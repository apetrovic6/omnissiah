package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"os/exec"
	"slices"
	"strings"
	"time"
)

const trailerName = "Flake-Ancestry-Exception"

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: flake-ancestry <base> <candidate>")
		os.Exit(2)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	defer cancel()
	if err := check(ctx, gitRepo{}, os.Args[1], os.Args[2], newProver().prove, os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, "flake-ancestry:", err)
		os.Exit(1)
	}
}

func check(ctx context.Context, repo gitRepo, base, candidate string, prove func(context.Context, pin, pin) proof, output io.Writer) error {
	oldCommit, err := repo.commit(ctx, base)
	if err != nil {
		return fmt.Errorf("base: %w", err)
	}
	newCommit, err := repo.commit(ctx, candidate)
	if err != nil {
		return fmt.Errorf("candidate: %w", err)
	}
	if oldCommit == newCommit {
		return nil
	}
	oldBlob, err := repo.lockObject(ctx, oldCommit)
	if err != nil {
		return fmt.Errorf("base flake.lock: %w", err)
	}
	newBlob, err := repo.lockObject(ctx, newCommit)
	if err != nil {
		return fmt.Errorf("candidate flake.lock: %w", err)
	}
	if oldBlob == newBlob {
		return nil
	}
	if newBlob == "" {
		return errors.New("candidate removes flake.lock")
	}
	oldRoot, err := repo.readLock(ctx, oldBlob)
	if err != nil {
		return fmt.Errorf("base flake.lock: %w", err)
	}
	newRoot, err := repo.readLock(ctx, newBlob)
	if err != nil {
		return fmt.Errorf("candidate flake.lock: %w", err)
	}
	changes, err := retainedInputs(oldRoot, newRoot)
	if err != nil {
		return err
	}

	type comparison struct{ old, new pin }
	seen := make(map[comparison]proof)
	type decision struct {
		retainedInput
		proof
	}
	var decisions []decision
	// Ambiguous renames compare against all previous pins from that source.
	// A nested rollback is a warning only under a root that stayed unchanged
	// or advanced; a rejected or approved root rewind does not waive it.
	type rootState struct{ nonRewinding, advanced bool }
	owners := make(map[string]rootState)
	markOwner := func(input retainedInput, nonRewinding, advanced bool) {
		if input.path == input.owner {
			previous, found := owners[input.owner]
			owners[input.owner] = rootState{nonRewinding && (!found || previous.nonRewinding), advanced || previous.advanced}
		}
	}
	for _, input := range changes {
		old, new := input.old, input.new
		if old == new {
			markOwner(input, old.problem == "", false)
			continue
		}
		var result proof
		switch archiveIssue := old.tarballChange(new); {
		case new.problem != "":
			result = proof{unknown, "candidate " + new.problem}
		case old.problem != "":
			result = proof{unknown, "base " + old.problem}
		case archiveIssue != "":
			result = proof{approval, archiveIssue}
		case old.source != new.source:
			result = proof{approval, "source repository changed"}
		case old.rev == new.rev:
			markOwner(input, true, false)
			continue
		case new.rev == "":
			result = proof{approval, "candidate lost its Git revision"}
		case old.rev == "":
			result = proof{unknown, "base has no Git revision to compare"}
		case !old.public || !new.public:
			result = proof{unknown, "no supported public HTTPS Git upstream"}
		default:
			key := comparison{old, new}
			var ok bool
			result, ok = seen[key]
			if !ok {
				result = prove(ctx, old, new)
				seen[key] = result
			}
		}
		markOwner(input, result.kind == forward, result.kind == forward)
		decisions = append(decisions, decision{input, result})
	}

	var pending []decision
	var failures []error
	for _, d := range decisions {
		line := fmt.Sprintf("%s: %s -> %s", d.path, d.old.tuple(), d.new.tuple())
		switch {
		case d.kind == forward:
			fmt.Fprintf(output, "flake-ancestry: %s: forward\n", line)
		case d.kind == behind && d.path != d.owner && owners[d.owner].nonRewinding:
			movement := "stayed unchanged"
			if owners[d.owner].advanced {
				movement = "moved forward"
			}
			fmt.Fprintf(output, "flake-ancestry: warning: %s: %s (root input %s %s)\n", line, d.reason, d.owner, movement)
		case d.kind == unknown:
			fmt.Fprintf(output, "flake-ancestry: %s: %s\n", line, d.reason)
			failures = append(failures, fmt.Errorf("%s: %s", line, d.reason))
		default:
			fmt.Fprintf(output, "flake-ancestry: %s: %s (requires an exception)\n", line, d.reason)
			pending = append(pending, d)
		}
	}
	if len(pending) == 0 {
		return errors.Join(failures...)
	}

	// Do not attempt to deepen a shallow clone until all pin verdicts are
	// visible. An inaccessible origin must not hide any of the diagnostics.
	exceptions, err := repo.exceptions(ctx, oldCommit, newCommit)
	if err != nil {
		paths := make(map[string]bool)
		for _, d := range pending {
			paths[d.path] = true
		}
		failures = append(failures, fmt.Errorf("read %s for %s: %w", trailerName, strings.Join(slices.Sorted(maps.Keys(paths)), ", "), err))
	}
	for _, d := range pending {
		tuple := d.path + " " + d.old.tuple() + " " + d.new.tuple()
		if reason := exceptions[tuple]; reason != "" {
			fmt.Fprintf(output, "flake-ancestry: approved %s (%s): %q\n", tuple, d.reason, reason)
		} else {
			failures = append(failures, fmt.Errorf("%s: %s; to approve, add the commit trailer `%s: %s <reason>`", d.path, d.reason, trailerName, tuple))
		}
	}
	return errors.Join(failures...)
}

type gitRepo struct {
	dir string
	env []string
}

func (g gitRepo) run(ctx context.Context, limit int, args ...string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, "git", args...)
	cmd.Dir = g.dir
	cmd.Env = g.env
	if cmd.Env == nil {
		cmd.Env = append(os.Environ(), "GIT_NO_REPLACE_OBJECTS=1", "GIT_NO_LAZY_FETCH=1")
	}
	cmd.WaitDelay = time.Second
	out := limitedBuffer{remaining: limit}
	stderr := limitedBuffer{remaining: 8 << 10}
	cmd.Stdout, cmd.Stderr = &out, &stderr
	err := cmd.Run()
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if out.truncated {
		return nil, fmt.Errorf("git %s output exceeds %d bytes", args[0], limit)
	}
	if err != nil {
		return nil, fmt.Errorf("git %s: %w: %q", args[0], err, bytes.TrimSpace(stderr.buf.Bytes()))
	}
	return out.buf.Bytes(), nil
}

type limitedBuffer struct {
	buf       bytes.Buffer
	remaining int
	truncated bool
}

func (b *limitedBuffer) Write(p []byte) (int, error) {
	n := min(b.remaining, len(p))
	_, _ = b.buf.Write(p[:n])
	b.remaining -= n
	b.truncated = b.truncated || n < len(p)
	return len(p), nil
}

func (g gitRepo) commit(ctx context.Context, revision string) (string, error) {
	actual, err := g.run(ctx, 128, "rev-parse", "--verify", "--end-of-options", revision+"^{commit}")
	if err != nil {
		return "", err
	}
	return string(bytes.TrimSpace(actual)), nil
}

func (g gitRepo) lockObject(ctx context.Context, commit string) (string, error) {
	entry, err := g.run(ctx, 512, "ls-tree", "--full-tree", commit, "--", "flake.lock")
	if err != nil || len(entry) == 0 {
		return "", err
	}
	fields := strings.Fields(string(entry))
	if len(fields) != 4 || (fields[0] != "100644" && fields[0] != "100755") || fields[1] != "blob" || !objectID.MatchString(fields[2]) || fields[3] != "flake.lock" {
		return "", errors.New("expected a regular Git blob")
	}
	return fields[2], nil
}

func (g gitRepo) readLock(ctx context.Context, blob string) (*lockNode, error) {
	if blob == "" {
		return nil, nil
	}
	content, err := g.run(ctx, 16<<20, "cat-file", "blob", blob)
	if err != nil {
		return nil, err
	}
	return parseLock(content)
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

func (g gitRepo) completeIncomingRange(ctx context.Context, base, candidate string) error {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()

	for _, depth := range []int{32, 128, 512, 0} {
		boundaries, err := g.incomingBoundaries(ctx, base, candidate)
		if err != nil {
			return fmt.Errorf("cannot establish the exact incoming Git range: %w", err)
		}
		if len(boundaries) == 0 {
			return nil
		}
		if depth == 0 {
			break
		}
		// Fetch the shallow roots relevant to these two commits, not all
		// refs. The candidate itself may have never been published.
		args := []string{"fetch", "--no-tags", "--no-write-fetch-head", "--no-auto-maintenance", "--no-recurse-submodules",
			fmt.Sprintf("--deepen=%d", depth), "--", "origin"}
		if _, err := g.run(ctx, 4096, append(args, boundaries...)...); err != nil {
			// Don't print fetch stderr: a transport can include credentials
			// from the local origin configuration in its diagnostics.
			return errors.New("cannot deepen the incoming Git range from origin; fetch enough history to read its exception trailers")
		}
	}
	return errors.New("incoming Git range is still shallow after bounded deepening; fetch enough history to read its exception trailers")
}

func (g gitRepo) incomingBoundaries(ctx context.Context, base, candidate string) ([]string, error) {
	shallow, err := g.run(ctx, 64, "rev-parse", "--is-shallow-repository")
	if err != nil || string(bytes.TrimSpace(shallow)) == "false" {
		return nil, err
	}

	// If every visible incoming commit descends from base, no incoming
	// history is cut off: any shallow edge on that side is behind base.
	// This lets a shallow checkout with a local child read its trailers
	// without contacting origin.
	incoming := base + ".." + candidate
	count, err := g.run(ctx, 64, "rev-list", "--count", incoming)
	if err != nil {
		return nil, err
	}
	alongBase, err := g.run(ctx, 64, "rev-list", "--count", "--ancestry-path="+base, incoming)
	if err != nil {
		return nil, err
	}
	if bytes.Equal(count, alongBase) {
		return nil, nil
	}

	path, err := g.run(ctx, 1<<16, "rev-parse", "--path-format=absolute", "--git-path", "shallow")
	if err != nil {
		return nil, err
	}
	shallowIDs, err := os.ReadFile(strings.TrimSuffix(string(path), "\n"))
	if err != nil {
		return nil, err
	}
	roots, err := g.run(ctx, 1<<20, "rev-list", "--max-parents=0", base, candidate)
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
