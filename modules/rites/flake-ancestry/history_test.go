package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// twoInputs locks inputs a and b, one field per line like a real lock, so
// that independent edits merge cleanly.
func twoInputs(t *testing.T, a, b string) []byte {
	var lock bytes.Buffer
	if err := json.Indent(&lock, fixtureLock(t, "root", attrs{"a": "a", "b": "b"}, attrs{
		"a": fixtureNode("example", "a", a, nil),
		"b": fixtureNode("example", "b", b, nil),
	}), "", "  "); err != nil {
		t.Fatal(err)
	}
	return lock.Bytes()
}

// byRevision orders the fixture revisions revA < revB < revC.
func byRevision(_ context.Context, old, new pin) proof {
	if old.rev < new.rev {
		return proof{forward, ""}
	}
	return proof{behind, "candidate is behind the base revision"}
}

func runMerge(t *testing.T, g gitRepo, base, candidate string) (string, error) {
	t.Helper()
	var out bytes.Buffer
	err := g.checkMerge(t.Context(), base, candidate, func(repo gitRepo, base, candidate string) error {
		return check(t.Context(), repo, base, candidate, byRevision, &out)
	})
	return out.String(), err
}

func TestMergeChecksTheLockThatWouldLand(t *testing.T) {
	g := fixtureRepo(t)
	fixtureWrite(t, g, "other.txt", []byte("base\n"))
	fixtureGit(t, g, "add", "--", "other.txt")
	fork := fixtureCommit(t, g, twoInputs(t, revA, revA), "fork")
	fixtureWrite(t, g, "other.txt", []byte("master\n"))
	fixtureGit(t, g, "add", "--", "other.txt")
	master := fixtureCommit(t, g, twoInputs(t, revB, revA), "master advances a")

	fixtureGit(t, g, "switch", "--quiet", "-c", "stale", fork)
	fixtureWrite(t, g, "other.txt", []byte("branch\n")) // conflicts, but not in the lock
	fixtureGit(t, g, "add", "--", "other.txt")
	stale := fixtureCommit(t, g, twoInputs(t, revA, revB), "stale branch advances b")
	out, err := runMerge(t, g, master, stale)
	if err != nil || strings.Contains(out, "flake-ancestry: a: ") || !strings.Contains(out, "flake-ancestry: b: ") {
		t.Fatalf("stale branch with an independent bump was refused or misread: %v\n%s", err, out)
	}

	fixtureGit(t, g, "switch", "--quiet", "-c", "rollback", master)
	rollback := fixtureCommit(t, g, twoInputs(t, revA, revA), "roll back a")
	if _, err := runMerge(t, g, master, rollback); err == nil || !strings.HasPrefix(err.Error(), "a: ") {
		t.Fatalf("rollback on a current branch was accepted: %v", err)
	}
	fixtureGit(t, g, "switch", "--quiet", "-c", "stale-rollback", fork)
	fixtureCommit(t, g, []byte(`{"version":7,"root":"root","nodes":{"root":{}}}`), "drop all inputs")
	dropped := fixtureCommit(t, g, twoInputs(t, revA, revC), "restore the lock with b advanced")
	if out, err := runMerge(t, g, master, dropped); err != nil || strings.Contains(out, "flake-ancestry: a: ") {
		// The branch never touched a after the fork, so the merge keeps
		// master's a; only b's own move is checked.
		t.Fatalf("a branch-side lock churn was misread: %v\n%s", err, out)
	}

	fixtureGit(t, g, "switch", "--quiet", "-c", "lock-conflict", fork)
	conflict := fixtureCommit(t, g, twoInputs(t, revC, revA), "advance a differently")
	if _, err := runMerge(t, g, master, conflict); err == nil || !strings.Contains(err.Error(), "flake.lock conflicts") {
		t.Fatalf("a lock conflict was not reported: %v", err)
	}
	if objects := fixtureGit(t, g, "count-objects"); objects != fixtureGit(t, g, "count-objects") || len(fixtureGit(t, g, "for-each-ref", "refs/caller")) != 0 {
		t.Fatal("unexpected repository state")
	}
	if refs := fixtureGit(t, g, "for-each-ref", "--format=%(refname)"); strings.Contains(refs, "caller") {
		t.Fatalf("the temporary store's refs leaked into the clone: %s", refs)
	}
}

func TestMergeWritesNothingToTheCaller(t *testing.T) {
	g := fixtureRepo(t)
	fork := fixtureCommit(t, g, twoInputs(t, revA, revA), "fork")
	master := fixtureCommit(t, g, twoInputs(t, revB, revA), "master advances a")
	fixtureGit(t, g, "switch", "--quiet", "-c", "stale", fork)
	stale := fixtureCommit(t, g, twoInputs(t, revA, revB), "stale branch advances b")
	fixtureGit(t, g, "gc", "--quiet")
	before := fixtureGit(t, g, "count-objects", "-v")
	if _, err := runMerge(t, g, master, stale); err != nil {
		t.Fatal(err)
	}
	if after := fixtureGit(t, g, "count-objects", "-v"); after != before {
		t.Fatalf("the synthetic merge was written to the caller's clone:\n%s\n%s", before, after)
	}
}

// A shallow clone hides the fork of a stale branch. The merge and its
// trailers are read from a temporary store deepened from the push target,
// and only as far as the branch's own range needs.
func TestShallowStaleMergeDeepensOnlyTheTemporaryStore(t *testing.T) {
	remote := fixtureRepo(t)
	fixtureCommit(t, remote, twoInputs(t, revA, revB), "old history")
	for range 6 {
		fixtureCommit(t, remote, nil, "more old history")
	}
	fork := fixtureCommit(t, remote, twoInputs(t, revA, revB), "fork")
	master := fixtureCommit(t, remote, twoInputs(t, revB, revB), "master advances a")
	fixtureGit(t, remote, "switch", "--quiet", "-c", "stale", fork)
	trailer := trailerName + ": b https://github.com/example/b@" + revB + " https://github.com/example/b@" + revA + " reviewed rollback"
	stale := fixtureCommit(t, remote, twoInputs(t, revA, revA), "roll back b\n\n"+trailer)

	g := gitRepo{dir: t.TempDir(), env: remote.env}
	fixtureGit(t, g, "clone", "--quiet", "--depth=1", "--no-single-branch", "file://"+remote.dir, ".")
	fixtureGit(t, g, "remote", "rename", "origin", "push-target")
	g.remote = "push-target"
	shallow := filepath.Join(g.dir, ".git", "shallow")
	boundary, err := os.ReadFile(shallow)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := g.run(t.Context(), 64, "merge-base", master, stale); err == nil {
		t.Fatal("the fixture exposes the fork")
	}
	// One step of depth 1 reaches the fork, but not the root: the
	// trailer range must be judged on the branch, not the synthetic merge.
	steps := deepenSteps
	deepenSteps = []int{1}
	defer func() { deepenSteps = steps }()
	out, err := runMerge(t, g, master, stale)
	if err != nil || !strings.Contains(out, "approved b ") || strings.Contains(out, "flake-ancestry: a: ") {
		t.Fatalf("shallow stale branch: %v\n%s", err, out)
	}
	if after, err := os.ReadFile(shallow); err != nil || !bytes.Equal(after, boundary) {
		t.Fatalf("the caller's shallow boundary changed: %v", err)
	}
}

// A force push to master: the old remote tip is not in the clone.
func TestPairFetchesAMissingBaseIntoTheTemporaryStore(t *testing.T) {
	remote := fixtureRepo(t)
	// The base arrives without blobs; its lock is read from the remote.
	fixtureGit(t, remote, "config", "uploadpack.allowFilter", "true")
	fork := fixtureCommit(t, remote, oneInput(t, "project", revA), "fork")
	base := fixtureCommit(t, remote, oneInput(t, "project", revC), "remote master")
	g := gitRepo{dir: t.TempDir(), env: remote.env}
	fixtureGit(t, g, "init", "--quiet", "--template=", "-b", "fixture")
	fixtureGit(t, g, "fetch", "--quiet", "file://"+remote.dir, fork+":refs/heads/start")
	fixtureGit(t, g, "switch", "--quiet", "start")
	candidate := fixtureCommit(t, g, oneInput(t, "project", revB), "rewritten master")
	if _, err := g.commit(t.Context(), base); err == nil {
		t.Fatal("the fixture already has the base")
	}
	g.remote = "file://" + remote.dir
	var out bytes.Buffer
	err := g.checkPair(t.Context(), base, candidate, func(repo gitRepo, base, candidate string) error {
		return check(t.Context(), repo, base, candidate, byRevision, &out)
	})
	if err == nil || !strings.HasPrefix(err.Error(), "input: ") {
		t.Fatalf("rollback against a missing base was not checked: %v\n%s", err, &out)
	}
	if _, err := g.commit(t.Context(), base); err == nil {
		t.Fatal("the missing base was fetched into the caller's clone")
	}
}

func TestDeepenAsksOnlyForTheTwoCommitsBoundaries(t *testing.T) {
	remote := fixtureRepo(t)
	root := fixtureCommit(t, remote, oneInput(t, "project", revA), "root")
	fixtureCommit(t, remote, nil, "base parent")
	base := fixtureCommit(t, remote, nil, "base")
	fixtureGit(t, remote, "switch", "--quiet", "-c", "unrelated", root)
	fixtureCommit(t, remote, nil, "unrelated parent")
	fixtureCommit(t, remote, nil, "unrelated tip")
	g := gitRepo{dir: t.TempDir(), env: remote.env}
	fixtureGit(t, g, "clone", "--quiet", "--depth=1", "--no-single-branch", "file://"+remote.dir, ".")
	all := strings.Fields(fixtureGit(t, g, "rev-parse", "--path-format=absolute", "--git-path", "shallow"))
	content, err := os.ReadFile(all[0])
	if err != nil || len(strings.Fields(string(content))) != 2 {
		t.Fatalf("fixture needs two shallow tips: %v %q", err, content)
	}
	got, err := g.shallowRoots(t.Context(), base, base)
	if err != nil || !slices.Equal(got, []string{base}) {
		t.Fatalf("deepen would ask for unrelated boundaries: %v %v", got, err)
	}
}

// Master merged a side branch whose commits a shallow clone cuts off. A
// branch built on that side branch looks as if it brought those commits,
// trailers included, unless the hidden side of base is deepened too.
func TestShallowBaseDoesNotLendLandedTrailersToTheBranch(t *testing.T) {
	remote := fixtureRepo(t)
	fork := fixtureCommit(t, remote, oneInput(t, "project", revB), "fork")
	main := fixtureCommit(t, remote, nil, "master work")
	fixtureGit(t, remote, "switch", "--quiet", "-c", "side", fork)
	trailer := trailerName + ": input " + sourceURL + "@" + revB + " " + sourceURL + "@" + revA + " side branch rollback"
	landed := fixtureCommit(t, remote, oneInput(t, "project", revA), "roll back on the side\n\n"+trailer)
	for range 3 {
		fixtureCommit(t, remote, nil, "more side work")
	}
	side := fixtureGit(t, remote, "rev-parse", "HEAD")
	// Master merges the side branch but keeps its own pin.
	merge := fixtureGit(t, remote, "commit-tree", main+"^{tree}", "-p", main, "-p", side, "-m", "merge side, keep the pin")
	fixtureGit(t, remote, "update-ref", "refs/heads/fixture", merge)
	fixtureGit(t, remote, "switch", "--quiet", "-c", "branch", landed)
	branch := fixtureCommit(t, remote, nil, "branch on the landed rollback")

	g := gitRepo{dir: t.TempDir(), env: remote.env}
	fixtureGit(t, g, "clone", "--quiet", "--depth=3", "--no-single-branch", "file://"+remote.dir, ".")
	if _, err := g.run(t.Context(), 64, "merge-base", "--is-ancestor", landed, merge); err == nil {
		t.Fatal("the fixture shows master's copy of the side branch")
	}
	g.remote = "origin"
	var out bytes.Buffer
	err := g.checkPair(t.Context(), merge, branch, func(repo gitRepo, base, candidate string) error {
		return check(t.Context(), repo, base, candidate, byRevision, &out)
	})
	if err == nil || !strings.Contains(err.Error(), "to approve") {
		t.Fatalf("a trailer that master already has approved the branch: %v\n%s", err, &out)
	}
}

func fileCommit(t *testing.T, g gitRepo, name, message string) string {
	t.Helper()
	content, _ := os.ReadFile(filepath.Join(g.dir, name))
	fixtureWrite(t, g, name, append(content, message+"\n"...))
	fixtureGit(t, g, "add", "--", name)
	return fixtureCommit(t, g, nil, message)
}

// Fable's round-3 scenario: a clone made at one depth and fetched later at
// another sees an older common ancestor while the real fork is cut off.
// Merging from that ancestor hides the branch's rollback.
func TestShallowMergeBaseMustBeTheRealFork(t *testing.T) {
	seed := fixtureRepo(t)
	fixtureGit(t, seed, "config", "uploadpack.allowFilter", "true")
	for _, m := range []string{"old 1", "old 2", "old 3"} {
		fileCommit(t, seed, "f.txt", m)
	}
	fixtureWrite(t, seed, "flake.lock", twoInputs(t, revA, revA))
	fixtureGit(t, seed, "add", "--", "flake.lock")
	old := fileCommit(t, seed, "f.txt", "O: b at its old pin")
	fixtureCommit(t, seed, twoInputs(t, revA, revB), "T: master advances b")

	work := gitRepo{dir: t.TempDir(), env: seed.env}
	fixtureGit(t, work, "clone", "--quiet", "--depth=2", "file://"+seed.dir, ".")
	rollback := fixtureCommit(t, work, twoInputs(t, revA, revA), "C: put b back")

	fileCommit(t, seed, "f.txt", "M2")
	fileCommit(t, seed, "f.txt", "M1")
	fixtureGit(t, seed, "switch", "--quiet", "-c", "side", old)
	fileCommit(t, seed, "g.txt", "P: side branch from O")
	fixtureGit(t, seed, "switch", "--quiet", "fixture")
	fixtureGit(t, seed, "merge", "--quiet", "--no-ff", "-m", "M: merge the side branch", "side")
	master := fixtureGit(t, seed, "rev-parse", "HEAD")
	fixtureGit(t, work, "fetch", "--quiet", "--depth=3", "origin", "fixture")
	if fork := fixtureGit(t, work, "merge-base", master, rollback); fork != old {
		t.Fatalf("the fixture must show the older ancestor as the merge base, got %s", fork)
	}

	work.remote = "origin"
	out, err := runMerge(t, work, master, rollback)
	if err == nil || !strings.HasPrefix(err.Error(), "b: ") {
		t.Fatalf("rollback behind a wrong shallow merge base passed: %v\n%s", err, out)
	}
}

// A pre-push hook can run with GIT_DIR, GIT_OBJECT_DIRECTORY and the like
// set. None of them may point the store's commands at the caller's clone.
func TestStoreIgnoresTheCallersGitEnvironment(t *testing.T) {
	remote := fixtureRepo(t)
	fork := fixtureCommit(t, remote, oneInput(t, "project", revA), "fork")
	base := fixtureCommit(t, remote, oneInput(t, "project", revC), "remote master")
	g := gitRepo{dir: t.TempDir(), env: remote.env}
	fixtureGit(t, g, "init", "--quiet", "--template=", "-b", "fixture")
	fixtureGit(t, g, "fetch", "--quiet", "file://"+remote.dir, fork+":refs/heads/start")
	fixtureGit(t, g, "switch", "--quiet", "start")
	candidate := fixtureCommit(t, g, oneInput(t, "project", revB), "rewritten master")
	git := filepath.Join(g.dir, ".git")
	g.env = append(slices.Clone(remote.env), "GIT_DIR="+git, "GIT_OBJECT_DIRECTORY="+filepath.Join(git, "objects"), "GIT_INDEX_FILE="+filepath.Join(git, "index"))
	g.remote = "file://" + remote.dir
	err := g.checkPair(t.Context(), base, candidate, func(repo gitRepo, base, candidate string) error {
		return check(t.Context(), repo, base, candidate, byRevision, io.Discard)
	})
	if err == nil || !strings.HasPrefix(err.Error(), "input: ") {
		t.Fatalf("rollback against a fetched base: %v", err)
	}
	if _, err := g.commit(t.Context(), base); err == nil {
		t.Fatal("the store's fetch wrote into the caller's object directory")
	}
}

// Lazy fetching a missing commit would download its whole history without
// negotiation. Store commands must fail instead; only blob reads may fetch.
func TestStoreDoesNotLazilyFetchCommits(t *testing.T) {
	remote := fixtureRepo(t)
	fixtureGit(t, remote, "config", "uploadpack.allowFilter", "true")
	fixtureGit(t, remote, "config", "uploadpack.allowAnySHA1InWant", "true")
	fork := fixtureCommit(t, remote, oneInput(t, "project", revA), "fork")
	missing := fixtureCommit(t, remote, oneInput(t, "project", revB), "not in the clone")
	g := gitRepo{dir: t.TempDir(), env: remote.env}
	fixtureGit(t, g, "init", "--quiet", "--template=", "-b", "fixture")
	fixtureGit(t, g, "fetch", "--quiet", "file://"+remote.dir, fork+":refs/heads/start")
	g.remote = "file://" + remote.dir
	o, cleanup, err := g.overlay(t.Context())
	defer cleanup()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := o.commit(t.Context(), missing); err == nil {
		t.Fatal("a store command lazily fetched a missing commit")
	}
}

// The branch tip merges its fork, so a merge base is visible, but the
// branch's own history is cut off below its tip: the commit carrying the
// trailer is hidden until the range is deepened.
func TestShallowIncomingRangeIsDeepenedForItsTrailers(t *testing.T) {
	remote := fixtureRepo(t)
	fileCommit(t, remote, "f.txt", "root")
	fork := fixtureCommit(t, remote, oneInput(t, "project", revB), "fork")
	master := fileCommit(t, remote, "f.txt", "master work")
	fixtureGit(t, remote, "switch", "--quiet", "-c", "branch", fork)
	trailer := trailerName + ": input " + sourceURL + "@" + revB + " " + sourceURL + "@" + revA + " reviewed rollback"
	fixtureCommit(t, remote, oneInput(t, "project", revA), "roll back\n\n"+trailer)
	middle := fixtureCommit(t, remote, nil, "more branch work")
	tip := fixtureGit(t, remote, "commit-tree", middle+"^{tree}", "-p", middle, "-p", fork, "-m", "merge the fork back in")
	fixtureGit(t, remote, "update-ref", "refs/heads/branch", tip)

	g := gitRepo{dir: t.TempDir(), env: remote.env}
	fixtureGit(t, g, "clone", "--quiet", "--depth=3", "--single-branch", "-b", "fixture", "file://"+remote.dir, ".")
	fixtureGit(t, g, "fetch", "--quiet", "--depth=2", "origin", "branch")
	if fixtureGit(t, g, "merge-base", master, tip) != fork {
		t.Fatal("the fixture must show the fork")
	}
	g.remote = "origin"
	var out bytes.Buffer
	err := g.checkPair(t.Context(), master, tip, func(repo gitRepo, base, candidate string) error {
		return check(t.Context(), repo, base, candidate, byRevision, &out)
	})
	if err != nil || !strings.Contains(out.String(), "approved input ") {
		t.Fatalf("the hidden trailer was not read: %v\n%s", err, &out)
	}
}
