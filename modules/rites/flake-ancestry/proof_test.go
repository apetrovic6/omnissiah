package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/cgi"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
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
		{"behind-with-unrelated-merge-base", "behind", revA, revC, 200, unknown, false},
		{"diverged-with-base-as-merge-base", "diverged", revA, revA, 200, unknown, false},
		{"diverged-with-candidate-as-merge-base", "diverged", revA, revB, 200, unknown, false},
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

func fixtureHTTPGit(t *testing.T, filtered bool, commits int, observe func(*http.Request)) (remote, oldest, newest, fork string) {
	t.Helper()
	g := fixtureRepo(t)
	fixtureGit(t, g, "config", "uploadpack.allowReachableSHA1InWant", "true")
	if filtered {
		fixtureGit(t, g, "config", "uploadpack.allowFilter", "true")
	}
	oldest = fixtureCommit(t, g, []byte("first tree"), "first revision")
	for i := range commits - 1 {
		newest = fixtureCommit(t, g, fmt.Appendf(nil, "tree %d", i), fmt.Sprintf("revision %d", i))
	}
	fixtureGit(t, g, "checkout", "--quiet", "-b", "fork", oldest)
	fork = fixtureCommit(t, g, []byte("fork tree"), "forked revision")
	git, err := exec.LookPath("git")
	if err != nil {
		t.Fatal(err)
	}
	backend := &cgi.Handler{
		Path: git,
		Args: []string{"http-backend"},
		Env:  append(g.env, "GIT_PROJECT_ROOT="+filepath.Dir(g.dir), "GIT_HTTP_EXPORT_ALL=1"),
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if observe != nil {
			observe(r)
		}
		backend.ServeHTTP(w, r)
	}))
	t.Cleanup(server.Close)
	return server.URL + "/" + filepath.Base(g.dir) + "/.git", oldest, newest, fork
}

func TestShallowGitProofs(t *testing.T) {
	remote, oldest, newest, fork := fixtureHTTPGit(t, true, 6, nil)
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

func TestDeepGitProofRelaysGzippedNegotiation(t *testing.T) {
	var size atomic.Int64
	remote, oldest, newest, _ := fixtureHTTPGit(t, true, 70, func(r *http.Request) {
		if r.Header.Get("Content-Encoding") != "gzip" {
			return
		}
		compressed, err := io.ReadAll(r.Body)
		if err != nil {
			t.Error(err)
			return
		}
		r.Body = io.NopCloser(bytes.NewReader(compressed))
		decoded, err := gzip.NewReader(bytes.NewReader(compressed))
		if err != nil {
			t.Error(err)
			return
		}
		defer decoded.Close()
		request, err := io.ReadAll(decoded)
		if err != nil {
			t.Error(err)
			return
		}
		if len(request) > 1024 && bytes.Contains(request, []byte("command=fetch")) && bytes.Contains(request, []byte("have ")) {
			size.Store(int64(len(request)))
		}
	})
	p := newProver()
	p.git.depths = []int{32, 128}
	if got := p.gitProof(t.Context(), remote, oldest, newest); got.kind != forward || size.Load() <= 1024 {
		t.Fatalf("deepening must prove forward through a gzipped Git request > 1024 bytes: %+v (observed %d bytes)", got, size.Load())
	}
}

func TestExactGitFallbackWithoutFilterOrCallerGitConfig(t *testing.T) {
	remote, oldest, newest, _ := fixtureHTTPGit(t, false, 6, nil)
	upstream, err := url.Parse(remote)
	if err != nil {
		t.Fatal(err)
	}
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "try again", http.StatusServiceUnavailable)
	}))
	defer api.Close()
	t.Setenv("GIT_CONFIG_COUNT", "1")
	t.Setenv("GIT_CONFIG_KEY_0", "url.file:///not-a-repository.insteadOf")
	t.Setenv("GIT_CONFIG_VALUE_0", "http://127.0.0.1:")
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

func TestGitFetchDoesNotFollowRedirects(t *testing.T) {
	remote, oldest, newest, _ := fixtureHTTPGit(t, true, 2, nil)
	redirect := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, remote+r.URL.RequestURI(), http.StatusTemporaryRedirect)
	}))
	defer redirect.Close()
	g := proofRepo(t.TempDir())
	fixtureGit(t, g, "init", "--quiet", "--bare", "--template=")
	if err := g.fetchExact(t.Context(), redirect.URL, oldest, newest, 4); err == nil || !strings.Contains(err.Error(), "307") {
		t.Fatalf("Git must reject redirects from the relay: %v", err)
	}
}

func TestGitProofDisallowsNonHTTPTransport(t *testing.T) {
	upstream := fixtureRepo(t)
	rev := fixtureCommit(t, upstream, []byte("fixture tree"), "revision")
	g := proofRepo(t.TempDir())
	fixtureGit(t, g, "init", "--quiet", "--bare", "--template=")
	remote := (&url.URL{Scheme: "file", Path: upstream.dir}).String()
	if err := g.fetchExact(t.Context(), remote, rev, rev, 4); err == nil || !strings.Contains(err.Error(), "transport 'file' not allowed") {
		t.Fatalf("Git can only use the relay's HTTP transport: %v", err)
	}
}

func TestProofClientDoesNotFollowRedirects(t *testing.T) {
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Error("proof client followed a redirect")
		fmt.Fprintf(w, `{"base_commit":{"sha":%q},"merge_base_commit":{"sha":%q},"status":"ahead"}`, revA, revA)
	}))
	defer target.Close()
	redirect := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, target.URL, http.StatusFound)
	}))
	defer redirect.Close()
	p := newProver()
	p.githubAPI = redirect.URL
	got, fallback := p.githubCompare(t.Context(), "example/project", revA, revB)
	if got.kind != unknown || fallback || !strings.Contains(got.reason, "HTTP 302") {
		t.Fatalf("redirect is not ancestry evidence: %+v, fallback=%v", got, fallback)
	}
}

func TestProofIgnoresProxyEnvironment(t *testing.T) {
	// net/http caches its environment proxy configuration process-wide.
	// Use a fresh process so another test cannot hide a proxy regression.
	if os.Getenv("FLAKE_ANCESTRY_TEST_PROXY") != "1" {
		cmd := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^TestProofIgnoresProxyEnvironment$")
		cmd.Env = append(os.Environ(), "FLAKE_ANCESTRY_TEST_PROXY=1")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("isolated proxy check: %v\n%s", err, out)
		}
		return
	}
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, `{"base_commit":{"sha":%q},"merge_base_commit":{"sha":%q},"status":"ahead"}`, revA, revA)
	}))
	defer target.Close()
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Error("proof client used caller's HTTP proxy")
		http.Error(w, "proxy not permitted", http.StatusBadGateway)
	}))
	defer proxy.Close()

	t.Setenv("HTTP_PROXY", proxy.URL)
	t.Setenv("NO_PROXY", "")
	p := newProver()
	p.githubAPI = "http://proof.example.invalid"
	dial := &net.Dialer{}
	p.client.Transport.(*http.Transport).DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		if addr == "proof.example.invalid:80" {
			addr = target.Listener.Addr().String()
		}
		return dial.DialContext(ctx, network, addr)
	}
	if got, fallback := p.githubCompare(t.Context(), "example/project", revA, revB); got.kind != forward || fallback {
		t.Fatalf("proxy environment prevented the direct proof: %+v, fallback=%v", got, fallback)
	}
}

func TestGitRelayRejectsNonUploadPackRequests(t *testing.T) {
	var accessed atomic.Bool
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		accessed.Store(true)
	}))
	defer upstream.Close()
	g := &gitHTTP{remote: upstream.URL, client: newProver().client, remaining: 1 << 20}
	for _, req := range [][2]string{
		{"GET", "/HEAD"}, {"GET", "/HEAD?service=git-upload-pack"},
		{"GET", "/info/refs"}, {"GET", "/info/refs?service=git-receive-pack"},
		{"POST", "/git-receive-pack"}, {"POST", "/git-upload-pack?other"}, {"PUT", "/git-upload-pack"},
	} {
		out := httptest.NewRecorder()
		g.ServeHTTP(out, httptest.NewRequest(req[0], req[1], nil))
		if out.Code != http.StatusNotFound || accessed.Load() {
			t.Errorf("%s %s bypassed the upload-pack allowlist: status=%d upstream=%v", req[0], req[1], out.Code, accessed.Load())
		}
	}
}

func TestGitRelayRejectsInvalidUpstreamResponse(t *testing.T) {
	for _, tc := range []struct {
		name, mime, encoding, reason string
		status                       int
	}{
		{"wrong-type", "text/html", "", "uncompressed smart HTTP", http.StatusOK},
		{"compressed-response", "application/x-git-upload-pack-advertisement", "gzip", "uncompressed smart HTTP", http.StatusOK},
		{"error-status", "application/x-git-upload-pack-advertisement", "", "HTTP 403", http.StatusForbidden},
	} {
		t.Run(tc.name, func(t *testing.T) {
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", tc.mime)
				if tc.encoding != "" {
					w.Header().Set("Content-Encoding", tc.encoding)
				}
				w.WriteHeader(tc.status)
				fmt.Fprint(w, "not a usable response")
			}))
			defer upstream.Close()
			g := &gitHTTP{remote: upstream.URL, client: newProver().client, remaining: 1 << 20}
			out := httptest.NewRecorder()
			g.ServeHTTP(out, httptest.NewRequest("GET", "/info/refs?service=git-upload-pack", nil))
			if out.Code != http.StatusBadGateway || !strings.Contains(g.failure(), tc.reason) || out.Body.Len() != 0 {
				t.Fatalf("invalid upstream response was not rejected: HTTP %d, reason=%q, body=%q", out.Code, g.failure(), out.Body.String())
			}
		})
	}
}

func TestGitRelayBoundsUploadPackRequests(t *testing.T) {
	for _, tc := range []struct {
		name         string
		budget, size int
	}{
		{"per-request", 1 << 20, 64 << 10},
		{"cumulative-budget", 256, 256},
	} {
		t.Run(tc.name, func(t *testing.T) {
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				t.Error("oversized request reached the upstream")
			}))
			defer upstream.Close()
			g := &gitHTTP{remote: upstream.URL, client: newProver().client, remaining: int64(tc.budget)}
			out := httptest.NewRecorder()
			g.ServeHTTP(out, httptest.NewRequest("POST", "/git-upload-pack", strings.NewReader(strings.Repeat("x", tc.size))))
			if out.Code != http.StatusBadGateway || !strings.Contains(g.failure(), "request exceeded its transfer budget") {
				t.Fatalf("unbounded upload-pack request: HTTP %d, reason=%q", out.Code, g.failure())
			}
		})
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func TestProofRejectsIncompatibleObjectIDs(t *testing.T) {
	for _, tc := range []struct{ name, old, new, reason string }{
		{"mixed-object-formats", revA, strings.Repeat("b", 64), "different Git object formats"},
		{"abbreviated-ids", revA[:8], revB[:8], "full Git object IDs"},
		{"nonhex-id", revA, strings.Repeat("z", 40), "full Git object IDs"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := newProver()
			p.client.Transport = roundTripFunc(func(*http.Request) (*http.Response, error) {
				t.Error("incompatible object IDs reached the proof network")
				return nil, fmt.Errorf("unexpected network request")
			})
			got := p.prove(t.Context(), pin{source: sourceURL, rev: tc.old}, pin{source: sourceURL, rev: tc.new})
			if got.kind != unknown || !strings.Contains(got.reason, tc.reason) {
				t.Fatalf("invalid revisions were not rejected: %+v", got)
			}
		})
	}
}

func mockArchiveProof(t *testing.T, handler http.HandlerFunc) prover {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	endpoint, err := url.Parse(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	p := newProver()
	p.githubAPI = server.URL
	transport := p.client.Transport
	p.client.Transport = roundTripFunc(func(req *http.Request) (*http.Response, error) {
		switch req.URL.Host {
		case "api.flakehub.com", "releases.nixos.org", endpoint.Host:
			clone := req.Clone(req.Context())
			clone.URL.Scheme, clone.URL.Host = endpoint.Scheme, endpoint.Host
			return transport.RoundTrip(clone)
		default:
			t.Errorf("unexpected network target %q", req.URL.Host)
			return nil, fmt.Errorf("unexpected network target")
		}
	})
	return p
}

func TestFlakeHubArchiveEvidence(t *testing.T) {
	for _, tc := range []struct {
		name, metadataRev, repo, version, linkURL, linkRev, reason string
		big, base, skipLink                                        bool
		status                                                     int
		want                                                       verdict
	}{
		{name: "pinned-release-can-prove-forward", want: forward},
		{name: "old-publication-can-prove-forward", base: true, want: forward},
		{name: "older-archive-claims-newer-revision", metadataRev: revA, reason: "release does not match", want: approval},
		{name: "older-base-archive-claims-newer-revision", base: true, metadataRev: revB, reason: "base FlakeHub release does not match", want: approval},
		{name: "different-backing-repo", repo: "https://github.com/other/project", reason: "release does not match", want: approval},
		{name: "different-release-version", version: "2.0.0", reason: "release does not match", want: approval},
		{name: "different-immutable-archive", linkURL: fixtureFlakeHubOld, reason: "immutable link does not match", want: approval},
		{name: "different-immutable-revision", linkRev: revA, reason: "immutable link does not match", want: approval},
		{name: "missing-immutable-link", skipLink: true, reason: "did not provide an immutable archive link", want: unknown},
		{name: "missing-archive", status: http.StatusNotFound, reason: "HTTP 404", want: approval},
		{name: "temporarily-unavailable-archive", status: http.StatusServiceUnavailable, reason: "HTTP 503", want: unknown},
		{name: "oversized-release-metadata", big: true, reason: "bounded archive metadata", want: unknown},
	} {
		t.Run(tc.name, func(t *testing.T) {
			old := pin{source: sourceURL, rev: revA, public: true}
			next := pin{source: sourceURL, rev: revB, public: true}
			url, rev, version := fixtureFlakeHubNew, revB, "1.1.0"
			if tc.base {
				url, rev, version = fixtureFlakeHubOld, revA, "1.0.0"
				old = archiveFixture(t, url, rev, fixtureHashOld)
			} else {
				next = archiveFixture(t, url, rev, fixtureHashNew)
			}
			value := func(test, normal string) string {
				if test != "" {
					return test
				}
				return normal
			}
			api := mockArchiveProof(t, func(w http.ResponseWriter, r *http.Request) {
				switch r.Method + " " + r.URL.Path {
				case "GET /version/example/project/" + version:
					padding := ""
					if tc.big {
						padding = strings.Repeat("x", 512<<10)
					}
					fmt.Fprintf(w, `{"repo_url":%q,"version":%q,"revision":%q,"readme":%q}`,
						value(tc.repo, sourceURL), value(tc.version, version), value(tc.metadataRev, rev), padding)
				case "HEAD " + strings.TrimPrefix(url, "https://api.flakehub.com"):
					if tc.status != 0 {
						w.WriteHeader(tc.status)
						return
					}
					w.Header().Set("Location", "https://flake-archives.flakehub.invalid/archive")
					if !tc.skipLink {
						w.Header().Set("Link", fmt.Sprintf(`<%s?rev=%s&revCount=42>; rel="immutable"`, value(tc.linkURL, url), value(tc.linkRev, rev)))
					}
					w.WriteHeader(http.StatusTemporaryRedirect)
				case "GET /repos/example/project/compare/" + revA + "..." + revB:
					if tc.want != forward {
						t.Error("unattested archive reached the Git ancestry check")
					}
					fmt.Fprintf(w, `{"base_commit":{"sha":%q},"merge_base_commit":{"sha":%q},"status":"ahead"}`, revA, revA)
				default:
					t.Errorf("unexpected request %s %s", r.Method, r.URL)
					http.NotFound(w, r)
				}
			})
			if got := api.prove(t.Context(), old, next); got.kind != tc.want || !strings.Contains(got.reason, tc.reason) {
				t.Fatalf("FlakeHub archive evidence: got %+v, want %v with reason containing %q", got, tc.want, tc.reason)
			}
		})
	}
}

func TestNixReleaseRequiresFullArchiveRevision(t *testing.T) {
	const repo = "https://github.com/nixos/nixpkgs"
	const path = "/nixos/unstable/nixos-27.05pre1137158.bbbbbbbbbbbb/"
	old := pin{source: repo, rev: revA, public: true}
	next := archiveFixture(t, "https://releases.nixos.org"+path+"nixexprs.tar.xz", revB, fixtureHashNew)
	for _, tc := range []struct {
		name, revision string
		want           verdict
	}{
		{"attested-release", revB, forward},
		{"full-revision-mismatch-despite-matching-prefix", revB[:12] + revC[12:], approval},
		{"missing-revision-evidence", "not a revision", unknown},
	} {
		t.Run(tc.name, func(t *testing.T) {
			api := mockArchiveProof(t, func(w http.ResponseWriter, r *http.Request) {
				switch r.Method + " " + r.URL.Path {
				case "GET " + path + "git-revision":
					fmt.Fprintln(w, tc.revision)
				case "GET /repos/nixos/nixpkgs/compare/" + revA + "..." + revB:
					if tc.want != forward {
						t.Error("unattested release reached the Git ancestry check")
					}
					fmt.Fprintf(w, `{"base_commit":{"sha":%q},"merge_base_commit":{"sha":%q},"status":"ahead"}`, revA, revA)
				default:
					t.Errorf("unexpected request %s %s", r.Method, r.URL)
					http.NotFound(w, r)
				}
			})
			if got := api.prove(t.Context(), old, next); got.kind != tc.want {
				t.Fatalf("NixOS archive evidence: got %+v, want %v", got, tc.want)
			}
		})
	}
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
