package main

import (
	"context"
	"fmt"
	"net/http"
	"net/http/cgi"
	"net/http/httptest"
	"net/url"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestGitHubCompareEvidence(t *testing.T) {
	for _, tc := range []struct {
		name, status, base, merge string
		code                      int
		want                      verdict
		fallback                  bool
	}{
		{"ahead", "ahead", revA, revA, 200, forward, false},
		{"behind", "behind", revA, revB, 200, behind, false},
		{"diverged", "diverged", revA, revC, 200, diverged, false},
		{"wrong-merge-base", "ahead", revA, revC, 200, unknown, false},
		{"wrong-base", "ahead", revC, revA, 200, unknown, false},
		{"does-not-assume-identical", "identical", revA, revA, 200, unknown, false},
		{"missing-revision", "", "", "", 404, unknown, false},
		{"not-authorized", "not authorized", "", "", 403, unknown, false},
		{"secondary-rate-limit", "secondary rate limit", "", "", 403, unknown, true},
		{"rate-limited", "", "", "", 429, unknown, true},
		{"transient", "", "", "", 503, unknown, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/repos/example/project/compare/"+revA+"..."+revB || r.URL.RawQuery != "per_page=1" || r.Header.Get("Authorization") != "" {
					t.Errorf("unexpected compare request: %s (auth=%v)", r.URL, r.Header.Get("Authorization") != "")
				}
				w.WriteHeader(tc.code)
				if tc.code == http.StatusOK {
					fmt.Fprintf(w, `{"base_commit":{"sha":%q},"merge_base_commit":{"sha":%q},"status":%q,"files":[{"patch":%q}]}`, tc.base, tc.merge, tc.status, strings.Repeat("diff", 300_000))
				} else {
					fmt.Fprint(w, tc.status)
				}
			}))
			defer server.Close()
			p := newProver()
			p.githubAPI = server.URL
			got, fallback := p.githubCompare(t.Context(), "example/project", revA, revB)
			if got.kind != tc.want || fallback != tc.fallback {
				t.Fatalf("got %+v, fallback=%v; want verdict=%v, fallback=%v", got, fallback, tc.want, tc.fallback)
			}
		})
	}
}

func fixtureHTTPGit(t *testing.T, filtered bool) (remote, oldest, newest, fork string) {
	t.Helper()
	g := fixtureRepo(t)
	fixtureGit(t, g, "config", "uploadpack.allowReachableSHA1InWant", "true")
	if filtered {
		fixtureGit(t, g, "config", "uploadpack.allowFilter", "true")
	}
	oldest = fixtureCommit(t, g, []byte("first tree"), "first revision")
	for i := range 5 {
		newest = fixtureCommit(t, g, fmt.Appendf(nil, "tree %d", i), fmt.Sprintf("revision %d", i))
	}
	fixtureGit(t, g, "checkout", "--quiet", "-b", "fork", oldest)
	fork = fixtureCommit(t, g, []byte("fork tree"), "forked revision")
	git, err := exec.LookPath("git")
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(&cgi.Handler{
		Path: git,
		Args: []string{"http-backend"},
		Env:  append(g.env, "GIT_PROJECT_ROOT="+filepath.Dir(g.dir), "GIT_HTTP_EXPORT_ALL=1"),
	})
	t.Cleanup(server.Close)
	return server.URL + "/" + filepath.Base(g.dir) + "/.git", oldest, newest, fork
}

func TestShallowGitProofs(t *testing.T) {
	remote, oldest, newest, fork := fixtureHTTPGit(t, true)
	for _, tc := range []struct {
		name, old, new string
		depths         []int
		transfer       int64
		want           verdict
		reason         string
	}{
		{"deepens-to-forward", oldest, newest, []int{2, 8}, 1 << 20, forward, ""},
		{"reverse-proof", newest, oldest, []int{2, 8}, 1 << 20, behind, "ancestor of the base"},
		{"complete-fork", newest, fork, []int{2, 8}, 1 << 20, diverged, "complete Git history"},
		{"shallow-miss-is-not-divergence", oldest, newest, []int{2}, 1 << 20, unknown, "depth budget"},
		{"unavailable-object", oldest, revA, []int{2, 8}, 1 << 20, unknown, "shallow-fetch both exact"},
		{"transfer-exhausted", oldest, newest, []int{2, 8}, 32, unknown, "transfer budget"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := newProver()
			p.git.depths, p.git.transfer = tc.depths, tc.transfer
			got := p.gitProof(t.Context(), remote, tc.old, tc.new)
			if got.kind != tc.want || !strings.Contains(got.reason, tc.reason) {
				t.Fatalf("got %+v, want verdict=%v and reason containing %q", got, tc.want, tc.reason)
			}
		})
	}
}

func TestExactGitFallbackWithoutFilterOrCallerGitConfig(t *testing.T) {
	remote, oldest, newest, _ := fixtureHTTPGit(t, false)
	upstream, err := url.Parse(remote)
	if err != nil {
		t.Fatal(err)
	}
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "try again", http.StatusServiceUnavailable)
	}))
	defer api.Close()
	t.Setenv("GIT_DIR", filepath.Join(t.TempDir(), "not-a-repository"))
	t.Setenv("GIT_CONFIG_COUNT", "1")
	t.Setenv("GIT_CONFIG_KEY_0", "protocol.http.allow")
	t.Setenv("GIT_CONFIG_VALUE_0", "never")
	p := newProver()
	p.githubAPI = api.URL
	p.client.Transport = rewriteGitHub{p.client.Transport, upstream}
	got := p.prove(t.Context(), pin{source: sourceURL, rev: oldest, public: true}, pin{source: sourceURL, rev: newest, public: true})
	if got.kind != forward {
		t.Fatalf("transient GitHub error must try the same bounded Git proof: %+v", got)
	}
}

type rewriteGitHub struct {
	base     http.RoundTripper
	upstream *url.URL
}

func (r rewriteGitHub) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.URL.Host == "github.com" {
		clone := req.Clone(req.Context())
		clone.URL.Scheme, clone.URL.Host = r.upstream.Scheme, r.upstream.Host
		clone.URL.Path = r.upstream.Path + strings.TrimPrefix(clone.URL.Path, "/example/project.git")
		req = clone
	}
	return r.base.RoundTrip(req)
}

func TestGitTimeBudget(t *testing.T) {
	hit := make(chan struct{}, 1)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hit <- struct{}{}
		<-r.Context().Done()
	}))
	defer server.Close()
	p := newProver()
	p.git.timeout = time.Second
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	got := p.gitProof(ctx, server.URL, revA, revB)
	if got.kind != unknown || !strings.Contains(got.reason, "time budget") || ctx.Err() != nil {
		t.Fatalf("expected the Git time budget to stop a stalled request: %+v", got)
	}
	select {
	case <-hit:
	default:
		t.Fatal("test did not reach the stalled upstream")
	}
}
