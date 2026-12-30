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
	"strconv"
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
	oldest = fixtureCommit(t, g, []byte("first tree"), "first revision")
	for i := range commits - 1 {
		newest = fixtureCommit(t, g, fmt.Appendf(nil, "tree %d", i), fmt.Sprintf("revision %d", i))
	}
	fixtureGit(t, g, "checkout", "--quiet", "-b", "fork", oldest)
	fork = fixtureCommit(t, g, []byte("fork tree"), "forked revision")
	return serveGit(t, g, filtered, observe), oldest, newest, fork
}

func serveGit(t *testing.T, g gitRepo, filtered bool, observe func(*http.Request)) string {
	t.Helper()
	return serveGitCounting(t, g, filtered, observe, new(atomic.Int64))
}

type countingWriter struct {
	http.ResponseWriter
	n *atomic.Int64
}

func (w countingWriter) Write(b []byte) (int, error) {
	w.n.Add(int64(len(b)))
	return w.ResponseWriter.Write(b)
}

func serveGitCounting(t *testing.T, g gitRepo, filtered bool, observe func(*http.Request), served *atomic.Int64) string {
	t.Helper()
	fixtureGit(t, g, "config", "uploadpack.allowReachableSHA1InWant", "true")
	if filtered {
		fixtureGit(t, g, "config", "uploadpack.allowFilter", "true")
	}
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
		backend.ServeHTTP(countingWriter{w, served}, r)
	}))
	t.Cleanup(server.Close)
	return server.URL + "/" + filepath.Base(g.dir) + "/.git"
}

// uploadRequest returns an upload-pack request body, decompressed if
// needed, and restores the body for the backend.
func uploadRequest(t *testing.T, r *http.Request) []byte {
	if r.Method != http.MethodPost {
		return nil
	}
	raw, err := io.ReadAll(r.Body)
	if err != nil {
		t.Error(err)
		return nil
	}
	r.Body = io.NopCloser(bytes.NewReader(raw))
	if r.Header.Get("Content-Encoding") != "gzip" {
		return raw
	}
	decoded, err := gzip.NewReader(bytes.NewReader(raw))
	if err != nil {
		t.Error(err)
		return nil
	}
	defer decoded.Close()
	request, err := io.ReadAll(decoded)
	if err != nil {
		t.Error(err)
	}
	return request
}

func TestGitProofs(t *testing.T) {
	remote, oldest, newest, fork := fixtureHTTPGit(t, true, 6, nil)
	for _, tc := range []struct {
		name, old, new string
		transfer       int64
		want           verdict
		reason         string
	}{
		{"forward", oldest, newest, 1 << 20, forward, ""},
		{"reverse-proof", newest, oldest, 1 << 20, behind, "ancestor of the base"},
		{"diverged", newest, fork, 1 << 20, diverged, "neither revision is an ancestor"},
		{"unavailable-object", oldest, revA, 1 << 20, unknown, "fetch both exact"},
		{"transfer-exhausted", oldest, newest, 32, unknown, "transfer budget"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := newProver()
			p.git.transfer = tc.transfer
			got := p.gitProof(t.Context(), remote, tc.old, tc.new)
			if got.kind != tc.want || !strings.Contains(got.reason, tc.reason) {
				t.Fatalf("got %+v, want verdict=%v and reason containing %q", got, tc.want, tc.reason)
			}
		})
	}
}

// linearHistory serves one linear branch of n commits and returns their
// IDs, oldest first, and a count of the bytes the server has sent.
func linearHistory(t *testing.T, n int) (string, []string, *atomic.Int64) {
	t.Helper()
	g := fixtureRepo(t)
	var stream bytes.Buffer
	for i := range n {
		fmt.Fprintf(&stream, "commit refs/heads/fixture\nmark :%d\ncommitter fixture <fixture@localhost> %d +0000\ndata %d\n%d\n", i+1, 1_700_000_000+i*60, len(strconv.Itoa(i))+1, i)
		if i > 0 {
			fmt.Fprintf(&stream, "from :%d\n", i)
		}
	}
	cmd := exec.CommandContext(t.Context(), "git", "fast-import", "--quiet")
	cmd.Dir, cmd.Env, cmd.Stdin = g.dir, g.env, &stream
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("fast-import: %v\n%s", err, out)
	}
	ids := strings.Fields(fixtureGit(t, g, "rev-list", "--reverse", "refs/heads/fixture"))
	if len(ids) != n {
		t.Fatalf("fixture has %d commits, want %d", len(ids), n)
	}
	served := new(atomic.Int64)
	return serveGitCounting(t, g, true, nil, served), ids, served
}

// A weekly nixpkgs move is thousands of commits. Its proof must fetch the
// range between the two revisions, not a depth ladder or the history.
func TestGitProofOfLargeMoveFetchesOnlyTheRange(t *testing.T) {
	remote, ids, served := linearHistory(t, 6000)
	full := proofRepo(t.TempDir())
	fixtureGit(t, full, "init", "--quiet", "--bare", "--template=")
	served.Store(0)
	if err := full.fetchCommits(t.Context(), remote, "", ids[len(ids)-1]); err != nil {
		t.Fatal(err)
	}
	history := served.Load()
	for _, tc := range []struct {
		name     string
		old, new int
		want     verdict
	}{
		{"forward", 4800, 5999, forward},
		{"behind", 5999, 4800, behind},
	} {
		t.Run(tc.name, func(t *testing.T) {
			served.Store(0)
			got := newProver().gitProof(t.Context(), remote, ids[tc.old], ids[tc.new])
			if got.kind != tc.want || served.Load() > history/3 {
				t.Fatalf("got %+v after %d of %d history bytes, want %v from the range alone", got, served.Load(), history, tc.want)
			}
		})
	}
}

func TestGitRelayRequestsSelfContainedPacks(t *testing.T) {
	var forwarded []byte
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		forwarded, _ = io.ReadAll(r.Body)
		if r.Header.Get("Content-Encoding") != "" {
			t.Errorf("decoded request forwarded with Content-Encoding %q", r.Header.Get("Content-Encoding"))
		}
		if got := r.Header.Get("User-Agent"); got != "git/test" {
			t.Errorf("forwarded User-Agent %q, want Git's own", got)
		}
		w.Header().Set("Content-Type", "application/x-git-upload-pack-result")
		fmt.Fprint(w, "0000")
	}))
	defer upstream.Close()
	pkt := func(s string) string { return fmt.Sprintf("%04x%s", len(s)+4, s) }
	v2 := pkt("command=fetch\n") + "0001" + pkt("thin-pack\n") + pkt("ofs-delta\n") + pkt("want "+revA+"\n") + pkt("done\n") + "0000"
	v0 := pkt("want "+revA+" multi_ack_detailed thin-pack side-band-64k ofs-delta\n") + "0000" + pkt("done\n")
	var compressed bytes.Buffer
	zw := gzip.NewWriter(&compressed)
	fmt.Fprint(zw, v2)
	zw.Close()
	for _, tc := range []struct {
		name, body, encoding, want string
	}{
		{"protocol-v2", v2, "", pkt("command=fetch\n") + "0001" + pkt("ofs-delta\n") + pkt("want "+revA+"\n") + pkt("done\n") + "0000"},
		{"gzipped", compressed.String(), "gzip", pkt("command=fetch\n") + "0001" + pkt("ofs-delta\n") + pkt("want "+revA+"\n") + pkt("done\n") + "0000"},
		{"protocol-v0", v0, "", pkt("want "+revA+" multi_ack_detailed side-band-64k ofs-delta\n") + "0000" + pkt("done\n")},
	} {
		t.Run(tc.name, func(t *testing.T) {
			g := &gitHTTP{remote: upstream.URL, client: newProver().client, remaining: 1 << 20}
			req := httptest.NewRequest("POST", "/git-upload-pack", strings.NewReader(tc.body))
			req.Header.Set("User-Agent", "git/test")
			if tc.encoding != "" {
				req.Header.Set("Content-Encoding", tc.encoding)
			}
			out := httptest.NewRecorder()
			g.ServeHTTP(out, req)
			if out.Code != http.StatusOK || string(forwarded) != tc.want {
				t.Fatalf("HTTP %d (%s); forwarded %q, want %q", out.Code, g.failure(), forwarded, tc.want)
			}
		})
	}
}

func TestDeepGitFetchRelaysGzippedNegotiation(t *testing.T) {
	var size atomic.Int64
	remote, oldest, newest, _ := fixtureHTTPGit(t, true, 70, func(r *http.Request) {
		// The relay forwards the request decoded.
		request := uploadRequest(t, r)
		if len(request) > 1024 && bytes.Contains(request, []byte("command=fetch")) && bytes.Contains(request, []byte("have ")) {
			size.Store(int64(len(request)))
		}
	})
	p := newProver()
	loopback, bridge, stop, err := startRelay(t.Context(), remote, p.client, 1<<20, 10*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	g := proofRepo(t.TempDir())
	fixtureGit(t, g, "init", "--quiet", "--bare", "--template=")
	// Deepening sends one "have" per local commit: more than 1024 bytes,
	// which Git compresses.
	for _, depth := range []string{"--depth=32", "--depth=128"} {
		if err := g.fetchCommits(t.Context(), loopback, depth, oldest, newest); err != nil {
			t.Fatalf("%s: %v (relay: %s)", depth, err, bridge.failure())
		}
	}
	if _, err := g.run(t.Context(), 64, "merge-base", "--is-ancestor", oldest, newest); err != nil || size.Load() <= 1024 {
		t.Fatalf("a gzipped Git request > 1024 bytes must pass the relay: %v (observed %d bytes)", err, size.Load())
	}
}

func TestRateLimitedGitHubIsAskedOnceAndPairsAreCached(t *testing.T) {
	var fetches atomic.Int64
	remote, oldest, newest, fork := fixtureHTTPGit(t, true, 6, func(r *http.Request) {
		if r.Method == http.MethodPost {
			fetches.Add(1)
		}
	})
	upstream, err := url.Parse(remote)
	if err != nil {
		t.Fatal(err)
	}
	var compares atomic.Int64
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		compares.Add(1)
		http.Error(w, "slow down", http.StatusTooManyRequests)
	}))
	defer api.Close()
	p := newProver()
	p.githubAPI = api.URL
	p.client.Transport = rewriteGitHub{p.client.Transport, upstream}
	at := func(rev string) pin { return pin{source: sourceURL, rev: rev, public: true} }

	if got := p.prove(t.Context(), at(oldest), at(newest)); got.kind != forward || compares.Load() != 1 {
		t.Fatalf("rate-limited compare must fall back to Git once: %+v, %d API calls", got, compares.Load())
	}
	before := fetches.Load()
	if got := p.prove(t.Context(), at(oldest), at(newest)); got.kind != forward || fetches.Load() != before {
		t.Fatalf("repeated pair was proven again: %+v", got)
	}
	if got := p.prove(t.Context(), at(newest), at(oldest)); got.kind != behind || fetches.Load() != before {
		t.Fatalf("reverse of a proven pair was proven again: %+v", got)
	}
	if got := p.prove(t.Context(), at(oldest), at(fork)); got.kind != forward || compares.Load() != 1 {
		t.Fatalf("a rate-limited run asked the GitHub API again: %+v, %d API calls", got, compares.Load())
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
	if err := g.fetchCommits(t.Context(), redirect.URL, "--depth=4", oldest, newest); err == nil || !strings.Contains(err.Error(), "307") {
		t.Fatalf("Git must reject redirects from the relay: %v", err)
	}
}

func TestGitProofDisallowsNonHTTPTransport(t *testing.T) {
	upstream := fixtureRepo(t)
	rev := fixtureCommit(t, upstream, []byte("fixture tree"), "revision")
	g := proofRepo(t.TempDir())
	fixtureGit(t, g, "init", "--quiet", "--bare", "--template=")
	remote := (&url.URL{Scheme: "file", Path: upstream.dir}).String()
	if err := g.fetchCommits(t.Context(), remote, "--depth=4", rev, rev); err == nil || !strings.Contains(err.Error(), "transport 'file' not allowed") {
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
				// Like the live API: "=<version>" is that exact release, while a
				// bare version is a requirement answered by the newest release.
				if requirement, ok := strings.CutPrefix(r.URL.Path, "/version/example/project/"); ok && !strings.HasPrefix(requirement, "=") {
					fmt.Fprintf(w, `{"repo_url":%q,"version":"1.1.0","revision":%q}`, sourceURL, revB)
					return
				}
				switch r.Method + " " + r.URL.Path {
				case "GET /version/example/project/=" + version:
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

func TestGitHubCompareFollowsOnlyAMovedRepositorysStableID(t *testing.T) {
	pair := "/compare/" + revA + "..." + revB + "?per_page=1"
	for _, tc := range []struct {
		name, location string
		status         int
		want           verdict
	}{
		{"renamed-repository", "/repositories/42" + pair, http.StatusMovedPermanently, forward},
		{"other-comparison", "/repositories/42/compare/" + revC + "..." + revB + "?per_page=1", http.StatusMovedPermanently, unknown},
		{"other-endpoint", "/repos/other/project" + pair, http.StatusMovedPermanently, unknown},
		{"temporary-redirect", "/repositories/42" + pair, http.StatusFound, unknown},
		{"non-numeric-id", "/repositories/x42" + pair, http.StatusMovedPermanently, unknown},
		{"repeated-redirect", "/repositories/43" + pair, http.StatusMovedPermanently, unknown},
		{"other-host", "https://api.example.invalid/repositories/42" + pair, http.StatusMovedPermanently, unknown},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var server *httptest.Server
			server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch r.URL.RequestURI() {
				case "/repos/example/project" + pair:
					location := tc.location
					if strings.HasPrefix(location, "/") {
						location = server.URL + location
					}
					w.Header().Set("Location", location)
					w.WriteHeader(tc.status)
				case "/repositories/43" + pair:
					w.Header().Set("Location", server.URL+"/repositories/42"+pair)
					w.WriteHeader(http.StatusMovedPermanently)
				case "/repositories/42" + pair:
					if tc.want != forward && tc.name != "repeated-redirect" {
						t.Error("followed a redirect that is not the moved repository's stable ID")
					}
					fmt.Fprintf(w, `{"base_commit":{"sha":%q},"merge_base_commit":{"sha":%q},"status":"ahead"}`, revA, revA)
				default:
					t.Errorf("unexpected request %s", r.URL)
					http.NotFound(w, r)
				}
			}))
			defer server.Close()
			p := newProver()
			p.githubAPI = server.URL
			if got, fallback := p.githubCompare(t.Context(), "example/project", revA, revB); got.kind != tc.want || fallback {
				t.Fatalf("got %+v, fallback=%v; want %v", got, fallback, tc.want)
			}
		})
	}
}

func TestUnprovenMoveWithoutTheAPISaysToRetry(t *testing.T) {
	remote, oldest, newest, _ := fixtureHTTPGit(t, true, 6, nil)
	upstream, err := url.Parse(remote)
	if err != nil {
		t.Fatal(err)
	}
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "slow down", http.StatusTooManyRequests)
	}))
	defer api.Close()
	p := newProver()
	p.githubAPI = api.URL
	p.git.transfer = 64 // far too little for the move
	p.client.Transport = rewriteGitHub{p.client.Transport, upstream}
	got := p.prove(t.Context(), pin{source: sourceURL, rev: oldest, public: true}, pin{source: sourceURL, rev: newest, public: true})
	if got.kind != unknown || !strings.Contains(got.reason, "transfer budget") || !strings.HasSuffix(got.reason, needsGitHubAPI) {
		t.Fatalf("an unproven move must say to re-run with the API: %+v", got)
	}
}

// An undecided comparison is asked again, and a 5xx is not a rate limit:
// the next request still goes to the API.
func TestUnknownIsNotCachedAndServerErrorsAreNotRateLimits(t *testing.T) {
	remote, _, _, _ := fixtureHTTPGit(t, true, 2, nil)
	upstream, err := url.Parse(remote)
	if err != nil {
		t.Fatal(err)
	}
	var compares atomic.Int64
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if compares.Add(1) == 1 {
			http.Error(w, "unavailable", http.StatusServiceUnavailable)
			return
		}
		fmt.Fprintf(w, `{"base_commit":{"sha":%q},"merge_base_commit":{"sha":%q},"status":"ahead"}`, revA, revA)
	}))
	defer api.Close()
	p := newProver()
	p.githubAPI = api.URL
	p.git.transfer = 64 // the Git fallback cannot decide either
	p.client.Transport = rewriteGitHub{p.client.Transport, upstream}
	old, next := pin{source: sourceURL, rev: revA, public: true}, pin{source: sourceURL, rev: revB, public: true}
	if got := p.prove(t.Context(), old, next); got.kind != unknown {
		t.Fatalf("first comparison: %+v", got)
	}
	if got := p.prove(t.Context(), old, next); got.kind != forward || compares.Load() != 2 {
		t.Fatalf("second comparison: %+v after %d API calls", got, compares.Load())
	}
}

func TestCachedBehindAnswersTheReverseAsForward(t *testing.T) {
	var compares atomic.Int64
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		compares.Add(1)
		fmt.Fprintf(w, `{"base_commit":{"sha":%q},"merge_base_commit":{"sha":%q},"status":"behind"}`, revB, revA)
	}))
	defer api.Close()
	p := newProver()
	p.githubAPI = api.URL
	at := func(rev string) pin { return pin{source: sourceURL, rev: rev, public: true} }
	if got := p.prove(t.Context(), at(revB), at(revA)); got.kind != behind {
		t.Fatalf("first comparison: %+v", got)
	}
	if got := p.prove(t.Context(), at(revA), at(revB)); got.kind != forward || compares.Load() != 1 {
		t.Fatalf("reverse of a cached rollback: %+v after %d API calls", got, compares.Load())
	}
}

func TestGitProofFetchesCommitsOnly(t *testing.T) {
	remote, _, newest, _ := fixtureHTTPGit(t, true, 4, nil)
	g := proofRepo(t.TempDir())
	fixtureGit(t, g, "init", "--quiet", "--bare", "--template=")
	if err := g.fetchCommits(t.Context(), remote, "", newest); err != nil {
		t.Fatal(err)
	}
	types := fixtureGit(t, g, "cat-file", "--batch-all-objects", "--batch-check=%(objecttype)")
	if strings.Trim(strings.ReplaceAll(types, "commit", ""), "\n") != "" {
		t.Fatalf("the proof fetched more than commits:\n%s", types)
	}
}

func TestGitRelayRejectsMalformedRequests(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Error("a malformed request reached the upstream")
	}))
	defer upstream.Close()
	var bomb bytes.Buffer
	zw := gzip.NewWriter(&bomb)
	zw.Write(make([]byte, 2<<20))
	zw.Close()
	for _, tc := range []struct{ name, body, encoding, reason string }{
		{"decoded-size-limit", bomb.String(), "gzip", "could not decode"},
		{"unsupported-encoding", "0000", "deflate", "unsupported Git upload-pack request encoding"},
		{"reserved-length", "0003", "", "malformed"},
		{"truncated-line", "00ffwant", "", "malformed"},
		{"truncated-length", "00", "", "malformed"},
		{"not-hexadecimal", "zzzzwant", "", "malformed"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			g := &gitHTTP{remote: upstream.URL, client: newProver().client, remaining: 1 << 20}
			req := httptest.NewRequest("POST", "/git-upload-pack", strings.NewReader(tc.body))
			if tc.encoding != "" {
				req.Header.Set("Content-Encoding", tc.encoding)
			}
			out := httptest.NewRecorder()
			g.ServeHTTP(out, req)
			if out.Code != http.StatusBadGateway || !strings.Contains(g.failure(), tc.reason) {
				t.Fatalf("HTTP %d, reason %q; want %q", out.Code, g.failure(), tc.reason)
			}
		})
	}
}
