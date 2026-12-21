package main

import (
	"bytes"
	"crypto/sha1"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
)

const (
	testToken    = "fake-token-for-tests"
	upstreamName = "manjo/rust-app-template"
	forkName     = "renovate-bot/rust-app-template"
)

var (
	manjo = User{ID: 42, Login: "manjo"}
	bot   = User{ID: 91, Login: "renovate-bot"}
	other = User{ID: 77, Login: "hermes"}
)

type fakeRepo struct {
	repo     Repo
	pulls    []*PR
	branches map[string]bool
	comments map[int64][]Comment // pull request number -> its comments
}

// fakeForge is the slice of Forgejo 15's API the mirror uses, with Forgejo's permission rules for it: only
// the repository owner edits a repository or syncs a fork, and only the poster or the owner edits a PR.
type fakeForge struct {
	t      *testing.T
	mu     sync.Mutex
	srv    *httptest.Server
	repos  map[string]*fakeRepo
	writes []string
	next   int64

	ignorePoster   bool           // the server ignores ?poster=, so only the client's own checks remain
	posterDropsAll bool           // a broken ?poster= filter that returns nothing
	maxItems       int            // Forgejo's MAX_RESPONSE_ITEMS: caps ?limit=
	noTotal        bool           // omit X-Total-Count
	badTotal       bool           // X-Total-Count one higher than the truth
	branchFail     map[string]int // branch name -> status for GET branches/<name>
	redirectUser   bool           // GET /user answers 307 to /elsewhere
	elsewhereHits  int
	forkCommit     string
	baseCommit     string
	diverged       bool
	commentsFail   int // status for GET issues/<n>/comments
	commentsHidden int // comments X-Total-Count counts but the response leaves out (a paging Forgejo)
	commentLists   int // GET issues/<n>/comments calls
}

func newFake(t *testing.T) *fakeForge {
	t.Helper()
	up := &Repo{ID: 9, FullName: upstreamName, Owner: &manjo, DefaultBranch: "master", HasActions: true, HasIssues: true, HasPulls: true}
	f := &fakeForge{
		t: t,
		repos: map[string]*fakeRepo{
			upstreamName: {repo: *up, branches: map[string]bool{"master": true, "renovate/manjo-own": true}},
			forkName: {repo: Repo{
				ID: 50, FullName: forkName, Owner: &bot, Fork: true, Parent: up, DefaultBranch: "master",
				HasActions: true, HasWiki: true, HasProjects: true, HasPackages: true, HasReleases: true, HasIssues: true, HasPulls: true,
			}, branches: map[string]bool{"master": true}},
		},
		next:       100,
		maxItems:   50,
		branchFail: map[string]int{},
		forkCommit: "aaaa",
		baseCommit: "aaaa",
	}
	f.srv = httptest.NewServer(http.HandlerFunc(f.serve))
	t.Cleanup(f.srv.Close)
	return f
}

func (f *fakeForge) mirror(t *testing.T) (*Mirror, *bytes.Buffer) {
	t.Helper()
	api, err := newClient(f.srv.URL, testToken)
	if err != nil {
		t.Fatal(err)
	}
	logs := &bytes.Buffer{}
	return &Mirror{API: api, Cfg: Config{Fork: forkName, Upstream: upstreamName, Base: "master", Prefix: "renovate/"}, Log: logs}, logs
}

// sha is a stable 40-hex commit ID for a name.
func sha(name string) string { return fmt.Sprintf("%x", sha1.Sum([]byte(name))) }

func branchOf(repo *Repo, ref string) *Branch {
	return &Branch{Ref: ref, Sha: sha(ref), Repo: repo}
}

// forkPR adds an open Renovate PR (and its branch) in the fork.
func (f *fakeForge) forkPR(branch, title, body string) *PR {
	fork := f.repos[forkName]
	fork.branches[branch] = true
	f.next++
	pr := &PR{Number: f.next, Title: title, Body: body, State: "open", User: &bot,
		HTMLURL: fmt.Sprintf("https://forge.example/%s/pulls/%d", forkName, f.next),
		Head:    branchOf(&fork.repo, branch), Base: branchOf(&fork.repo, "master")}
	fork.pulls = append(fork.pulls, pr)
	return pr
}

// upstreamPR adds a PR upstream with any author, head repository and base.
func (f *fakeForge) upstreamPR(poster User, headRepo, branch, base, title, state string, merged bool) *PR {
	f.next++
	pr := &PR{Number: f.next, Title: title, Body: "b", State: state, Merged: merged, User: &poster,
		Head: branchOf(&f.repos[headRepo].repo, branch), Base: branchOf(&f.repos[upstreamName].repo, base)}
	f.repos[upstreamName].pulls = append(f.repos[upstreamName].pulls, pr)
	return pr
}

func (f *fakeForge) find(repo string, n int64) *PR {
	for _, pr := range f.repos[repo].pulls {
		if pr.Number == n {
			return pr
		}
	}
	return nil
}

func (f *fakeForge) reply(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	if v != nil {
		_ = json.NewEncoder(w).Encode(v)
	}
}

func (f *fakeForge) serve(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if r.Header.Get("Authorization") != "token "+testToken {
		f.reply(w, 401, nil)
		return
	}
	if r.URL.Path == "/elsewhere" {
		f.elsewhereHits++
		f.reply(w, 200, bot)
		return
	}
	path := strings.TrimPrefix(r.URL.Path, "/api/v1")
	if r.Method != "GET" {
		f.writes = append(f.writes, r.Method+" "+path)
	}
	var body map[string]any
	if r.Body != nil {
		raw, _ := io.ReadAll(r.Body)
		if len(raw) > 0 {
			if err := json.Unmarshal(raw, &body); err != nil {
				f.reply(w, 422, nil)
				return
			}
		}
	}
	if path == "/user" && r.Method == "GET" {
		if f.redirectUser {
			http.Redirect(w, r, "/elsewhere", http.StatusTemporaryRedirect)
			return
		}
		f.reply(w, 200, bot)
		return
	}
	parts := strings.SplitN(strings.TrimPrefix(path, "/repos/"), "/", 3)
	if !strings.HasPrefix(path, "/repos/") || len(parts) < 2 {
		f.reply(w, 404, nil)
		return
	}
	full := parts[0] + "/" + parts[1]
	repo := f.repos[full]
	if repo == nil {
		f.reply(w, 404, nil)
		return
	}
	rest := ""
	if len(parts) == 3 {
		rest = parts[2]
	}
	isOwner := repo.repo.Owner.ID == bot.ID
	switch {
	case rest == "" && r.Method == "GET":
		f.reply(w, 200, repo.repo)
	case rest == "" && r.Method == "PATCH":
		if !isOwner {
			f.reply(w, 403, nil)
			return
		}
		set := func(key string, dst *bool) {
			if v, ok := body[key].(bool); ok {
				*dst = v
			}
		}
		set("has_actions", &repo.repo.HasActions)
		set("has_wiki", &repo.repo.HasWiki)
		set("has_projects", &repo.repo.HasProjects)
		set("has_packages", &repo.repo.HasPackages)
		set("has_releases", &repo.repo.HasReleases)
		set("has_issues", &repo.repo.HasIssues)
		set("has_pull_requests", &repo.repo.HasPulls)
		f.reply(w, 200, repo.repo)
	case rest == "sync_fork" && r.Method == "GET":
		f.reply(w, 200, SyncForkInfo{Allowed: !f.diverged && f.forkCommit != f.baseCommit, ForkCommit: f.forkCommit, BaseCommit: f.baseCommit})
	case rest == "sync_fork" && r.Method == "POST":
		if !isOwner || !repo.repo.Fork {
			f.reply(w, 403, nil)
			return
		}
		if f.diverged || f.forkCommit == f.baseCommit {
			f.reply(w, 400, nil)
			return
		}
		f.forkCommit = f.baseCommit
		f.reply(w, 204, nil)
	case strings.HasPrefix(rest, "branches/") && r.Method == "GET":
		if status := f.branchFail[strings.TrimPrefix(rest, "branches/")]; status != 0 {
			f.reply(w, status, nil)
		} else if repo.branches[strings.TrimPrefix(rest, "branches/")] {
			f.reply(w, 200, map[string]any{"name": strings.TrimPrefix(rest, "branches/")})
		} else {
			f.reply(w, 404, nil)
		}
	case strings.HasPrefix(rest, "issues/") && strings.HasSuffix(rest, "/comments") && r.Method == "GET":
		if f.commentsFail != 0 {
			f.reply(w, f.commentsFail, nil)
			return
		}
		// Like Forgejo 15's ListIssueComments: no paging, page and limit ignored, every comment each time.
		n, _ := strconv.ParseInt(strings.TrimSuffix(strings.TrimPrefix(rest, "issues/"), "/comments"), 10, 64)
		f.commentLists++
		rows := append([]Comment{}, repo.comments[n]...)
		total := len(rows) + f.commentsHidden
		w.Header().Set("X-Total-Count", strconv.Itoa(total))
		f.reply(w, 200, rows)
	case rest == "pulls" && r.Method == "GET":
		q := r.URL.Query()
		page, _ := strconv.Atoi(q.Get("page"))
		limit, _ := strconv.Atoi(q.Get("limit"))
		if limit <= 0 || limit > f.maxItems {
			limit = f.maxItems
		}
		var rows []PR
		for _, pr := range repo.pulls {
			if st := q.Get("state"); st != "all" && pr.State != st {
				continue
			}
			if p := q.Get("poster"); p != "" && (f.posterDropsAll || !f.ignorePoster && pr.User.Login != p) {
				continue
			}
			rows = append(rows, *pr)
		}
		lo, hi := (page-1)*limit, page*limit
		if lo > len(rows) {
			lo = len(rows)
		}
		if hi > len(rows) {
			hi = len(rows)
		}
		if !f.noTotal {
			total := len(rows)
			if f.badTotal {
				total++
			}
			w.Header().Set("X-Total-Count", strconv.Itoa(total))
		}
		f.reply(w, 200, rows[lo:hi])
	case rest == "pulls" && r.Method == "POST":
		owner, branch, ok := strings.Cut(fmt.Sprint(body["head"]), ":")
		headRepo := f.repos[owner+"/"+parts[1]]
		if !ok || headRepo == nil || !headRepo.branches[branch] {
			f.reply(w, 422, nil)
			return
		}
		for _, pr := range repo.pulls {
			if pr.State == "open" && pr.Head.Repo.FullName == headRepo.repo.FullName && pr.Head.Ref == branch && pr.Base.Ref == fmt.Sprint(body["base"]) {
				f.reply(w, 409, nil)
				return
			}
		}
		f.next++
		pr := &PR{Number: f.next, Title: fmt.Sprint(body["title"]), Body: fmt.Sprint(body["body"]), State: "open", User: &bot,
			Head: branchOf(&headRepo.repo, branch), Base: branchOf(&repo.repo, fmt.Sprint(body["base"]))}
		repo.pulls = append(repo.pulls, pr)
		f.reply(w, 201, pr)
	case strings.HasPrefix(rest, "pulls/") && r.Method == "PATCH":
		n, _ := strconv.ParseInt(strings.TrimPrefix(rest, "pulls/"), 10, 64)
		pr := f.find(full, n)
		if pr == nil {
			f.reply(w, 404, nil)
			return
		}
		if pr.User.ID != bot.ID && !isOwner {
			f.reply(w, 403, nil)
			return
		}
		if v, ok := body["title"].(string); ok {
			pr.Title = v
		}
		if v, ok := body["body"].(string); ok {
			pr.Body = v
		}
		if v, ok := body["state"].(string); ok {
			pr.State = v
		}
		f.reply(w, 201, pr)
	default:
		f.reply(w, 404, nil)
	}
}

func (f *fakeForge) takeWrites() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	w := f.writes
	f.writes = nil
	return w
}

// assertWritesOnly checks every write against what the mirror may do: edit its fork and fork PRs, sync the
// fork, open upstream PRs, and edit the upstream PRs it owns. Nothing else upstream.
func (f *fakeForge) assertWritesOnly(t *testing.T, writes []string) {
	t.Helper()
	for _, w := range writes {
		method, path, _ := strings.Cut(w, " ")
		switch {
		case method == "PATCH" && path == "/repos/"+forkName:
		case method == "POST" && path == "/repos/"+forkName+"/sync_fork":
		case method == "PATCH" && strings.HasPrefix(path, "/repos/"+forkName+"/pulls/"):
		case method == "POST" && path == "/repos/"+upstreamName+"/pulls":
		case method == "PATCH" && strings.HasPrefix(path, "/repos/"+upstreamName+"/pulls/"):
			n, _ := strconv.ParseInt(strings.TrimPrefix(path, "/repos/"+upstreamName+"/pulls/"), 10, 64)
			pr := f.find(upstreamName, n)
			if pr == nil || pr.User.ID != bot.ID || pr.Head.Repo.FullName != forkName || !strings.HasPrefix(pr.Head.Ref, "renovate/") || pr.Base.Ref != "master" {
				t.Fatalf("edited an upstream pull request that isn't the mirror's: %s", w)
			}
		default:
			t.Fatalf("unexpected write: %s", w)
		}
	}
}

func openUpstream(f *fakeForge) []*PR {
	var out []*PR
	for _, pr := range f.repos[upstreamName].pulls {
		if pr.State == "open" && pr.User.ID == bot.ID {
			out = append(out, pr)
		}
	}
	return out
}

func mustRun(t *testing.T, m *Mirror, step func() error) {
	t.Helper()
	if err := step(); err != nil {
		t.Fatalf("%v", err)
	}
}

func TestMirror_opens_an_upstream_PR_for_each_fork_PR_and_is_idempotent(t *testing.T) {
	f := newFake(t)
	a := f.forkPR("renovate/cargo-non-breaking", "chore(deps): update cargo non-breaking", "Body A")
	f.forkPR("renovate/toml-1.x", "fix(deps): update rust crate toml to v1", "Body B")
	m, logs := f.mirror(t)
	mustRun(t, m, m.Mirror)

	ups := openUpstream(f)
	if len(ups) != 2 {
		t.Fatalf("want 2 upstream PRs, got %d", len(ups))
	}
	first := ups[0]
	if first.Head.Repo.FullName != forkName || first.Head.Ref != a.Head.Ref || first.Base.Ref != "master" || first.Title != a.Title {
		t.Fatalf("unexpected upstream PR %+v", first)
	}
	if !strings.HasSuffix(first.Body, "\n\nBody A") || !strings.Contains(first.Body, a.HTMLURL) {
		t.Fatalf("body = %q", first.Body)
	}
	f.assertWritesOnly(t, f.takeWrites())
	if !strings.Contains(logs.String(), "opened "+upstreamName+"#") {
		t.Fatalf("logs = %s", logs)
	}

	mustRun(t, m, m.Mirror)
	if w := f.takeWrites(); len(w) != 0 {
		t.Fatalf("second run wrote %v", w)
	}
	if len(openUpstream(f)) != 2 {
		t.Fatal("second run changed the upstream PRs")
	}
}

func TestMirror_follows_title_and_body(t *testing.T) {
	f := newFake(t)
	a := f.forkPR("renovate/tokio-1.x", "update tokio to v1.49", "old")
	m, _ := f.mirror(t)
	mustRun(t, m, m.Mirror)
	f.takeWrites()

	a.Title, a.Body = "update tokio to v1.50", "new"
	mustRun(t, m, m.Mirror)
	w := f.takeWrites()
	f.assertWritesOnly(t, w)
	up := openUpstream(f)
	if len(up) != 1 || up[0].Title != "update tokio to v1.50" || !strings.HasSuffix(up[0].Body, "\n\nnew") || len(w) != 1 {
		t.Fatalf("upstream = %+v, writes %v", up, w)
	}
}

func TestMirror_closes_upstream_when_the_fork_PR_or_branch_is_gone(t *testing.T) {
	for _, gone := range []string{"closed", "merged", "branch deleted"} {
		t.Run(gone, func(t *testing.T) {
			f := newFake(t)
			a := f.forkPR("renovate/sha2-0.x", "update sha2", "x")
			keep := f.forkPR("renovate/rand", "update rand", "y")
			m, logs := f.mirror(t)
			mustRun(t, m, m.Mirror)
			f.takeWrites()

			switch gone {
			case "closed":
				a.State = "closed"
			case "merged":
				a.State, a.Merged = "closed", true
				delete(f.repos[forkName].branches, a.Head.Ref)
			case "branch deleted":
				delete(f.repos[forkName].branches, a.Head.Ref)
			}
			mustRun(t, m, m.Mirror)
			w := f.takeWrites()
			f.assertWritesOnly(t, w)
			up := openUpstream(f)
			if len(up) != 1 || up[0].Head.Ref != keep.Head.Ref || len(w) != 1 {
				t.Fatalf("open upstream = %v, writes %v", up, w)
			}
			if !strings.Contains(logs.String(), "is gone") {
				t.Fatalf("logs = %s", logs)
			}
		})
	}
}

func TestMirror_upstream_close_declines_the_update_in_the_fork(t *testing.T) {
	f := newFake(t)
	a := f.forkPR("renovate/argon2-0.x", "update argon2 to v0.6", "x")
	m, _ := f.mirror(t)
	mustRun(t, m, m.Mirror)
	f.takeWrites()

	up := openUpstream(f)[0]
	up.State = "closed" // manjo closes it without merging
	mustRun(t, m, m.Mirror)
	w := f.takeWrites()
	f.assertWritesOnly(t, w)
	if a.State != "closed" || len(w) != 1 || w[0] != fmt.Sprintf("PATCH /repos/%s/pulls/%d", forkName, a.Number) {
		t.Fatalf("fork PR state %s, writes %v", a.State, w)
	}
	if len(openUpstream(f)) != 0 {
		t.Fatal("reopened upstream")
	}
}

func TestMirror_merged_upstream_then_the_same_fork_PR_moves_on(t *testing.T) {
	f := newFake(t)
	a := f.forkPR("renovate/base64-0.x", "update base64 to v0.23", "x")
	m, _ := f.mirror(t)
	mustRun(t, m, m.Mirror)
	f.takeWrites()

	// Merged upstream; the fork PR stays open, at the merged head, until Renovate sees the change.
	up := openUpstream(f)[0]
	up.State, up.Merged = "closed", true
	mustRun(t, m, m.Mirror)
	if w := f.takeWrites(); len(w) != 0 || a.State != "open" {
		t.Fatalf("writes %v, fork PR %s", w, a.State)
	}

	// Renovate then moves the same fork PR on to a newer release (new head; the title may or may not
	// change): new content, a new upstream PR.
	a.Head.Sha = sha("base64 v0.24")
	mustRun(t, m, m.Mirror)
	w := f.takeWrites()
	f.assertWritesOnly(t, w)
	if ups := openUpstream(f); len(ups) != 1 || ups[0].Number == up.Number || len(w) != 1 {
		t.Fatalf("upstream %v writes %v", ups, w)
	}
}

// Renovate's grouped PRs keep their branch and title for good. A merged or mirror-closed upstream PR belongs
// to one fork PR; the next fork PR of the same group is new (review-fable R2-1, both reproduced cases).
func TestMirror_reused_branch_and_title_after_a_merge_or_a_mirror_close(t *testing.T) {
	const branch, title = "renovate/cargo-non-breaking", "chore(deps): update cargo non-breaking"
	for _, how := range []string{"merged upstream", "closed by the mirror"} {
		t.Run(how, func(t *testing.T) {
			f := newFake(t)
			first := f.forkPR(branch, title, "week 1")
			m, logs := f.mirror(t)
			mustRun(t, m, m.Mirror)
			up1 := openUpstream(f)[0]

			// The first group PR ends, and Renovate deletes its branch.
			switch how {
			case "merged upstream":
				up1.State, up1.Merged = "closed", true
				first.State = "closed" // Renovate's autoclose once the change is on the fork's master
			case "closed by the mirror":
				first.State = "closed" // e.g. Renovate closed it; the mirror then closes up1
			}
			delete(f.repos[forkName].branches, branch)
			mustRun(t, m, m.Mirror)
			if up1.State != "closed" {
				t.Fatal("upstream PR left open")
			}
			f.takeWrites()

			// A week later: same branch, same title, a new fork PR at a new head.
			second := f.forkPR(branch, title, "week 2")
			second.Head.Sha = sha("week 2")
			mustRun(t, m, m.Mirror)
			w := f.takeWrites()
			f.assertWritesOnly(t, w)
			ups := openUpstream(f)
			if second.State != "open" || len(ups) != 1 || ups[0].Number == up1.Number || len(w) != 1 || w[0] != "POST /repos/"+upstreamName+"/pulls" {
				t.Fatalf("fork PR %s, upstream %v, writes %v, logs %s", second.State, ups, w, logs)
			}
			if mk, ok := parseMarker(ups[0].Body); !ok || mk.forkPR != second.Number || mk.head != second.Head.Sha {
				t.Fatalf("marker = %+v %v", mk, ok)
			}
		})
	}
}

// A decline belongs to the fork PR it was made on: an older, closed-unmerged upstream PR with the same branch
// and title doesn't decline a newer fork PR, and one without a marker (or with someone's edit of it) never
// declines anything.
func TestMirror_declines_only_the_fork_PR_the_upstream_PR_was_for(t *testing.T) {
	const branch, title = "renovate/forgejo-actions", "chore(deps): update forgejo actions"
	f := newFake(t)
	old := f.upstreamPR(bot, forkName, branch, "master", title, "closed", false)
	old.Body = fmt.Sprintf("<!-- renovate-mirror fork-pr=%d head=%s -->\nold", 3, sha("old"))
	unmarked := f.upstreamPR(bot, forkName, branch, "master", title, "closed", false)
	unmarked.Body = "edited by hand"
	fpr := f.forkPR(branch, title, "now")
	m, _ := f.mirror(t)
	mustRun(t, m, m.Mirror)
	w := f.takeWrites()
	f.assertWritesOnly(t, w)
	if fpr.State != "open" || len(openUpstream(f)) != 1 || len(w) != 1 {
		t.Fatalf("fork PR %s, writes %v", fpr.State, w)
	}
}

// Forgejo caps ?limit= at MAX_RESPONSE_ITEMS. A short page is not the last one (review-fable R2-2).
func TestPulls_reads_every_page_whatever_the_server_page_size(t *testing.T) {
	for _, tc := range []struct {
		name     string
		maxItems int
		noTotal  bool
	}{{"total header, 2 per page", 2, false}, {"no total header, 2 per page", 2, true}, {"1 per page", 1, false}, {"default", 50, false}} {
		t.Run(tc.name, func(t *testing.T) {
			f := newFake(t)
			f.maxItems, f.noTotal = tc.maxItems, tc.noTotal
			var fork []*PR
			for i := range 5 {
				fork = append(fork, f.forkPR(fmt.Sprintf("renovate/dep-%d", i), fmt.Sprintf("update dep %d", i), "x"))
			}
			m, _ := f.mirror(t)
			mustRun(t, m, m.Mirror)
			if n := len(openUpstream(f)); n != 5 {
				t.Fatalf("mirrored %d of 5", n)
			}
			f.takeWrites()
			// Second run sees all five upstream PRs too: no duplicates, nothing closed.
			mustRun(t, m, m.Mirror)
			if w := f.takeWrites(); len(w) != 0 {
				t.Fatalf("second run wrote %v", w)
			}
			_ = fork
		})
	}
	f := newFake(t)
	f.maxItems, f.badTotal = 2, true
	f.forkPR("renovate/a", "a", "x")
	m, _ := f.mirror(t)
	if err := m.Mirror(); err == nil || !strings.Contains(err.Error(), "X-Total-Count") {
		t.Fatalf("err = %v", err)
	}
	if w := f.takeWrites(); len(w) != 0 {
		t.Fatalf("wrote %v on an inconsistent listing", w)
	}
}

// A failed branch check is not "branch gone": its upstream PR stays open and the run fails (review-fable R2-3).
func TestMirror_a_failed_branch_check_keeps_the_upstream_PR_open(t *testing.T) {
	f := newFake(t)
	f.forkPR("renovate/x", "x", "x")
	m, _ := f.mirror(t)
	mustRun(t, m, m.Mirror)
	f.takeWrites()
	f.branchFail["renovate/x"] = 500
	if err := m.Mirror(); err == nil || !strings.Contains(err.Error(), "HTTP 500") {
		t.Fatalf("err = %v", err)
	}
	if w := f.takeWrites(); len(w) != 0 || len(openUpstream(f)) != 1 {
		t.Fatalf("writes %v, open upstream %d", w, len(openUpstream(f)))
	}
}

// A redirect (a renamed account or repository answers 3xx) is an error, never followed (review-fable R2-3).
func TestClient_never_follows_redirects(t *testing.T) {
	f := newFake(t)
	f.redirectUser = true
	m, _ := f.mirror(t)
	if err := m.Mirror(); err == nil || !strings.Contains(err.Error(), "HTTP 307") {
		t.Fatalf("err = %v", err)
	}
	if f.elsewhereHits != 0 {
		t.Fatal("followed the redirect")
	}
}

// The fork's default branch must be -base: Renovate targets the one, the mirror the other (review-fable R2-4).
func TestMirror_refuses_a_fork_whose_default_branch_is_not_the_base(t *testing.T) {
	f := newFake(t)
	f.forkPR("renovate/x", "x", "x")
	f.repos[forkName].repo.DefaultBranch = "main"
	m, _ := f.mirror(t)
	for _, step := range []func() error{m.Mirror, m.Prepare} {
		if err := step(); err == nil || !strings.Contains(err.Error(), "default branch") {
			t.Fatalf("err = %v", err)
		}
	}
	if w := f.takeWrites(); len(w) != 0 {
		t.Fatalf("writes = %v", w)
	}
}

// 409 on create with the mirror's own PR behind it (here: a poster filter that returned nothing): adopt it,
// don't fail (review-fable R2-4).
func TestMirror_adopts_its_own_PR_after_a_409(t *testing.T) {
	f := newFake(t)
	fpr := f.forkPR("renovate/x", "new title", "new body")
	own := f.upstreamPR(bot, forkName, "renovate/x", "master", "old title", "open", false)
	f.posterDropsAll = true
	m, logs := f.mirror(t)
	mustRun(t, m, m.Mirror)
	w := f.takeWrites()
	f.assertWritesOnly(t, w)
	if own.Title != "new title" || !strings.HasSuffix(own.Body, "\n\nnew body") || len(openUpstream(f)) != 1 {
		t.Fatalf("own %+v, writes %v", own, w)
	}
	if !strings.Contains(logs.String(), "adopting") {
		t.Fatalf("logs = %s", logs)
	}
	_ = fpr
}

func TestParseMarker(t *testing.T) {
	good := fmt.Sprintf("<!-- renovate-mirror fork-pr=12 head=%s -->\nbody", sha("x"))
	if mk, ok := parseMarker(good); !ok || mk.forkPR != 12 || mk.head != sha("x") {
		t.Fatalf("%+v %v", mk, ok)
	}
	for _, bad := range []string{
		"",
		"body\n" + good,
		fmt.Sprintf("<!-- renovate-mirror fork-pr=0 head=%s -->\n", sha("x")),
		"<!-- renovate-mirror fork-pr=12 head=abc -->\n",
		fmt.Sprintf("<!-- renovate-mirror fork-pr=12 head=%s -->", sha("x")),
		fmt.Sprintf(" <!-- renovate-mirror fork-pr=12 head=%s -->\n", sha("x")),
	} {
		if _, ok := parseMarker(bad); ok {
			t.Fatalf("parsed %q", bad)
		}
	}
}

// Upstream PRs that look related but aren't the mirror's: never edited, never closed, never counted as
// "already mirrored". The server-side poster filter is ignored in half the cases, so only the client's own
// guard stands between them and an edit.
func TestMirror_never_touches_upstream_PRs_that_are_not_its_own(t *testing.T) {
	for _, ignorePoster := range []bool{false, true} {
		t.Run(fmt.Sprintf("ignorePoster=%v", ignorePoster), func(t *testing.T) {
			f := newFake(t)
			f.ignorePoster = ignorePoster
			f.repos[forkName].branches["renovate/gone"] = true
			f.repos[forkName].branches["feature/not-renovate"] = true
			foreign := []*PR{
				// manjo's own branch named like Renovate's, in the upstream repo.
				f.upstreamPR(manjo, upstreamName, "renovate/manjo-own", "master", "manjo's", "open", false),
				// someone else opened a PR from the bot's fork branch.
				f.upstreamPR(other, forkName, "renovate/gone", "master", "hermes", "open", false),
				// the bot, but not a Renovate branch.
				f.upstreamPR(bot, forkName, "feature/not-renovate", "master", "bot topic", "open", false),
				// the bot, a Renovate branch, but another base.
				f.upstreamPR(bot, forkName, "renovate/gone", "release", "bot other base", "open", false),
				// the bot's login on another account ID.
				f.upstreamPR(User{ID: 92, Login: "renovate-bot"}, forkName, "renovate/gone", "master", "impostor", "open", false),
				// the bot, from a repo that is not its fork (its upstream branch of the same name).
				f.upstreamPR(bot, upstreamName, "renovate/manjo-own", "master", "bot from upstream", "open", false),
			}
			before := map[int64]PR{}
			for _, pr := range foreign {
				before[pr.Number] = *pr
			}
			// renovate/gone has no fork PR, so a guard that let any of these through would close it; the
			// fork PR on renovate/fresh must get its own upstream PR.
			f.forkPR("renovate/fresh", "fresh", "z")
			m, logs := f.mirror(t)
			mustRun(t, m, m.Mirror)
			w := f.takeWrites()
			f.assertWritesOnly(t, w)
			for _, pr := range foreign {
				if *pr != before[pr.Number] {
					t.Fatalf("foreign PR #%d changed: %+v", pr.Number, *pr)
				}
				if slices.Contains(w, fmt.Sprintf("PATCH /repos/%s/pulls/%d", upstreamName, pr.Number)) {
					t.Fatalf("patched foreign PR #%d", pr.Number)
				}
			}
			if len(w) != 1 || w[0] != "POST /repos/"+upstreamName+"/pulls" {
				t.Fatalf("writes = %v", w)
			}
			if ups := openUpstream(f); ups[len(ups)-1].Head.Ref != "renovate/fresh" {
				t.Fatalf("no upstream PR for renovate/fresh: %v", ups)
			}

			// A fork PR on the branch someone else's open PR already uses: Forgejo refuses a second open PR
			// for the same head and base (409). The mirror skips that branch with a warning, adopts nothing,
			// finishes the other branches, and then fails the run naming the branch and the blocking PR, so
			// RenovateRunFailed fires (review-fable R3-1).
			f.forkPR("renovate/gone", "hermes", "z")
			f.forkPR("renovate/also-new", "also new", "z")
			err := m.Mirror()
			blocker := fmt.Sprintf("renovate/gone by %s#%d (hermes)", upstreamName, foreign[1].Number)
			if err == nil || !strings.Contains(err.Error(), "1 branch(es) blocked") || !strings.Contains(err.Error(), blocker) {
				t.Fatalf("err = %v", err)
			}
			if !strings.Contains(logs.String(), "WARNING: skipped renovate/gone") || !strings.Contains(logs.String(), "blocked by someone else's pull request") {
				t.Fatalf("logs = %s", logs)
			}
			if ups := openUpstream(f); ups[len(ups)-1].Head.Ref != "renovate/also-new" {
				t.Fatalf("the other branch wasn't mirrored: %v", ups)
			}
			w = f.takeWrites()
			f.assertWritesOnly(t, w)
			for _, pr := range foreign {
				if *pr != before[pr.Number] {
					t.Fatalf("foreign PR #%d changed: %+v", pr.Number, *pr)
				}
			}
		})
	}
}

func TestMirror_ignores_fork_PRs_that_are_not_Renovate_s(t *testing.T) {
	f := newFake(t)
	fork := f.repos[forkName]
	up := &f.repos[upstreamName].repo
	for _, b := range []string{"feature/not-renovate", "renovate/by-other", "renovate/from-upstream", "renovate/to-develop", "renovate/to-upstream", "renovate"} {
		fork.branches[b] = true
	}
	fork.branches["develop"] = true
	add := func(user *User, head, base *Branch) {
		f.next++
		fork.pulls = append(fork.pulls, &PR{Number: f.next, Title: head.Ref, State: "open", User: user, Head: head, Base: base})
	}
	// Each differs from a Renovate PR in one field only.
	add(&bot, branchOf(&fork.repo, "feature/not-renovate"), branchOf(&fork.repo, "master"))
	add(&bot, branchOf(&fork.repo, "renovate"), branchOf(&fork.repo, "master"))
	add(&other, branchOf(&fork.repo, "renovate/by-other"), branchOf(&fork.repo, "master"))
	add(&bot, branchOf(up, "renovate/from-upstream"), branchOf(&fork.repo, "master"))
	add(&bot, branchOf(&fork.repo, "renovate/to-develop"), branchOf(&fork.repo, "develop"))
	add(&bot, branchOf(&fork.repo, "renovate/to-upstream"), branchOf(up, "master"))
	m, _ := f.mirror(t)
	mustRun(t, m, m.Mirror)
	if w := f.takeWrites(); len(w) != 0 {
		t.Fatalf("writes = %v", w)
	}
}

func TestMirror_refuses_a_fork_that_is_not_the_bot_s_fork_of_upstream(t *testing.T) {
	cases := map[string]func(r *Repo){
		"not a fork":       func(r *Repo) { r.Fork = false },
		"no parent":        func(r *Repo) { r.Parent = nil },
		"other parent":     func(r *Repo) { r.Parent = &Repo{FullName: "manjo/other"} },
		"other owner":      func(r *Repo) { r.Owner = &manjo },
		"owner ID differs": func(r *Repo) { r.Owner = &User{ID: 92, Login: "renovate-bot"} },
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			f := newFake(t)
			f.forkPR("renovate/x", "x", "x")
			mutate(&f.repos[forkName].repo)
			m, _ := f.mirror(t)
			if err := m.Mirror(); err == nil {
				t.Fatal("mirror accepted the fork")
			}
			if err := m.Prepare(); err == nil {
				t.Fatal("prepare accepted the fork")
			}
			if w := f.takeWrites(); len(w) != 0 {
				t.Fatalf("writes = %v", w)
			}
		})
	}
}

func TestPrepare_switches_units_off_and_fast_forwards(t *testing.T) {
	f := newFake(t)
	f.forkCommit, f.baseCommit = "old", "new"
	m, logs := f.mirror(t)
	mustRun(t, m, m.Prepare)
	r := f.repos[forkName].repo
	if r.HasActions || r.HasWiki || r.HasProjects || r.HasPackages || r.HasReleases || !r.HasIssues || !r.HasPulls {
		t.Fatalf("units = %+v", r)
	}
	if f.forkCommit != "new" {
		t.Fatal("not synced")
	}
	w := f.takeWrites()
	f.assertWritesOnly(t, w)
	// Actions go off before anything is pushed to the fork.
	if len(w) != 2 || w[0] != "PATCH /repos/"+forkName || w[1] != "POST /repos/"+forkName+"/sync_fork" {
		t.Fatalf("writes = %v", w)
	}
	if !strings.Contains(logs.String(), "fast-forwarded") {
		t.Fatalf("logs = %s", logs)
	}

	// Again: nothing to do, and no POST that Forgejo would answer 400.
	mustRun(t, m, m.Prepare)
	if w := f.takeWrites(); len(w) != 0 {
		t.Fatalf("second prepare wrote %v", w)
	}
}

func TestPrepare_never_forces_a_diverged_fork(t *testing.T) {
	f := newFake(t)
	f.forkCommit, f.baseCommit, f.diverged = "mine", "theirs", true
	m, _ := f.mirror(t)
	if err := m.Prepare(); err == nil || !strings.Contains(err.Error(), "can't be fast-forwarded") {
		t.Fatalf("err = %v", err)
	}
	for _, w := range f.takeWrites() {
		if strings.HasSuffix(w, "/sync_fork") {
			t.Fatalf("synced a diverged fork: %s", w)
		}
	}
}

func TestMirror_errors_fail_the_run(t *testing.T) {
	f := newFake(t)
	f.forkPR("renovate/x", "x", "x")
	m, _ := f.mirror(t)
	m.API.token = "wrong"
	if err := m.Mirror(); err == nil || !strings.Contains(err.Error(), "HTTP 401") {
		t.Fatalf("err = %v", err)
	}
}

func TestClient_refuses_plain_http_and_bad_tokens(t *testing.T) {
	for _, base := range []string{"http://forge.example", "ftp://forge.example", "https://forge.example/sub", "https://u:p@forge.example", "not a url"} {
		if _, err := newClient(base, testToken); err == nil {
			t.Fatalf("accepted %q", base)
		}
	}
	for _, tok := range []string{"", "a b", "tok\n"} {
		if _, err := newClient("https://forge.example", tok); err == nil {
			t.Fatalf("accepted token %q", tok)
		}
	}
	if _, err := newClient("https://forge.example/", testToken); err != nil {
		t.Fatal(err)
	}
}

func TestRun_cli(t *testing.T) {
	f := newFake(t)
	f.forkPR("renovate/x", "x", "x")
	dir := t.TempDir()
	tokenFile := filepath.Join(dir, "token")
	if err := os.WriteFile(tokenFile, []byte(testToken+"\n"), 0o400); err != nil {
		t.Fatal(err)
	}
	var out, errOut bytes.Buffer
	args := []string{"-forge", f.srv.URL, "-token-file", tokenFile, "-fork", forkName, "-upstream", upstreamName}
	if code := run(append(args, "mirror"), &out, &errOut); code != 0 {
		t.Fatalf("exit %d: %s", code, errOut.String())
	}
	if code := run(append(args, "prepare"), &out, &errOut); code != 0 {
		t.Fatalf("exit %d: %s", code, errOut.String())
	}
	if strings.Contains(out.String()+errOut.String(), testToken) {
		t.Fatal("token in the output")
	}
	for _, bad := range [][]string{
		append(args, "push"),
		{"-forge", f.srv.URL, "-token-file", tokenFile, "-fork", forkName, "-upstream", forkName, "mirror"},
		{"-forge", f.srv.URL, "-token-file", tokenFile, "-fork", "nope", "-upstream", upstreamName, "mirror"},
		{"-forge", f.srv.URL, "-token-file", tokenFile, "-fork", forkName, "-upstream", upstreamName, "-branch-prefix", "renovate", "mirror"},
	} {
		if code := run(bad, &out, &errOut); code != 2 {
			t.Fatalf("args %v: exit %d", bad, code)
		}
	}
	if code := run([]string{"-forge", f.srv.URL, "-token-file", filepath.Join(dir, "missing"), "-fork", forkName, "-upstream", upstreamName, "mirror"}, &out, &errOut); code != 1 {
		t.Fatalf("missing token file: exit %d", code)
	}
}

// The fork head goes into the marker; a fork PR without a commit ID the marker can hold is not mirrored,
// and the run fails rather than open an upstream PR it couldn't recognise later.
func TestMirror_refuses_a_fork_PR_without_a_head_commit(t *testing.T) {
	for _, head := range []string{"", "abc", "not-hex-" + sha("x")[:32]} {
		f := newFake(t)
		f.forkPR("renovate/x", "x", "x").Head.Sha = head
		m, _ := f.mirror(t)
		if err := m.Mirror(); err == nil || !strings.Contains(err.Error(), "unexpected head commit") {
			t.Fatalf("head %q: err = %v", head, err)
		}
		if w := f.takeWrites(); len(w) != 0 {
			t.Fatalf("head %q: writes %v", head, w)
		}
	}
}

// comment adds a comment to a fork PR.
func (f *fakeForge) comment(pr *PR, by User, body string) {
	fork := f.repos[forkName]
	if fork.comments == nil {
		fork.comments = map[int64][]Comment{}
	}
	f.next++
	fork.comments[pr.Number] = append(fork.comments[pr.Number], Comment{ID: f.next, Body: body, User: &by})
}

const artifactComment = "### ⚠️ Artifact update problem\n\nRenovate failed to update an artifact related to this branch. " +
	"You probably do not want to merge this PR as-is.\n\n```\nrender failed: chart or FOD missing from ncps\n```"

func TestMirror_artifact_problem_holds_the_upstream_PR_as_WIP_until_it_is_gone(t *testing.T) {
	f := newFake(t)
	a := f.forkPR("renovate/searxng-images", "chore(deps): update searxng", "Body A")
	f.comment(a, bot, artifactComment)
	m, _ := f.mirror(t)

	// Opened held: WIP title, the problem quoted above the fork's body.
	mustRun(t, m, m.Mirror)
	f.assertWritesOnly(t, f.takeWrites())
	up := openUpstream(f)
	if len(up) != 1 || up[0].Title != "WIP: chore(deps): update searxng" {
		t.Fatalf("upstream = %+v", up)
	}
	if !strings.Contains(up[0].Body, "render failed: chart or FOD missing from ncps") ||
		!strings.HasSuffix(up[0].Body, "\n\nBody A") || !markerRe.MatchString(up[0].Body) {
		t.Fatalf("body = %q", up[0].Body)
	}
	mustRun(t, m, m.Mirror)
	if w := f.takeWrites(); len(w) != 0 {
		t.Fatalf("second run wrote %v", w)
	}

	// Renovate deletes its comment once the artifacts succeed: the hold is released.
	f.repos[forkName].comments[a.Number] = nil
	mustRun(t, m, m.Mirror)
	w := f.takeWrites()
	f.assertWritesOnly(t, w)
	up = openUpstream(f)
	if len(w) != 1 || up[0].Title != a.Title || strings.Contains(up[0].Body, "Artifact update problem") {
		t.Fatalf("upstream = %+v, writes %v", up[0], w)
	}
}

func TestMirror_artifact_problem_from_anyone_but_the_bot_is_ignored(t *testing.T) {
	f := newFake(t)
	a := f.forkPR("renovate/tokio-1.x", "update tokio", "Body")
	f.comment(a, other, artifactComment)
	f.comment(a, manjo, artifactComment)
	m, _ := f.mirror(t)
	mustRun(t, m, m.Mirror)
	up := openUpstream(f)
	if len(up) != 1 || up[0].Title != "update tokio" || strings.Contains(up[0].Body, "Artifact update problem") {
		t.Fatalf("upstream = %+v", up)
	}
}

func TestMirror_comment_listing_error_skips_the_branch(t *testing.T) {
	f := newFake(t)
	f.forkPR("renovate/a", "update a", "Body")
	m, _ := f.mirror(t)
	f.commentsFail = 500
	if err := m.Mirror(); err == nil {
		t.Fatal("want an error")
	}
	if len(openUpstream(f)) != 0 {
		t.Fatal("opened an upstream PR without knowing its artifact state")
	}
}

func TestMirror_artifact_problem_appearing_later_holds_an_open_upstream_PR(t *testing.T) {
	f := newFake(t)
	a := f.forkPR("renovate/searxng-images", "chore(deps): update searxng", "Body A")
	m, _ := f.mirror(t)
	mustRun(t, m, m.Mirror)
	f.takeWrites()

	// A later Renovate run updates the branch and fails its artifacts.
	f.comment(a, bot, "Some other note from Renovate")
	f.comment(a, bot, "### ⚠️ Artifact update problem\n\nfirst failure\n\n")
	f.comment(a, bot, "### ⚠️ Artifact update problem\n\nsecond failure\n\n")
	mustRun(t, m, m.Mirror)
	w := f.takeWrites()
	f.assertWritesOnly(t, w)
	up := openUpstream(f)
	if len(w) != 1 || up[0].Title != "WIP: "+a.Title {
		t.Fatalf("upstream = %+v, writes %v", up[0], w)
	}
	// The latest problem is quoted, trimmed (no trailing blank lines before the separator), not the earlier
	// one, and not the bot's unrelated comment.
	if !strings.Contains(up[0].Body, "second failure\n\n---\n\n") || strings.Contains(up[0].Body, "first failure") ||
		strings.Contains(up[0].Body, "Some other note") {
		t.Fatalf("body = %q", up[0].Body)
	}
}

func TestMirror_bot_comments_without_the_heading_hold_nothing(t *testing.T) {
	f := newFake(t)
	a := f.forkPR("renovate/tokio-1.x", "update tokio", "Body")
	f.comment(a, bot, "Renovate notes: ### ⚠️ Artifact update problem is mentioned, but this isn't one")
	m, _ := f.mirror(t)
	mustRun(t, m, m.Mirror)
	if up := openUpstream(f); len(up) != 1 || up[0].Title != "update tokio" {
		t.Fatalf("upstream = %+v", up)
	}
}

func TestMirror_partial_comment_listing_is_an_error(t *testing.T) {
	f := newFake(t)
	a := f.forkPR("renovate/a", "update a", "Body")
	f.comment(a, bot, "hello")
	f.commentsHidden = 1 // X-Total-Count says 2, one row comes back
	m, _ := f.mirror(t)
	if err := m.Mirror(); err == nil || !strings.Contains(err.Error(), "X-Total-Count") {
		t.Fatalf("err = %v", err)
	}
	if len(openUpstream(f)) != 0 {
		t.Fatal("opened an upstream PR from a partial comment list")
	}
}

func TestMirror_declined_or_merged_fork_PRs_list_no_comments(t *testing.T) {
	f := newFake(t)
	a := f.forkPR("renovate/a", "update a", "Body")
	m, _ := f.mirror(t)
	mustRun(t, m, m.Mirror)
	up := openUpstream(f)[0]
	up.State, up.Merged = "closed", true // merged at the head it mirrored
	f.takeWrites()
	f.commentLists = 0
	f.commentsFail = 500 // would fail the run if the mirror still asked
	mustRun(t, m, m.Mirror)
	if f.commentLists != 0 {
		t.Fatalf("listed comments %d times for a fork PR merged upstream at the same head", f.commentLists)
	}
	_ = a
}
