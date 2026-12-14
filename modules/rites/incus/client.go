package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"path/filepath"
	"regexp"
	"time"
)

type client struct {
	http *http.Client
}

func newClient(socket string) (*client, error) {
	if !filepath.IsAbs(socket) {
		return nil, errors.New("Incus socket must be an absolute Unix socket path")
	}
	dialer := net.Dialer{Timeout: 5 * time.Second}
	return &client{http: &http.Client{
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return dialer.DialContext(ctx, "unix", socket)
			},
		},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Timeout:       130 * time.Second,
	}}, nil
}

type response struct {
	Type      string          `json:"type"`
	Operation string          `json:"operation"`
	Error     string          `json:"error"`
	ErrorCode int             `json:"error_code"`
	Metadata  json.RawMessage `json:"metadata"`
}

func (c *client) request(ctx context.Context, method, path, etag string, body any) (response, string, error) {
	var input io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return response{}, "", err
		}
		input = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://unix"+path, input)
	if err != nil {
		return response{}, "", err
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if etag != "" {
		req.Header.Set("If-Match", etag)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return response{}, "", fmt.Errorf("%s %s: %w", method, path, err)
	}
	defer resp.Body.Close()
	var result response
	decodeErr := json.NewDecoder(resp.Body).Decode(&result)
	if resp.StatusCode < 200 || resp.StatusCode >= 300 || result.Type == "error" || result.ErrorCode != 0 {
		return response{}, "", fmt.Errorf("%s %s: HTTP %d: %s", method, path, resp.StatusCode, result.Error)
	}
	if decodeErr != nil {
		return response{}, "", fmt.Errorf("%s %s: decoding response: %w", method, path, decodeErr)
	}
	return result, resp.Header.Get("ETag"), nil
}

func (c *client) get(ctx context.Context, path string, out any) (string, error) {
	r, etag, err := c.request(ctx, http.MethodGet, path, "", nil)
	if err != nil {
		return "", err
	}
	if r.Type != "sync" {
		return "", fmt.Errorf("GET %s: unexpected response type %q", path, r.Type)
	}
	if err := json.Unmarshal(r.Metadata, out); err != nil {
		return "", fmt.Errorf("GET %s: decoding metadata: %w", path, err)
	}
	return etag, nil
}

var operationPath = regexp.MustCompile(`^/1\.0/operations/[a-zA-Z0-9-]+$`)

func (c *client) write(ctx context.Context, method, path, etag string, body any) error {
	if method == http.MethodPut && etag == "" {
		return fmt.Errorf("PUT %s: refusing update without ETag", path)
	}
	r, _, err := c.request(ctx, method, path, etag, body)
	if err != nil {
		return err
	}
	switch r.Type {
	case "sync":
		return nil
	case "async":
		if !operationPath.MatchString(r.Operation) {
			return fmt.Errorf("%s %s: invalid operation path %q", method, path, r.Operation)
		}
		var op struct {
			Status     string `json:"status"`
			StatusCode int    `json:"status_code"`
			Error      string `json:"err"`
		}
		if _, err := c.get(ctx, r.Operation+"/wait?timeout=120", &op); err != nil {
			return err
		}
		if op.StatusCode != 200 {
			return fmt.Errorf("%s %s: operation %s: %s (%d): %s", method, path, r.Operation, op.Status, op.StatusCode, op.Error)
		}
		return nil
	default:
		return fmt.Errorf("%s %s: unexpected response type %q", method, path, r.Type)
	}
}

func instancePath(name string) string { return "/1.0/instances/" + url.PathEscape(name) }

func poolPath(pool string) string { return "/1.0/storage-pools/" + url.PathEscape(pool) }

func customVolumesPath(pool string) string { return poolPath(pool) + "/volumes/custom" }

func customVolumePath(pool, volume string) string {
	return customVolumesPath(pool) + "/" + url.PathEscape(volume)
}
