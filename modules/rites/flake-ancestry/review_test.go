package main

import (
	"bytes"
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func backwards(context.Context, pin, pin) proof { return proof{behind, "rollback"} }

func TestNestedRollbackNeedsItsOwnNonRewindingRoot(t *testing.T) {
	for _, tc := range []struct {
		name, parent string
		rootAlias    bool
		pass         bool
	}{
		{"owner advances", revB, false, true},
		{"owner stays unchanged", revA, false, true},
		{"owner rolls back", revC, false, false},
		{"root alias has strict policy", revB, true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			lock := func(owner, leaf, other string) []byte {
				inputs := attrs{"parent": "parent", "unrelated": "other"}
				if tc.rootAlias {
					inputs["root-alias"] = []string{"parent", "leaf"}
				}
				return fixtureLock(t, "root", inputs, attrs{
					"parent": fixtureNode("example", "parent", owner, attrs{"leaf": "leaf"}),
					"leaf":   fixtureNode("example", "leaf", leaf, nil),
					"other":  fixtureNode("example", "other", other, nil),
				})
			}
			g := fixtureRepo(t)
			base := fixtureCommit(t, g, lock(revA, revB, revA), "base")
			candidate := fixtureCommit(t, g, lock(tc.parent, revA, revB), "update")
			var out bytes.Buffer
			err := check(t.Context(), g, base, candidate, func(_ context.Context, old, new pin) proof {
				if old.rev == revA && new.rev == revB {
					return proof{forward, ""}
				}
				return proof{behind, "rollback"}
			}, &out)
			if (err == nil) != tc.pass {
				t.Fatalf("pass=%v, error=%v\n%s", tc.pass, err, &out)
			}
			if tc.pass || tc.rootAlias {
				movement := "moved forward"
				if tc.parent == revA {
					movement = "stayed unchanged"
				}
				for _, want := range []string{"warning: parent/leaf:", "@" + revB + " ->", "@" + revA, "root input parent " + movement} {
					if !strings.Contains(out.String(), want) {
						t.Fatalf("missing %q in %s", want, &out)
					}
				}
			}
			if tc.rootAlias && !strings.Contains(err.Error(), "root-alias: rollback") {
				t.Fatalf("strict root alias was not rejected: %v", err)
			}
			if !tc.pass && !tc.rootAlias && !strings.Contains(err.Error(), "parent/leaf: rollback") {
				t.Fatalf("nested rollback under rewound owner was not rejected: %v", err)
			}
		})
	}
}

func TestRenameRetainsRepositoryPin(t *testing.T) {
	g := fixtureRepo(t)
	lock := func(name, rev string) []byte {
		return fixtureLock(t, "root", attrs{name: "node"}, attrs{"node": fixtureNode("example", "project", rev, nil)})
	}
	base := fixtureCommit(t, g, lock("old-name", revB), "base")
	candidate := fixtureCommit(t, g, lock("new-name", revA), "rename and roll back")
	err := check(t.Context(), g, base, candidate, backwards, io.Discard)
	if err == nil || !strings.Contains(err.Error(), "new-name: rollback") {
		t.Fatalf("rename evaded the prior pin: %v", err)
	}
}

func TestNestedFollowsResolveFromRootAndUseDirectPath(t *testing.T) {
	lock := func(rev string) *lockNode {
		root, err := parseLock(fixtureLock(t, "root", attrs{"parent": "p"}, attrs{
			"p":    fixtureNode("example", "parent", revA, attrs{"a-alias": []string{"parent", "z-leaf"}, "z-leaf": "leaf"}),
			"leaf": fixtureNode("example", "leaf", rev, nil),
		}))
		if err != nil {
			t.Fatal(err)
		}
		return root
	}
	inputs, err := retainedInputs(lock(revB), lock(revA))
	if err != nil {
		t.Fatal(err)
	}
	var paths []string
	for _, input := range inputs {
		if input.old != input.new {
			paths = append(paths, input.path)
		}
	}
	if strings.Join(paths, ",") != "parent/z-leaf" {
		t.Fatalf("resolved paths = %v; want one canonical direct path", paths)
	}
}

func TestRejectMalformedLockGraph(t *testing.T) {
	for _, tc := range []struct{ name, raw, want string }{
		{"version", `{"version":6,"root":"root","nodes":{"root":{}}}`, "version 7"},
		{"locked-root", `{"version":7,"root":"root","nodes":{"root":{"locked":{"type":"path"}}}}`, "unlocked root"},
		{"cyclic-follows", `{"version":7,"root":"root","nodes":{"root":{"inputs":{"loop":["loop"]}}}}`, "cyclic"},
		{"invalid-name", `{"version":7,"root":"root","nodes":{"root":{"inputs":{"one/two":"leaf"}},"leaf":{"locked":{"type":"path"}}}}`, "invalid input"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, err := parseLock([]byte(tc.raw))
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("wanted %q, got %v", tc.want, err)
			}
		})
	}
	lock, err := parseLock(fixtureLock(t, "root", attrs{strings.Repeat("x", (16<<10)+1): "leaf"}, attrs{
		"leaf": fixtureNode("example", "leaf", revA, nil),
	}))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := retainedInputs(lock, lock); err == nil || !strings.Contains(err.Error(), "complexity limit") {
		t.Fatalf("oversized lock path: %v", err)
	}
}

func TestInvalidPinsNeverReachAncestryBackend(t *testing.T) {
	for _, tc := range []struct {
		name, old, new, want string
		unsupported          bool
	}{
		{"base-rev-missing", "", revB, "base has no Git revision", false},
		{"revision-not-full", revA, revB[:12], "revision is not a full Git object ID", false},
		{"unsupported-repository", revA, revB, "no supported public HTTPS Git upstream", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			lock := func(rev string) []byte {
				if !tc.unsupported {
					return oneInput(t, "project", rev)
				}
				return fixtureLock(t, "root", attrs{"input": "node"}, attrs{
					"node": attrs{"locked": attrs{"type": "git", "url": "https://unsupported.invalid/org/repo", "rev": rev}},
				})
			}
			g := fixtureRepo(t)
			base := fixtureCommit(t, g, lock(tc.old), "base")
			candidate := fixtureCommit(t, g, lock(tc.new), "update")
			err := check(t.Context(), g, base, candidate, noProof(t), io.Discard)
			if err == nil || !strings.Contains(err.Error(), tc.want) || strings.Contains(err.Error(), "to approve") {
				t.Fatalf("wanted non-overridable %q, got %v", tc.want, err)
			}
		})
	}
}

func TestCandidateLockMustRemainRegularBlob(t *testing.T) {
	g := fixtureRepo(t)
	base := fixtureCommit(t, g, oneInput(t, "project", revA), "base")
	fixtureGit(t, g, "rm", "--", "flake.lock")
	missing := fixtureCommit(t, g, nil, "drop lock")
	if err := check(t.Context(), g, base, missing, noProof(t), io.Discard); err == nil || !strings.Contains(err.Error(), "removes flake.lock") {
		t.Fatalf("deleted lock accepted: %v", err)
	}
	fixtureWrite(t, g, "real-lock", oneInput(t, "project", revA))
	if err := os.Symlink("real-lock", filepath.Join(g.dir, "flake.lock")); err != nil {
		t.Fatal(err)
	}
	fixtureGit(t, g, "add", "--", "flake.lock", "real-lock")
	link := fixtureCommit(t, g, nil, "redirect lock")
	if err := check(t.Context(), g, base, link, noProof(t), io.Discard); err == nil || !strings.Contains(err.Error(), "regular Git blob") {
		t.Fatalf("non-regular lock accepted: %v", err)
	}
}

func TestTarballExceptionBindsExactArchiveIdentity(t *testing.T) {
	const stable = "https://api.flakehub.com/f/pinned/example/project/1.1.0/01948eb7-9cba-704f-bbf3-3fa956735b52/source.tar.gz"
	const oldArchive = "https://api.flakehub.com/f/pinned/example/project/1.0.0/01948eb7-9cba-704f-bbf3-3fa956735b53/source.tar.gz"
	g := fixtureRepo(t)
	tarball := func(url, hash string) []byte {
		return fixtureLock(t, "root", attrs{"input": "node"}, attrs{
			"node": attrs{"locked": attrs{"type": "tarball", "url": url, "narHash": hash, "rev": revB}},
		})
	}
	base := fixtureCommit(t, g, tarball(stable, "base-digest"), "base")
	candidate := fixtureCommit(t, g, tarball(oldArchive, "new-digest"), "different archive claims the same rev")
	if err := check(t.Context(), g, base, candidate, noProof(t), io.Discard); err == nil || !strings.Contains(err.Error(), "same Git revision") {
		t.Fatalf("changed archive silently accepted: %v", err)
	}
	pinToken := func(url, hash string) string {
		return (lockedSource{Type: "tarball", URL: url, NarHash: hash, Rev: revB}).normalize().tuple()
	}
	trailer := "approve exact archive\n\n" + trailerName + ": input " + pinToken(stable, "base-digest") + " " + pinToken(oldArchive, "new-digest") + " reviewed archive"
	approved := fixtureCommit(t, g, nil, trailer)
	if err := check(t.Context(), g, base, approved, noProof(t), io.Discard); err != nil {
		t.Fatalf("exact archive exception failed: %v", err)
	}
	changed := fixtureCommit(t, g, tarball(oldArchive, "unapproved-digest"), "unapproved digest")
	if err := check(t.Context(), g, base, changed, noProof(t), io.Discard); err == nil || !strings.Contains(err.Error(), "same Git revision") {
		t.Fatalf("approval leaked to another narHash: %v", err)
	}
}

func TestReplaceRefsCannotChangeCheckedCommit(t *testing.T) {
	g := fixtureRepo(t)
	base := fixtureCommit(t, g, oneInput(t, "project", revB), "base")
	candidate := fixtureCommit(t, g, oneInput(t, "project", revA), "rollback")
	replacement := fixtureCommit(t, g, oneInput(t, "project", revB), "fake candidate")
	fixtureGit(t, g, "replace", candidate, replacement)
	g.env = nil // Exercise the production environment that must disable replacements.
	if err := check(t.Context(), g, base, candidate, backwards, io.Discard); err == nil || !strings.Contains(err.Error(), "input: rollback") {
		t.Fatalf("replacement ref hid the rollback: %v", err)
	}
}

func TestShallowExceptionsReadOnlyTheExactIncomingRange(t *testing.T) {
	for _, name := range []string{"deepen", "unavailable", "no-remote", "complete-without-fetch", "no-pending-exception"} {
		t.Run(name, func(t *testing.T) {
			lock := func(rev string) []byte {
				return fixtureLock(t, "root", attrs{"input": "node", "second": "node2"}, attrs{
					"node":  fixtureNode("example", "project", rev, nil),
					"node2": fixtureNode("example", "second", rev, nil),
				})
			}
			remote := fixtureRepo(t)
			fork := fixtureCommit(t, remote, lock(revB), "common base")
			base := fixtureCommit(t, remote, nil, "advance base independently")
			fixtureGit(t, remote, "switch", "-c", "incoming", fork)
			exact := func(path, source string) string {
				return trailerName + ": " + path + " " + source + "@" + revB + " " + source + "@" + revA + " approved regression"
			}
			approval := "rollback\n\n" + exact("input", sourceURL) + "\n" + exact("second", "https://github.com/example/second")
			fixtureCommit(t, remote, lock(revA), approval)
			candidate := fixtureCommit(t, remote, nil, "incoming tip; no trailers here")
			g := gitRepo{dir: t.TempDir(), env: remote.env}
			fixtureGit(t, g, "clone", "--quiet", "--no-hardlinks", "--depth=1", "--no-single-branch", "file://"+remote.dir, ".")
			// The push target is not necessarily called origin.
			fixtureGit(t, g, "remote", "rename", "origin", "upstream")
			g.remote = "upstream"
			switch name {
			case "no-remote":
				g.remote = ""
			case "deepen":
			default:
				fixtureGit(t, g, "remote", "set-url", "upstream", filepath.Join(g.dir, "missing-origin"))
			}
			if name == "complete-without-fetch" {
				fixtureGit(t, g, "switch", "--detach", base)
				candidate = fixtureCommit(t, g, lock(revA), approval)
			}
			boundary, err := os.ReadFile(filepath.Join(g.dir, ".git", "shallow"))
			if err != nil {
				t.Fatal(err)
			}
			defer func() {
				after, err := os.ReadFile(filepath.Join(g.dir, ".git", "shallow"))
				if err != nil || !bytes.Equal(after, boundary) {
					t.Errorf("the check changed the caller's shallow boundary: %v", err)
				}
				if count := fixtureGit(t, g, "count-objects"); !strings.HasPrefix(count, "0 objects") && name != "complete-without-fetch" {
					t.Errorf("the check wrote objects into the caller's clone: %s", count)
				}
			}()
			var verdicts bytes.Buffer
			run := func(prove func(context.Context, pin, pin) proof) error {
				return g.checkPair(t.Context(), base, candidate, func(repo gitRepo, base, candidate string) error {
					return check(t.Context(), repo, base, candidate, prove, &verdicts)
				})
			}
			if name == "no-pending-exception" {
				err := run(func(context.Context, pin, pin) proof { return proof{forward, ""} })
				if err != nil || strings.Count(verdicts.String(), ": forward") != 2 {
					t.Fatalf("ordinary forward moves tried to read incomplete history: %v\n%s", err, &verdicts)
				}
				return
			}
			err = run(backwards)
			switch name {
			case "unavailable", "no-remote":
				want := map[string]string{"unavailable": "for input, second: cannot deepen", "no-remote": "for input, second: history is shallow"}[name]
				if err == nil || !strings.Contains(err.Error(), want) || strings.Contains(err.Error(), "missing-origin") {
					t.Fatalf("lost incomplete-range diagnostic: %v", err)
				}
				for _, want := range []string{"input: ", "second: ", "rollback (requires an exception)"} {
					if !strings.Contains(verdicts.String(), want) {
						t.Fatalf("missing verdict %q before history lookup: %s", want, &verdicts)
					}
				}
			default:
				if err != nil || strings.Count(verdicts.String(), "flake-ancestry: approved ") != 2 {
					t.Fatalf("exact range trailers not applied: %v\n%s", err, &verdicts)
				}
			}
		})
	}
}
