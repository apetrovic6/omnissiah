package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"manifest-diff/internal/forge"
)

const (
	baseRev = "1111111111111111111111111111111111111111"
	headRev = "2222222222222222222222222222222222222222"
)

func storePath(name string) string { return fmt.Sprintf("/nix/store/%s-%s", strings.Repeat("a", 32), name) }

func system(names ...string) closure {
	c := closure{}
	for _, name := range names {
		c[storePath(name)] = 1 << 20
	}
	return c
}

func TestCompare(t *testing.T) {
	before := system("nixos-system-luna-27.05.1", "linux-6.18.68", "linux-6.18.68-modules", "postgresql-17.6", "postgresql-17.6-lib",
		"python3-3.13.1", "python3-3.14.0", "gone-1.0", "unit-foo.service", "same-1", "source-han-sans-2.0")
	after := system("nixos-system-luna-27.05.2", "linux-6.18.71", "linux-6.18.71-modules", "postgresql-17.7", "postgresql-17.7-lib",
		"python3-3.14.0", "new-tool-0.1", "unit-bar.service", "same-1", "same-1-man", "source-han-sans-2.0")
	got := compare(before, after)
	slices.SortFunc(got, func(a, b change) int { return strings.Compare(a.Name, b.Name) })
	want := []change{
		{"gone", "1.0", ""},
		{"linux", "6.18.68, 6.18.68-modules", "6.18.71, 6.18.71-modules"},
		{"new-tool", "", "0.1"},
		{"postgresql", "17.6", "17.7"},
		{"python3", "3.13.1, 3.14.0", "3.14.0"},
	}
	if !slices.Equal(got, want) {
		t.Fatalf("got  %v\nwant %v", got, want)
	}
}

func TestParseClosureRefusesHoles(t *testing.T) {
	top := storePath("nixos-system-luna-1")
	for name, raw := range map[string]string{
		"missing path": `{"` + top + `":{"narSize":1},"` + storePath("x-1") + `":null}`,
		"no top":       `{"` + storePath("x-1") + `":{"narSize":1}}`,
		"not JSON":     `oops`,
	} {
		if _, err := parseClosure([]byte(raw), top); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestRenderGroupsMachines(t *testing.T) {
	kernel := change{"linux", "6.18.68", "6.18.71"}
	text := render([]result{
		{Machine: "luna", Changes: []change{kernel, {"only-luna", "", "1"}}, Before: 1 << 30, After: 1<<30 + 5<<20},
		{Machine: "sol", Changes: []change{kernel}, Before: 1 << 30, After: 1 << 30},
		{Machine: "ryza", Problem: "the new system is not in the cache"},
	}, 60000)
	for _, want := range []string{
		marker + "\n", "| luna | 1 | 1 | 0 | 1.0 GiB (+5 MiB) |", "| ryza | not compared: the new system is not in the cache | | | |",
		"| `linux` | `6.18.68` | `6.18.71` | all |", "| `only-luna` | – | `1` | luna |", "<summary>Updated: 1</summary>",
	} {
		if !strings.Contains(text, want) {
			t.Errorf("lacks %q:\n%s", want, text)
		}
	}
	if strings.Contains(text, "Removed:") {
		t.Error("an empty group is shown")
	}
}

func TestRenderStaysUnderTheLimit(t *testing.T) {
	var changes []change
	for i := range 3000 {
		n := fmt.Sprint(i)
		changes = append(changes, change{"updated" + n, "1", "2"}, change{"added" + n, "", "1"}, change{"removed" + n, "1", ""})
	}
	for _, limit := range []int{minLimit, 10000, 60000} {
		text := render([]result{{Machine: "luna", Changes: changes}}, limit)
		if len(text) > limit {
			t.Errorf("%d bytes, the limit is %d", len(text), limit)
		}
		if !strings.Contains(text, "is cut") || !strings.HasSuffix(text, footer) || strings.Count(text, "<details>") != strings.Count(text, "</details>") {
			t.Errorf("limit %d: badly cut:\n%s", limit, text[len(text)-600:])
		}
	}
}

// fakeNix knows two commits and the machines luna (needs the real store), ryza (not in the cache) and mars
// (doesn't evaluate).
func fakeNix(args ...string) ([]byte, error) {
	line := strings.Join(args, " ")
	version := "1"
	if strings.Contains(line, headRev) {
		version = "2"
	}
	switch {
	case strings.Contains(line, "builtins.attrNames"):
		return []byte(`["luna","mars","ryza"]`), nil
	case strings.Contains(line, "x86_64-linux.mars."):
		return nil, errors.New("SECRET evaluation message")
	case strings.Contains(line, "x86_64-linux.ryza."):
		return []byte(storePath("nixos-system-ryza-" + version)), nil
	case strings.Contains(line, "x86_64-linux.luna.") && strings.Contains(line, "dummy://"):
		return nil, errors.New("this store can't build")
	case strings.Contains(line, "x86_64-linux.luna."):
		return []byte(storePath("nixos-system-luna-" + version)), nil
	case args[0] == "path-info" && strings.Contains(line, "nixos-system-luna"):
		top := args[len(args)-1]
		return json.Marshal(map[string]any{top: map[string]int{"narSize": 1}, storePath("tool-" + top[len(top)-1:]): map[string]int{"narSize": 2}})
	case args[0] == "path-info":
		return nil, errors.New("no such path")
	}
	return nil, errors.New("unexpected: " + line)
}

func noEnv(string) string { return "" }

func TestRun(t *testing.T) {
	var out, log strings.Builder
	err := run([]string{"-base", baseRev, "-head", headRev, "-machines", `["treefmt","ryza","mars","luna","luna"]`}, noEnv, fakeNix, &out, &log)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"| luna | 1 | 0 | 0 |", "| `tool` | `1` | `2` | luna |", "| mars | not compared", "| ryza | not compared"} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("lacks %q:\n%s", want, out.String())
		}
	}
	if strings.Contains(out.String(), "treefmt") || strings.Contains(out.String(), "SECRET") || !strings.Contains(log.String(), "SECRET") {
		t.Errorf("a check or an error message reached the summary:\n%s", out.String())
	}

	for name, args := range map[string][]string{
		"no machine":   {"-base", baseRev, "-head", headRev, "-machines", `["treefmt"]`},
		"short commit": {"-base", "1111", "-head", headRev, "-machines", `["luna"]`},
		"branch":       {"-base", baseRev, "-head", "master", "-machines", `["luna"]`},
	} {
		if err := run(args, noEnv, fakeNix, io.Discard, io.Discard); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestPost(t *testing.T) {
	const api = "/api/v1/repos/manjo/omnissiah"
	head, comments := headRev, []map[string]any{}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "token tok" {
			t.Errorf("Authorization = %q", r.Header.Get("Authorization"))
		}
		switch r.Method + " " + r.URL.Path {
		case "GET " + api + "/pulls":
			rows := []map[string]any{}
			if r.URL.Query().Get("page") == "2" {
				rows = append(rows, map[string]any{"number": 9, "head": map[string]string{"sha": head}})
			} else if r.URL.Query().Get("page") == "1" {
				rows = append(rows, map[string]any{"number": 3, "head": map[string]string{"sha": baseRev}})
			}
			json.NewEncoder(w).Encode(rows)
		case "GET " + api + "/issues/9/comments":
			json.NewEncoder(w).Encode(comments)
		case "POST " + api + "/issues/9/comments":
			var in struct{ Body string }
			json.NewDecoder(r.Body).Decode(&in)
			comments = append(comments, map[string]any{"id": 1, "body": in.Body, "user": map[string]int{"id": forge.ActionsUserID}})
			w.WriteHeader(http.StatusCreated)
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer server.Close()
	file := filepath.Join(t.TempDir(), "summary.md")
	os.WriteFile(file, []byte(marker+"\nhello"), 0o644)
	env := map[string]string{"FORGE_URL": server.URL, "REPOSITORY": "manjo/omnissiah", "COMMENT_TOKEN": "tok"}
	post := func() (string, error) {
		var out strings.Builder
		// No nix here: the step that holds the token must not evaluate anything.
		err := run([]string{"-post", file, "-head", headRev}, func(k string) string { return env[k] }, nil, &out, io.Discard)
		return out.String(), err
	}
	for _, want := range []string{"comment on #9: added", "comment on #9: already up to date"} {
		if out, err := post(); err != nil || !strings.Contains(out, want) {
			t.Fatalf("want %q, got %v: %s", want, err, out)
		}
	}
	head = baseRev // replaced by a newer push, or merged
	if out, err := post(); err != nil || !strings.Contains(out, "nothing to comment on") {
		t.Fatalf("%v: %s", err, out)
	}
	os.WriteFile(file, []byte("something else"), 0o644)
	if _, err := post(); err == nil {
		t.Fatal("posted a file that isn't a summary")
	}
}
