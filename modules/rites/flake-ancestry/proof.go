package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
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
		git: gitLimits{
			depths:   []int{8, 32, 128, 512},
			timeout:  30 * time.Second,
			transfer: 64 << 20,
		},
	}
}

func (p prover) prove(ctx context.Context, old, new pin) proof {
	if len(old.rev) != len(new.rev) {
		return proof{unknown, "revisions use different Git object formats"}
	}
	var apiFailure string
	if repo, ok := strings.CutPrefix(old.source, "https://github.com/"); ok {
		response, fallback := p.githubCompare(ctx, repo, old.rev, new.rev)
		if !fallback {
			return response
		}
		apiFailure = response.reason
	}
	remote := old.source
	if remote != "https://spectrum-os.org/git/spectrum" {
		remote += ".git"
	}
	response := p.gitProof(ctx, remote, old.rev, new.rev)
	if apiFailure != "" && response.kind == unknown {
		response.reason = apiFailure + "; " + response.reason
	}
	return response
}

func (p prover) githubCompare(ctx context.Context, repo, old, new string) (proof, bool) {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	endpoint := p.githubAPI + "/repos/" + repo + "/compare/" + old + "..." + new + "?per_page=1"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return proof{unknown, "could not construct GitHub compare request"}, false
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "flake-ancestry")
	resp, err := p.client.Do(req)
	if err != nil {
		return proof{unknown, "GitHub compare request failed"}, true
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		transient := resp.StatusCode >= 500 || resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode == http.StatusRequestTimeout
		if resp.StatusCode == http.StatusForbidden {
			body, _ := io.ReadAll(io.LimitReader(resp.Body, 4<<10))
			transient = resp.Header.Get("X-RateLimit-Remaining") == "0" || resp.Header.Get("Retry-After") != "" ||
				strings.Contains(strings.ToLower(string(body)), "rate limit")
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
