package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

var (
	revA = strings.Repeat("a", 40)
	revB = strings.Repeat("b", 40)
	revC = strings.Repeat("c", 40)
)

const sourceURL = "https://github.com/example/project"

type attrs = map[string]any

func fixtureRepo(t *testing.T) gitRepo {
	t.Helper()
	dir := t.TempDir()
	g := gitRepo{dir: dir, env: []string{
		"PATH=" + os.Getenv("PATH"), "HOME=" + dir, "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=" + os.DevNull,
		"GIT_AUTHOR_NAME=fixture", "GIT_AUTHOR_EMAIL=fixture@localhost", "GIT_AUTHOR_DATE=2026-01-02T03:04:05Z",
		"GIT_COMMITTER_NAME=fixture", "GIT_COMMITTER_EMAIL=fixture@localhost", "GIT_COMMITTER_DATE=2026-01-02T03:04:05Z",
	}}
	fixtureGit(t, g, "init", "--quiet", "--template=", "-b", "fixture")
	return g
}

func fixtureGit(t *testing.T, g gitRepo, args ...string) string {
	t.Helper()
	out, err := g.run(t.Context(), 1<<20, args...)
	if err != nil {
		t.Fatal(err)
	}
	return string(bytes.TrimSpace(out))
}

func fixtureWrite(t *testing.T, g gitRepo, name string, b []byte) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(g.dir, name), b, 0o600); err != nil {
		t.Fatal(err)
	}
}

func fixtureCommit(t *testing.T, g gitRepo, lock []byte, message string) string {
	t.Helper()
	if lock != nil {
		fixtureWrite(t, g, "flake.lock", lock)
		fixtureGit(t, g, "add", "--", "flake.lock")
	}
	fixtureGit(t, g, "commit", "--quiet", "--allow-empty", "-m", message)
	return fixtureGit(t, g, "rev-parse", "HEAD")
}

func fixtureLock(t *testing.T, root string, inputs, nodes attrs) []byte {
	t.Helper()
	nodes[root] = attrs{"inputs": inputs}
	lock, err := json.Marshal(attrs{"version": 7, "root": root, "nodes": nodes})
	if err != nil {
		t.Fatal(err)
	}
	return lock
}

func fixtureNode(owner, repo, rev string, inputs attrs) attrs {
	locked := attrs{"type": "github", "owner": owner, "repo": repo}
	if rev != "" {
		locked["rev"] = rev
	}
	return attrs{"inputs": inputs, "locked": locked}
}

func oneInput(t *testing.T, repo, rev string) []byte {
	t.Helper()
	return fixtureLock(t, "root", attrs{"input": "node"}, attrs{"node": fixtureNode("example", repo, rev, nil)})
}

func noProof(t *testing.T) func(context.Context, pin, pin) proof {
	t.Helper()
	return func(_ context.Context, old, new pin) proof {
		t.Errorf("unexpected ancestry lookup %s -> %s", old.tuple(), new.tuple())
		return proof{unknown, "unexpected lookup"}
	}
}

func TestUnchangedEffectiveLockSkipsParsingAndNetwork(t *testing.T) {
	g := fixtureRepo(t)
	base := fixtureCommit(t, g, []byte("not valid JSON"), "base")
	intermediate := fixtureCommit(t, g, oneInput(t, "project", revA), "branch modifies lock")
	baseTree := fixtureGit(t, g, "rev-parse", base+"^{tree}")
	merge := fixtureGit(t, g, "commit-tree", baseTree, "-p", base, "-p", intermediate, "-m", "synthetic merge keeps base lock")
	if err := check(t.Context(), g, base, merge, noProof(t), io.Discard); err != nil {
		t.Fatal(err)
	}
}

func TestRenumberedTransitiveNodesAndFollowsUseCommittedTrees(t *testing.T) {
	lock := func(root, parent, child, twin, varyingInput, rev string) []byte {
		return fixtureLock(t, root, attrs{
			"parent": parent, "alias": []string{"parent", "leaf"}, "mirror": []string{"alias"}, "root-loop": []string{},
			"twin": twin, varyingInput: "unpaired",
		}, attrs{
			parent:     fixtureNode("example", "parent", revC, attrs{"leaf": child}),
			child:      fixtureNode("example", "project", rev, nil),
			twin:       fixtureNode("example", "project", rev, nil),
			"unpaired": fixtureNode("example", varyingInput, rev, nil),
		})
	}
	g := fixtureRepo(t)
	oldLock := lock("root", "parent", "leaf", "leaf_2", "removed", revA)
	base := fixtureCommit(t, g, oldLock, "base")
	candidate := fixtureCommit(t, g, lock("renamed-root", "parent_42", "leaf_5", "leaf_47", "added", revB), "advance both pins")
	fixtureWrite(t, g, "flake.lock", oldLock) // Worktree is not the candidate.
	calls := 0
	prover := func(_ context.Context, old, new pin) proof {
		calls++
		if old.source != sourceURL || old.rev != revA || new.source != old.source || new.rev != revB {
			t.Errorf("unexpected comparison: %s -> %s", old.tuple(), new.tuple())
		}
		return proof{forward, ""}
	}
	if err := check(t.Context(), g, base, candidate, prover, io.Discard); err != nil || calls != 1 {
		t.Fatalf("deduplicated transitive/alias comparison: calls=%d, error=%v", calls, err)
	}
}

func TestCaseInsensitiveJSONKeysCannotShadowPins(t *testing.T) {
	g := fixtureRepo(t)
	base := fixtureCommit(t, g, oneInput(t, "project", revB), "base")
	lock := `{"version":7,"root":"root","nodes":{
		"root":{"inputs":{"input":"node"},"Inputs":{}},
		"node":{"locked":{"type":"github","owner":"example","repo":"project","rev":"` + revA + `","Rev":"` + revB + `"}}
	}}`
	candidate := fixtureCommit(t, g, []byte(lock), "rollback with differently cased decoys")
	err := check(t.Context(), g, base, candidate, func(_ context.Context, old, new pin) proof {
		if old.rev != revB || new.rev != revA {
			t.Errorf("checked %s -> %s rather than the effective revisions", old.rev, new.rev)
		}
		return proof{behind, "rollback"}
	}, io.Discard)
	if err == nil || !strings.Contains(err.Error(), "input: rollback") {
		t.Fatalf("case-insensitive decoys hid an effective rollback: %v", err)
	}
}

func TestRetargetedAliasIsNotAnAddedOrRemovedInput(t *testing.T) {
	g := fixtureRepo(t)
	base := fixtureCommit(t, g, fixtureLock(t, "root", attrs{"alias": []string{"branch", "item"}, "branch": "a"}, attrs{
		"a": fixtureNode("example", "branch", revA, attrs{"item": "x"}), "x": fixtureNode("example", "project", revA, nil),
	}), "base")
	candidate := fixtureCommit(t, g, fixtureLock(t, "root", attrs{"alias": []string{"replacement"}, "replacement": "x"}, attrs{
		"x": fixtureNode("example", "replacement", revA, nil),
	}), "retarget alias")
	err := check(t.Context(), g, base, candidate, noProof(t), io.Discard)
	if err == nil || !strings.Contains(err.Error(), "alias: source repository changed") {
		t.Fatalf("retained alias source move: %v", err)
	}
}

func TestCommitTrailerMustBindExactIncomingChange(t *testing.T) {
	exact := "input " + sourceURL + "@" + revB + " " + sourceURL + "@" + revA
	trailer := func(tuple string) string { return trailerName + ": " + tuple }
	for _, tc := range []struct {
		name, before, message string
		kind                  verdict
		pass                  bool
	}{
		{"exact", "", "rollback\n\n" + trailer(exact) + " upstream regression", behind, true},
		{"approved-divergence", "", "rewritten\n\n" + trailer(exact) + " intentional upstream rewrite", diverged, true},
		{"wrong-path", "", "rollback\n\n" + trailer("other"+strings.TrimPrefix(exact, "input")) + " reason", behind, false},
		{"wrong-old-source", "", "rollback\n\n" + trailer(strings.Replace(exact, sourceURL, sourceURL+"-other", 1)) + " reason", behind, false},
		{"wrong-revision", "", "rollback\n\n" + trailer(strings.Replace(exact, revB, revC, 1)) + " reason", behind, false},
		{"missing-reason", "", "rollback\n\n" + trailer(exact), behind, false},
		{"body-text", "", "rollback\n\n" + trailer(exact) + " reason\n\nnot a trailer", behind, false},
		{"outside-range", "base\n\n" + trailer(exact) + " old reason", "rollback", behind, false},
		{"cannot-approve-outage", "", "rollback\n\n" + trailer(exact) + " reason", unknown, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			g := fixtureRepo(t)
			base := fixtureCommit(t, g, oneInput(t, "project", revB), "base"+tc.before)
			candidate := fixtureCommit(t, g, oneInput(t, "project", revA), tc.message)
			var output bytes.Buffer
			err := check(t.Context(), g, base, candidate, func(context.Context, pin, pin) proof {
				return proof{tc.kind, "fixture ancestry result"}
			}, &output)
			if tc.pass {
				if err != nil || !strings.Contains(output.String(), "approved "+exact) {
					t.Fatalf("exact approval: output=%q error=%v", output.String(), err)
				}
			} else if err == nil || !strings.Contains(err.Error(), exact) && tc.kind != unknown ||
				tc.kind == unknown && (!strings.Contains(err.Error(), "fixture ancestry result") || strings.Contains(err.Error(), "to approve")) {
				t.Fatalf("unexpected result: output=%q error=%v", output.String(), err)
			}
		})
	}
}

func TestSourceMoveAndRevisionLossNeedApprovalEvenWithNoLookup(t *testing.T) {
	for _, tc := range []struct {
		name, repo, rev, reason, tuple string
	}{
		{"repository", "replacement", revA, "source repository changed", "https://github.com/example/replacement@" + revA},
		{"lost-revision", "project", "", "lost its Git revision", sourceURL + "@-"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			g := fixtureRepo(t)
			base := fixtureCommit(t, g, oneInput(t, "project", revA), "base")
			candidate := fixtureCommit(t, g, oneInput(t, tc.repo, tc.rev), "intentional migration")
			err := check(t.Context(), g, base, candidate, noProof(t), io.Discard)
			if err == nil || !strings.Contains(err.Error(), tc.reason) {
				t.Fatalf("unapproved %s: %v", tc.name, err)
			}
			approved := fixtureCommit(t, g, nil, "Approve migration\n\n"+trailerName+": input "+sourceURL+"@"+revA+" "+tc.tuple+" reviewed migration")
			if err := check(t.Context(), g, base, approved, noProof(t), io.Discard); err != nil {
				t.Fatalf("approved %s: %v", tc.name, err)
			}
		})
	}
}
