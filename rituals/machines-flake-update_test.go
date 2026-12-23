package rituals

import (
	"encoding/base64"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

const (
	generated = "modules/taghmata/nixidy/_generated"
	manifest  = "modules/noosphere/taghmata/nixidy/manifests/prod/app/service.yaml"
	oldRev    = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	newRev    = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
)

type fixture struct {
	t                    *testing.T
	repo, pushed, output string
	base                 string
	env                  map[string]string
}

func write(t *testing.T, path, text string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(text), 0o755); err != nil {
		t.Fatal(err)
	}
}

func read(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func setup(t *testing.T, mode string) *fixture {
	t.Helper()
	top := t.TempDir()
	bin := filepath.Join(top, "bin")
	git, err := exec.LookPath("git")
	if err != nil {
		t.Fatal(err)
	}
	f := &fixture{t: t, repo: filepath.Join(top, "repo"), pushed: filepath.Join(top, "pushed"), output: filepath.Join(top, "outputs")}
	f.env = map[string]string{
		"PATH": bin + ":" + os.Getenv("PATH"), "PUSHED": f.pushed, "GIT_REAL": git,
		"GITHUB_OUTPUT": f.output, "CI_PUSH_TOKEN": "fixture-push-token", "MODE": mode,
		"RENDER_DESCRIPTION_FILE": filepath.Join(top, "description"),
		"RUNNER_TEMP":             top, "RENDER_STAGE_FILE": filepath.Join(top, "flake-render-stage"),
		"GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
	}
	for _, name := range []string{"machines-flake-update.sh", "render-manifests-pr.sh"} {
		write(t, filepath.Join(f.repo, "rituals", name), read(t, name))
	}
	write(t, filepath.Join(f.repo, manifest), "  helm.sh/chart: app-1.0.0\n")
	write(t, filepath.Join(f.repo, "flake.lock"), fmt.Sprintf(`{
  "root": "fixtureRoot", "nodes": {
    "fixtureRoot": {"inputs": {"dep": "dep_old", "alias": ["dep"], "z-later": "later"}},
    "dep_old": {"locked": {"rev": "%s", "url": "https://fixture-secret@example.invalid"}},
    "later": {"locked": {"rev": "cccccccccccccccccccccccccccccccccccccccc"}}
  }
}`, oldRev))
	write(t, f.output, "")
	write(t, filepath.Join(bin, "git"), `#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = push ]; then printf '%s\n' "$@" >"$PUSHED"; exit 0; fi
done
exec "$GIT_REAL" "$@"
`)
	write(t, filepath.Join(bin, "sleep"), "#!/usr/bin/env bash\nexit 0\n")
	write(t, filepath.Join(bin, "nix"), fmt.Sprintf(`#!/usr/bin/env bash
case "$*" in
  'flake update --option max-connection-attempts 3 dep')
    if [ "$MODE" != unchanged ]; then
      sed -i 's/%s/%s/g; s/dep_old/dep_new/g' flake.lock
    fi ;;
  'flake update --option max-connection-attempts 3 alias') ;;
  'flake update --option max-connection-attempts 3 z-later') [ "$MODE" != partial ] ;;
  *flake-ancestry*) [ "$MODE" != ancestry-failure ] ;;
  'run --no-update-lock-file .#gen-crd')
    if [ "$MODE" != lock-only ]; then
      mkdir -p '%s'; echo '{}' >'%s/chart.nix'
    fi ;;
  'fmt --no-update-lock-file -- %s') ;;
  'run --no-update-lock-file .#render-prod')
    [ "$MODE" != render-failure ] || exit 1
    if [ "$MODE" != lock-only ]; then
      git cat-file -e HEAD:'%s/chart.nix' || exit 31
      echo '  helm.sh/chart: app-2.0.0' >'%s'
    fi ;;
  *) exit 99 ;;
esac
`, oldRev, newRev, generated, generated, generated, generated, manifest))
	f.run("git", "init", "-q")
	f.run("git", "config", "user.email", "fixture@example.invalid")
	f.run("git", "config", "user.name", "Fixture")
	f.run("git", "add", "--", "flake.lock", manifest, "rituals/machines-flake-update.sh", "rituals/render-manifests-pr.sh")
	f.run("git", "commit", "-qm", "base")
	f.base = strings.TrimSpace(f.run("git", "rev-parse", "HEAD"))
	f.env["BASE_SHA"] = f.base
	return f
}

func (f *fixture) exec(name string, args ...string) (string, error) {
	cmd := exec.Command(name, args...)
	cmd.Dir = f.repo
	cmd.Env = os.Environ()
	for k, v := range f.env {
		cmd.Env = append(cmd.Env, k+"="+v)
	}
	out, err := cmd.CombinedOutput()
	return string(out), err
}

func (f *fixture) run(name string, args ...string) string {
	f.t.Helper()
	out, err := f.exec(name, args...)
	if err != nil {
		f.t.Fatalf("%s %v: %v\n%s", name, args, err, out)
	}
	return out
}

func (f *fixture) candidate() bool {
	f.t.Helper()
	f.run("bash", "rituals/machines-flake-update.sh", "update")
	f.run("bash", "rituals/machines-flake-update.sh", "commit")
	return strings.Contains(read(f.t, f.output), "changed=true\n")
}

func (f *fixture) notPublished() {
	f.t.Helper()
	if _, err := os.Stat(f.pushed); !os.IsNotExist(err) || strings.Contains(read(f.t, f.output), "ref=") {
		f.t.Fatal("candidate was published")
	}
}

func contains(t *testing.T, text string, parts ...string) {
	t.Helper()
	for _, part := range parts {
		if !strings.Contains(text, part) {
			t.Fatalf("expected %q in %q", part, text)
		}
	}
}

func TestProducerPublication(t *testing.T) {
	for _, mode := range []string{"rendered", "lock-only", "unchanged", "ancestry-failure", "render-failure", "dirty"} {
		t.Run(mode, func(t *testing.T) {
			f := setup(t, mode)
			if changed := f.candidate(); !changed || mode == "unchanged" {
				if mode != "unchanged" || changed || strings.TrimSpace(f.run("git", "rev-parse", "HEAD")) != f.base {
					t.Fatal("unexpected lock candidate")
				}
				f.notPublished()
				return
			}
			out, err := f.exec("bash", "rituals/machines-flake-update.sh", "ancestry", f.base)
			if mode == "ancestry-failure" {
				if err == nil {
					t.Fatal("ancestry failure was accepted")
				}
				f.notPublished()
				return
			}
			if err != nil {
				t.Fatal(err, out)
			}
			out, err = f.exec("bash", "rituals/render-manifests-pr.sh", "--no-push")
			if mode == "render-failure" {
				if err == nil {
					t.Fatal("failed render was accepted")
				}
				f.notPublished()
				return
			}
			if err != nil {
				t.Fatal(err, out)
			}
			if mode == "dirty" {
				write(t, filepath.Join(f.repo, "stray"), "dirty")
				if _, err := f.exec("bash", "rituals/machines-flake-update.sh", "publish"); err == nil {
					t.Fatal("dirty candidate was accepted")
				}
				f.notPublished()
				return
			}
			f.run("bash", "rituals/machines-flake-update.sh", "publish")
			head := strings.TrimSpace(f.run("git", "rev-parse", "HEAD"))
			push := read(t, f.pushed)
			contains(t, push, head+":refs/for/master\n", "topic=ci-flake-update\n")
			contains(t, read(t, f.output), "ref="+head+"\n")
			_, encoded, _ := strings.Cut(push, "description={base64}")
			encoded, _, _ = strings.Cut(encoded, "\n")
			description, err := base64.StdEncoding.DecodeString(encoded)
			if err != nil {
				t.Fatal(err)
			}
			wantCommits := "chore(flake): update inputs (Forgejo CI)\n"
			if mode == "lock-only" {
				contains(t, string(description), "no render changes")
			} else {
				contains(t, string(description), "app: 1.0.0 -> 2.0.0", "CRD option modules", "Merging deploys")
				wantCommits = "chore(app): render manifests\nchore(nixidy): regenerate CRD options\n" + wantCommits
			}
			if got := f.run("git", "log", "--format=%s", f.base+"..HEAD"); got != wantCommits {
				t.Fatalf("commits = %q, want %q", got, wantCommits)
			}
		})
	}
}

func TestAlertPostsPartialRevisions(t *testing.T) {
	f := setup(t, "partial")
	if _, err := f.exec("bash", "rituals/machines-flake-update.sh", "update"); err == nil {
		t.Fatal("partial update was accepted")
	}
	f.notPublished()

	type post struct{ method, path, auth, click, body string }
	posts := make(chan post, 4)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer r.Body.Close()
		body, err := io.ReadAll(r.Body)
		if err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		posts <- post{r.Method, r.URL.Path, r.Header.Get("Authorization"), r.Header.Get("Click"), string(body)}
	}))
	defer server.Close()
	f.env["NTFY_URL"] = server.URL + "/homelab-alerts"
	f.env["NTFY_TOKEN"] = "fixture-ntfy-token"
	f.env["RUN_URL"] = "https://forge.example.invalid/org/repo/actions/runs/42"
	f.env["NO_PROXY"] = "127.0.0.1"
	for _, step := range []string{"CHECKOUT", "UPDATE", "COMMIT", "ANCESTRY", "RENDER", "PLAN", "PUBLISH"} {
		f.env[step+"_OUTCOME"] = ""
	}
	// Execute the workflow's actual alert shell block with a loopback endpoint.
	workflow := read(t, "../.forgejo/workflows/machines.yml")
	block := regexp.MustCompile(`(?s)name: Alert on update failure\n.*?        run: \|\n((?: {10}[^\n]*\n|\n)+)`).FindStringSubmatch(workflow)
	if len(block) != 2 {
		t.Fatal("workflow alert shell block missing")
	}
	alert := regexp.MustCompile(`(?m)^ {10}`).ReplaceAllString(block[1], "")
	f.env["CHECKOUT_OUTCOME"], f.env["UPDATE_OUTCOME"] = "success", "failure"
	f.run("bash", "-c", alert)
	f.env["CHECKOUT_OUTCOME"], f.env["UPDATE_OUTCOME"] = "failure", ""
	f.run("bash", "-c", alert)
	f.env["NTFY_TOKEN"] = ""
	contains(t, f.run("bash", "-c", alert), "NTFY_TOKEN is not set")
	if len(posts) != 2 {
		t.Fatalf("received %d notifications, want 2", len(posts))
	}
	first := <-posts
	if first.method != "POST" || first.path != "/homelab-alerts" || first.auth != "Bearer fixture-ntfy-token" || first.click != f.env["RUN_URL"] {
		t.Fatalf("unexpected ntfy request: %+v", first)
	}
	contains(t, first.body, "Failed step: Update flake inputs", "dep: "+oldRev+" -> "+newRev,
		"alias: "+oldRev+" -> "+newRev, f.env["RUN_URL"])
	for _, unwanted := range []string{"fixture-secret", "fixture-ntfy-token", "z-later"} {
		if strings.Contains(first.body, unwanted) {
			t.Fatalf("notification included %q: %s", unwanted, first.body)
		}
	}
	contains(t, (<-posts).body, "Failed step: Checkout", "Input revision changes unavailable.", f.env["RUN_URL"])

	f.env["CHECKOUT_OUTCOME"], f.env["UPDATE_OUTCOME"] = "success", ""
	f.env["NTFY_TOKEN"] = "fixture-ntfy-token"
	for _, failure := range []struct {
		step, label  string
		duringRender bool
	}{
		{step: "COMMIT", label: "Commit the candidate lock"},
		{step: "ANCESTRY", label: "Verify input ancestry"},
		{step: "RENDER", label: "Generate or format CRD options"},
		{step: "RENDER", label: "Render prod", duringRender: true},
		{step: "PLAN", label: "Plan builds"},
		{step: "PUBLISH", label: "Publish the final candidate"},
	} {
		f.env[failure.step+"_OUTCOME"] = "failure"
		if failure.duringRender {
			write(t, f.env["RENDER_STAGE_FILE"], "render\n")
		}
		f.run("bash", "-c", alert)
		if len(posts) != 1 {
			t.Fatalf("%s failure sent %d notifications, want 1", failure.label, len(posts))
		}
		contains(t, (<-posts).body, "Failed step: "+failure.label, "dep: "+oldRev+" -> "+newRev, f.env["RUN_URL"])
		f.env[failure.step+"_OUTCOME"] = ""
	}

	var more strings.Builder
	for i := range 80 {
		fmt.Fprintf(&more, `"wide-%02d": ["dep"],`, i)
	}
	lock := filepath.Join(f.repo, "flake.lock")
	write(t, lock, strings.Replace(read(t, lock), `"inputs": {`, `"inputs": {`+more.String(), 1))
	f.env["UPDATE_OUTCOME"] = "failure"
	f.run("bash", "-c", alert)
	if len(posts) != 2 {
		t.Fatalf("received %d notifications for long input list, want 2", len(posts))
	}
	first, second := <-posts, <-posts
	for _, msg := range []post{first, second} {
		if len(msg.body) > 4096 {
			t.Fatalf("notification has %d bytes", len(msg.body))
		}
		contains(t, msg.body, "Failed step: Update flake inputs", f.env["RUN_URL"])
	}
	contains(t, first.body, "wide-00: (absent) -> "+newRev)
	contains(t, second.body, "wide-79: (absent) -> "+newRev)
}
