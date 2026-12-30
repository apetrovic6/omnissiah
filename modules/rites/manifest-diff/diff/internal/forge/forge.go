// Package forge keeps one comment per tool on a Forgejo pull request.
package forge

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

// ActionsUserID is the poster of comments made with an Actions run's automatic token (forgejo-actions).
const ActionsUserID = -2

const maxResponse = 32 << 20

type comment struct {
	ID   int64  `json:"id"`
	Body string `json:"body"`
	User *struct {
		ID int64 `json:"id"`
	} `json:"user"`
}

// Client talks to one repository. It never follows redirects and never logs bodies.
type Client struct {
	base, token string
	http        *http.Client
}

// NewClient checks the addresses, so that the token only goes to an https forge.
func NewClient(forge, token, repo string) (*Client, error) {
	u, err := url.Parse(forge)
	if err != nil || u.Host == "" || strings.Trim(u.Path, "/") != "" || u.RawQuery != "" || u.User != nil {
		return nil, errors.New("FORGE_URL is not a forge address")
	}
	// Plain HTTP only for a loopback test server.
	if u.Scheme != "https" && (u.Scheme != "http" || u.Hostname() != "127.0.0.1") {
		return nil, errors.New("FORGE_URL must be https")
	}
	owner, name, ok := strings.Cut(repo, "/")
	if !ok || owner == "" || name == "" || strings.Contains(name, "/") {
		return nil, errors.New("REPOSITORY must be <owner>/<name>")
	}
	return &Client{
		base:  u.Scheme + "://" + u.Host + "/api/v1/repos/" + url.PathEscape(owner) + "/" + url.PathEscape(name),
		token: token,
		http: &http.Client{
			Timeout:       30 * time.Second,
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		},
	}, nil
}

func (c *Client) do(method, path string, body, out any, want int) (http.Header, error) {
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		reader = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, c.base+path, reader)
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
		return nil, fmt.Errorf("Forgejo %s %s: reading the response: %w", method, path, err)
	}
	if resp.StatusCode != want {
		return nil, fmt.Errorf("Forgejo %s %s: HTTP %d", method, path, resp.StatusCode)
	}
	if out != nil {
		if len(raw) > maxResponse || json.Unmarshal(raw, out) != nil {
			return nil, fmt.Errorf("Forgejo %s %s: unexpected response", method, path)
		}
	}
	return resp.Header, nil
}

// Upsert edits the calling tool's comment on the pull request, found by the marker its body starts with, or
// adds it when there is something to say.
func (c *Client) Upsert(number int64, marker, body string, hasChanges bool) (string, error) {
	path := fmt.Sprintf("/issues/%d/comments", number)
	// Forgejo returns every comment in one answer and ignores paging. Should that change, a short list is an
	// error: a missed comment would mean a second one.
	var rows []comment
	header, err := c.do("GET", path, nil, &rows, http.StatusOK)
	if err != nil {
		return "", err
	}
	if total := header.Get("X-Total-Count"); total != "" && total != strconv.Itoa(len(rows)) {
		return "", fmt.Errorf("Forgejo listed %d comments but counts %s", len(rows), total)
	}
	for _, row := range rows {
		// The marker alone proves nothing, anyone can write it.
		if row.User == nil || row.User.ID != ActionsUserID || !strings.HasPrefix(row.Body, marker) {
			continue
		}
		if row.Body == body {
			return "already up to date", nil
		}
		_, err := c.do("PATCH", fmt.Sprintf("/issues/comments/%d", row.ID), map[string]string{"body": body}, nil, http.StatusOK)
		return "updated", err
	}
	if !hasChanges {
		return "none needed", nil
	}
	_, err = c.do("POST", path, map[string]string{"body": body}, nil, http.StatusCreated)
	return "added", err
}

// OpenPullRequest returns the number of the open pull request whose head is this commit, or 0.
func (c *Client) OpenPullRequest(head string) (int64, error) {
	const limit = 50
	for page := 1; page <= 20; page++ {
		var rows []struct {
			Number int64 `json:"number"`
			Head   struct {
				SHA string `json:"sha"`
			} `json:"head"`
		}
		if _, err := c.do("GET", fmt.Sprintf("/pulls?state=open&limit=%d&page=%d", limit, page), nil, &rows, http.StatusOK); err != nil {
			return 0, err
		}
		for _, row := range rows {
			if row.Head.SHA == head {
				return row.Number, nil
			}
		}
		if len(rows) == 0 {
			return 0, nil
		}
	}
	return 0, errors.New("too many open pull requests")
}
