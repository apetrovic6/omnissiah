package main

import (
	"bytes"
	"context"
	"io"
	"strings"
	"testing"
)

func TestNestedWaiverDoesNotApproveOtherVerdicts(t *testing.T) {
	for _, tc := range []struct {
		name, ownerRev, childRepo, want string
		kind                            verdict
	}{
		{"diverged child", revA, "project", "diverged child", diverged},
		{"source move", revA, "replacement", "source repository changed", unknown},
		{"unknown child", revA, "project", "unknown child", unknown},
		{"malformed unchanged root", "invalid", "project", "malformed unchanged root", behind},
	} {
		t.Run(tc.name, func(t *testing.T) {
			lock := func(repo, rev string) []byte {
				return fixtureLock(t, "root", attrs{"owner": "parent"}, attrs{
					"parent": fixtureNode("example", "parent", tc.ownerRev, attrs{"child": "child"}),
					"child":  fixtureNode("example", repo, rev, nil),
				})
			}
			g := fixtureRepo(t)
			base := fixtureCommit(t, g, lock("project", revB), "base")
			candidate := fixtureCommit(t, g, lock(tc.childRepo, revA), "change child")
			var out bytes.Buffer
			err := check(t.Context(), g, base, candidate, func(context.Context, pin, pin) proof {
				if tc.childRepo != "project" {
					t.Error("source change should not require a Git query")
				}
				return proof{tc.kind, tc.want}
			}, &out)
			if err == nil || !strings.Contains(err.Error(), "owner/child:") || !strings.Contains(err.Error(), tc.want) || strings.Contains(out.String(), "warning:") {
				t.Fatalf("child was not rejected with %q: %v\n%s", tc.want, err, &out)
			}
		})
	}
}

func TestRootDirectPinOwnsIdenticalRootAlias(t *testing.T) {
	lock := func(rev string) []byte {
		return fixtureLock(t, "root", attrs{"a-alias": []string{"z-direct"}, "z-direct": "dep"}, attrs{
			"dep": fixtureNode("example", "project", rev, nil),
		})
	}
	g := fixtureRepo(t)
	base := fixtureCommit(t, g, lock(revB), "base")
	trailer := trailerName + ": z-direct " + sourceURL + "@" + revB + " " + sourceURL + "@" + revA + " approved regression"
	candidate := fixtureCommit(t, g, lock(revA), "rollback\n\n"+trailer)
	var out bytes.Buffer
	if err := check(t.Context(), g, base, candidate, backwards, &out); err != nil || strings.Contains(out.String(), "a-alias:") {
		t.Fatalf("root alias required a second exception for its direct pin: %v\n%s", err, &out)
	}
}

func TestAmbiguousRenameChecksEveryRemovedPin(t *testing.T) {
	g := fixtureRepo(t)
	base := fixtureCommit(t, g, fixtureLock(t, "root", attrs{"a-removed": "a", "z-removed": "z"}, attrs{
		"a": fixtureNode("example", "project", revA, nil),
		"z": fixtureNode("example", "project", revC, nil),
	}), "base")
	candidate := fixtureCommit(t, g, fixtureLock(t, "root", attrs{"renamed": "node"}, attrs{
		"node": fixtureNode("example", "project", revB, nil),
	}), "ambiguous rename")
	err := check(t.Context(), g, base, candidate, func(_ context.Context, old, _ pin) proof {
		if old.rev == revA {
			return proof{forward, ""}
		}
		return proof{behind, "rollback from second pin"}
	}, io.Discard)
	if err == nil || !strings.Contains(err.Error(), "renamed: rollback from second pin") {
		t.Fatalf("rename evaded one of the removed pins: %v", err)
	}
}

func TestUnsupportedLockedTypeAndRepositoryName(t *testing.T) {
	_, err := parseLock([]byte(`{"version":7,"root":"root","nodes":{"root":{"inputs":{"dep":"dep"}},"dep":{"locked":{"type":""}}}}`))
	if err == nil || !strings.Contains(err.Error(), "has no locked source") {
		t.Fatalf("empty locked type accepted: %v", err)
	}
	if pin := (lockedSource{Type: "git", URL: "https://github.com/example/.bad-repository", Rev: revA}).normalize(); pin.public {
		t.Fatalf("invalid repository name accepted: %s", pin.tuple())
	}
}

func TestFlakeHubRequiresCanonicalArchiveID(t *testing.T) {
	const prefix = "https://api.flakehub.com/f/pinned/example/project/1.1.0/"
	valid := (lockedSource{Type: "tarball", URL: prefix + "01948eb7-9cba-704f-bbf3-3fa956735b52/source.tar.gz", Rev: revA}).normalize()
	invalid := (lockedSource{Type: "tarball", URL: prefix + "not-an-archive-uuid/source.tar.gz", Rev: revA}).normalize()
	if !valid.public || invalid.public || invalid.archive.versionPath != "" {
		t.Fatalf("FlakeHub recognition failed: valid=%t invalid=%t", valid.public, invalid.public)
	}
}

func TestMalformedBaseCannotApproveSourceMove(t *testing.T) {
	g := fixtureRepo(t)
	bad := (lockedSource{Type: "github", Owner: "example", Repo: "project", Rev: "invalid-fixture"}).normalize()
	base := fixtureCommit(t, g, oneInput(t, "project", bad.rev), "base")
	candidate := fixtureCommit(t, g, oneInput(t, "replacement", revA), "change source\n\n"+trailerName+": input "+bad.tuple()+" https://github.com/example/replacement@"+revA+" approved source")
	var out bytes.Buffer
	err := check(t.Context(), g, base, candidate, noProof(t), &out)
	if err == nil || !strings.Contains(err.Error(), "base revision is not a full Git object ID") || !strings.Contains(out.String(), "@<invalid>") || strings.Contains(out.String(), bad.rev) {
		t.Fatalf("invalid base accepted or raw revision printed: %v\n%s", err, &out)
	}
}

func TestUnversionedContentNeedsExactException(t *testing.T) {
	for _, tc := range []struct{ kind, attr, location string }{
		{"file", "url", "https://example.invalid/dependency"},
		{"path", "path", "./dependency"},
		{"git", "url", sourceURL + ".git"},
	} {
		t.Run(tc.kind, func(t *testing.T) {
			g := fixtureRepo(t)
			lock := func(narHash string) []byte {
				return fixtureLock(t, "root", attrs{"input": "dep"}, attrs{
					"dep": attrs{"locked": attrs{"type": tc.kind, tc.attr: tc.location, "narHash": narHash}},
				})
			}
			const oldHash, newHash = "old-nar-fixture", "new-nar-fixture"
			base := fixtureCommit(t, g, lock(oldHash), "base")
			candidate := fixtureCommit(t, g, lock(newHash), "content mismatch")
			var out bytes.Buffer
			err := check(t.Context(), g, base, candidate, noProof(t), &out)
			if err == nil || !strings.Contains(err.Error(), "narHash changed without a Git revision") || strings.Contains(out.String(), newHash) {
				t.Fatalf("unversioned content change accepted or digest printed: %v\n%s", err, &out)
			}
			tuple := func(hash string) string {
				s := lockedSource{Type: tc.kind, NarHash: hash}
				if tc.attr == "path" {
					s.Path = tc.location
				} else {
					s.URL = tc.location
				}
				return s.normalize().tuple()
			}
			approved := fixtureCommit(t, g, nil, "Approve content\n\n"+trailerName+": input "+tuple(oldHash)+" "+tuple(newHash)+" reviewed content")
			if err := check(t.Context(), g, base, approved, noProof(t), io.Discard); err != nil {
				t.Fatalf("exact content approval failed: %v", err)
			}
			changed := fixtureCommit(t, g, lock("other-nar-fixture"), "another mismatch")
			if err := check(t.Context(), g, base, changed, noProof(t), io.Discard); err == nil || !strings.Contains(err.Error(), "narHash changed without a Git revision") {
				t.Fatalf("approval leaked to another narHash: %v", err)
			}
		})
	}
}
