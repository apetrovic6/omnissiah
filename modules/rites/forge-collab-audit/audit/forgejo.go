package main

import (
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
	maxPages    = 200
)

// User, Repo and Team hold only the Forgejo 15 API fields this program reads.
type User struct {
	ID      int64  `json:"id"`
	Login   string `json:"login"`
	IsAdmin bool   `json:"is_admin"`
}

type Repo struct {
	ID       int64  `json:"id"`
	FullName string `json:"full_name"`
	Owner    *User  `json:"owner"`
}

type Team struct {
	ID                      int64             `json:"id"`
	Name                    string            `json:"name"`
	Permission              string            `json:"permission"`
	UnitsMap                map[string]string `json:"units_map"`
	IncludesAllRepositories bool              `json:"includes_all_repositories"`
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

// Client talks to one Forgejo instance with one token, read-only (GET only). It never follows redirects and
// never logs request or response bodies.
type Client struct {
	base  string // scheme://host[:port], no trailing slash
	token string
	http  *http.Client
}

func newClient(base, token string) (*Client, error) {
	u, err := url.Parse(base)
	if err != nil || u.Host == "" || u.Path != "" && u.Path != "/" || u.RawQuery != "" || u.User != nil {
		return nil, fmt.Errorf("invalid forge URL %q", base)
	}
	// Plain HTTP only to a loopback address (the forge on the same host); the token must never cross the
	// network in clear.
	if u.Scheme != "https" && !(u.Scheme == "http" && (u.Hostname() == "127.0.0.1" || u.Hostname() == "::1")) {
		return nil, fmt.Errorf("forge URL must be https or loopback http: %q", base)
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

// get fetches path, expects 200 and decodes the body into out.
func (c *Client) get(path string, query url.Values, out any) (http.Header, error) {
	target := c.base + "/api/v1" + path
	if len(query) > 0 {
		target += "?" + query.Encode()
	}
	req, err := http.NewRequest("GET", target, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "token "+c.token)
	req.Header.Set("Accept", "application/json")
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, fmt.Errorf("Forgejo GET %s: %w", path, errors.Unwrap(err))
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxResponse+1))
	if err != nil {
		return nil, fmt.Errorf("Forgejo GET %s: reading response: %w", path, err)
	}
	if resp.StatusCode != http.StatusOK {
		return nil, &APIError{Method: "GET", Path: path, Status: resp.StatusCode}
	}
	if len(raw) > maxResponse {
		return nil, fmt.Errorf("Forgejo GET %s: response too large", path)
	}
	if err := json.Unmarshal(raw, out); err != nil {
		return nil, fmt.Errorf("Forgejo GET %s: unexpected response", path)
	}
	return resp.Header, nil
}

// paginate collects every page of a listing.
//
// A short page is not the end: Forgejo caps limit at MAX_RESPONSE_ITEMS, which may be below pageLimit. The
// listing ends on an empty page, or once X-Total-Count rows are in; a total that changes between pages, or
// more or fewer rows than it, is an error. An audit that silently read half a list would report a clean
// forge it never looked at.
func paginate[T any](what string, fetch func(q url.Values) ([]T, http.Header, error)) ([]T, error) {
	var all []T
	total := -1
	for page := 1; page <= maxPages; page++ {
		q := url.Values{"page": {strconv.Itoa(page)}, "limit": {strconv.Itoa(pageLimit)}}
		rows, hdr, err := fetch(q)
		if err != nil {
			return nil, err
		}
		if raw := hdr.Get("X-Total-Count"); raw != "" {
			n, err := strconv.Atoi(raw)
			if err != nil || n < 0 || (total >= 0 && n != total) {
				return nil, fmt.Errorf("%s: inconsistent X-Total-Count", what)
			}
			total = n
		}
		all = append(all, rows...)
		if total >= 0 && len(all) > total {
			return nil, fmt.Errorf("%s: more rows than X-Total-Count", what)
		}
		if len(rows) == 0 || len(all) == total {
			if total >= 0 && len(all) != total {
				return nil, fmt.Errorf("%s: fewer rows than X-Total-Count", what)
			}
			return all, nil
		}
	}
	return nil, fmt.Errorf("%s: more than %d pages", what, maxPages)
}

// list is paginate for endpoints that answer a bare JSON array.
func list[T any](c *Client, what, path string) ([]T, error) {
	return paginate(what, func(q url.Values) ([]T, http.Header, error) {
		var rows []T
		hdr, err := c.get(path, q, &rows)
		return rows, hdr, err
	})
}

func (c *Client) CurrentUser() (User, error) {
	var u User
	if _, err := c.get("/user", nil, &u); err != nil {
		return User{}, err
	}
	if u.ID <= 0 || u.Login == "" {
		return User{}, errors.New("Forgejo /user: unexpected account")
	}
	return u, nil
}

// Repos lists every repository the token's account can see: for a site admin, all of them.
func (c *Client) Repos() ([]Repo, error) {
	return paginate("repository search", func(q url.Values) ([]Repo, http.Header, error) {
		var res struct {
			OK   bool   `json:"ok"`
			Data []Repo `json:"data"`
		}
		hdr, err := c.get("/repos/search", q, &res)
		if err == nil && !res.OK {
			err = errors.New("Forgejo /repos/search: not ok")
		}
		return res.Data, hdr, err
	})
}

// Collaborators lists a repository's collaborators (the owner is never one).
func (c *Client) Collaborators(full string) ([]User, error) {
	return list[User](c, full+" collaborators", repoPath(full)+"/collaborators")
}

// Permission is a collaborator's access level on a repository: none, read, write, admin or owner.
func (c *Client) Permission(full, login string) (string, error) {
	var p struct {
		Permission string `json:"permission"`
	}
	path := repoPath(full) + "/collaborators/" + url.PathEscape(login) + "/permission"
	if _, err := c.get(path, nil, &p); err != nil {
		return "", err
	}
	if p.Permission == "" {
		return "", fmt.Errorf("Forgejo GET %s: no permission in response", path)
	}
	return p.Permission, nil
}

// IsOrg asks GET /orgs/<name>: 200 an organisation, 404 a user, anything else an error (a 403 is a token
// without read:organization, which must not pass for "not an organisation").
func (c *Client) IsOrg(name string) (bool, error) {
	var org struct {
		ID int64 `json:"id"`
	}
	_, err := c.get("/orgs/"+url.PathEscape(name), nil, &org)
	if err == nil {
		return true, nil
	}
	if isStatus(err, http.StatusNotFound) {
		return false, nil
	}
	return false, err
}

func (c *Client) Teams(org string) ([]Team, error) {
	return list[Team](c, org+" teams", "/orgs/"+url.PathEscape(org)+"/teams")
}

func (c *Client) TeamMembers(id int64) ([]User, error) {
	return list[User](c, fmt.Sprintf("team %d members", id), fmt.Sprintf("/teams/%d/members", id))
}

func (c *Client) TeamRepos(id int64) ([]Repo, error) {
	return list[Repo](c, fmt.Sprintf("team %d repositories", id), fmt.Sprintf("/teams/%d/repos", id))
}

// SiteAdmins lists every account with the site administrator flag (read:admin).
func (c *Client) SiteAdmins() ([]User, error) {
	users, err := list[User](c, "users", "/admin/users")
	if err != nil {
		return nil, err
	}
	var admins []User
	for _, u := range users {
		if u.IsAdmin {
			admins = append(admins, u)
		}
	}
	return admins, nil
}
