package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const (
	maxResponse = 8 << 20
	pageLimit   = 50
	maxPages    = 100
)

// User, Repo, Branch and PR hold only the Forgejo 15 API fields this program reads.
type User struct {
	ID    int64  `json:"id"`
	Login string `json:"login"`
}

type Repo struct {
	ID            int64  `json:"id"`
	FullName      string `json:"full_name"`
	Owner         *User  `json:"owner"`
	Fork          bool   `json:"fork"`
	Parent        *Repo  `json:"parent"`
	DefaultBranch string `json:"default_branch"`
	HasActions    bool   `json:"has_actions"`
	HasWiki       bool   `json:"has_wiki"`
	HasProjects   bool   `json:"has_projects"`
	HasPackages   bool   `json:"has_packages"`
	HasReleases   bool   `json:"has_releases"`
	HasIssues     bool   `json:"has_issues"`
	HasPulls      bool   `json:"has_pull_requests"`
}

type Branch struct {
	Ref  string `json:"ref"`
	Sha  string `json:"sha"`
	Repo *Repo  `json:"repo"`
}

type PR struct {
	Number  int64   `json:"number"`
	Title   string  `json:"title"`
	Body    string  `json:"body"`
	State   string  `json:"state"`
	Merged  bool    `json:"merged"`
	HTMLURL string  `json:"html_url"`
	User    *User   `json:"user"`
	Head    *Branch `json:"head"`
	Base    *Branch `json:"base"`
}

// Comment is a comment on an issue or pull request (Forgejo serves a PR's comments under issues).
type Comment struct {
	ID   int64  `json:"id"`
	Body string `json:"body"`
	User *User  `json:"user"`
}

type SyncForkInfo struct {
	Allowed    bool   `json:"allowed"`
	ForkCommit string `json:"fork_commit"`
	BaseCommit string `json:"base_commit"`
}

// APIError is a Forgejo answer with an unexpected status.
type APIError struct {
	Method, Path string
	Status       int
}

func (e *APIError) Error() string {
	return fmt.Sprintf("Forgejo %s %s: HTTP %d", e.Method, e.Path, e.Status)
}

func isStatus(err error, status int) bool {
	var apiErr *APIError
	return errors.As(err, &apiErr) && apiErr.Status == status
}

// Client talks to one Forgejo instance with one token. It never follows redirects (a renamed account or
// repository answers 3xx) and never logs request or response bodies.
type Client struct {
	base  string // https://host, no trailing slash
	token string
	http  *http.Client
}

func newClient(base, token string) (*Client, error) {
	u, err := url.Parse(base)
	if err != nil || u.Host == "" || u.Path != "" && u.Path != "/" || u.RawQuery != "" || u.User != nil {
		return nil, fmt.Errorf("invalid forge URL %q", base)
	}
	// Plain HTTP only for a loopback test server; the token must never cross the network in clear.
	if u.Scheme != "https" && !(u.Scheme == "http" && (u.Hostname() == "127.0.0.1" || u.Hostname() == "::1")) {
		return nil, fmt.Errorf("forge URL must be https: %q", base)
	}
	if token == "" || strings.ContainsAny(token, " \t\r\n") {
		return nil, errors.New("empty or malformed token")
	}
	return &Client{
		base:  u.Scheme + "://" + u.Host,
		token: token,
		http: &http.Client{
			Timeout: 60 * time.Second,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		},
	}, nil
}

// repoPath returns /repos/<owner>/<name> with both segments escaped.
func repoPath(full string) string {
	owner, name, _ := strings.Cut(full, "/")
	return "/repos/" + url.PathEscape(owner) + "/" + url.PathEscape(name)
}

func (c *Client) do(method, path string, query url.Values, body any, want int, out any) error {
	_, err := c.doHeaders(method, path, query, body, want, out)
	return err
}

// doHeaders is do, also returning the response headers.
func (c *Client) doHeaders(method, path string, query url.Values, body any, want int, out any) (http.Header, error) {
	target := c.base + "/api/v1" + path
	if len(query) > 0 {
		target += "?" + query.Encode()
	}
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		reader = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, target, reader)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "token "+c.token)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, fmt.Errorf("Forgejo %s %s: %w", method, path, errors.Unwrap(err))
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxResponse+1))
	if err != nil {
		return nil, fmt.Errorf("Forgejo %s %s: reading response: %w", method, path, err)
	}
	if resp.StatusCode != want {
		return nil, &APIError{Method: method, Path: path, Status: resp.StatusCode}
	}
	if len(raw) > maxResponse {
		return nil, fmt.Errorf("Forgejo %s %s: response too large", method, path)
	}
	if out != nil {
		if err := json.Unmarshal(raw, out); err != nil {
			return nil, fmt.Errorf("Forgejo %s %s: unexpected response", method, path)
		}
	}
	return resp.Header, nil
}

func (c *Client) CurrentUser() (User, error) {
	var u User
	if err := c.do("GET", "/user", nil, nil, http.StatusOK, &u); err != nil {
		return User{}, err
	}
	if u.ID <= 0 || u.Login == "" {
		return User{}, errors.New("Forgejo /user: unexpected account")
	}
	return u, nil
}

func (c *Client) Repo(full string) (Repo, error) {
	var r Repo
	if err := c.do("GET", repoPath(full), nil, nil, http.StatusOK, &r); err != nil {
		return Repo{}, err
	}
	if !sameName(r.FullName, full) || r.Owner == nil {
		return Repo{}, fmt.Errorf("Forgejo repository %s: unexpected metadata", full)
	}
	return r, nil
}

func (c *Client) EditRepo(full string, fields map[string]any) (Repo, error) {
	var r Repo
	err := c.do("PATCH", repoPath(full), nil, fields, http.StatusOK, &r)
	return r, err
}

func (c *Client) SyncForkInfo(full string) (SyncForkInfo, error) {
	var info SyncForkInfo
	err := c.do("GET", repoPath(full)+"/sync_fork", nil, nil, http.StatusOK, &info)
	return info, err
}

func (c *Client) SyncFork(full string) error {
	return c.do("POST", repoPath(full)+"/sync_fork", nil, nil, http.StatusNoContent, nil)
}

// BranchExists asks GET /repos/<repo>/branches/<name>: 200 yes, 404 no, anything else an error.
func (c *Client) BranchExists(full, branch string) (bool, error) {
	err := c.do("GET", repoPath(full)+"/branches/"+url.PathEscape(branch), nil, nil, http.StatusOK, nil)
	if err == nil {
		return true, nil
	}
	if isStatus(err, http.StatusNotFound) {
		return false, nil
	}
	return false, err
}

// Pulls lists pull requests, all pages. poster narrows on the server; callers still check every row.
//
// A short page is not the end: Forgejo caps limit at MAX_RESPONSE_ITEMS, which may be below pageLimit. The
// listing ends on an empty page, or once X-Total-Count rows are in; a total that changes between pages, or
// more rows than it, is an error (a list that moved under us could hide a PR or show one twice).
func (c *Client) Pulls(full, state, poster string) ([]PR, error) {
	var all []PR
	total := -1
	for page := 1; page <= maxPages; page++ {
		q := url.Values{"state": {state}, "page": {strconv.Itoa(page)}, "limit": {strconv.Itoa(pageLimit)}}
		if poster != "" {
			q.Set("poster", poster)
		}
		var rows []PR
		hdr, err := c.doHeaders("GET", repoPath(full)+"/pulls", q, nil, http.StatusOK, &rows)
		if err != nil {
			return nil, err
		}
		if raw := hdr.Get("X-Total-Count"); raw != "" {
			n, err := strconv.Atoi(raw)
			if err != nil || n < 0 || (total >= 0 && n != total) {
				return nil, fmt.Errorf("Forgejo %s pulls: inconsistent X-Total-Count", full)
			}
			total = n
		}
		all = append(all, rows...)
		if total >= 0 && len(all) > total {
			return nil, fmt.Errorf("Forgejo %s pulls: more rows than X-Total-Count", full)
		}
		if len(rows) == 0 || len(all) == total {
			if total >= 0 && len(all) != total {
				return nil, fmt.Errorf("Forgejo %s pulls: fewer rows than X-Total-Count", full)
			}
			return all, nil
		}
	}
	return nil, fmt.Errorf("Forgejo %s pulls: more than %d pages", full, maxPages)
}

// Comments lists a pull request's comments (Forgejo serves them under issues). Forgejo 15's
// ListIssueComments has no paging: it ignores page and limit and returns every comment, so this is one
// request. If a later Forgejo starts paging, X-Total-Count above the rows returned is an error rather than a
// silently partial list (an artifact problem on page 2 must not release a held PR).
func (c *Client) Comments(full string, number int64) ([]Comment, error) {
	var rows []Comment
	hdr, err := c.doHeaders("GET", fmt.Sprintf("%s/issues/%d/comments", repoPath(full), number), nil, nil, http.StatusOK, &rows)
	if err != nil {
		return nil, err
	}
	if raw := hdr.Get("X-Total-Count"); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n != len(rows) {
			return nil, fmt.Errorf("Forgejo %s#%d comments: X-Total-Count %q but %d rows", full, number, raw, len(rows))
		}
	}
	return rows, nil
}

func (c *Client) CreatePull(full string, fields map[string]any) (PR, error) {
	var pr PR
	err := c.do("POST", repoPath(full)+"/pulls", nil, fields, http.StatusCreated, &pr)
	return pr, err
}

func (c *Client) EditPull(full string, number int64, fields map[string]any) (PR, error) {
	var pr PR
	err := c.do("PATCH", fmt.Sprintf("%s/pulls/%d", repoPath(full), number), nil, fields, http.StatusCreated, &pr)
	return pr, err
}
