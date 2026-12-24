package rituals

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// flake-bump (rituals/flake-bump.sh) on the producer's fixture: the same
// mocked Nix, lock and manifests as the Machines bot tests.

func (f *fixture) bump(args ...string) (string, error) {
	return f.exec("bash", append([]string{"rituals/flake-bump.sh"}, args...)...)
}

func (f *fixture) head() string {
	return strings.TrimSpace(f.run("git", "rev-parse", "HEAD"))
}

func (f *fixture) subjects() string {
	return f.run("git", "log", "--reverse", "--format=%s", f.base+"..HEAD")
}

func exists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

func TestFlakeBumpCommits(t *testing.T) {
	lock := "chore(flake): bump all inputs\n"
	crds := "chore(nixidy): regenerate CRD options for the flake bump\n"
	render := "chore(nixidy): render prod for the flake bump\n"
	for _, tc := range []struct{ mode, want string }{
		{"lock-only", lock},
		{"crd-only", lock + crds},
		{"rendered", lock + crds + render},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			f := setup(t, tc.mode)
			out, err := f.bump()
			if err != nil {
				t.Fatal(err, out)
			}
			if got := f.subjects(); got != tc.want {
				t.Fatalf("commits = %q, want %q\n%s", got, tc.want, out)
			}
			if status := f.run("git", "status", "--porcelain", "--untracked-files=no"); status != "" {
				t.Fatalf("left changes behind:\n%s", status)
			}
			// No AI or other trailer, and the moved inputs in the lock commit.
			body := f.run("git", "log", "--format=%B", f.base+"..HEAD")
			if strings.Contains(body, "Co-Authored-By") {
				t.Fatal("a commit carries a trailer")
			}
			lockBody := f.run("git", "log", "-1", "--format=%B", f.base+"..HEAD", "--", "flake.lock")
			// Root inputs only; alias is a root input that follows dep.
			contains(t, lockBody, "- dep: "+oldRev+" -> "+newRev, "- alias: ", "cuda-packages is not moved unless named")
			// Every root input but CUDA, as the bot updates them.
			if got := strings.Fields(read(t, f.attempts)); strings.Join(got, " ") != "alias dep z-later" {
				t.Fatalf("updated %v", got)
			}
			// The checked candidate is the lock commit itself.
			lockCommit := strings.Fields(f.run("git", "rev-list", "--reverse", f.base+"..HEAD"))[0]
			if got := read(t, f.ancestry); got != f.base+" "+lockCommit+"\n" {
				t.Fatalf("ancestry ran as %q", got)
			}
			// The fixture branch is master: a direct push is the first suggestion.
			contains(t, out, "committing on branch master", "verifying the result", "Inputs moved:",
				"  git push            (the pre-push hook", "-o topic=flake-bump")
		})
	}
}

func TestFlakeBumpNamedInput(t *testing.T) {
	f := setup(t, "rendered")
	out, err := f.bump("dep")
	if err != nil {
		t.Fatal(err, out)
	}
	if got := strings.TrimSpace(read(t, f.attempts)); got != "dep" {
		t.Fatalf("updated %q, want only dep", got)
	}
	lockBody := f.run("git", "log", "-1", "--format=%B", f.base+"..HEAD", "--", "flake.lock")
	if !strings.HasPrefix(lockBody, "chore(flake): bump dep\n") || strings.Contains(lockBody, "cuda-packages") {
		t.Fatalf("lock commit:\n%s", lockBody)
	}
	if out, err := setup(t, "rendered").bump("nope"); err == nil {
		t.Fatal("an unknown input was accepted")
	} else {
		contains(t, out, "nope is not a root input")
	}
}

func TestFlakeBumpRefusals(t *testing.T) {
	refuse := func(t *testing.T, f *fixture, want string) {
		t.Helper()
		out, err := f.bump()
		if err == nil {
			t.Fatal("flake-bump went ahead:\n" + out)
		}
		contains(t, out, want)
		if f.head() != f.base || exists(f.attempts) || exists(f.ancestry) {
			t.Fatal("flake-bump updated or committed before refusing")
		}
	}
	t.Run("dirty", func(t *testing.T) {
		f := setup(t, "rendered")
		write(t, filepath.Join(f.repo, manifest), "edited\n")
		refuse(t, f, "uncommitted changes")
	})
	t.Run("untracked-generated", func(t *testing.T) {
		f := setup(t, "rendered")
		write(t, filepath.Join(f.repo, generated, "stray.nix"), "{}\n")
		refuse(t, f, "stray.nix")
	})
	t.Run("detached", func(t *testing.T) {
		f := setup(t, "rendered")
		f.run("git", "switch", "-q", "--detach")
		refuse(t, f, "HEAD is detached")
	})
}

func TestFlakeBumpUnchanged(t *testing.T) {
	f := setup(t, "unchanged")
	out, err := f.bump()
	if err != nil {
		t.Fatal(err, out)
	}
	contains(t, out, "flake.lock did not change")
	if f.head() != f.base || exists(f.ancestry) {
		t.Fatal("an unchanged lock made a commit or ran the checks")
	}
}

func TestFlakeBumpFailures(t *testing.T) {
	t.Run("ancestry", func(t *testing.T) {
		f := setup(t, "ancestry-failure")
		out, err := f.bump()
		if err == nil {
			t.Fatal("a failed ancestry check was accepted")
		}
		contains(t, out, "dep moved backwards", "nothing is committed", "git checkout -- flake.lock")
		if f.head() != f.base {
			t.Fatal("the lock was committed after a failed ancestry check")
		}
		if f.run("git", "status", "--porcelain") != " M flake.lock\n" {
			t.Fatal("the updated lock was not left for inspection")
		}
	})
	t.Run("render", func(t *testing.T) {
		f := setup(t, "render-failure")
		out, err := f.bump()
		if err == nil {
			t.Fatal("a failed render was accepted")
		}
		contains(t, out, "lock and CRD option commits are made", "source fix", "git reset --hard "+f.base)
		// Never reset by itself: the lock and CRD commits stay.
		want := "chore(flake): bump all inputs\nchore(nixidy): regenerate CRD options for the flake bump\n"
		if got := f.subjects(); got != want {
			t.Fatalf("commits = %q, want %q", got, want)
		}
	})
	t.Run("verify", func(t *testing.T) {
		f := setup(t, "verify-failure")
		out, err := f.bump()
		if err == nil {
			t.Fatal("a failed final check was accepted")
		}
		contains(t, out, "nix run .#render-prod && git add", "git reset --hard "+f.base)
	})
}

// render-manifests-pr.sh now runs the shared commands; the producer tests
// cover its output. Here: the modes stay the commands the hook runs.
func TestLockRenderModes(t *testing.T) {
	f := setup(t, "rendered")
	lockRender := func(args ...string) (string, error) {
		return f.exec("bash", append([]string{"rituals/check-locked-render.sh"}, args...)...)
	}
	if out, err := lockRender("crd"); err != nil {
		t.Fatal(err, out)
	}
	if !exists(filepath.Join(f.repo, generated, "chart.nix")) {
		t.Fatal("crd did not regenerate the options")
	}
	// The mocked render needs the generated options committed first.
	f.run("git", "add", "--", generated)
	f.run("git", "commit", "-qm", "crds")
	for _, args := range [][]string{{"render"}, {"render", "prod"}} {
		if out, err := lockRender(args...); err != nil {
			t.Fatal(args, err, out)
		}
	}
	contains(t, read(t, filepath.Join(f.repo, manifest)), "app-2.0.0")
	// The environment reaches the render, from both callers.
	renders := filepath.Join(filepath.Dir(f.repo), "renders")
	if out, err := lockRender("render", "staging"); err != nil {
		t.Fatal(err, out)
	}
	if got := read(t, renders); got != "staging\n" {
		t.Fatalf("renders = %q", got)
	}
	os.Remove(renders)
	f.run("git", "commit", "-qam", "rendered prod")
	f.env["ENV_NAME"] = "staging"
	if out, err := f.exec("bash", "rituals/render-manifests-pr.sh", "--no-push"); err != nil {
		t.Fatal(err, out)
	}
	if got := read(t, renders); got != "staging\n" {
		t.Fatalf("render-manifests-pr.sh rendered %q, want staging", got)
	}
	if out, err := lockRender("bogus"); err == nil {
		t.Fatal("an unknown mode was accepted")
	} else {
		contains(t, out, "usage: check-locked-render.sh")
	}
}

const manifests = "modules/noosphere/taghmata/nixidy/manifests/prod"

// newBase replaces the fixture lock in a new base commit.
func (f *fixture) newBase(lock string) {
	f.t.Helper()
	write(f.t, filepath.Join(f.repo, "flake.lock"), lock)
	f.run("git", "commit", "-qam", "new base lock")
	f.base = f.head()
	f.env["BASE_SHA"] = f.base
}

func TestFlakeBumpListsRootInputsOnly(t *testing.T) {
	f := setup(t, "lock-only")
	// dep has a nested input that moves with it.
	f.newBase(fmt.Sprintf(`{
  "root": "fixtureRoot", "nodes": {
    "fixtureRoot": {"inputs": {"dep": "dep_old", "z-later": "later", "cuda-packages": "cuda"}},
    "dep_old": {"inputs": {"sub": "dep_sub"}, "locked": {"rev": "%s"}},
    "dep_sub": {"locked": {"rev": "%s"}},
    "later": {"locked": {"rev": "cccccccccccccccccccccccccccccccccccccccc"}},
    "cuda": {"locked": {"rev": "dddddddddddddddddddddddddddddddddddddddd"}}
  }
}`, oldRev, oldRev))
	out, err := f.bump()
	if err != nil {
		t.Fatal(err, out)
	}
	// Not vacuous: the bot's change list has the nested line.
	contains(t, f.run("bash", "rituals/machines-flake-update.sh", "changes", f.base), "dep/sub: "+oldRev+" -> "+newRev)
	lockBody := f.run("git", "log", "-1", "--format=%B", "HEAD", "--", "flake.lock")
	contains(t, lockBody, "- dep: "+oldRev+" -> "+newRev)
	if strings.Contains(lockBody, "dep/sub") || strings.Contains(out, "dep/sub") {
		t.Fatalf("a nested input was listed:\n%s\n%s", lockBody, out)
	}
}

func TestFlakeBumpStops(t *testing.T) {
	lock := "chore(flake): bump all inputs\n"
	crds := "chore(nixidy): regenerate CRD options for the flake bump\n"
	for _, tc := range []struct {
		mode    string
		want    []string
		commits string // "" = nothing committed and no ancestry check
	}{
		{"partial", []string{"could not update z-later", "nix flake update failed", "git checkout -- flake.lock"}, ""},
		{"update-touches", []string{"changed files other than flake.lock", manifest}, ""},
		{"crd-failure", []string{"gen-crd or nix fmt failed", "lock commit is made"}, lock},
		{"render-leftovers", []string{"render-prod changed files outside " + manifests, "leftover.nix"}, lock + crds},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			f := setup(t, tc.mode)
			out, err := f.bump()
			if err == nil {
				t.Fatal("flake-bump went ahead:\n" + out)
			}
			contains(t, out, tc.want...)
			if got := f.subjects(); got != tc.commits {
				t.Fatalf("commits = %q, want %q\n%s", got, tc.commits, out)
			}
			if tc.commits == "" {
				if exists(f.ancestry) {
					t.Fatal("checked ancestry after a failed update")
				}
			} else {
				contains(t, out, "git reset --hard "+f.base)
			}
		})
	}
}

func TestFlakeBumpBranchHint(t *testing.T) {
	f := setup(t, "rendered")
	f.run("git", "switch", "-qc", "manjo/some-topic")
	out, err := f.bump()
	if err != nil {
		t.Fatal(err, out)
	}
	contains(t, out, "committing on branch manjo/some-topic",
		"\n  git push origin HEAD:refs/for/master -o topic=some-topic\n")
	if strings.Contains(out, "the pre-push hook checks the ancestry") {
		t.Fatalf("a topic branch was told to push to master directly:\n%s", out)
	}
}

func TestFlakeBumpAncestryException(t *testing.T) {
	tuple := "dep fixture@old fixture@new"
	f := setup(t, "ancestry-exception")
	out, err := f.bump("dep")
	if err == nil {
		t.Fatal("a refused move was committed without an exception")
	}
	contains(t, out, "to approve", "nothing is committed",
		"nix run .#flake-bump -- --ancestry-exception '<input/path> <old> <new> <reason>' dep")
	if f.head() != f.base {
		t.Fatal("the refused lock was committed")
	}
	f.run("git", "checkout", "--", "flake.lock")

	// Both spellings, and the trailer pasted as the checker prints it.
	for _, args := range [][]string{
		{"--ancestry-exception", tuple + " intended rollback", "dep"},
		{"--ancestry-exception=`Flake-Ancestry-Exception: " + tuple + " intended rollback`", "--", "dep"},
	} {
		f := setup(t, "ancestry-exception")
		out, err := f.bump(args...)
		if err != nil {
			t.Fatal(args, err, out)
		}
		lockCommit := strings.Fields(f.run("git", "rev-list", "--reverse", f.base+"..HEAD"))[0]
		trailers := f.run("git", "log", "-1", "--format=%(trailers:key=Flake-Ancestry-Exception,valueonly)", lockCommit)
		if strings.TrimSpace(trailers) != tuple+" intended rollback" {
			t.Fatalf("lock commit trailers = %q", trailers)
		}
		if subject := f.run("git", "log", "-1", "--format=%s", lockCommit); subject != "chore(flake): bump dep\n" {
			t.Fatalf("subject = %q", subject)
		}
	}

	for _, args := range [][]string{
		{"--ancestry-exception"},
		{"--ancestry-exception", "dep fixture@old fixture@new"},
		{"--ancestry-exception", tuple + " <reason>"},
		{"--ancestry-exception", tuple + " two\nlines"},
	} {
		f := setup(t, "ancestry-exception")
		out, err := f.bump(args...)
		if err == nil {
			t.Fatalf("%q was accepted:\n%s", args, out)
		}
		contains(t, out, "--ancestry-exception")
		if exists(f.attempts) {
			t.Fatalf("%q updated the lock before refusing", args)
		}
	}
}
