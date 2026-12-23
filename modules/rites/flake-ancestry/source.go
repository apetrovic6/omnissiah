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
	Type, Host, Owner, Repo, URL, Path, ID, Rev, NarHash string
}

func (s *lockedSource) UnmarshalJSON(blob []byte) error {
	return exactFields(blob, map[string]any{
		"type": &s.Type, "host": &s.Host, "owner": &s.Owner, "repo": &s.Repo,
		"url": &s.URL, "path": &s.Path, "id": &s.ID, "rev": &s.Rev, "narHash": &s.NarHash,
	})
}

type pin struct {
	source  string // canonical repository (also used in exception trailers)
	rev     string
	public  bool
	narHash string
	problem string // malformed evidence, not an approvable history change
	archive archivePin
}

type archivePin struct {
	url, narHash string
	issue        string
	versionPath  string // FlakeHub release metadata, on api.flakehub.com
	revisionURL  string // full Git revision sidecar for a NixOS release
}

var (
	sourcePart = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.-]*$`)
	objectID   = regexp.MustCompile(`^(?:[0-9a-f]{40}|[0-9a-f]{64})$`)
	channel    = regexp.MustCompile(`^nix(?:os|pkgs)-(?:unstable|[0-9]{2}\.[0-9]{2})(?:-(?:small|darwin|aarch64))?$`)
	release    = regexp.MustCompile(`^nix(?:os|pkgs)-[0-9]{2}\.[0-9]{2}[A-Za-z0-9.-]*\.([0-9a-f]{7,64})$`)
	releaseID  = regexp.MustCompile(`^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$`)
)

func (s lockedSource) normalize() pin {
	p := pin{rev: strings.ToLower(s.Rev)}
	if p.rev == "" && s.Type != "tarball" {
		p.narHash = s.NarHash
	}
	if p.rev != "" && !objectID.MatchString(p.rev) {
		p.problem = "revision is not a full Git object ID"
	}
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
		if s.Type == "tarball" {
			p.archive.url, p.archive.narHash = s.URL, s.NarHash
			if ok {
				p.source = p.archive.repository(host, path, p.rev)
			}
		} else if ok {
			p.source = gitRepository(host, path)
		}
	}
	if p.source != "" {
		p.public = true
		return p
	}

	// Keep source moves detectable even for non-Git or unsupported inputs.
	// Do not put an arbitrary URL (possibly containing credentials) in logs
	// or in a suggested exception trailer.
	s.Rev, s.NarHash = "", ""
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

func (a *archivePin) repository(host string, path []string, rev string) string {
	const nixpkgs = "https://github.com/nixos/nixpkgs"
	const mismatch = "archive URL revision does not match the locked revision"
	switch {
	case forgejo(host):
		if len(path) == 7 && path[0] == "api" && path[1] == "v1" && path[2] == "repos" {
			path = path[3:]
		}
		if len(path) == 4 && path[2] == "archive" {
			archiveRev, ok := strings.CutSuffix(path[3], ".tar.gz")
			if ok && objectID.MatchString(archiveRev) {
				if rev != "" && rev != archiveRev {
					a.issue = mismatch
				}
				return gitRepository(host, path[:2])
			}
		}
	case host == "api.flakehub.com" || host == "flakehub.com":
		if host == "api.flakehub.com" && len(path) == 7 && path[0] == "f" && path[1] == "pinned" &&
			sourcePart.MatchString(path[4]) && releaseID.MatchString(path[5]) && path[6] == "source.tar.gz" {
			if repo := gitRepository("github.com", path[2:4]); repo != "" {
				a.versionPath = "/version/" + strings.Join(path[2:4], "/") + "/=" + path[4]
				return repo
			}
		}
		if len(path) == 4 && path[0] == "f" && strings.HasSuffix(path[3], ".tar.gz") {
			a.issue = "mutable FlakeHub URL does not pin an archive to the locked revision"
			return gitRepository("github.com", path[1:3])
		}
	case host == "channels.nixos.org":
		if len(path) == 2 && channel.MatchString(path[0]) && path[1] == "nixexprs.tar.xz" {
			a.issue = "mutable channel URL does not pin an archive to the locked revision"
			return nixpkgs
		}
	case host == "releases.nixos.org":
		if (len(path) == 3 || len(path) == 4 && sourcePart.MatchString(path[1])) &&
			(path[0] == "nixos" || path[0] == "nixpkgs") && path[len(path)-1] == "nixexprs.tar.xz" {
			if match := release.FindStringSubmatch(path[len(path)-2]); match != nil {
				if rev != "" && !strings.HasPrefix(rev, match[1]) {
					a.issue = mismatch
				}
				a.revisionURL = "https://" + host + "/" + strings.Join(path[:len(path)-1], "/") + "/git-revision"
				return nixpkgs
			}
		}
	}
	return ""
}

func (p pin) contentChange(next pin) string {
	if p.rev == "" && next.rev == "" && p.narHash != next.narHash {
		return "narHash changed without a Git revision"
	}
	if next.archive.issue != "" {
		return "candidate " + next.archive.issue
	}
	if p.archive.issue != "" {
		return "base " + p.archive.issue
	}
	if p.rev == next.rev && (p.archive.url != next.archive.url || p.archive.narHash != next.archive.narHash) {
		if p.rev == "" {
			return "archive URL or narHash changed without a Git revision"
		}
		return "archive URL or narHash changed at the same Git revision"
	}
	return ""
}

func (p pin) tuple() string {
	rev := p.rev
	if rev == "" {
		rev = "-"
	}
	if !objectID.MatchString(rev) && rev != "-" {
		rev = "<invalid>"
	}
	tuple := p.source + "@" + rev
	if p.archive.url != "" || p.archive.narHash != "" {
		// Exception trailers must cover the exact fetch identity without
		// exposing arbitrary URLs, including any embedded credentials.
		identity, _ := json.Marshal([2]string{p.archive.url, p.archive.narHash})
		tuple += fmt.Sprintf("#tarball:%x", sha256.Sum256(identity))
	}
	if p.narHash != "" {
		tuple += fmt.Sprintf("#nar:%x", sha256.Sum256([]byte(p.narHash)))
	}
	return tuple
}
