package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"
)

type verdict uint8

const (
	unknown verdict = iota
	forward
	behind
	diverged
	approval
)

type proof struct {
	kind   verdict
	reason string
}

type prover struct {
	client    *http.Client
	githubAPI string
	git       gitLimits
	cache     *proofCache
}

// One run often compares the same repository pair through several inputs.
// Ask once, and stop asking the GitHub API once it has rate-limited the run.
type proofCache struct {
	mu            sync.Mutex
	ancestry      map[[3]string]proof
	githubLimited bool
}

func newProver() prover {
	// Do not take proxy credentials, credential helpers, URL rewrite rules,
	// cookies, or redirect targets from the invoking user's environment.
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.Proxy = nil
	transport.DisableCompression = true
	transport.ResponseHeaderTimeout = 8 * time.Second
	transport.MaxResponseHeaderBytes = 32 << 10
	return prover{
		client: &http.Client{
			Transport: transport,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		},
		githubAPI: "https://api.github.com",
		cache:     &proofCache{ancestry: make(map[[3]string]proof)},
		git: gitLimits{
			timeout:  30 * time.Second,
			transfer: 64 << 20,
		},
	}
}

func (p prover) prove(ctx context.Context, old, new pin) proof {
	if !objectID.MatchString(old.rev) || !objectID.MatchString(new.rev) {
		return proof{unknown, "expected full Git object IDs"}
	}
	if len(old.rev) != len(new.rev) {
		return proof{unknown, "revisions use different Git object formats"}
	}
	if result := p.attestArchive(ctx, new); result.kind != forward {
		result.reason = "candidate " + result.reason
		return result
	}
	if result := p.attestArchive(ctx, old); result.kind != forward {
		result.reason = "base " + result.reason
		return result
	}
	key := [3]string{old.source, old.rev, new.rev}
	if result, ok := p.cached(key); ok {
		return result
	}
	result := p.ancestry(ctx, old, new)
	if result.kind != unknown {
		p.cache.mu.Lock()
		p.cache.ancestry[key] = result
		p.cache.mu.Unlock()
	}
	return result
}

// cached returns a decided comparison of this pair, or of its reverse.
func (p prover) cached(key [3]string) (proof, bool) {
	p.cache.mu.Lock()
	defer p.cache.mu.Unlock()
	if result, ok := p.cache.ancestry[key]; ok {
		return result, true
	}
	switch reverse := p.cache.ancestry[[3]string{key[0], key[2], key[1]}]; reverse.kind {
	case forward:
		return proof{behind, "candidate is behind the base revision"}, true
	case behind:
		return proof{forward, ""}, true
	case diverged:
		return reverse, true
	}
	return proof{}, false
}

func (p prover) ancestry(ctx context.Context, old, new pin) proof {
	var apiFailure string
	if repo, ok := strings.CutPrefix(old.source, "https://github.com/"); ok {
		p.cache.mu.Lock()
		limited := p.cache.githubLimited
		p.cache.mu.Unlock()
		if limited {
			apiFailure = "GitHub compare is rate-limited for this run"
		} else {
			response, fallback := p.githubCompare(ctx, repo, old.rev, new.rev)
			if !fallback {
				return response
			}
			apiFailure = response.reason
		}
	}
	remote := old.source
	if remote != "https://spectrum-os.org/git/spectrum" {
		remote += ".git"
	}
	response := p.gitProof(ctx, remote, old.rev, new.rev)
	if apiFailure != "" && response.kind == unknown {
		// A large move, such as one stable nixpkgs release to the next,
		// exceeds the Git budget. Say what will work: a trailer won't.
		response.reason = apiFailure + "; " + response.reason + "; " + needsGitHubAPI
	}
	return response
}

func (p prover) attestArchive(ctx context.Context, pin pin) proof {
	if pin.archive.versionPath == "" && pin.archive.revisionURL == "" {
		return proof{forward, ""}
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if pin.archive.revisionURL != "" {
		body, problem := p.archiveMetadata(ctx, pin.archive.revisionURL, 128)
		if problem.kind != forward {
			return problem
		}
		rev := strings.TrimSpace(string(body))
		if !objectID.MatchString(rev) {
			return proof{unknown, "archive did not provide a valid Git revision"}
		}
		if rev != pin.rev {
			return proof{approval, "NixOS release revision does not match the locked revision"}
		}
		return proof{forward, ""}
	}

	// The version API identifies the backing repository and Git revision.
	// The Nix immutable Link on the exact pinned URL additionally identifies
	// the archive UUID. Neither request downloads the tarball.
	body, problem := p.archiveMetadata(ctx, "https://api.flakehub.com"+pin.archive.versionPath, 512<<10)
	if problem.kind != forward {
		return problem
	}
	var release struct {
		Version  string `json:"version"`
		RepoURL  string `json:"repo_url"`
		Revision string `json:"revision"`
	}
	if err := json.Unmarshal(body, &release); err != nil || release.Version == "" || release.RepoURL == "" || !objectID.MatchString(release.Revision) {
		return proof{unknown, "FlakeHub did not provide valid release metadata"}
	}
	// "=<version>" asks for that exact release; a bare version is a
	// requirement that FlakeHub answers with the newest compatible release.
	version := strings.TrimPrefix(pin.archive.versionPath[strings.LastIndexByte(pin.archive.versionPath, '/')+1:], "=")
	host, path, ok := splitPublicURL(release.RepoURL, false)
	if !ok || gitRepository(host, path) != pin.source || release.Version != version || release.Revision != pin.rev {
		return proof{approval, "FlakeHub release does not match the locked repository, version, or revision"}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodHead, pin.archive.url, nil)
	if err != nil {
		return proof{unknown, "could not construct FlakeHub archive request"}
	}
	req.Header.Set("User-Agent", "flake-ancestry")
	resp, err := p.client.Do(req)
	if err != nil {
		return proof{unknown, "FlakeHub archive request failed"}
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusTemporaryRedirect && resp.StatusCode != http.StatusOK {
		return archiveHTTPStatus(resp.StatusCode)
	}
	for _, link := range resp.Header.Values("Link") {
		target, rel, ok := strings.Cut(strings.TrimPrefix(link, "<"), ">;")
		if !ok || !strings.HasPrefix(link, "<") || strings.TrimSpace(rel) != `rel="immutable"` {
			continue
		}
		archiveURL, query, _ := strings.Cut(target, "?")
		params, err := url.ParseQuery(query)
		revs := params["rev"]
		if err != nil || len(revs) != 1 || !objectID.MatchString(revs[0]) {
			return proof{unknown, "FlakeHub immutable link did not provide a valid Git revision"}
		}
		if archiveURL != pin.archive.url || revs[0] != pin.rev {
			return proof{approval, "FlakeHub immutable link does not match the locked archive URL or revision"}
		}
		return proof{forward, ""}
	}
	return proof{unknown, "FlakeHub did not provide an immutable archive link"}
}

func (p prover) archiveMetadata(ctx context.Context, endpoint string, limit int64) ([]byte, proof) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, proof{unknown, "could not construct archive metadata request"}
	}
	req.Header.Set("User-Agent", "flake-ancestry")
	resp, err := p.client.Do(req)
	if err != nil {
		return nil, proof{unknown, "archive metadata request failed"}
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, archiveHTTPStatus(resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil || int64(len(body)) > limit {
		return nil, proof{unknown, "could not read bounded archive metadata"}
	}
	return body, proof{forward, ""}
}

func archiveHTTPStatus(code int) proof {
	kind := unknown
	if code == http.StatusNotFound || code == http.StatusGone {
		kind = approval
	}
	return proof{kind, fmt.Sprintf("archive evidence returned HTTP %d", code)}
}

var repositoryID = regexp.MustCompile(`^[1-9][0-9]{0,18}$`)

func (p prover) githubCompare(ctx context.Context, repo, old, new string) (proof, bool) {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	compare := "/compare/" + old + "..." + new
	endpoint := p.githubAPI + "/repos/" + repo + compare + "?per_page=1"
	var resp *http.Response
	for attempt := 0; ; attempt++ {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
		if err != nil {
			return proof{unknown, "could not construct GitHub compare request"}, false
		}
		req.Header.Set("Accept", "application/vnd.github+json")
		req.Header.Set("User-Agent", "flake-ancestry")
		if resp, err = p.client.Do(req); err != nil {
			return proof{unknown, "GitHub compare request failed"}, true
		}
		defer resp.Body.Close()
		// A renamed or transferred repository answers with its stable ID.
		// Follow that one redirect: same API, same comparison, once.
		if location := resp.Header.Get("Location"); attempt == 0 && resp.StatusCode == http.StatusMovedPermanently && location != "" {
			if moved, ok := strings.CutPrefix(location, p.githubAPI+"/repositories/"); ok {
				if id, rest, ok := strings.Cut(moved, "/"); ok && repositoryID.MatchString(id) && rest == strings.TrimPrefix(compare, "/")+"?per_page=1" {
					endpoint = location
					continue
				}
			}
		}
		break
	}
	if resp.StatusCode != http.StatusOK {
		transient := resp.StatusCode >= 500 || resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode == http.StatusRequestTimeout
		if resp.StatusCode == http.StatusForbidden {
			body, _ := io.ReadAll(io.LimitReader(resp.Body, 4<<10))
			transient = resp.Header.Get("X-RateLimit-Remaining") == "0" || resp.Header.Get("Retry-After") != "" ||
				strings.Contains(strings.ToLower(string(body)), "rate limit")
		}
		if transient && resp.StatusCode < 500 && resp.StatusCode != http.StatusRequestTimeout {
			p.cache.mu.Lock()
			p.cache.githubLimited = true
			p.cache.mu.Unlock()
		}
		return proof{unknown, fmt.Sprintf("GitHub compare returned HTTP %d", resp.StatusCode)}, transient
	}
	status, base, merge, err := compareEvidence(io.LimitReader(resp.Body, 1<<20))
	if err != nil || base != old || !objectID.MatchString(merge) || len(merge) != len(old) {
		return proof{unknown, "GitHub compare did not return valid evidence for the requested revisions"}, false
	}
	switch {
	case status == "ahead" && merge == old:
		return proof{forward, ""}, false
	case status == "behind" && merge == new:
		return proof{behind, "candidate is behind the base revision"}, false
	case status == "diverged" && merge != old && merge != new:
		return proof{diverged, "revisions have diverged"}, false
	default:
		return proof{unknown, "GitHub compare did not prove ancestry or a known history change"}, false
	}
}

// GitHub places the proof fields before the commit and file lists. Do not
// download patch bodies just to check the status and merge-base commit ID.
func compareEvidence(body io.Reader) (status, base, merge string, err error) {
	dec := json.NewDecoder(body)
	first, err := dec.Token()
	if err != nil || first != json.Delim('{') {
		return "", "", "", fmt.Errorf("expected a GitHub compare object")
	}
	for dec.More() {
		key, err := dec.Token()
		if err != nil {
			return "", "", "", err
		}
		switch key {
		case "status":
			err = dec.Decode(&status)
		case "base_commit", "merge_base_commit":
			var commit struct{ SHA string }
			err = dec.Decode(&commit)
			if key == "base_commit" {
				base = commit.SHA
			} else {
				merge = commit.SHA
			}
		default:
			var ignored json.RawMessage
			err = dec.Decode(&ignored)
		}
		if err != nil {
			return "", "", "", err
		}
		if status != "" && base != "" && merge != "" {
			return status, base, merge, nil
		}
	}
	return "", "", "", fmt.Errorf("missing GitHub compare evidence")
}

const needsGitHubAPI = "this move cannot be proven without the GitHub API: re-run when it answers again " +
	"(its rate limit resets within an hour); no exception trailer can approve an unproven move"
