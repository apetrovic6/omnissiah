package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
	"unicode"
)

const (
	httpRequestTimeout = 30 * time.Second
	maxErrorBodyBytes  = 300
	maxPullPages       = 1000
)

// snippet sanitizes untrusted external text for single-line logging: it replaces
// known secrets with [REDACTED], flattens control characters and newlines to
// spaces, and caps the result to maxRunes runes.
func snippet(s string, maxRunes int, secrets ...string) string {
	out := redactSecrets(s, secrets...)
	var b strings.Builder
	b.Grow(len(out))
	for _, r := range out {
		if r < 0x20 || r == 0x7f || unicode.IsControl(r) {
			b.WriteByte(' ')
		} else {
			b.WriteRune(r)
		}
	}
	clean := strings.TrimSpace(b.String())
	return truncateRunes(clean, maxRunes)
}

func redactSecrets(s string, secrets ...string) string {
	out := s
	for _, sec := range secrets {
		if sec == "" {
			continue
		}
		out = strings.ReplaceAll(out, sec, "[REDACTED]")
	}
	return out
}

// ForgejoClient talks to one Forgejo instance using HTTP basic auth.
type ForgejoClient struct {
	baseURL  string
	username string
	password string
	basicB64 string
	client   *http.Client
}

// PullRequest is the subset of Forgejo's pull request object needed for reviews.
type PullRequest struct {
	Number int    `json:"number"`
	Title  string `json:"title"`
	Body   string `json:"body"`
	Draft  bool   `json:"draft"`
	Head   struct {
		SHA string `json:"sha"`
	} `json:"head"`
	Base struct {
		Ref string `json:"ref"`
	} `json:"base"`
}

// ReviewPayload is the JSON body for POST /pulls/{index}/reviews.
type ReviewPayload struct {
	CommitID string                 `json:"commit_id"`
	Event    string                 `json:"event"`
	Body     string                 `json:"body"`
	Comments []ReviewCommentPayload `json:"comments"`
}

// ReviewCommentPayload is one inline comment inside ReviewPayload.
type ReviewCommentPayload struct {
	Path        string `json:"path"`
	NewPosition int    `json:"new_position"`
	Body        string `json:"body"`
}

// APIError captures a non-2xx HTTP response from Forgejo with a short body snippet.
type APIError struct {
	Method     string
	Path       string
	StatusCode int
	Snippet    string
}

func (e *APIError) Error() string {
	if e.Snippet != "" {
		return fmt.Sprintf("forgejo %s %s: HTTP %d: %s", e.Method, e.Path, e.StatusCode, e.Snippet)
	}
	return fmt.Sprintf("forgejo %s %s: HTTP %d", e.Method, e.Path, e.StatusCode)
}

func newForgejoClient(baseURL, username, password string, httpClient *http.Client) *ForgejoClient {
	c := httpClient
	if c == nil {
		c = &http.Client{Timeout: httpRequestTimeout}
	}
	return &ForgejoClient{
		baseURL:  strings.TrimRight(baseURL, "/"),
		username: username,
		password: password,
		basicB64: base64.StdEncoding.EncodeToString([]byte(username + ":" + password)),
		client:   c,
	}
}

func (c *ForgejoClient) secrets() []string {
	return []string{c.password, c.basicB64}
}

func (c *ForgejoClient) doJSON(ctx context.Context, method, path string, reqBody any, out any) error {
	var bodyReader io.Reader
	if reqBody != nil {
		encoded, err := json.Marshal(reqBody)
		if err != nil {
			return fmt.Errorf("marshal request for %s %s: %w", method, path, err)
		}
		bodyReader = bytes.NewReader(encoded)
	}

	reqCtx, cancel := context.WithTimeout(ctx, httpRequestTimeout)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, method, c.baseURL+path, bodyReader)
	if err != nil {
		return fmt.Errorf("build request %s %s: %w", method, path, err)
	}
	req.SetBasicAuth(c.username, c.password)
	req.Header.Set("Accept", "application/json")
	if reqBody != nil {
		req.Header.Set("Content-Type", "application/json")
	}

	resp, err := c.client.Do(req)
	if err != nil {
		return fmt.Errorf("forgejo %s %s: %s", method, path, snippet(err.Error(), maxErrorBodyBytes, c.secrets()...))
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		raw, _ := io.ReadAll(io.LimitReader(resp.Body, int64(maxErrorBodyBytes*4)))
		return &APIError{
			Method:     method,
			Path:       path,
			StatusCode: resp.StatusCode,
			Snippet:    snippet(string(raw), maxErrorBodyBytes, c.secrets()...),
		}
	}

	if out != nil {
		// Cap response read at 16 MiB so a misbehaving server cannot exhaust memory.
		data, err := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
		if err != nil {
			return fmt.Errorf("read response %s %s: %w", method, path, err)
		}
		if err := json.Unmarshal(data, out); err != nil {
			return fmt.Errorf("decode response %s %s: %w", method, path, err)
		}
	} else {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	}
	return nil
}

func (c *ForgejoClient) ListOpenPulls(ctx context.Context, owner, repo string) ([]PullRequest, error) {
	var all []PullRequest
	escapedOwner := url.PathEscape(owner)
	escapedRepo := url.PathEscape(repo)
	for page := 1; page <= maxPullPages; page++ {
		path := fmt.Sprintf("/api/v1/repos/%s/%s/pulls?state=open&limit=50&page=%d", escapedOwner, escapedRepo, page)
		var batch []PullRequest
		if err := c.doJSON(ctx, http.MethodGet, path, nil, &batch); err != nil {
			return nil, err
		}
		if len(batch) == 0 {
			break
		}
		all = append(all, batch...)
	}
	return all, nil
}

func (c *ForgejoClient) CreateReview(ctx context.Context, owner, repo string, prNumber int, payload ReviewPayload) error {
	path := fmt.Sprintf("/api/v1/repos/%s/%s/pulls/%d/reviews", url.PathEscape(owner), url.PathEscape(repo), prNumber)
	return c.doJSON(ctx, http.MethodPost, path, payload, nil)
}

func (c *ForgejoClient) CreateIssueComment(ctx context.Context, owner, repo string, prNumber int, body string) error {
	path := fmt.Sprintf("/api/v1/repos/%s/%s/issues/%d/comments", url.PathEscape(owner), url.PathEscape(repo), prNumber)
	payload := struct {
		Body string `json:"body"`
	}{Body: body}
	return c.doJSON(ctx, http.MethodPost, path, payload, nil)
}
