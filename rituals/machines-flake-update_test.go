package rituals

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

const (
	generated = "modules/taghmata/nixidy/_generated"
	manifest  = "modules/noosphere/taghmata/nixidy/manifests/prod/app/service.yaml"
	oldRev    = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	newRev    = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
)

// The scripts the fixture repository holds: the producer, the render it runs,
// the shared nixidy commands and flake-bump.
var rituals = []string{"machines-flake-update.sh", "render-manifests-pr.sh", "check-locked-render.sh", "flake-bump.sh"}

func ritualPaths() []string {
	paths := make([]string, len(rituals))
	for i, name := range rituals {
		paths[i] = "rituals/" + name
	}
	return paths
}

type workflowStep struct {
	ID              string            `json:"id"`
	Name            string            `json:"name"`
	If              string            `json:"if"`
	Run             string            `json:"run"`
	Env             map[string]string `json:"env"`
	With            map[string]any    `json:"with"`
	ContinueOnError any               `json:"continue-on-error"`
}

type workflowJob struct {
	If              string            `json:"if"`
	Needs           []string          `json:"needs"`
	Steps           []workflowStep    `json:"steps"`
	Env             map[string]string `json:"env"`
	ContinueOnError any               `json:"continue-on-error"`
}

func (job workflowJob) step(t *testing.T, id string) workflowStep {
	t.Helper()
	for _, step := range job.Steps {
		if step.ID == id || step.Name == id {
			return step
		}
	}
	t.Fatalf("no workflow step %q", id)
	return workflowStep{}
}

type workflow struct {
	Env  map[string]string      `json:"env"`
	On   map[string]any         `json:"on"`
	Jobs map[string]workflowJob `json:"jobs"`
}

func machinesWorkflow(t *testing.T) workflow {
	t.Helper()
	out, err := exec.Command("yq", "-o=json", ".", "../.forgejo/workflows/machines.yml").Output()
	if err != nil {
		t.Fatal(err)
	}
	var w workflow
	if err := json.Unmarshal(out, &w); err != nil {
		t.Fatal(err)
	}
	return w
}

func TestWorkflowGatesPublication(t *testing.T) {
	w := machinesWorkflow(t)
	update, build := w.Jobs["update"], w.Jobs["build"]
	// Status checks belong in the workflow: the shell commands execute
	// independently and the publish command cannot see earlier step results.
	if got := strings.Join(strings.Fields(update.step(t, "publish").If), " "); got !=
		"${{ success() && steps.commit.outputs.changed == 'true' }}" {
		t.Errorf("publish must require a successful candidate, got %q", got)
	}
	checkout := update.step(t, "checkout")
	if got := fmt.Sprint(checkout.With["fetch-depth"]); got != "0" {
		t.Errorf("update needs full history for ancestry exceptions, got fetch-depth %s", got)
	}
	if got := fmt.Sprint(checkout.With["persist-credentials"]); got != "false" {
		t.Errorf("update must not persist checkout credentials, got %q", got)
	}
	for _, id := range []string{"ancestry", "render"} {
		if got := update.step(t, id).If; got != "${{ steps.commit.outputs.changed == 'true' }}" {
			t.Errorf("%s must run on every successful lock change, got %q", id, got)
		}
	}
	var producer []string
	for _, step := range update.Steps {
		if step.ID != "" {
			producer = append(producer, step.ID)
		}
		if step.ContinueOnError != nil && step.ContinueOnError != false {
			t.Errorf("producer step %q can ignore failures", step.ID)
		}
	}
	if !slices.Equal(producer, []string{"checkout", "update", "commit", "ancestry", "render", "out", "publish"}) {
		t.Errorf("producer steps must verify and render before publishing: %v", producer)
	}
	if update.ContinueOnError != nil && update.ContinueOnError != false {
		t.Error("producer job can ignore failures")
	}
	targets := w.Jobs["targets"]
	if !slices.Contains(targets.Needs, "update") || !slices.Contains(targets.Needs, "plan") {
		t.Errorf("targets must wait for the producer or planner: needs %v", targets.Needs)
	}
	if targets.If != "${{ always() && !cancelled() && (needs.update.result == 'success' || needs.plan.result == 'success') }}" {
		t.Errorf("targets must run after either planner, got %q", targets.If)
	}
	if !slices.Equal(build.Needs, []string{"targets"}) {
		t.Errorf("build must wait for the collected list: needs %v", build.Needs)
	}
	if build.If != "${{ always() && !cancelled() && needs.targets.result == 'success' && needs.targets.outputs.machines != '[]' }}" {
		t.Errorf("build must wait for a successful nonempty list, got %q", build.If)
	}
}

// The step that evaluates the new inputs must not get the token.
func TestPackageChangesToken(t *testing.T) {
	job := machinesWorkflow(t).Jobs["packages"]
	if !slices.Contains(job.Needs, "build") || !strings.Contains(job.If, "needs.update.result == 'success'") {
		t.Errorf("packages must follow a published update and its builds: needs %v, if %q", job.Needs, job.If)
	}
	for _, step := range job.Steps {
		for name, value := range step.Env {
			if (strings.Contains(value, "token") || strings.Contains(value, "secrets")) != (step.Name == "Comment" && name == "COMMENT_TOKEN") {
				t.Errorf("step %q: %s = %q", step.Name, name, value)
			}
		}
		if step.With != nil && fmt.Sprint(step.With["persist-credentials"]) != "false" {
			t.Error("packages must not persist checkout credentials")
		}
	}
	for name, value := range job.Env {
		if strings.Contains(value, "token") || strings.Contains(value, "secrets") {
			t.Errorf("the whole job sees %s", name)
		}
	}
}

// Forgejo 17 skips a job whose matrix names a skipped job. Only `targets` always runs.
func TestMatrixNamesOnlyTargets(t *testing.T) {
	raw, err := os.ReadFile("../.forgejo/workflows/machines.yml")
	if err != nil {
		t.Fatal(err)
	}
	found := 0
	for _, line := range strings.Split(string(raw), "\n") {
		if strings.HasPrefix(strings.TrimSpace(line), "machine: ${{") {
			found++
			if strings.TrimSpace(line) != "machine: ${{ fromJSON(needs.targets.outputs.machines) }}" {
				t.Errorf("the matrix names another job: %s", strings.TrimSpace(line))
			}
		}
	}
	if found != 1 {
		t.Errorf("found %d matrix lines", found)
	}
}

const alertName = "Alert on update failure"

func TestWorkflowAlertAndSecretScope(t *testing.T) {
	w := machinesWorkflow(t)
	for event := range w.On {
		switch event {
		case "push", "schedule", "workflow_dispatch":
		default:
			t.Errorf("unexpected Machines trigger %q (secrets require a trusted event)", event)
		}
	}
	update := w.Jobs["update"]
	alert := update.step(t, alertName)
	if alert.If != "${{ failure() }}" {
		t.Errorf("alerts must run only on failure, got %q", alert.If)
	}
	for name, id := range map[string]string{
		"CHECKOUT": "checkout", "UPDATE": "update", "COMMIT": "commit",
		"ANCESTRY": "ancestry", "RENDER": "render", "PLAN": "out", "PUBLISH": "publish",
	} {
		key := name + "_OUTCOME"
		if want := "${{ steps." + id + ".outcome }}"; alert.Env[key] != want {
			t.Errorf("alert %s = %q, want %q", key, alert.Env[key], want)
		}
	}
	for token, target := range map[string]string{"CI_PUSH_TOKEN": "publish", "NTFY_TOKEN": alertName} {
		ref := "${{ secrets." + token + " }}"
		check := func(location string, env map[string]string, allowed bool) {
			if allowed && env[token] != ref {
				t.Errorf("%s must receive %s directly from secrets", location, token)
			}
			for key, value := range env {
				if (key == token || strings.Contains(value, "secrets."+token)) && !(allowed && key == token) {
					t.Errorf("%s exposes %s", location, token)
				}
			}
		}
		check("workflow", w.Env, false)
		for jobName, job := range w.Jobs {
			check(jobName, job.Env, false)
			for _, step := range job.Steps {
				check(jobName+"/"+step.Name, step.Env, jobName == "update" && (step.ID == target || step.Name == target))
			}
		}
	}
}

type fixture struct {
	t                              *testing.T
	repo, pushed, output, attempts string
	posts, ancestry                string
	base                           string
	env                            map[string]string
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
	bash, err := exec.LookPath("bash")
	if err != nil {
		t.Fatal(err)
	}
	// The Nix build sandbox need not have /usr/bin/env.
	writeScript := func(path, text string) {
		t.Helper()
		write(t, path, "#!"+bash+"\n"+strings.TrimPrefix(text, "#!/usr/bin/env bash\n"))
	}
	f := &fixture{
		t: t, repo: filepath.Join(top, "repo"), pushed: filepath.Join(top, "pushed"),
		output: filepath.Join(top, "outputs"), attempts: filepath.Join(top, "attempts"),
		posts: filepath.Join(top, "posts"), ancestry: filepath.Join(top, "ancestry"),
	}
	f.env = map[string]string{
		"PATH": bin + ":" + os.Getenv("PATH"), "PUSHED": f.pushed, "GIT_REAL": git,
		"HOME": top, "LC_ALL": "C", "ATTEMPTS": f.attempts, "POSTS": f.posts,
		"ANCESTRY_LOG": f.ancestry, "GITHUB_OUTPUT": f.output, "CI_PUSH_TOKEN": "fixture-push-token", "MODE": mode,
		"RENDER_DESCRIPTION_FILE": filepath.Join(top, "description"),
		"RUNNER_TEMP":             top, "RENDER_STAGE_FILE": filepath.Join(top, "flake-render-stage"),
		"GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
		"MANIFEST": manifest, "RENDERS": filepath.Join(top, "renders"),
	}
	for _, name := range rituals {
		writeScript(filepath.Join(f.repo, "rituals", name), read(t, name))
	}
	write(t, filepath.Join(f.repo, manifest), "  helm.sh/chart: app-1.0.0\n")
	write(t, filepath.Join(f.repo, "flake.lock"), fmt.Sprintf(`{
  "root": "fixtureRoot", "nodes": {
    "fixtureRoot": {"inputs": {"dep": "dep_old", "alias": ["dep"], "z-later": "later", "cuda-packages": "cuda"}},
    "dep_old": {"locked": {"rev": "%s"}},
    "later": {"locked": {"rev": "cccccccccccccccccccccccccccccccccccccccc"}},
    "cuda": {"locked": {"rev": "dddddddddddddddddddddddddddddddddddddddd"}}
  }
}`, oldRev))
	write(t, f.output, "")
	writeScript(filepath.Join(bin, "git"), `for arg in "$@"; do
  if [ "$arg" = push ]; then printf '%s\n' "$@" >"$PUSHED"; exit 0; fi
done
exec "$GIT_REAL" "$@"
`)
	writeScript(filepath.Join(bin, "sleep"), "exit 0\n")
	writeScript(filepath.Join(bin, "curl"), `set -eu
index=0
while [ -d "$POSTS/$index" ]; do index=$((index + 1)); done
dir="$POSTS/$index"
mkdir -p "$dir"
printf '%s\0' "$@" >"$dir/args"
for arg do
  case "$arg" in
    @*) cat "${arg#@}" >"$dir/header" ;;
  esac
done
`)
	writeScript(filepath.Join(bin, "nix"), fmt.Sprintf(`if [ "$1 $2" = "flake update" ]; then
  printf '%%s\n' "${@: -1}" >>"$ATTEMPTS"
fi
case "$*" in
  'flake update --option max-connection-attempts 3 dep')
    if [ "$MODE" != unchanged ]; then
      sed -i 's/%s/%s/g; s/dep_old/dep_new/g' flake.lock
    fi
    [ "$MODE" != update-touches ] || echo touched >>"$MANIFEST" ;;
  'flake update --option max-connection-attempts 3 alias') ;;
  'flake update --option max-connection-attempts 3 cuda-packages') ;;
  'flake update --option max-connection-attempts 3 z-later') [ "$MODE" != partial ] ;;
  *flake-ancestry*)
    if [ "$#" != 6 ] || [ "$1 $2" != 'run --no-update-lock-file' ] ||
      [ "$3" != "git+file://$PWD?rev=$BASE_SHA#flake-ancestry" ] ||
      [ "$4" != -- ] || [ "$5" != "$BASE_SHA" ] || [ "$6" != "$(git rev-parse HEAD)" ]; then
      echo 'fixture: ancestry must run the base-pinned checker on the committed candidate' >&2
      exit 1
    fi
    [ "$MODE" != ancestry-failure ] ;;
  'run --no-update-lock-file .#gen-crd')
    [ "$MODE" != crd-failure ] || exit 1
    if [ "$MODE" != lock-only ]; then
      mkdir -p '%s'; echo '{}' >'%s/chart.nix'
    fi ;;
  'fmt --no-update-lock-file -- %s') ;;
  'run --no-update-lock-file .#render-prod')
    [ "$MODE" != render-failure ] || exit 1
    if [ "$MODE" != lock-only ]; then
      git cat-file -e HEAD:'%s/chart.nix' || exit 31
      [ "$MODE" = crd-only ] || echo '  helm.sh/chart: app-2.0.0' >'%s'
    fi
    if [ "$MODE" = render-leftovers ]; then echo '{}' >'%s/leftover.nix'; fi ;;
  'build --no-update-lock-file --no-link .#nixidyChecks.x86_64-linux.prod')
    if [ "$MODE" = verify-failure ]; then
      echo 'fixture: the drift check failed' >&2
      exit 1
    fi ;;
  'log --no-update-lock-file .#nixidyChecks.x86_64-linux.prod')
    # The drift check's own log: only a stale render has one here.
    [ "$MODE" = verify-failure ] || exit 1
    echo 'Render them with: nix run .#render-prod' ;;
  'run --no-update-lock-file .#render-staging') echo staging >>"$RENDERS" ;;
  *) exit 99 ;;
esac
`, oldRev, newRev, generated, generated, generated, generated, manifest, generated))
	// flake-bump runs the checker from its own package: it must get the
	// candidate lock commit, on top of the base, before anything is committed.
	writeScript(filepath.Join(bin, "flake-ancestry"), `printf '%s\n' "$*" >>"$ANCESTRY_LOG"
if [ "$#" != 2 ] || [ "$1" != "$BASE_SHA" ] || [ "$(git rev-parse HEAD)" != "$BASE_SHA" ] ||
  [ "$(git rev-parse "$2^")" != "$BASE_SHA" ] || ! git show "$2:flake.lock" | grep -q '"dep_new"'; then
  echo 'fixture: flake-bump must check the uncommitted candidate lock against the base' >&2
  exit 1
fi
if [ "$MODE" = ancestry-failure ]; then
  echo 'fixture: dep moved backwards' >&2
  exit 1
fi
# As flake-ancestry reads exceptions (history.go): trailer values in base..candidate.
if [ "$MODE" = ancestry-exception ]; then
  trailers=$(git log --format='%(trailers:key=Flake-Ancestry-Exception,valueonly,unfold=true)' "$1..$2" --)
  if ! printf '%s\n' "$trailers" | grep -qxF 'dep fixture@old fixture@new intended rollback'; then
    echo 'dep: moved backwards; to approve, add the commit trailer Flake-Ancestry-Exception: dep fixture@old fixture@new <reason>' >&2
    exit 1
  fi
fi
`)
	f.run("git", "init", "-q")
	f.run("git", "config", "user.email", "fixture@example.invalid")
	f.run("git", "config", "user.name", "Fixture")
	f.run("git", append([]string{"add", "--", "flake.lock", manifest}, ritualPaths()...)...)
	f.run("git", "commit", "-qm", "base")
	f.base = strings.TrimSpace(f.run("git", "rev-parse", "HEAD"))
	f.env["BASE_SHA"] = f.base
	return f
}

func (f *fixture) exec(name string, args ...string) (string, error) {
	cmd := exec.Command(name, args...)
	cmd.Dir = f.repo
	cmd.Env = make([]string, 0, len(f.env))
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
	job := machinesWorkflow(t).Jobs["update"]
	ancestry, render, publish := job.step(t, "ancestry").Run, job.step(t, "render").Run, job.step(t, "publish").Run
	for _, mode := range []string{"rendered", "lock-only", "unchanged", "ancestry-failure", "render-failure", "render-leftovers", "dirty", "missing-token"} {
		t.Run(mode, func(t *testing.T) {
			f := setup(t, mode)
			if changed := f.candidate(); !changed || mode == "unchanged" {
				if mode != "unchanged" || changed || strings.TrimSpace(f.run("git", "rev-parse", "HEAD")) != f.base {
					t.Fatal("unexpected lock candidate")
				}
				f.notPublished()
				return
			}
			out, err := f.exec("bash", "-c", ancestry)
			if mode == "ancestry-failure" {
				if err == nil {
					t.Fatal("ancestry failure was accepted")
				}
				return
			}
			if err != nil {
				t.Fatal(err, out)
			}
			out, err = f.exec("bash", "-c", render)
			if mode == "render-failure" || mode == "render-leftovers" {
				if err == nil {
					t.Fatal("failed render was accepted")
				}
				if mode == "render-leftovers" {
					contains(t, out, "changes left uncommitted after the per-application commits", "leftover.nix")
				}
				f.notPublished()
				return
			}
			if err != nil {
				t.Fatal(err, out)
			}
			f.notPublished()
			var rejection string
			switch mode {
			case "dirty":
				write(t, filepath.Join(f.repo, "stray"), "dirty")
				rejection = "candidate is not clean"
			case "missing-token":
				f.env["CI_PUSH_TOKEN"] = ""
				rejection = "CI_PUSH_TOKEN is not set"
			}
			out, err = f.exec("bash", "-c", publish)
			if rejection != "" {
				if err == nil {
					t.Fatalf("publication succeeded; wanted %q", rejection)
				}
				contains(t, out, rejection)
				f.notPublished()
				return
			}
			if err != nil {
				t.Fatal(err, out)
			}
			head := strings.TrimSpace(f.run("git", "rev-parse", "HEAD"))
			push := read(t, f.pushed)
			contains(t, push, head+":refs/for/master\n", "topic=ci-flake-update\n", "force-push=true\n")
			if token := f.env["CI_PUSH_TOKEN"]; strings.Contains(push, token) || strings.Contains(out, token) {
				t.Fatal("push credential leaked to argv or log")
			}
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

func TestUpdateRetriesWithoutMovingCUDA(t *testing.T) {
	f := setup(t, "partial")
	out, err := f.exec("bash", "rituals/machines-flake-update.sh", "update")
	if err == nil {
		t.Fatal("partial update was accepted")
	}
	contains(t, out, "could not update z-later after 3 attempts")
	if got, want := strings.Fields(read(t, f.attempts)), []string{"alias", "dep", "z-later", "z-later", "z-later"}; !slices.Equal(got, want) {
		t.Fatalf("expected to skip CUDA and retry only the failed input: got %v, want %v", got, want)
	}
}

func TestCommitRejectsOtherChanges(t *testing.T) {
	for _, staged := range []bool{false, true} {
		t.Run(fmt.Sprintf("staged=%t", staged), func(t *testing.T) {
			f := setup(t, "lock-only")
			f.run("bash", "rituals/machines-flake-update.sh", "update")
			write(t, filepath.Join(f.repo, manifest), "unrelated change\n")
			if staged {
				f.run("git", "add", "--", manifest)
			}
			out, err := f.exec("bash", "rituals/machines-flake-update.sh", "commit")
			if err == nil {
				t.Fatal("committed a lock candidate with unrelated changes")
			}
			contains(t, out, "changed files other than flake.lock")
			if got := strings.TrimSpace(f.run("git", "rev-parse", "HEAD")); got != f.base {
				t.Fatalf("commit changed HEAD: %s", got)
			}
		})
	}
}

func (f *fixture) notifications(want int) []string {
	f.t.Helper()
	entries, err := os.ReadDir(f.posts)
	if err != nil && !os.IsNotExist(err) {
		f.t.Fatal(err)
	}
	if len(entries) != want {
		f.t.Fatalf("sent %d notifications, want %d", len(entries), want)
	}
	bodies := make([]string, 0, want)
	for _, entry := range entries {
		dir := filepath.Join(f.posts, entry.Name())
		raw := read(f.t, filepath.Join(dir, "args"))
		if strings.Contains(raw, f.env["NTFY_TOKEN"]) {
			f.t.Fatal("ntfy credential leaked to argv")
		}
		args := strings.Split(raw, "\x00")
		i := slices.Index(args, "--data-binary")
		if i == -1 || i+1 == len(args) || !slices.Contains(args, f.env["NTFY_URL"]) ||
			!slices.Contains(args, "Click: "+f.env["RUN_URL"]) {
			f.t.Fatalf("unexpected ntfy request args: %q", args)
		}
		if header := read(f.t, filepath.Join(dir, "header")); header != "Authorization: Bearer "+f.env["NTFY_TOKEN"]+"\n" {
			f.t.Fatal("incorrect ntfy authorization")
		}
		bodies = append(bodies, args[i+1])
	}
	if err := os.RemoveAll(f.posts); err != nil {
		f.t.Fatal(err)
	}
	return bodies
}

func TestAlertPostsPartialRevisions(t *testing.T) {
	f := setup(t, "partial")
	if _, err := f.exec("bash", "rituals/machines-flake-update.sh", "update"); err == nil {
		t.Fatal("partial update was accepted")
	}
	lock := filepath.Join(f.repo, "flake.lock")
	withUnsafe := strings.NewReplacer(
		`"inputs": {`, `"inputs": {"bad-revision": "bad", "unsafe path fixture": ["dep"],`,
		`"nodes": {`, `"nodes": {"bad": {"locked": {"rev": "revision-secret-fixture"}},`,
	).Replace(read(t, lock))
	write(t, lock, withUnsafe)

	f.env["NTFY_URL"] = "https://ntfy.example.invalid/homelab-alerts"
	f.env["NTFY_TOKEN"] = "fixture-ntfy-token"
	f.env["RUN_URL"] = "https://forge.example.invalid/org/repo/actions/runs/42"
	for _, step := range []string{"CHECKOUT", "UPDATE", "COMMIT", "ANCESTRY", "RENDER", "PLAN", "PUBLISH"} {
		f.env[step+"_OUTCOME"] = ""
	}
	alert := machinesWorkflow(t).Jobs["update"].step(t, alertName).Run
	f.env["CHECKOUT_OUTCOME"], f.env["UPDATE_OUTCOME"] = "success", "failure"
	log := f.run("bash", "-c", alert)
	first := f.notifications(1)[0]
	contains(t, first, "Failed step: Update flake inputs", "dep: "+oldRev+" -> "+newRev, "alias: "+oldRev+" -> "+newRev,
		"bad-revision: (absent) -> (no Git revision)", f.env["RUN_URL"])
	for _, unwanted := range []string{"revision-secret-fixture", "unsafe path fixture", "fixture-ntfy-token", "z-later"} {
		if strings.Contains(first, unwanted) || strings.Contains(log, unwanted) {
			t.Fatalf("notification or log included %q", unwanted)
		}
	}
	f.env["CHECKOUT_OUTCOME"], f.env["UPDATE_OUTCOME"] = "failure", ""
	f.run("bash", "-c", alert)
	contains(t, f.notifications(1)[0], "Failed step: Checkout", "Input revision changes unavailable.", f.env["RUN_URL"])
	f.env["NTFY_TOKEN"] = ""
	contains(t, f.run("bash", "-c", alert), "NTFY_TOKEN is not set")
	f.notifications(0)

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
		contains(t, f.notifications(1)[0], "Failed step: "+failure.label, "dep: "+oldRev+" -> "+newRev, f.env["RUN_URL"])
		f.env[failure.step+"_OUTCOME"] = ""
	}

	var more strings.Builder
	for i := range 80 {
		fmt.Fprintf(&more, `"wide-%02d": ["dep"],`, i)
	}
	write(t, lock, strings.Replace(read(t, lock), `"inputs": {`, `"inputs": {`+more.String(), 1))
	f.env["UPDATE_OUTCOME"] = "failure"
	f.run("bash", "-c", alert)
	pages := f.notifications(2)
	for _, page := range pages {
		if len(page) > 4096 {
			t.Fatalf("notification has %d bytes", len(page))
		}
		contains(t, page, "Failed step: Update flake inputs", f.env["RUN_URL"])
	}
	contains(t, pages[0], "wide-00: (absent) -> "+newRev)
	contains(t, pages[1], "wide-79: (absent) -> "+newRev)
}
