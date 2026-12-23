package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"os"
	"os/exec"
	"strconv"
	"sync"
	"time"
)

type gitLimits struct {
	depths   []int
	timeout  time.Duration
	transfer int64
}

func proofRepo(dir string) gitRepo {
	return gitRepo{dir: dir, env: []string{
		"PATH=" + os.Getenv("PATH"), "HOME=" + dir, "XDG_CONFIG_HOME=" + dir,
		"LANG=C", "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=" + os.DevNull,
		"GIT_NO_LAZY_FETCH=1", "GIT_NO_REPLACE_OBJECTS=1", "GIT_ALLOW_PROTOCOL=http", "GIT_TERMINAL_PROMPT=0",
	}}
}

func (g gitRepo) fetchExact(ctx context.Context, remote, old, new string, depth int) error {
	_, err := g.run(ctx, 4096, "-c", "http.followRedirects=false", "-c", "http.proxy=", "-c", "protocol.version=2",
		"fetch", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", "--no-auto-maintenance",
		"--depth="+strconv.Itoa(depth), "--filter=blob:none", "--", remote, old+":refs/heads/old", new+":refs/heads/new")
	return err
}

func (p prover) gitProof(ctx context.Context, remote, old, new string) proof {
	ctx, cancel := context.WithTimeout(ctx, p.git.timeout)
	defer cancel()
	scratch, err := os.MkdirTemp("", "flake-ancestry-")
	if err != nil {
		return proof{unknown, "could not create a temporary Git repository"}
	}
	defer os.RemoveAll(scratch)
	g := proofRepo(scratch)
	format := "sha1"
	if len(old) == 64 {
		format = "sha256"
	}
	if _, err := g.run(ctx, 512, "init", "--quiet", "--bare", "--template=", "--object-format="+format); err != nil {
		return proof{unknown, fmt.Sprintf("cannot initialize temporary Git repository: %v", err)}
	}

	// Git fetch has no wire-byte limit. Restrict its loopback relay to the
	// smart HTTP upload-pack endpoints on the chosen, credential-free remote.
	// The relay enforces one cumulative transfer budget across all depths.
	bridge := &gitHTTP{remote: remote, client: p.client, remaining: p.git.transfer}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return proof{unknown, "could not start the Git transfer relay"}
	}
	server := &http.Server{
		Handler:           bridge,
		ReadHeaderTimeout: time.Second,
		ReadTimeout:       p.git.timeout,
		WriteTimeout:      p.git.timeout,
		MaxHeaderBytes:    16 << 10,
		BaseContext:       func(net.Listener) context.Context { return ctx },
	}
	defer server.Close()
	go server.Serve(listener)
	loopback := "http://" + listener.Addr().String()

	for _, depth := range p.git.depths {
		fetchErr := g.fetchExact(ctx, loopback, old, new, depth)
		if ctx.Err() != nil {
			return proof{unknown, "Git ancestry time budget exhausted"}
		}
		if reason := bridge.failure(); reason != "" {
			return proof{unknown, reason}
		}
		if fetchErr != nil {
			return proof{unknown, fmt.Sprintf("could not shallow-fetch both exact Git revisions (depth %d): %v", depth, fetchErr)}
		}

		for _, direction := range []struct {
			ancestor, descendant string
			result               proof
		}{
			{old, new, proof{forward, ""}},
			{new, old, proof{behind, "candidate is an ancestor of the base revision"}},
		} {
			_, err := g.run(ctx, 64, "merge-base", "--is-ancestor", direction.ancestor, direction.descendant)
			if err == nil {
				return direction.result
			}
			var exit *exec.ExitError
			if !errors.As(err, &exit) || exit.ExitCode() != 1 {
				return proof{unknown, fmt.Sprintf("local Git ancestry test failed: %v", err)}
			}
		}
		shallow, err := g.run(ctx, 64, "rev-parse", "--is-shallow-repository")
		if err != nil {
			return proof{unknown, fmt.Sprintf("could not inspect shallow boundaries: %v", err)}
		}
		if string(bytes.TrimSpace(shallow)) == "false" {
			return proof{diverged, "neither revision is an ancestor of the other in complete Git history"}
		}
	}
	return proof{unknown, fmt.Sprintf("could not prove ancestry within Git depth budget %v (history may be shallow)", p.git.depths)}
}

type gitHTTP struct {
	remote string
	client *http.Client

	mu        sync.Mutex
	remaining int64
	err       string
}

func (g *gitHTTP) failure() string {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.err
}

func (g *gitHTTP) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	var mediaType string
	switch {
	case r.Method == http.MethodGet && r.URL.Path == "/info/refs" && r.URL.RawQuery == "service=git-upload-pack":
		mediaType = "application/x-git-upload-pack-advertisement"
	case r.Method == http.MethodPost && r.URL.Path == "/git-upload-pack" && r.URL.RawQuery == "":
		mediaType = "application/x-git-upload-pack-result"
	default:
		http.NotFound(w, r)
		return
	}

	g.mu.Lock()
	defer g.mu.Unlock()
	fail := func(reason string) {
		g.err = reason
		w.WriteHeader(http.StatusBadGateway)
	}
	if g.err != "" {
		w.WriteHeader(http.StatusBadGateway)
		return
	}
	var body io.Reader
	if r.Method == http.MethodPost {
		const requestLimit = 64 << 10
		limit := min(requestLimit, g.remaining)
		request, err := io.ReadAll(io.LimitReader(r.Body, limit))
		if err != nil || int64(len(request)) == limit {
			fail("Git upload-pack request exceeded its transfer budget or could not be read")
			return
		}
		g.remaining -= int64(len(request))
		body = bytes.NewReader(request)
	}
	target := g.remote + r.URL.Path
	if r.URL.RawQuery != "" {
		target += "?" + r.URL.RawQuery
	}
	req, err := http.NewRequestWithContext(r.Context(), r.Method, target, body)
	if err != nil {
		fail("could not construct Git upload-pack request")
		return
	}
	// Git may gzip a buffered upload-pack negotiation, including during
	// deepening. The body and its encoding header must travel together.
	for _, name := range []string{"Accept", "Content-Type", "Content-Encoding", "Git-Protocol"} {
		if value := r.Header.Get(name); value != "" {
			req.Header.Set(name, value)
		}
	}
	req.Header.Set("Accept-Encoding", "identity")
	resp, err := g.client.Do(req)
	if err != nil {
		fail("Git upload-pack request failed")
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		fail(fmt.Sprintf("Git upload-pack returned HTTP %d", resp.StatusCode))
		return
	}
	actualType, _, _ := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	if actualType != mediaType || (resp.Header.Get("Content-Encoding") != "" && resp.Header.Get("Content-Encoding") != "identity") {
		fail("remote did not return an uncompressed smart HTTP Git response")
		return
	}
	if resp.ContentLength >= g.remaining {
		fail("Git ancestry transfer budget exhausted")
		return
	}
	w.Header().Set("Content-Type", mediaType)
	if resp.ContentLength >= 0 {
		w.Header().Set("Content-Length", strconv.FormatInt(resp.ContentLength, 10))
	}
	w.WriteHeader(http.StatusOK)
	n, err := io.Copy(w, io.LimitReader(resp.Body, g.remaining))
	g.remaining -= n
	if g.remaining == 0 {
		g.err = "Git ancestry transfer budget exhausted"
	} else if err != nil {
		g.err = "Git upload-pack transfer interrupted"
	}
}
