package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

// closure maps every store path of a system to its unpacked size.
type closure map[string]int64

func parseClosure(raw []byte, top string) (closure, error) {
	var paths map[string]*struct {
		NarSize int64 `json:"narSize"`
	}
	if err := json.Unmarshal(raw, &paths); err != nil {
		return nil, fmt.Errorf("nix path-info: %w", err)
	}
	c := closure{}
	for path, info := range paths {
		if info == nil {
			return nil, errors.New("the cache lacks a part of the system")
		}
		c[path] = info.NarSize
	}
	if _, ok := c[top]; !ok {
		return nil, errors.New("the cache's answer lacks the system itself")
	}
	return c, nil
}

func (c closure) size() (total int64) {
	for _, n := range c {
		total += n
	}
	return total
}

var (
	// A store path's name, in the characters Nix allows. Nothing in it can end a Markdown code span.
	pathRE = regexp.MustCompile(`^/nix/store/[0-9a-z]{32}-([0-9A-Za-z+._?=-]+)$`)
	// Nix's own rule: the version starts at the first dash that no letter follows.
	versionRE = regexp.MustCompile(`^(.+?)-([^A-Za-z].*)$`)
	// The other outputs of a package have its version, so they would only repeat it.
	outputRE = regexp.MustCompile(`-(bin|data|debug|dev|devdoc|dist|doc|getent|info|lib|libs|man|out|static|terminfo|xgcc)$`)
)

// packages maps names to their versions. Paths without a version (units, scripts, config files) change with
// almost every update and say little, so they are left out.
func (c closure) packages() map[string][]string {
	found := map[string][]string{}
	for path := range c {
		m := pathRE.FindStringSubmatch(path)
		if m == nil {
			continue
		}
		name := m[1]
		for outputRE.MatchString(name) {
			name = outputRE.ReplaceAllString(name, "")
		}
		v := versionRE.FindStringSubmatch(name)
		if v == nil || strings.HasPrefix(v[1], "nixos-system-") {
			continue
		}
		if !slices.Contains(found[v[1]], v[2]) {
			found[v[1]] = append(found[v[1]], v[2])
		}
	}
	for _, versions := range found {
		slices.Sort(versions)
	}
	return found
}

// change is one package's versions before and after; an empty side means added or removed.
type change struct{ Name, Before, After string }

func compare(before, after closure) []change {
	old, new := before.packages(), after.packages()
	var changes []change
	for name, versions := range old {
		if !slices.Equal(versions, new[name]) {
			changes = append(changes, change{name, strings.Join(versions, ", "), strings.Join(new[name], ", ")})
		}
	}
	for name, versions := range new {
		if _, ok := old[name]; !ok {
			changes = append(changes, change{Name: name, After: strings.Join(versions, ", ")})
		}
	}
	return changes
}

func intersect(wanted, known []string) []string {
	var both []string
	for _, name := range wanted {
		if slices.Contains(known, name) && !slices.Contains(both, name) {
			both = append(both, name)
		}
	}
	slices.Sort(both)
	return both
}

func absolute(repo string) (string, error) {
	path, err := filepath.Abs(repo)
	if err != nil {
		return "", err
	}
	if strings.ContainsAny(path, "?#%") {
		return "", errors.New("the checkout's path has a character that a flake address can't hold")
	}
	return path, nil
}
