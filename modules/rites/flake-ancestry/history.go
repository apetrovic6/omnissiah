package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

// historyStore is a temporary bare repository that borrows the caller's
// objects as alternates and starts from a copy of its shallow boundary.
// Missing commits, deeper history and the synthetic merge are written here,
// never to the caller's clone: its objects, refs and shallow file stay as
// they were.
type historyStore struct {
	// fetch is set when the push target is the store's promisor remote, so
	// that history may be fetched from it.
	fetch bool
	// blobs is the environment for commands that read file contents: it lets
	// Git fetch blobs that a blob-filtered fetch left out. Every other
	// command runs without lazy fetching, which for a missing commit would
	// download its whole history without negotiation.
	blobs []string
}

const historyRemote = "ancestry"

// Each deepen fetches commits and trees, not blobs.
var deepenSteps = []int{64, 512, 4096}

// Each fetch from the push target has its own limit, well inside the
// overall budget, so that a hanging remote fails the check promptly.
var historyFetchTimeout = 30 * time.Second

// overlay creates the temporary store. The caller must call the returned
// cleanup function.
func (g gitRepo) overlay(ctx context.Context) (gitRepo, func(), error) {
	paths, err := g.run(ctx, 1<<16, "rev-parse", "--path-format=absolute", "--git-path", "objects", "--git-path", "shallow", "--show-object-format")
	lines := strings.Split(strings.TrimSuffix(string(paths), "\n"), "\n")
	if err != nil || len(lines) != 3 {
		return gitRepo{}, func() {}, fmt.Errorf("cannot locate the Git object store: %w", err)
	}
	objects, shallow, format := lines[0], lines[1], lines[2]
	url := ""
	if g.remote != "" {
		url = g.remote
		// A configured remote name; anything else is used as a URL.
		if named, err := g.run(ctx, 1<<16, "remote", "get-url", "--", g.remote); err == nil {
			url = strings.TrimSuffix(string(named), "\n")
		}
	}
	localVars, err := g.run(ctx, 4096, "rev-parse", "--local-env-vars")
	if err != nil {
		return gitRepo{}, func() {}, err
	}

	dir, err := os.MkdirTemp("", "flake-ancestry-history-")
	if err != nil {
		return gitRepo{}, func() {}, err
	}
	cleanup := func() { os.RemoveAll(dir) }

	// Never let the caller's GIT_DIR, GIT_OBJECT_DIRECTORY, GIT_INDEX_FILE
	// and so on point a command in the store back at the caller's clone.
	env := g.env
	if env == nil {
		env = os.Environ()
	}
	drop := strings.Fields(string(localVars))
	env = slices.DeleteFunc(slices.Clone(env), func(v string) bool {
		name, _, _ := strings.Cut(v, "=")
		return slices.Contains(drop, name) || name == "GIT_NO_LAZY_FETCH" || name == "GIT_NO_REPLACE_OBJECTS" ||
			name == "GIT_CONFIG_COUNT" || strings.HasPrefix(name, "GIT_CONFIG_KEY_") || strings.HasPrefix(name, "GIT_CONFIG_VALUE_")
	})
	env = append(env, "GIT_DIR="+dir, "GIT_NO_REPLACE_OBJECTS=1")
	if url != "" {
		// The URL may carry credentials. Give it to each command in its
		// environment, never in the store's config file or in argv.
		env = append(env, "GIT_CONFIG_COUNT=1", "GIT_CONFIG_KEY_0=remote."+historyRemote+".url", "GIT_CONFIG_VALUE_0="+url)
	}
	noLazy := append(slices.Clone(env), "GIT_NO_LAZY_FETCH=1")
	store := &historyStore{fetch: url != "", blobs: noLazy}
	if url != "" {
		store.blobs = env
	}
	o := gitRepo{dir: dir, env: noLazy, history: store}

	if _, err := o.run(ctx, 512, "init", "--quiet", "--bare", "--template=", "--object-format="+format); err != nil {
		cleanup()
		return gitRepo{}, func() {}, err
	}
	if err := os.WriteFile(filepath.Join(dir, "objects", "info", "alternates"), []byte(objects+"\n"), 0o600); err != nil {
		cleanup()
		return gitRepo{}, func() {}, err
	}
	if boundary, err := os.ReadFile(shallow); err == nil {
		err = os.WriteFile(filepath.Join(dir, "shallow"), boundary, 0o600)
		if err != nil {
			cleanup()
			return gitRepo{}, func() {}, err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		cleanup()
		return gitRepo{}, func() {}, err
	}
	config := [][2]string{{"gc.auto", "0"}, {"maintenance.auto", "false"}, {"fetch.writeCommitGraph", "false"}}
	if url != "" {
		config = append(config,
			[2]string{"remote." + historyRemote + ".promisor", "true"},
			[2]string{"remote." + historyRemote + ".partialclonefilter", "blob:none"},
			[2]string{"core.repositoryformatversion", "1"},
			[2]string{"extensions.partialClone", historyRemote})
	}
	for _, kv := range config {
		if _, err := o.run(ctx, 512, "config", kv[0], kv[1]); err != nil {
			cleanup()
			return gitRepo{}, func() {}, err
		}
	}
	// Copy the caller's refs so that a fetch negotiates from what it has.
	refs, err := g.run(ctx, 16<<20, "for-each-ref", "--format=create refs/caller/%(refname) %(objectname)", "refs/heads", "refs/remotes", "refs/tags")
	if err == nil && len(refs) > 0 {
		cmd := exec.CommandContext(ctx, "git", "update-ref", "--stdin")
		cmd.Dir, cmd.Env, cmd.Stdin = dir, env, bytes.NewReader(refs)
		err = cmd.Run()
	}
	if err != nil {
		cleanup()
		return gitRepo{}, func() {}, fmt.Errorf("cannot prepare the temporary Git store: %w", err)
	}
	return o, cleanup, nil
}

func (g gitRepo) shallow(ctx context.Context) (bool, error) {
	out, err := g.run(ctx, 64, "rev-parse", "--is-shallow-repository")
	return string(bytes.TrimSpace(out)) == "true", err
}

// resolve finds a commit in the caller's clone, or fetches a missing full
// object ID from the push target into the store.
func (g gitRepo) resolve(ctx context.Context, caller gitRepo, revision string) (string, error) {
	if commit, err := caller.commit(ctx, revision); err == nil {
		return commit, nil
	}
	if !objectID.MatchString(revision) || g.history == nil || !g.history.fetch {
		return "", fmt.Errorf("commit %s is not available locally", revision)
	}
	args := []string{"fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--no-auto-maintenance", "--no-recurse-submodules", "--filter=blob:none"}
	// A full clone negotiates the missing commits exactly. A shallow store
	// takes the tip alone and deepens only if the check needs history.
	if shallow, err := g.shallow(ctx); err != nil {
		return "", err
	} else if shallow {
		args = append(args, "--depth=1")
	}
	if _, err := g.fetch(ctx, append(args, "--", historyRemote, revision)...); err != nil {
		// fetch never returns Git's stderr, which can include credentials.
		return "", fmt.Errorf("cannot fetch commit %s from the push remote: %w", revision, err)
	}
	return g.commit(ctx, revision)
}

func (g gitRepo) checkPair(ctx context.Context, base, candidate string, verify func(gitRepo, string, string) error) error {
	if g.remote == "" {
		return verify(g, base, candidate)
	}
	o, cleanup, err := g.overlay(ctx)
	defer cleanup()
	if err != nil {
		return err
	}
	if base, err = o.resolve(ctx, g, base); err != nil {
		return fmt.Errorf("base: %w", err)
	}
	if candidate, err = o.resolve(ctx, g, candidate); err != nil {
		return fmt.Errorf("candidate: %w", err)
	}
	return verify(o, base, candidate)
}

// checkMerge verifies the lock that merging candidate into base would land,
// as the pull request job does with its synthetic merge. Only a conflict in
// flake.lock itself stops it; other conflicted files don't matter here.
func (g gitRepo) checkMerge(ctx context.Context, base, candidate string, verify func(gitRepo, string, string) error) error {
	o, cleanup, err := g.overlay(ctx)
	defer cleanup()
	if err != nil {
		return err
	}
	if base, err = o.resolve(ctx, g, base); err != nil {
		return fmt.Errorf("base: %w", err)
	}
	if candidate, err = o.resolve(ctx, g, candidate); err != nil {
		return fmt.Errorf("candidate: %w", err)
	}
	var forks []string
	for step := 0; ; step++ {
		found, known, err := o.knownForks(ctx, base, candidate)
		if err != nil {
			return err
		}
		if known {
			forks = found
			break
		}
		if step == len(deepenSteps) {
			return errors.New("no certain merge base within the bounded history; fetch more history")
		}
		if err := o.deepen(ctx, base, candidate, deepenSteps[step]); err != nil {
			return fmt.Errorf("cannot find the merge base: %w", err)
		}
	}
	switch {
	case slices.Contains(forks, candidate):
		return nil // Nothing incoming: master already has the candidate.
	case slices.Equal(forks, []string{base}):
		return verify(o, base, candidate)
	}

	out, err := o.readingBlobs().run(ctx, 1<<20, "merge-tree", "--write-tree", "--name-only", "--no-messages", base, candidate)
	if err != nil && !exitCode(err, 1) {
		return fmt.Errorf("cannot merge the outgoing commit into the destination: %w", err)
	}
	lines := strings.Split(strings.TrimSuffix(string(out), "\n"), "\n")
	if !objectID.MatchString(lines[0]) {
		return errors.New("git merge-tree did not return a tree")
	}
	if slices.Contains(lines[1:], "flake.lock") {
		return errors.New("flake.lock conflicts with the destination branch; rebase and resolve it before pushing")
	}
	committer := o
	committer.env = append(slices.Clone(o.env),
		"GIT_AUTHOR_NAME=flake-ancestry", "GIT_AUTHOR_EMAIL=flake-ancestry@localhost", "GIT_AUTHOR_DATE=@0 +0000",
		"GIT_COMMITTER_NAME=flake-ancestry", "GIT_COMMITTER_EMAIL=flake-ancestry@localhost", "GIT_COMMITTER_DATE=@0 +0000")
	merge, err := committer.run(ctx, 128, "commit-tree", lines[0], "-p", base, "-p", candidate, "-m", "flake-ancestry: synthetic merge")
	if err != nil {
		return err
	}
	// The incoming range is base..candidate plus the merge itself.
	merged := o
	merged.incoming = candidate
	return verify(merged, base, string(bytes.TrimSpace(merge)))
}

func exitCode(err error, code int) bool {
	var exit *exec.ExitError
	return errors.As(err, &exit) && exit.ExitCode() == code
}

func (g gitRepo) exceptions(ctx context.Context, base, candidate string) (map[string]string, error) {
	if err := g.completeIncomingRange(ctx, base, candidate); err != nil {
		return nil, err
	}
	output, err := g.run(ctx, 4<<20, "log", "--no-notes", "--no-show-signature", "--no-color", "--format=%(trailers:key="+trailerName+",valueonly,unfold=true)", base+".."+candidate, "--")
	if err != nil {
		return nil, err
	}
	exceptions := make(map[string]string)
	for line := range strings.SplitSeq(string(output), "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 4 {
			tuple := strings.Join(fields[:3], " ")
			if _, ok := exceptions[tuple]; !ok {
				exceptions[tuple] = strings.Join(fields[3:], " ")
			}
		}
	}
	return exceptions, nil
}

// completeIncomingRange makes base..candidate exact, deepening only the
// temporary store, before its trailers are read.
func (g gitRepo) completeIncomingRange(ctx context.Context, base, candidate string) error {
	ctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	tip := candidate
	if g.incoming != "" {
		tip = g.incoming
	}
	for step := 0; ; step++ {
		exact, err := g.exactRange(ctx, base, tip)
		if err != nil {
			return fmt.Errorf("cannot establish the exact incoming Git range: %w", err)
		}
		if exact {
			return nil
		}
		if step == len(deepenSteps) {
			return errors.New("incoming Git range is still shallow after bounded deepening; fetch enough history to read its exception trailers")
		}
		if err := g.deepen(ctx, base, tip, deepenSteps[step]); err != nil {
			return err
		}
	}
}

// exactRange reports whether base..tip lists exactly the commits that are
// not ancestors of base, despite a shallow history. That holds when every
// listed commit descends from a visible merge base (so no listed commit is
// shallow) and every shallow commit behind base is behind a merge base too
// (so no listed commit is an ancestor of base through hidden history).
func (g gitRepo) exactRange(ctx context.Context, base, tip string) (bool, error) {
	if shallow, err := g.shallow(ctx); err != nil || !shallow {
		return err == nil, err
	}
	out, err := g.run(ctx, 1<<20, "merge-base", "--all", base, tip)
	if exitCode(err, 1) {
		return false, nil
	} else if err != nil {
		return false, err
	}
	forks := strings.Fields(string(out))
	incoming := base + ".." + tip
	count, err := g.run(ctx, 64, "rev-list", "--count", incoming)
	if err != nil {
		return false, err
	}
	args := []string{"rev-list", "--count"}
	for _, fork := range forks {
		args = append(args, "--ancestry-path="+fork)
	}
	along, err := g.run(ctx, 64, append(args, incoming)...)
	if err != nil || !bytes.Equal(count, along) {
		return false, err
	}
	behind, err := g.shallowRoots(ctx, append([]string{base, "--not"}, forks...)...)
	return len(behind) == 0, err
}

// shallowRoots lists the shallow boundary commits reachable from the given
// revisions, and only those: unrelated cut-off branches are left alone.
func (g gitRepo) shallowRoots(ctx context.Context, revisions ...string) ([]string, error) {
	path, err := g.run(ctx, 1<<16, "rev-parse", "--path-format=absolute", "--git-path", "shallow")
	if err != nil {
		return nil, err
	}
	shallowIDs, err := os.ReadFile(strings.TrimSuffix(string(path), "\n"))
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	} else if err != nil {
		return nil, err
	}
	roots, err := g.run(ctx, 1<<20, append([]string{"rev-list", "--max-parents=0"}, revisions...)...)
	if err != nil {
		return nil, err
	}
	reachable := make(map[string]bool)
	for _, id := range strings.Fields(string(roots)) {
		reachable[id] = true
	}
	var needed []string
	for _, id := range strings.Fields(string(shallowIDs)) {
		if reachable[id] && objectID.MatchString(id) {
			needed = append(needed, id)
		}
	}
	return needed, nil
}

// deepen fetches more history behind the shallow boundaries of base and tip
// into the temporary store. The tip may never have been published, so ask
// for the boundary commits, which came from the remote.
func (g gitRepo) deepen(ctx context.Context, base, tip string, depth int) error {
	boundaries, err := g.shallowRoots(ctx, base, tip)
	if err != nil {
		return err
	}
	if len(boundaries) == 0 {
		return errors.New("the two commits share no history")
	}
	if g.history == nil || !g.history.fetch {
		return errors.New("history is shallow; fetch more history or pass --remote to read it into a temporary store")
	}
	args := []string{"fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--no-auto-maintenance", "--no-recurse-submodules",
		"--filter=blob:none", fmt.Sprintf("--deepen=%d", depth), "--", historyRemote}
	if _, err := g.fetch(ctx, append(args, boundaries...)...); err != nil {
		return fmt.Errorf("cannot deepen the incoming Git range from the push remote (%w); fetch enough history to read its exception trailers", err)
	}
	return nil
}

// readingBlobs returns the repository set up to read file contents.
func (g gitRepo) readingBlobs() gitRepo {
	if g.history != nil {
		g.env = g.history.blobs
	}
	return g
}

// fetch runs one fetch from the push target within historyFetchTimeout.
// Its error never includes Git's stderr, which can contain credentials.
func (g gitRepo) fetch(ctx context.Context, args ...string) ([]byte, error) {
	fetchCtx, cancel := context.WithTimeout(ctx, historyFetchTimeout)
	defer cancel()
	out, err := g.run(fetchCtx, 4096, args...)
	if err != nil && ctx.Err() == nil && fetchCtx.Err() != nil {
		return nil, fmt.Errorf("timed out after %s", historyFetchTimeout)
	}
	if err != nil {
		return nil, errors.New("failed")
	}
	return out, nil
}

// knownForks returns the merge bases of base and candidate, and whether
// they are the true ones. In a shallow history Git can find an older
// common ancestor while the real fork is cut off. That is ruled out when
// no shallow boundary reachable from either commit lies outside the merge
// bases: a better fork would be an ancestor of such a boundary.
func (g gitRepo) knownForks(ctx context.Context, base, candidate string) ([]string, bool, error) {
	out, err := g.run(ctx, 1<<20, "merge-base", "--all", base, candidate)
	if exitCode(err, 1) {
		return nil, false, nil
	} else if err != nil {
		return nil, false, err
	}
	forks := strings.Fields(string(out))
	hidden, err := g.shallowRoots(ctx, append([]string{base, candidate, "--not"}, forks...)...)
	return forks, err == nil && len(hidden) == 0, err
}
