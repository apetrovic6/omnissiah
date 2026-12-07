package main

import (
	"bytes"
	"encoding/json"
	"maps"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
)

const testToken = "fake-token-for-tests"

// fakeForge is the slice of Forgejo 15's API the audit reads, paged the way Forgejo pages.
type fakeForge struct {
	t   *testing.T
	srv *httptest.Server

	users   map[string]User              // login -> account (IsAdmin = site admin)
	repos   []Repo                       // in listing order
	collabs map[string]map[string]string // repo -> login -> level
	orgs    map[string]bool              // owner logins that are organisations
	teams   map[string][]Team            // org -> teams
	members map[int64][]string           // team -> member logins
	trepos  map[int64][]string           // team -> repos (when not includes_all)

	maxItems     int            // Forgejo's MAX_RESPONSE_ITEMS: caps ?limit=
	noTotal      bool           // omit X-Total-Count
	badTotal     bool           // X-Total-Count one higher than the truth
	tokenUser    string         // whose token this is
	orgStatus    map[string]int // owner -> status for GET /orgs/<owner>
	permStatus   int            // non-zero: status for every permission lookup
	redirectUser bool           // GET /user answers 307 to /elsewhere
	elsewhere    int
}

func newFake(t *testing.T) *fakeForge {
	t.Helper()
	manjo := User{ID: 1, Login: "manjo", IsAdmin: true}
	f := &fakeForge{
		t: t,
		users: map[string]User{
			"manjo":        manjo,
			"hermes":       {ID: 2, Login: "hermes"},
			"renovate-bot": {ID: 3, Login: "renovate-bot"},
			"bob":          {ID: 4, Login: "bob"},
		},
		collabs:   map[string]map[string]string{},
		orgs:      map[string]bool{"artcraft": true},
		teams:     map[string][]Team{},
		members:   map[int64][]string{},
		trepos:    map[int64][]string{},
		maxItems:  50,
		tokenUser: "manjo",
		orgStatus: map[string]int{},
	}
	for _, full := range []string{
		"manjo/rust-app-template", "manjo/omnissiah", "artcraft/anicraft", "artcraft/cadcraft",
		"renovate-bot/rust-app-template",
	} {
		owner, _, _ := strings.Cut(full, "/")
		o := User{Login: owner}
		f.repos = append(f.repos, Repo{ID: int64(len(f.repos) + 1), FullName: full, Owner: &o})
	}
	// Today's forge: bots read-only on the template, one owners team per organisation.
	f.collabs["manjo/rust-app-template"] = map[string]string{"hermes": "read", "renovate-bot": "read"}
	f.teams["artcraft"] = []Team{{ID: 10, Name: "Owners", Permission: "owner", IncludesAllRepositories: true}}
	f.members[10] = []string{"manjo"}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/v1/user", f.user)
	mux.HandleFunc("GET /elsewhere", func(http.ResponseWriter, *http.Request) { f.elsewhere++ })
	mux.HandleFunc("GET /api/v1/admin/users", func(w http.ResponseWriter, r *http.Request) {
		var all []User
		for _, login := range []string{"bob", "hermes", "manjo", "renovate-bot"} {
			all = append(all, f.users[login])
		}
		page(f, w, r, all, false)
	})
	mux.HandleFunc("GET /api/v1/repos/search", func(w http.ResponseWriter, r *http.Request) { page(f, w, r, f.repos, true) })
	mux.HandleFunc("GET /api/v1/repos/{owner}/{repo}/collaborators", func(w http.ResponseWriter, r *http.Request) {
		full := r.PathValue("owner") + "/" + r.PathValue("repo")
		var rows []User
		for _, login := range slices.Sorted(maps.Keys(f.collabs[full])) {
			rows = append(rows, f.users[login])
		}
		page(f, w, r, rows, false)
	})
	mux.HandleFunc("GET /api/v1/repos/{owner}/{repo}/collaborators/{user}/permission", func(w http.ResponseWriter, r *http.Request) {
		if f.permStatus != 0 {
			w.WriteHeader(f.permStatus)
			return
		}
		level, ok := f.collabs[r.PathValue("owner")+"/"+r.PathValue("repo")][r.PathValue("user")]
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		writeJSON(w, map[string]any{"permission": level, "role_name": level, "user": f.users[r.PathValue("user")]})
	})
	mux.HandleFunc("GET /api/v1/orgs/{org}", func(w http.ResponseWriter, r *http.Request) {
		if st := f.orgStatus[r.PathValue("org")]; st != 0 {
			w.WriteHeader(st)
			return
		}
		if !f.orgs[r.PathValue("org")] {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		writeJSON(w, map[string]any{"id": 99, "username": r.PathValue("org")})
	})
	mux.HandleFunc("GET /api/v1/orgs/{org}/teams", func(w http.ResponseWriter, r *http.Request) {
		page(f, w, r, f.teams[r.PathValue("org")], false)
	})
	mux.HandleFunc("GET /api/v1/teams/{id}/members", func(w http.ResponseWriter, r *http.Request) {
		id, _ := strconv.ParseInt(r.PathValue("id"), 10, 64)
		var rows []User
		for _, login := range f.members[id] {
			rows = append(rows, f.users[login])
		}
		page(f, w, r, rows, false)
	})
	mux.HandleFunc("GET /api/v1/teams/{id}/repos", func(w http.ResponseWriter, r *http.Request) {
		id, _ := strconv.ParseInt(r.PathValue("id"), 10, 64)
		var rows []Repo
		for _, full := range f.trepos[id] {
			for _, repo := range f.repos {
				if repo.FullName == full {
					rows = append(rows, repo)
				}
			}
		}
		page(f, w, r, rows, false)
	})
	f.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			t.Errorf("audit sent %s %s: it must only read", r.Method, r.URL.Path)
		}
		if r.URL.Path != "/elsewhere" && r.Header.Get("Authorization") != "token "+testToken {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		mux.ServeHTTP(w, r)
	}))
	t.Cleanup(f.srv.Close)
	return f
}

func (f *fakeForge) user(w http.ResponseWriter, r *http.Request) {
	if f.redirectUser {
		http.Redirect(w, r, "/elsewhere", http.StatusTemporaryRedirect)
		return
	}
	writeJSON(w, f.users[f.tokenUser])
}

// page answers one page of rows the way Forgejo does: limit capped at MAX_RESPONSE_ITEMS, X-Total-Count set,
// and /repos/search's rows wrapped in {"ok":true,"data":[...]}.
func page[T any](f *fakeForge, w http.ResponseWriter, r *http.Request, rows []T, wrapped bool) {
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	if limit <= 0 || limit > f.maxItems {
		limit = f.maxItems
	}
	p, _ := strconv.Atoi(r.URL.Query().Get("page"))
	if p < 1 {
		p = 1
	}
	start := min((p-1)*limit, len(rows))
	end := min(start+limit, len(rows))
	out := rows[start:end]
	if out == nil {
		out = []T{}
	}
	if !f.noTotal {
		total := len(rows)
		if f.badTotal {
			total++
		}
		w.Header().Set("X-Total-Count", strconv.Itoa(total))
	}
	if wrapped {
		writeJSON(w, map[string]any{"ok": true, "data": out})
		return
	}
	writeJSON(w, out)
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(v)
}

// runAudit runs the program against f the way the systemd unit does.
func runAudit(t *testing.T, f *fakeForge, allow ...string) (int, string, string) {
	t.Helper()
	tokenFile := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(tokenFile, []byte(testToken+"\n"), 0o400); err != nil {
		t.Fatal(err)
	}
	args := []string{"-forge", f.srv.URL, "-token-file", tokenFile}
	for _, a := range allow {
		args = append(args, "-allow", a)
	}
	var stdout, stderr bytes.Buffer
	code := run(args, &stdout, &stderr)
	if strings.Contains(stdout.String()+stderr.String(), testToken) {
		t.Fatal("the token appeared in the output")
	}
	return code, stdout.String(), stderr.String()
}

func TestCleanForge(t *testing.T) {
	f := newFake(t)
	code, out, errOut := runAudit(t, f, "manjo")
	if code != 0 {
		t.Fatalf("exit %d, stdout %q, stderr %q", code, out, errOut)
	}
	want := "forge-collab-audit: clean: 5 repositories, 2 collaborator grants, 1 organisations, 1 teams\n"
	if out != want {
		t.Fatalf("stdout %q, want %q", out, want)
	}
}

func TestCollaboratorWriteIsReported(t *testing.T) {
	f := newFake(t)
	f.collabs["manjo/omnissiah"] = map[string]string{"bob": "write"}
	f.collabs["manjo/rust-app-template"]["hermes"] = "admin"
	code, out, _ := runAudit(t, f, "manjo")
	if code != 1 {
		t.Fatalf("exit %d, want 1; stdout %q", code, out)
	}
	for _, want := range []string{
		"UNEXPECTED WRITER manjo/omnissiah: bob has write (collaborator)\n",
		"UNEXPECTED WRITER manjo/rust-app-template: hermes has admin (collaborator)\n",
		"forge-collab-audit: 2 unexpected writer(s) across 5 repositories",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("stdout lacks %q:\n%s", want, out)
		}
	}
}

func TestTeamUnitWriteCoversAllOrgRepos(t *testing.T) {
	f := newFake(t)
	// A team made the modern way: permission "none", the access in units_map.
	f.teams["artcraft"] = append(f.teams["artcraft"], Team{
		ID: 11, Name: "devs", Permission: "none", IncludesAllRepositories: true,
		UnitsMap: map[string]string{"repo.code": "write", "repo.issues": "read", "repo.actions": "write"},
	})
	f.members[11] = []string{"bob"}
	code, out, _ := runAudit(t, f, "manjo")
	if code != 1 {
		t.Fatalf("exit %d, want 1; stdout %q", code, out)
	}
	for _, repo := range []string{"artcraft/anicraft", "artcraft/cadcraft"} {
		want := "UNEXPECTED WRITER " + repo + ": bob has units repo.actions=write,repo.code=write (team artcraft/devs)\n"
		if !strings.Contains(out, want) {
			t.Errorf("stdout lacks %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, "manjo/") {
		t.Errorf("an artcraft team was reported on another owner's repository:\n%s", out)
	}
}

func TestTeamWithChosenReposAndReadTeams(t *testing.T) {
	f := newFake(t)
	f.teams["artcraft"] = append(f.teams["artcraft"],
		Team{ID: 12, Name: "cad", Permission: "write"},
		Team{ID: 13, Name: "readers", Permission: "read", IncludesAllRepositories: true,
			UnitsMap: map[string]string{"repo.code": "read"}},
	)
	f.members[12] = []string{"bob"}
	f.trepos[12] = []string{"artcraft/cadcraft"}
	f.members[13] = []string{"hermes"}
	code, out, _ := runAudit(t, f, "manjo")
	if code != 1 {
		t.Fatalf("exit %d, want 1; stdout %q", code, out)
	}
	if !strings.Contains(out, "UNEXPECTED WRITER artcraft/cadcraft: bob has write (team artcraft/cad)\n") {
		t.Errorf("missing the cad team finding:\n%s", out)
	}
	if strings.Contains(out, "anicraft") || strings.Contains(out, "hermes") {
		t.Errorf("reported a repository outside the team, or a read-only team:\n%s", out)
	}
}

func TestAllowList(t *testing.T) {
	f := newFake(t)
	f.collabs["manjo/omnissiah"] = map[string]string{"bob": "write"}
	f.collabs["manjo/rust-app-template"]["hermes"] = "write"
	// bob is expected on omnissiah only; hermes nowhere.
	code, out, _ := runAudit(t, f, "manjo", "manjo/omnissiah:BOB")
	if code != 1 || strings.Contains(out, "bob") ||
		!strings.Contains(out, "UNEXPECTED WRITER manjo/rust-app-template: hermes has write (collaborator)") {
		t.Fatalf("exit %d, stdout:\n%s", code, out)
	}
	code, out, _ = runAudit(t, f, "manjo", "manjo/omnissiah:bob", "hermes")
	if code != 0 {
		t.Fatalf("everything allowed, still exit %d:\n%s", code, out)
	}
}

func TestOwnerIsNeverAFinding(t *testing.T) {
	f := newFake(t)
	// renovate-bot owns its fork; owning your own repository is not a grant. Without -allow manjo, manjo
	// shows up only as a site admin and as the artcraft owners team, never on its own repositories.
	code, out, _ := runAudit(t, f)
	if code != 1 {
		t.Fatalf("exit %d, want 1; stdout %q", code, out)
	}
	if strings.Contains(out, "renovate-bot") || strings.Contains(out, "manjo/") {
		t.Errorf("an owner was reported on its own repository:\n%s", out)
	}
	for _, want := range []string{
		"UNEXPECTED WRITER manjo is a site administrator",
		"UNEXPECTED WRITER artcraft/anicraft: manjo has owner (team artcraft/Owners)",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("stdout lacks %q:\n%s", want, out)
		}
	}
}

func TestExtraSiteAdminIsReported(t *testing.T) {
	f := newFake(t)
	bob := f.users["bob"]
	bob.IsAdmin = true
	f.users["bob"] = bob
	code, out, _ := runAudit(t, f, "manjo")
	if code != 1 || !strings.Contains(out, "UNEXPECTED WRITER bob is a site administrator (admin on every repository)\n") {
		t.Fatalf("exit %d, stdout:\n%s", code, out)
	}
}

func TestPagingBelowLimit(t *testing.T) {
	f := newFake(t)
	f.maxItems = 2 // the server caps ?limit=50 to 2: short pages are not the end
	f.collabs["manjo/omnissiah"] = map[string]string{"bob": "read", "hermes": "read", "renovate-bot": "write"}
	code, out, _ := runAudit(t, f, "manjo")
	if code != 1 || !strings.Contains(out, "renovate-bot has write") ||
		!strings.Contains(out, "across 5 repositories, 5 collaborator grants") {
		t.Fatalf("exit %d, stdout:\n%s", code, out)
	}
	f.noTotal = true
	code, out, _ = runAudit(t, f, "manjo")
	if code != 1 || !strings.Contains(out, "across 5 repositories, 5 collaborator grants") {
		t.Fatalf("without X-Total-Count: exit %d, stdout:\n%s", code, out)
	}
}

// Every way the audit could see less than the whole forge must fail, not report clean.
func TestFailuresAreNotClean(t *testing.T) {
	cases := map[string]struct {
		setup func(*fakeForge)
		want  string
	}{
		"token of a non-admin": {func(f *fakeForge) { f.tokenUser = "hermes" }, "hermes is not a site administrator"},
		"total off by one":     {func(f *fakeForge) { f.badTotal = true }, "fewer rows than X-Total-Count"},
		"no read:organization": {func(f *fakeForge) { f.orgStatus["artcraft"] = http.StatusForbidden }, "/orgs/artcraft: HTTP 403"},
		"permission lookup":    {func(f *fakeForge) { f.permStatus = http.StatusInternalServerError }, "/permission: HTTP 500"},
		"redirect":             {func(f *fakeForge) { f.redirectUser = true }, "GET /user: HTTP 307"},
		"no repositories":      {func(f *fakeForge) { f.repos = nil }, "listed no repositories"},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			f := newFake(t)
			tc.setup(f)
			code, out, errOut := runAudit(t, f, "manjo")
			if code != 1 || strings.Contains(out, "clean") || !strings.Contains(errOut, tc.want) {
				t.Fatalf("exit %d, stdout %q, stderr %q (want %q)", code, out, errOut, tc.want)
			}
			if f.elsewhere != 0 {
				t.Fatal("the client followed a redirect")
			}
		})
	}
}

func TestWrongToken(t *testing.T) {
	f := newFake(t)
	tokenFile := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(tokenFile, []byte("not-the-token"), 0o400); err != nil {
		t.Fatal(err)
	}
	var stdout, stderr bytes.Buffer
	if code := run([]string{"-forge", f.srv.URL, "-token-file", tokenFile}, &stdout, &stderr); code != 1 ||
		!strings.Contains(stderr.String(), "GET /user: HTTP 401") || strings.Contains(stderr.String(), "not-the-token") {
		t.Fatalf("exit %d, stdout %q, stderr %q", code, stdout.String(), stderr.String())
	}
}

func TestUsage(t *testing.T) {
	var stdout, stderr bytes.Buffer
	for _, args := range [][]string{
		{},
		{"-forge", "https://forge.example", "-token-file", "/x", "extra"},
		{"-forge", "https://forge.example", "-token-file", "/x", "-allow", "bad login"},
		{"-forge", "https://forge.example", "-token-file", "/x", "-allow", "no-slash:bob"},
	} {
		if code := run(args, &stdout, &stderr); code != 2 {
			t.Errorf("%q: exit %d, want 2", args, code)
		}
	}
}

func TestClientRefusesClearTextOffHost(t *testing.T) {
	for _, base := range []string{"http://forge.example", "http://192.168.1.105:9000", "https://forge.example/sub", "ftp://x"} {
		if _, err := newClient(base, "t"); err == nil {
			t.Errorf("%s accepted", base)
		}
	}
	for _, base := range []string{"https://forge.example", "http://127.0.0.1:9000", "http://[::1]:9000"} {
		if _, err := newClient(base, "t"); err != nil {
			t.Errorf("%s refused: %v", base, err)
		}
	}
}
