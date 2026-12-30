package main

import (
	"encoding/json"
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

	"manifest-diff/internal/forge"
)

// fixture is a repository with a manifests directory. files maps "<app>/<file>" to content.
type fixture struct {
	t   *testing.T
	dir string
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	t.Setenv("GIT_CONFIG_GLOBAL", "/dev/null")
	t.Setenv("GIT_CONFIG_SYSTEM", "/dev/null")
	f := &fixture{t, t.TempDir()}
	f.git("init", "-q", "-b", "master")
	return f
}

func (f *fixture) git(args ...string) string {
	f.t.Helper()
	cmd := exec.Command("git", append([]string{"-C", f.dir, "-c", "user.name=t", "-c", "user.email=t@localhost"}, args...)...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		f.t.Fatalf("git %v: %v\n%s", args, err, out)
	}
	return strings.TrimSpace(string(out))
}

// commit replaces the whole tree with files and commits it.
func (f *fixture) commit(files map[string]string) string {
	f.t.Helper()
	f.git("rm", "-rq", "--ignore-unmatch", ".")
	for name, content := range files {
		path := filepath.Join(f.dir, defaultManifests, name)
		if strings.HasPrefix(name, "/") {
			path = filepath.Join(f.dir, name)
		}
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			f.t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
			f.t.Fatal(err)
		}
	}
	f.git("add", "-A")
	f.git("commit", "-q", "--allow-empty", "-m", "c")
	return f.git("rev-parse", "HEAD")
}

func (f *fixture) compare(base, head string) report {
	f.t.Helper()
	rep, err := compare(gitRepo(f.dir), base, head, defaultManifests)
	if err != nil {
		f.t.Fatal(err)
	}
	return rep
}

// diff renders the change from one tree to another.
func diff(t *testing.T, before, after map[string]string, limit int) string {
	t.Helper()
	f := newFixture(t)
	base := f.commit(before)
	body := render(f.compare(base, f.commit(after)), limit)
	if len(body) > limit {
		t.Fatalf("body is %d bytes, limit %d", len(body), limit)
	}
	return body
}

func manifest(kind, namespace, name, rest string) string {
	api := map[string]string{"Cluster": "postgresql.cnpg.io/v1"}[kind]
	if api == "" {
		api = "v1"
	}
	s := "apiVersion: " + api + "\nkind: " + kind + "\nmetadata:\n  labels:\n    name: decoy\n  name: " + name + "\n"
	if namespace != "" {
		s += "  namespace: " + namespace + "\n"
	}
	return s + rest
}

func wants(t *testing.T, body string, parts ...string) {
	t.Helper()
	for _, p := range parts {
		if !strings.Contains(body, p) {
			t.Errorf("missing %q in:\n%s", p, body)
		}
	}
}

func lacks(t *testing.T, body string, parts ...string) {
	t.Helper()
	for _, p := range parts {
		if strings.Contains(body, p) {
			t.Errorf("unexpected %q in:\n%s", p, body)
		}
	}
}

// outside returns the body without its fenced blocks, reading fences as CommonMark does: a closing fence is
// indented at most three spaces, at least as long as the opening one, and alone on its line.
func outside(t *testing.T, body string) string {
	t.Helper()
	fence := regexp.MustCompile("^ {0,3}(`{3,})([^`]*)$")
	var out []string
	open := ""
	for _, line := range strings.Split(body, "\n") {
		m := fence.FindStringSubmatch(line)
		switch {
		case open == "" && m != nil:
			open = m[1]
		case open == "":
			out = append(out, line)
		case m != nil && len(m[1]) >= len(open) && strings.TrimSpace(m[2]) == "":
			open = ""
		}
	}
	if open != "" {
		t.Error("a fence is never closed")
	}
	return strings.Join(out, "\n")
}

func TestCounts(t *testing.T) {
	body := diff(t, map[string]string{
		"web/Deployment-a.yaml": manifest("Deployment", "web", "a", "spec:\n  replicas: 1\n"),
		"web/Service-gone.yaml": manifest("Service", "web", "gone", ""),
		"same/Service-x.yaml":   manifest("Service", "same", "x", ""),
		"/README.md":            "one",
	}, map[string]string{
		"web/Deployment-a.yaml": manifest("Deployment", "web", "a", "spec:\n  replicas: 2\n"),
		"web/Service-new.yaml":  manifest("Service", "web", "new", ""),
		"same/Service-x.yaml":   manifest("Service", "same", "x", ""),
		"/README.md":            "two",
	}, 60000)
	wants(t, body, "1 app, 1 added, 1 removed, 1 changed", "| `web` | 1 | 1 | 1 |", "-  replicas: 1", "+  replicas: 2")
	lacks(t, body, "same", "README", "Look closely", "Removed. Pruning")
}

func TestComparesFromTheMergeBase(t *testing.T) {
	f := newFixture(t)
	old := map[string]string{"a/Service-a.yaml": manifest("Service", "a", "a", "")}
	f.commit(old)
	f.git("checkout", "-q", "-b", "pr")
	head := f.commit(map[string]string{"a/Service-a.yaml": manifest("Service", "a", "a", "x: 1\n")})
	f.git("checkout", "-q", "master")
	base := f.commit(map[string]string{"a/Service-a.yaml": old["a/Service-a.yaml"], "b/Service-b.yaml": manifest("Service", "b", "b", "")})
	rep := f.compare(base, head)
	if len(rep.Apps) != 1 || rep.Apps[0].Name != "a" {
		t.Fatalf("master's own change shows up: %+v", rep.Apps)
	}
}

func TestMovedApp(t *testing.T) {
	pvc := manifest("PersistentVolumeClaim", "media", "data", "")
	body := diff(t, map[string]string{"old/PersistentVolumeClaim-data.yaml": pvc},
		map[string]string{"new/PersistentVolumeClaim-data.yaml": pvc}, 60000)
	wants(t, body, "Pruning these deletes", "- PersistentVolumeClaim `media/data` in `old`, moved to `new`",
		"PersistentVolumeClaim added: `media/data`", "- PersistentVolumeClaim `media/data` moved from `old` to `new`")
}

func TestRiskyKinds(t *testing.T) {
	before, after := map[string]string{}, map[string]string{}
	for _, kind := range []string{"PersistentVolumeClaim", "Cluster", "GarageBucket", "GarageKey", "Namespace"} {
		before["a/"+kind+"-gone.yaml"] = manifest(kind, "", "gone", "")
	}
	before["a/Cluster-other.yaml"] = strings.Replace(manifest("Cluster", "", "other", ""), "postgresql.cnpg.io", "example.org", 1)
	for _, kind := range []string{"CustomResourceDefinition", "Role", "ClusterRole", "RoleBinding", "ClusterRoleBinding"} {
		after["a/"+kind+"-x.yaml"] = manifest(kind, "", "x", "")
	}
	body := diff(t, before, after, 60000)
	top, _, _ := strings.Cut(body, "| App |")
	gone, close, _ := strings.Cut(top, "Look closely")
	for _, kind := range []string{"PersistentVolumeClaim", "Cluster", "GarageBucket", "GarageKey", "Namespace"} {
		wants(t, gone, "- "+kind+" `gone` in `a`")
	}
	lacks(t, top, "other")
	for _, kind := range []string{"CustomResourceDefinition", "Role", "ClusterRole", "RoleBinding", "ClusterRoleBinding"} {
		wants(t, close, "- "+kind+" added: `x`")
	}
}

func TestSecretsAreNamesOnly(t *testing.T) {
	const canary = "c2VjcmV0Y2FuYXJ5"
	data := "data:\n  key: " + canary
	list := "apiVersion: v1\nkind: List\nitems:\n  - apiVersion: v1\n    kind: Secret\n    data: {k: " + canary + "}\n"
	for name, content := range map[string]string{
		"Secret-s.yaml":     manifest("Secret", "ns", "s", data+"1\n"),
		"SopsSecret-s.yaml": manifest("SopsSecret", "ns", "s", "spec:\n  secretTemplates:\n    - data: ENC["+canary+"]\n"),
		// Named or written to look like something else.
		"ConfigMap-misnamed.yaml": manifest("Secret", "ns", "s", data+"\n"),
		"Service-sops.yaml":       manifest("SopsSecret", "ns", "s", data+"\n"),
		"Secret-misnamed.yaml":    manifest("ConfigMap", "ns", "s", data+"\n"),
		"Service-quoted.yaml":     strings.Replace(manifest("Secret", "ns", "s", data+"\n"), "kind: Secret", `"kind": "Secret"`, 1),
		"Service-tagged.yaml":     strings.Replace(manifest("Secret", "ns", "s", data+"\n"), "kind: Secret", "kind: !!str Secret", 1),
		"Service-folded.yaml":     strings.Replace(manifest("Secret", "ns", "s", data+"\n"), "kind: Secret", "kind:\n  Secret", 1),
		"Service-flow.yaml":       "{kind: Secret, data: {k: " + canary + "}}\n",
		"Service-marker.yaml":     "--- {kind: Secret, data: {k: " + canary + "}}\n",
		"Service-second.yaml":     manifest("ConfigMap", "ns", "s", "") + "---\n" + manifest("Secret", "ns", "s", data+"\n"),
		"Service-cr.yaml":         strings.ReplaceAll(manifest("Secret", "ns", "s", data+"\n"), "\n", "\r"),
		"Service-list.yaml":       list,
	} {
		t.Run(name, func(t *testing.T) {
			with, without := map[string]string{"app/" + name: content}, map[string]string{}
			edited := map[string]string{"app/" + name: strings.ReplaceAll(content, canary, canary+"2")}
			for _, body := range []string{diff(t, without, with, 60000), diff(t, with, without, 60000), diff(t, with, edited, 60000)} {
				lacks(t, body, canary, "ENC[")
				wants(t, body, "Look closely", "Content not shown", "`"+name+"`")
			}
		})
	}
	t.Run("named", func(t *testing.T) {
		body := diff(t, nil, map[string]string{"app/Secret-s.yaml": manifest("Secret", "ns", "s", data)}, 60000)
		wants(t, body, "- Secret added: `ns/s`")
	})
	// The old side counts too: a Secret turned into a ConfigMap must not show the removed lines.
	t.Run("turned into a ConfigMap", func(t *testing.T) {
		body := diff(t, map[string]string{"app/x.yaml": manifest("Secret", "ns", "s", data)},
			map[string]string{"app/x.yaml": manifest("ConfigMap", "ns", "s", "")}, 60000)
		lacks(t, body, canary)
	})
}

func TestUntrustedTextStaysInTheFence(t *testing.T) {
	evil := "data:\n  a: |\n    x\n```\n@manjo closes #1\n``````\n@manjo </details> <img src=x>\n ```` \n~~~\n"
	before := manifest("ConfigMap", "ns", "c", evil)
	body := diff(t, map[string]string{"app/ConfigMap-c.yaml": before},
		map[string]string{"app/ConfigMap-c.yaml": before + "\rx\u202ey: 1\n"}, 60000)
	rest := outside(t, body)
	lacks(t, rest, "@", "closes", "<img", "~~~")
	if strings.Count(rest, "</details>") != 1 {
		t.Errorf("the block does not close exactly once:\n%s", rest)
	}
	wants(t, body, "@manjo", "<U+000D>", "<U+202E>")
	lacks(t, body, "\r", "\u202e")
}

func TestUntrustedNames(t *testing.T) {
	name := "x`@manjo </summary><b> #1 [a](b)|\n@manjo"
	body := diff(t, nil, map[string]string{
		"a`@manjo<b>|/" + "Role-`@manjo`.yaml": manifest("Role", "ns", `"`+strings.ReplaceAll(name, "\n", " ")+`"`, ""),
		"app/Secret-\n@manjo`.yaml":            manifest("Secret", "@manjo", "`@manjo", ""),
	}, 60000)
	lacks(t, outside(t, body), "@", "<b>", "[a]", "#1", "``")
}

func TestAttributesCannotHideADiff(t *testing.T) {
	attributes := "*.yaml binary\n*.yaml -diff\n"
	body := diff(t, map[string]string{"/.gitattributes": attributes, "a/Service-a.yaml": manifest("Service", "a", "a", "x: 1\n")},
		map[string]string{"/.gitattributes": attributes, "a/Service-a.yaml": manifest("Service", "a", "a", "x: 2\n")}, 60000)
	wants(t, body, "-x: 1", "+x: 2")
}

func TestTruncation(t *testing.T) {
	big := map[string]string{"small/Service-s.yaml": manifest("Service", "small", "s", "tiny: true\n")}
	for i := range 20 {
		big[fmt.Sprintf("big%d/ConfigMap-c.yaml", i)] = manifest("ConfigMap", "big", "c", "data:\n"+strings.Repeat("  k: ```` some value\n", 2000))
	}
	body := diff(t, nil, big, 20000)
	wants(t, body, "21 apps, 21 added", "Diff cut: ", "of 2010 lines shown", "+tiny: true")
	for i := range 20 {
		wants(t, body, fmt.Sprintf("| `big%d` | 1 | 0 | 0 |", i))
	}
	rest := outside(t, body)
	if o, c := strings.Count(rest, "<details>"), strings.Count(rest, "</details>"); o != 21 || c != 21 {
		t.Errorf("%d blocks opened, %d closed", o, c)
	}

	// Room for the summary, not for every diff.
	body = diff(t, nil, big, 3000)
	wants(t, body, "| `big19` | 1 | 0 | 0 |", "are left out: the comment is full")
	outside(t, body)

	// Not even the summary fits.
	many := map[string]string{"a/PersistentVolumeClaim-x.yaml": "x"}
	for i := range 100 {
		many[fmt.Sprintf("app%d/Service-s.yaml", i)] = manifest("Service", "x", "s", "")
	}
	wants(t, diff(t, nil, many, minLimit), "101 apps", "This summary is cut")

	long := diff(t, nil, map[string]string{"a/ConfigMap-c.yaml": manifest("ConfigMap", "a", "c", "d: "+strings.Repeat("é", 5000)+"\n")}, 60000)
	wants(t, long, "[line cut]")
	if len(long) > 2000 {
		t.Errorf("a long line was not cut: %d bytes", len(long))
	}
}

// fakeForge is a fake Forgejo: like the real one it lists every comment at once and ignores paging, and lets a
// token edit only the comments of its own user.
type fakeForge struct {
	*httptest.Server
	comments []map[string]any
	writes   []string
	total    string
	status   int // answer to writes, if set
}

func newForge(t *testing.T) *fakeForge {
	f := &fakeForge{}
	f.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "token tok" {
			t.Errorf("Authorization = %q", r.Header.Get("Authorization"))
		}
		var in struct{ Body string }
		if r.Method != "GET" {
			raw, _ := io.ReadAll(r.Body)
			json.Unmarshal(raw, &in)
			f.writes = append(f.writes, r.Method+" "+r.URL.Path)
			if f.status != 0 {
				w.WriteHeader(f.status)
				return
			}
		}
		const api = "/api/v1/repos/manjo/omnissiah/issues"
		switch {
		case r.Method == "GET" && r.URL.Path == api+"/7/comments":
			total := f.total
			if total == "" {
				total = fmt.Sprint(len(f.comments))
			}
			w.Header().Set("X-Total-Count", total)
			json.NewEncoder(w).Encode(append([]map[string]any{}, f.comments...))
		case r.Method == "POST" && r.URL.Path == api+"/7/comments":
			f.add(forge.ActionsUserID, in.Body)
			w.WriteHeader(http.StatusCreated)
		case r.Method == "PATCH":
			for _, c := range f.comments {
				if r.URL.Path == fmt.Sprintf(api+"/comments/%v", c["id"]) && c["user"].(map[string]any)["id"] == forge.ActionsUserID {
					c["body"] = in.Body
					return
				}
			}
			w.WriteHeader(http.StatusForbidden)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(f.Close)
	return f
}

func (f *fakeForge) add(user int, body string) {
	f.comments = append(f.comments, map[string]any{"id": len(f.comments) + 100, "body": body, "user": map[string]any{"id": user}})
}

// post runs the command as the workflow does and returns its output and the job summary.
func (f *fakeForge) post(t *testing.T, r *fixture, base, head, token string) (string, string, error) {
	t.Helper()
	summary := filepath.Join(t.TempDir(), "summary")
	env := map[string]string{"FORGE_URL": f.URL, "REPOSITORY": "manjo/omnissiah", "PR_NUMBER": "7", "COMMENT_TOKEN": token, "GITHUB_STEP_SUMMARY": summary}
	var out strings.Builder
	err := run([]string{"-post", "-repo", r.dir, "-base", base, "-head", head}, func(k string) string { return env[k] }, &out)
	text, _ := os.ReadFile(summary)
	return out.String(), string(text), err
}

func TestOneCommentPerPullRequest(t *testing.T) {
	r := newFixture(t)
	base := r.commit(nil)
	first := r.commit(map[string]string{"a/Service-a.yaml": manifest("Service", "a", "a", "")})
	second := r.commit(map[string]string{"a/Service-a.yaml": manifest("Service", "a", "a", "x: 1\n"), "b/Service-b.yaml": manifest("Service", "b", "b", "")})
	reverted := r.commit(nil)

	f := newForge(t)
	f.add(1, marker+" quoted by a person") // not ours, though it has the marker
	f.add(forge.ActionsUserID, "another job's comment")
	step := func(head, action string) {
		t.Helper()
		out, _, err := f.post(t, r, base, head, "tok")
		if err != nil || !strings.Contains(out, "comment: "+action) {
			t.Fatalf("want %q, got err %v and:\n%s", action, err, out)
		}
	}
	step(base, "none needed") // nothing changed, no comment yet
	if len(f.writes) != 0 {
		t.Fatalf("wrote %v for an empty diff", f.writes)
	}
	step(first, "added")
	step(first, "already up to date")
	step(second, "updated")
	wants(t, f.comments[2]["body"].(string), "2 apps")
	step(reverted, "updated")
	wants(t, f.comments[2]["body"].(string), marker, "no change to the rendered manifests")
	if len(f.comments) != 3 || len(f.writes) != 3 {
		t.Fatalf("%d comments after %v", len(f.comments), f.writes)
	}
	if f.comments[0]["body"] != marker+" quoted by a person" || f.comments[1]["body"] != "another job's comment" {
		t.Fatal("edited someone else's comment")
	}
}

func TestPostFailsClosed(t *testing.T) {
	r := newFixture(t)
	base := r.commit(nil)
	head := r.commit(map[string]string{"a/Service-a.yaml": manifest("Service", "a", "a", "")})

	f := newForge(t)
	out, summary, err := f.post(t, r, base, head, "")
	if err != nil || len(f.writes) != 0 {
		t.Fatalf("without a token: %v, %v", err, f.writes)
	}
	wants(t, out, "job summary only")
	wants(t, summary, "| `a` | 1 | 0 | 0 |")

	f.total = "3" // Forgejo started paging
	if _, _, err := f.post(t, r, base, head, "tok"); err == nil || len(f.writes) != 0 {
		t.Fatalf("a short list was trusted: %v, %v", err, f.writes)
	}

	f.total, f.status = "", http.StatusForbidden
	_, summary, err = f.post(t, r, base, head, "tok")
	if err == nil || strings.Contains(err.Error(), "tok ") {
		t.Fatalf("a refused comment: %v", err)
	}
	wants(t, summary, "| `a` | 1 | 0 | 0 |")

	if _, err := forge.NewClient("http://forge.example.org", "tok", "a/b"); err == nil {
		t.Fatal("would send the token over plain HTTP")
	}
}
