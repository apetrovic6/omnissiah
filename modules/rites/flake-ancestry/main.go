package main

import (
	"bytes"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"maps"
	"os"
	"os/exec"
	"os/signal"
	"slices"
	"strings"
	"syscall"
	"time"
)

const trailerName = "Flake-Ancestry-Exception"

func main() {
	os.Exit(realMain(os.Args[1:], newProver().prove, os.Stdout, os.Stderr))
}

func realMain(args []string, prove func(context.Context, pin, pin) proof, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("flake-ancestry", flag.ContinueOnError)
	flags.SetOutput(stderr)
	var repo gitRepo
	merge := flags.Bool("merge", false, "check the merged lock")
	flags.StringVar(&repo.remote, "remote", "", "remote for missing Git history")
	flags.Usage = func() {
		fmt.Fprintln(stderr, "usage: flake-ancestry [--merge] [--remote <remote>] <base> <candidate>")
	}
	if err := flags.Parse(args); err != nil || flags.NArg() != 2 {
		if err == nil {
			flags.Usage()
		}
		return 2
	}
	// An interrupted or terminated check cancels its Git commands and
	// returns through every deferred cleanup: no temporary store is left
	// behind, with or without the push URL.
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	ctx, cancel := context.WithTimeout(ctx, 3*time.Minute)
	defer cancel()
	verify := func(g gitRepo, base, candidate string) error {
		return check(ctx, g, base, candidate, prove, stdout)
	}
	run := repo.checkPair
	if *merge {
		run = repo.checkMerge
	}
	if err := run(ctx, flags.Arg(0), flags.Arg(1), verify); err != nil {
		fmt.Fprintln(stderr, "flake-ancestry:", err)
		return 1
	}
	return 0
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
		switch pinIssue := old.contentChange(new); {
		case new.problem != "":
			result = proof{unknown, "candidate " + new.problem}
		case old.problem != "":
			result = proof{unknown, "base " + old.problem}
		case pinIssue != "":
			result = proof{approval, pinIssue}
		case old.source != new.source:
			result = proof{approval, "source repository changed"}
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
	dir    string
	remote string // push target to fetch missing history from, if any
	env    []string
	// history is set in a temporary store (see history.go).
	history *historyStore
	// incoming is the real tip when the candidate is a synthetic merge.
	incoming string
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
		// Some commands, such as merge-tree, report a result with exit code 1.
		return out.buf.Bytes(), fmt.Errorf("git %s: %w: %q", args[0], err, bytes.TrimSpace(stderr.buf.Bytes()))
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
	content, err := g.readingBlobs().run(ctx, 16<<20, "cat-file", "blob", blob)
	if err != nil {
		return nil, err
	}
	return parseLock(content)
}
