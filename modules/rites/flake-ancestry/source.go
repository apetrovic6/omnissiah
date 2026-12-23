package main

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net/url"
	"regexp"
	"strings"
)

type lockedSource struct {
	Type, Host, Owner, Repo, URL, Path, ID, Rev string
}

func (s *lockedSource) UnmarshalJSON(blob []byte) error {
	return exactFields(blob, map[string]any{
		"type": &s.Type, "host": &s.Host, "owner": &s.Owner, "repo": &s.Repo,
		"url": &s.URL, "path": &s.Path, "id": &s.ID, "rev": &s.Rev,
	})
}

type pin struct {
	source  string // canonical repository (also used in exception trailers)
	rev     string
	public  bool
	problem string
}

var (
	sourcePart = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.-]*$`)
	objectID   = regexp.MustCompile(`^(?:[0-9a-f]{40}|[0-9a-f]{64})$`)
	channel    = regexp.MustCompile(`^nix(?:os|pkgs)-(?:unstable|[0-9]{2}\.[0-9]{2})(?:-(?:small|darwin|aarch64))?$`)
	release    = regexp.MustCompile(`^nix(?:os|pkgs)-[0-9]{2}\.[0-9]{2}[^/]*\.([0-9a-f]{7,64})$`)
)

func (s lockedSource) normalize() pin {
	p := pin{rev: strings.ToLower(s.Rev)}
	if p.rev != "" && !objectID.MatchString(p.rev) {
		p.problem = "revision is not a full Git object ID"
	}
	var archiveRev string
	switch s.Type {
	case "github", "gitlab":
		host := strings.ToLower(s.Host)
		if s.Type == "github" && (host == "" || host == "github.com") {
			p.source = gitRepository("github.com", []string{s.Owner, s.Repo})
		} else if s.Type == "gitlab" && (host == "" || host == "gitlab.com" || host == "gitlab.gnome.org") {
			if host == "" {
				host = "gitlab.com"
			}
			p.source = gitRepository(host, append(strings.Split(s.Owner, "/"), s.Repo))
		}
	case "git", "tarball":
		host, path, ok := splitPublicURL(s.URL, s.Type == "git")
		if ok && s.Type == "git" {
			p.source = gitRepository(host, path)
		} else if ok {
			p.source, archiveRev = tarballRepository(host, path)
		}
	}
	if p.source != "" {
		p.public = true
		if p.rev != "" && archiveRev != "" && !strings.HasPrefix(p.rev, archiveRev) {
			p.problem = "archive URL revision does not match the locked revision"
		}
		return p
	}

	// Keep source moves detectable even for non-Git or unsupported inputs.
	// Do not put an arbitrary URL (possibly containing credentials) in logs
	// or in a suggested exception trailer.
	s.Rev = ""
	identity, _ := json.Marshal(s)
	p.source = fmt.Sprintf("unsupported:%x", sha256.Sum256(identity))
	return p
}

func splitPublicURL(raw string, git bool) (string, []string, bool) {
	if git {
		raw = strings.TrimPrefix(raw, "git+")
	}
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.User != nil || u.RawQuery != "" || u.ForceQuery || u.Fragment != "" || u.Opaque != "" || u.RawPath != "" || u.Path == "" {
		return "", nil, false
	}
	return strings.ToLower(u.Host), strings.Split(strings.TrimPrefix(u.Path, "/"), "/"), true
}

func forgejo(host string) bool {
	return host == "forge.ugalabugala.org" || host == "forge.noosphere.uk" || host == "git.clan.lol"
}

func gitRepository(host string, path []string) string {
	switch {
	case host == "spectrum-os.org":
		if len(path) == 2 && path[0] == "git" && path[1] == "spectrum" {
			return "https://spectrum-os.org/git/spectrum"
		}
		return ""
	case host == "github.com" || forgejo(host):
		if len(path) != 2 {
			return ""
		}
	case host == "gitlab.com" || host == "gitlab.gnome.org":
		if len(path) < 2 {
			return ""
		}
	default:
		return ""
	}

	last := len(path) - 1
	repo := strings.TrimSuffix(path[last], ".git")
	if !sourcePart.MatchString(repo) {
		return ""
	}
	for _, part := range path[:last] {
		if !sourcePart.MatchString(part) {
			return ""
		}
	}
	name := strings.Join(path[:last], "/") + "/" + repo
	if host == "github.com" || forgejo(host) {
		name = strings.ToLower(name)
	}
	return "https://" + host + "/" + name
}

func tarballRepository(host string, path []string) (repo string, archiveRev string) {
	const nixpkgs = "https://github.com/nixos/nixpkgs"
	switch {
	case forgejo(host):
		if len(path) == 7 && path[0] == "api" && path[1] == "v1" && path[2] == "repos" {
			path = path[3:]
		}
		if len(path) == 4 && path[2] == "archive" {
			rev, ok := strings.CutSuffix(path[3], ".tar.gz")
			if ok && objectID.MatchString(rev) {
				return gitRepository(host, path[:2]), rev
			}
		}
	case host == "api.flakehub.com":
		if len(path) == 7 && path[0] == "f" && path[1] == "pinned" && sourcePart.MatchString(path[4]) && sourcePart.MatchString(path[5]) && path[6] == "source.tar.gz" {
			return gitRepository("github.com", path[2:4]), ""
		}
	case host == "flakehub.com":
		if len(path) == 4 && path[0] == "f" && strings.HasSuffix(path[3], ".tar.gz") {
			return gitRepository("github.com", path[1:3]), ""
		}
	case host == "channels.nixos.org":
		if len(path) == 2 && channel.MatchString(path[0]) && path[1] == "nixexprs.tar.xz" {
			return nixpkgs, ""
		}
	case host == "releases.nixos.org":
		if len(path) >= 3 && len(path) <= 4 && (path[0] == "nixos" || path[0] == "nixpkgs") && path[len(path)-1] == "nixexprs.tar.xz" {
			if match := release.FindStringSubmatch(path[len(path)-2]); match != nil {
				return nixpkgs, match[1]
			}
		}
	}
	return "", ""
}

func (p pin) tuple() string {
	rev := p.rev
	if rev == "" {
		rev = "-"
	}
	if !objectID.MatchString(rev) && rev != "-" {
		rev = "<invalid>"
	}
	return p.source + "@" + rev
}
