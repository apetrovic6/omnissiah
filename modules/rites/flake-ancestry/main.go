package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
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

	type comparison struct {
		repo, old, new string
	}
	seen := make(map[comparison]proof)
	var exceptions map[string]string
	var failures []error
	for _, input := range changes {
		old, new := input.old, input.new
		var result proof
		switch {
		case new.problem != "":
			result = proof{unknown, "candidate " + new.problem}
		case old.problem != "":
			result = proof{unknown, "base " + old.problem}
		case old.source != new.source:
			result = proof{approval, "source repository changed"}
		case old.rev == new.rev:
			continue
		case new.rev == "":
			result = proof{approval, "candidate lost its Git revision"}
		case old.rev == "":
			result = proof{unknown, "base has no Git revision to compare"}
		case !old.public || !new.public:
			result = proof{unknown, "no supported public HTTPS Git upstream"}
		default:
			key := comparison{old.source, old.rev, new.rev}
			var ok bool
			result, ok = seen[key]
			if !ok {
				result = prove(ctx, old, new)
				seen[key] = result
			}
		}
		if result.kind == forward {
			continue
		}
		tuple := input.path + " " + old.tuple() + " " + new.tuple()
		if result.kind != unknown {
			if exceptions == nil {
				exceptions, err = repo.exceptions(ctx, oldCommit, newCommit)
				if err != nil {
					return fmt.Errorf("read %s: %w", trailerName, err)
				}
			}
			if reason := exceptions[tuple]; reason != "" {
				fmt.Fprintf(output, "flake-ancestry: approved %s (%s): %q\n", tuple, result.reason, reason)
				continue
			}
			failures = append(failures, fmt.Errorf("%s: %s; to approve, add the commit trailer `%s: %s <reason>`", input.path, result.reason, trailerName, tuple))
		} else {
			failures = append(failures, fmt.Errorf("%s: %s -> %s: %s", input.path, old.tuple(), new.tuple(), result.reason))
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
	shallow, err := g.run(ctx, 64, "rev-parse", "--is-shallow-repository")
	if err != nil {
		return nil, err
	}
	if string(bytes.TrimSpace(shallow)) != "false" {
		return nil, errors.New("need full local history to determine the exact incoming commit range")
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
