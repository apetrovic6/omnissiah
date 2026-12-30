package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

type gitLimits struct {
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

func (g gitRepo) fetchCommits(ctx context.Context, remote, bound string, revisions ...string) error {
	// Fetch commit objects only: ancestry needs neither trees nor blobs.
	// An empty bound fetches everything the remote finds missing.
	args := []string{"-c", "http.followRedirects=false", "-c", "http.proxy=", "-c", "protocol.version=2",
		"fetch", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", "--no-auto-maintenance", "--filter=tree:0"}
	if bound != "" {
		args = append(args, bound)
	}
	args = append(args, "--", remote)
	// One ref per revision: updating a ref would make Git walk history
	// that the proof repository deliberately does not have.
	for _, rev := range revisions {
		args = append(args, rev+":refs/heads/"+rev)
	}
	_, err := g.run(ctx, 4096, args...)
	return err
}

// gitProof decides ancestry the way a compare API does, from commit
// objects only. For each direction a fresh repository holds just one
// revision, at depth 1 but not marked shallow, and fetches the other. The
// remote then negotiates that revision as common and sends exactly the
// commits reachable from the other that are not its ancestors. Every
// commit on a path back to the held revision is such a commit, so a path
// arrives in full whenever one exists, and its absence after a complete
// fetch is evidence too. The transfer is proportional to the move, not to
// the repository's history, and no depth or date has to be guessed.
func (p prover) gitProof(ctx context.Context, remote, old, new string) proof {
	ctx, cancel := context.WithTimeout(ctx, p.git.timeout)
	defer cancel()
	scratch, err := os.MkdirTemp("", "flake-ancestry-")
	if err != nil {
		return proof{unknown, "could not create a temporary Git repository"}
	}
	defer os.RemoveAll(scratch)
	loopback, bridge, stop, err := startRelay(ctx, remote, p.client, p.git.transfer, p.git.timeout)
	if err != nil {
		return proof{unknown, "could not start the Git transfer relay"}
	}
	defer stop()
	format := "sha1"
	if len(old) == 64 {
		format = "sha256"
	}

	// reaches reports whether descendant's history contains ancestor.
	// A *proof result ends the proof: the budget or the relay failed.
	reaches := func(name, ancestor, descendant string) (bool, error, *proof) {
		g := proofRepo(filepath.Join(scratch, name))
		if err := os.Mkdir(g.dir, 0o700); err != nil {
			return false, nil, &proof{unknown, "could not create a temporary Git repository"}
		}
		if _, err := g.run(ctx, 512, "init", "--quiet", "--bare", "--template=", "--object-format="+format); err != nil {
			return false, nil, &proof{unknown, fmt.Sprintf("cannot initialize temporary Git repository: %v", err)}
		}
		fetchErr := g.fetchCommits(ctx, loopback, "--depth=1", ancestor)
		if fetchErr == nil {
			// The held commit must count as complete, or Git would send
			// its whole history instead of negotiating it as common.
			fetchErr = os.Remove(filepath.Join(g.dir, "shallow"))
		}
		if fetchErr == nil {
			fetchErr = g.fetchCommits(ctx, loopback, "", descendant)
		}
		switch reason := bridge.failure(); {
		case ctx.Err() != nil:
			return false, nil, &proof{unknown, "Git ancestry time budget exhausted"}
		case reason != "":
			return false, nil, &proof{unknown, reason}
		case fetchErr != nil:
			// A descendant that is already an ancestor of the held commit
			// has nothing to send; the other direction will show it.
			return false, fetchErr, nil
		}
		found, err := g.reachable(ctx, descendant, ancestor)
		if err != nil {
			return false, nil, &proof{unknown, fmt.Sprintf("could not read the fetched Git history: %v", err)}
		}
		return found, nil, nil
	}

	ahead, aheadErr, failed := reaches("forward", old, new)
	if failed != nil {
		return *failed
	}
	if ahead {
		return proof{forward, ""}
	}
	behindBase, behindErr, failed := reaches("backward", new, old)
	if failed != nil {
		return *failed
	}
	switch {
	case behindBase:
		return proof{behind, "candidate is an ancestor of the base revision"}
	case aheadErr == nil && behindErr == nil:
		return proof{diverged, "neither revision is an ancestor of the other in the fetched Git history"}
	}
	return proof{unknown, fmt.Sprintf("could not fetch both exact Git revisions: %v", errors.Join(aheadErr, behindErr))}
}

// reachable walks the parents of from, among the commits present, and
// reports whether target is among them. Parents the remote did not send
// are ancestors of the commit held before the fetch, and are skipped.
func (g gitRepo) reachable(ctx context.Context, from, target string) (bool, error) {
	objects, err := g.run(ctx, 64<<20, "cat-file", "--batch-all-objects", "--unordered", "--batch-check=%(objecttype) %(objectname)")
	if err != nil {
		return false, err
	}
	var commits bytes.Buffer
	for line := range strings.SplitSeq(string(objects), "\n") {
		if id, ok := strings.CutPrefix(line, "commit "); ok {
			commits.WriteString(id + "\n")
		}
	}
	cmd := exec.CommandContext(ctx, "git", "log", "--no-walk=unsorted", "--stdin", "--format=%H %P")
	cmd.Dir, cmd.Env, cmd.Stdin = g.dir, g.env, &commits
	out := limitedBuffer{remaining: 64 << 20}
	cmd.Stdout = &out
	if err := cmd.Run(); err != nil || out.truncated {
		return false, fmt.Errorf("git log: %v", err)
	}
	parents := make(map[string][]string)
	for line := range strings.SplitSeq(out.buf.String(), "\n") {
		if ids := strings.Fields(line); len(ids) > 0 {
			parents[ids[0]] = ids[1:]
		}
	}
	queue, seen := []string{from}, map[string]bool{from: true}
	for len(queue) > 0 {
		id := queue[0]
		queue = queue[1:]
		if id == target {
			return true, nil
		}
		for _, parent := range parents[id] {
			if !seen[parent] {
				seen[parent] = true
				queue = append(queue, parent)
			}
		}
	}
	return false, nil
}

// startRelay serves a loopback smart-HTTP endpoint for Git. Git fetch has
// no wire-byte limit, so the relay restricts it to the upload-pack endpoints
// of the chosen, credential-free remote and enforces one cumulative
// transfer budget across all of a proof's fetches.
func startRelay(ctx context.Context, remote string, client *http.Client, transfer int64, timeout time.Duration) (string, *gitHTTP, func(), error) {
	bridge := &gitHTTP{remote: remote, client: client, remaining: transfer}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return "", nil, nil, err
	}
	server := &http.Server{
		Handler:           bridge,
		ReadHeaderTimeout: time.Second,
		ReadTimeout:       timeout,
		WriteTimeout:      timeout,
		MaxHeaderBytes:    16 << 10,
		BaseContext:       func(net.Listener) context.Context { return ctx },
	}
	go server.Serve(listener)
	return "http://" + listener.Addr().String(), bridge, func() { server.Close() }, nil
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
		if r.Header.Get("Content-Encoding") == "gzip" {
			if request, err = gunzip(request, requestLimit<<4); err != nil {
				fail("could not decode the Git upload-pack request")
				return
			}
		} else if r.Header.Get("Content-Encoding") != "" {
			fail("unsupported Git upload-pack request encoding")
			return
		}
		if request, err = withoutThinPack(request); err != nil {
			fail("malformed Git upload-pack request")
			return
		}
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
	// Git gzips a negotiation over 1024 bytes. The relay forwards it decoded
	// (see above), so the encoding header must not travel with it.
	// gitlab.gnome.org answers 406 unless the User-Agent is Git's.
	for _, name := range []string{"Accept", "Content-Type", "Git-Protocol", "User-Agent"} {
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

func gunzip(body []byte, limit int64) ([]byte, error) {
	reader, err := gzip.NewReader(bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	defer reader.Close()
	decoded, err := io.ReadAll(io.LimitReader(reader, limit+1))
	if err == nil && int64(len(decoded)) > limit {
		err = errors.New("decoded request too large")
	}
	return decoded, err
}

// withoutThinPack removes the thin-pack capability from an upload-pack
// request. A thin pack may hold deltas against objects that only a real
// clone of the held revision's history would have; the proof repository
// has the commit alone, so it needs a self-contained pack.
func withoutThinPack(request []byte) ([]byte, error) {
	var out bytes.Buffer
	for len(request) > 0 {
		if len(request) < 4 {
			return nil, errors.New("truncated pkt-line")
		}
		size, err := strconv.ParseUint(string(request[:4]), 16, 16)
		if err != nil || size == 3 || int(size) > len(request) {
			return nil, errors.New("invalid pkt-line length")
		}
		if size < 4 { // flush, delimiter or response end
			out.Write(request[:4])
			request = request[4:]
			continue
		}
		line := string(request[4:size])
		request = request[size:]
		content, newline := strings.CutSuffix(line, "\n")
		if content == "thin-pack" { // protocol v2 argument
			continue
		}
		if strings.HasPrefix(content, "want ") { // protocol v0 capabilities
			fields := strings.Fields(content)
			content = strings.Join(slices.DeleteFunc(fields, func(f string) bool { return f == "thin-pack" }), " ")
			if newline {
				content += "\n"
			}
			line = content
		}
		fmt.Fprintf(&out, "%04x%s", len(line)+4, line)
	}
	return out.Bytes(), nil
}
