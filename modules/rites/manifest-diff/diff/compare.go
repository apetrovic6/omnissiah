package main

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"slices"
	"strings"
)

// unrecognised is the kind of a document this program can't read. Its content is never shown: it might be a
// Secret written in a way the small parser below doesn't know.
const unrecognised = "(unrecognised)"

type resource struct {
	Kind, Group, Namespace, Name string
}

func (r resource) label() string {
	if r.Namespace == "" {
		return r.Name
	}
	return r.Namespace + "/" + r.Name
}

func (r resource) secret() bool { return r.Kind == "Secret" || r.Kind == "SopsSecret" }

type action string

const (
	added   action = "added"
	removed action = "removed"
	changed action = "changed"
)

type change struct {
	Action action
	Res    resource
	App    string
	// Other is the other app of a resource that moved: the new one on a removal, the old one on an addition.
	Other string
}

type fileDiff struct {
	Path   string // relative to the app
	Hidden bool
	Lines  []string // hunks, raw; nil when hidden
}

type appDiff struct {
	Name    string
	Changes []change
	Files   []fileDiff
}

func (a appDiff) count(want action) int {
	n := 0
	for _, c := range a.Changes {
		if c.Action == want {
			n++
		}
	}
	return n
}

type report struct {
	Base, Head string // full commit IDs; Base is the merge base
	Apps       []appDiff
}

type gitRepo string

func (g gitRepo) run(args ...string) ([]byte, error) {
	cmd := exec.Command("git", append([]string{"-C", string(g), "--literal-pathspecs"}, args...)...)
	cmd.Env = append(os.Environ(), "LC_ALL=C", "GIT_EXTERNAL_DIFF=")
	out, err := cmd.Output()
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			return nil, fmt.Errorf("git %s: %v: %s", args[0], err, bytes.TrimSpace(exit.Stderr))
		}
		return nil, fmt.Errorf("git %s: %w", args[0], err)
	}
	return out, nil
}

func (g gitRepo) commit(rev string) (string, error) {
	out, err := g.run("rev-parse", "--verify", "--end-of-options", rev+"^{commit}")
	return strings.TrimSpace(string(out)), err
}

type id struct {
	app string
	res resource
}

func compare(g gitRepo, base, head, manifests string) (report, error) {
	manifests = strings.Trim(manifests, "/")
	base, err := g.commit(base)
	if err != nil {
		return report{}, err
	}
	head, err = g.commit(head)
	if err != nil {
		return report{}, err
	}
	merge, err := g.run("merge-base", base, head)
	if err != nil {
		return report{}, fmt.Errorf("no merge base: %w", err)
	}
	rep := report{Base: strings.TrimSpace(string(merge)), Head: head}

	// Flags rather than config or .gitattributes decide what is shown: --text shows a file the pull request
	// marked binary, and no textconv or external diff runs.
	raw, err := g.run("diff-tree", "-r", "-z", "--raw", "--no-renames", "--no-abbrev", rep.Base, head, "--", manifests)
	if err != nil {
		return report{}, err
	}

	apps := map[string]*appDiff{}
	before, after := map[id]string{}, map[id]string{}
	fields := strings.Split(strings.TrimSuffix(string(raw), "\x00"), "\x00")
	for i := 0; i+1 < len(fields); i += 2 {
		meta, path := strings.Fields(strings.TrimPrefix(fields[i], ":")), fields[i+1]
		if len(meta) != 5 {
			return report{}, fmt.Errorf("unexpected git diff-tree output")
		}
		rel := strings.TrimPrefix(path, manifests+"/")
		app, file, ok := strings.Cut(rel, "/")
		if !ok {
			app, file = "(top level)", rel
		}
		a := apps[app]
		if a == nil {
			a = &appDiff{Name: app}
			apps[app] = a
		}
		hidden := false
		for side, into := range []map[id]string{before, after} {
			docs, err := g.docs(meta[side], meta[2+side], file)
			if err != nil {
				return report{}, err
			}
			for _, d := range docs {
				into[id{app, d.res}] += d.text + "\n---\n"
				hidden = hidden || d.res.secret() || d.res.Kind == unrecognised
			}
		}
		fd := fileDiff{Path: file, Hidden: hidden}
		if !hidden {
			out, err := g.run("diff", "--text", "--no-textconv", "--no-ext-diff", "--no-color", "--no-renames",
				"--unified=3", "--inter-hunk-context=0", "--diff-algorithm=histogram", "--ws-error-highlight=none",
				rep.Base, head, "--", path)
			if err != nil {
				return report{}, err
			}
			fd.Lines = hunks(string(out))
		}
		a.Files = append(a.Files, fd)
	}

	record := func(k id, act action) {
		apps[k.app].Changes = append(apps[k.app].Changes, change{Action: act, Res: k.res, App: k.app})
	}
	for k, text := range after {
		if old, ok := before[k]; !ok {
			record(k, added)
		} else if old != text {
			record(k, changed)
		}
	}
	for k := range before {
		if _, ok := after[k]; !ok {
			record(k, removed)
		}
	}
	for _, a := range apps {
		slices.SortFunc(a.Changes, func(x, y change) int {
			return strings.Compare(x.Res.Kind+"\x00"+x.Res.label()+"\x00"+x.Res.Group, y.Res.Kind+"\x00"+y.Res.label()+"\x00"+y.Res.Group)
		})
		rep.Apps = append(rep.Apps, *a)
	}
	slices.SortFunc(rep.Apps, func(x, y appDiff) int { return strings.Compare(x.Name, y.Name) })
	pairMoves(rep.Apps)
	return rep, nil
}

// pairMoves links a resource removed from one app and added to another.
func pairMoves(apps []appDiff) {
	gone, came := map[resource]*change{}, map[resource]*change{}
	for i := range apps {
		for j := range apps[i].Changes {
			c := &apps[i].Changes[j]
			switch {
			case c.Res.Kind == unrecognised:
			case c.Action == removed:
				gone[c.Res] = c
			case c.Action == added:
				came[c.Res] = c
			}
		}
	}
	for res, from := range gone {
		if to := came[res]; to != nil {
			from.Other, to.Other = to.App, from.App
		}
	}
}

// hunks drops git's file header, which repeats the untrusted path.
func hunks(diff string) []string {
	lines := strings.Split(strings.TrimSuffix(diff, "\n"), "\n")
	for i, line := range lines {
		if strings.HasPrefix(line, "@@ ") {
			return lines[i:]
		}
	}
	return nil // a mode change only
}

type document struct {
	res  resource
	text string
}

// docs returns the documents of one side of a changed file; none if the file doesn't exist there.
func (g gitRepo) docs(mode, blob, file string) ([]document, error) {
	if mode == "000000" {
		return nil, nil
	}
	if !strings.HasPrefix(mode, "100") { // a symlink or a submodule, never a manifest
		return []document{{resource{Kind: unrecognised, Name: file}, mode + blob}}, nil
	}
	out, err := g.run("cat-file", "blob", blob)
	if err != nil {
		return nil, err
	}
	docs := parse(string(out), file)
	// nixidy names files <Kind>-<name>.yaml. If the name says Secret, believe it whatever the content says.
	for _, kind := range []string{"Secret", "SopsSecret"} {
		if strings.HasPrefix(file, kind+"-") && !slices.ContainsFunc(docs, func(d document) bool { return d.res.secret() }) {
			docs = append(docs, document{resource{Kind: unrecognised, Name: file}, blob})
		}
	}
	return docs, nil
}

var (
	topKey     = regexp.MustCompile(`^["']?(kind|apiVersion|metadata)["']?[ \t]*:(?:[ \t]+(.*))?$`)
	metaKey    = regexp.MustCompile(`^([ ]+)["']?(name|namespace)["']?[ \t]*:[ \t]+(.*)$`)
	indented   = regexp.MustCompile(`^([ ]+)[^ #]`)
	kindValue  = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9]*$`)
	nestedKind = regexp.MustCompile(`["']?kind["']?[ \t]*:[ \t]*["']?(Secret|SopsSecret)\b`)
)

// parse reads just enough YAML to name each document. It handles the block style nixidy and Helm write; a
// document it can't place gets the kind unrecognised, which hides the file's content.
func parse(content, file string) []document {
	var docs []document
	var lines []string
	flush := func() {
		text := strings.Join(lines, "\n")
		blank := !slices.ContainsFunc(lines, func(l string) bool {
			l = strings.TrimSpace(l)
			return l != "" && !strings.HasPrefix(l, "#")
		})
		if !blank {
			docs = append(docs, document{identify(lines, file), text})
		}
		lines = nil
	}
	for line := range strings.SplitSeq(strings.ReplaceAll(content, "\r", "\n"), "\n") {
		if line == "---" || line == "..." || strings.HasPrefix(line, "--- ") || strings.HasPrefix(line, "---\t") {
			flush()
			if rest := strings.TrimSpace(strings.TrimLeft(line, "-.")); rest != "" && !strings.HasPrefix(rest, "#") {
				lines = append(lines, rest) // "--- {kind: Secret}"
			}
			continue
		}
		lines = append(lines, line)
	}
	flush()
	return docs
}

func identify(lines []string, file string) resource {
	unknown := resource{Kind: unrecognised, Name: file}
	var res resource
	kinds, inMeta, indent := 0, false, ""
	for _, line := range lines {
		if m := topKey.FindStringSubmatch(line); m != nil {
			inMeta = m[1] == "metadata"
			switch m[1] {
			case "kind":
				kinds++
				res.Kind = scalar(m[2])
			case "apiVersion":
				if group, _, ok := strings.Cut(scalar(m[2]), "/"); ok {
					res.Group = group
				}
			}
			continue
		}
		if !strings.HasPrefix(line, " ") && line != "" && line[0] != '#' && line[0] != '-' {
			inMeta = false
		}
		if !inMeta {
			continue
		}
		if m := indented.FindStringSubmatch(line); m != nil && indent == "" {
			indent = m[1]
		}
		if m := metaKey.FindStringSubmatch(line); m != nil && m[1] == indent {
			if m[2] == "name" {
				res.Name = scalar(m[3])
			} else {
				res.Namespace = scalar(m[3])
			}
		}
	}
	if kinds != 1 || !kindValue.MatchString(res.Kind) {
		return unknown
	}
	if strings.HasSuffix(res.Kind, "List") && nestedKind.MatchString(strings.Join(lines, "\n")) {
		return unknown // may carry Secrets as items
	}
	if res.Name == "" {
		res.Name = file
	}
	return res
}

func scalar(v string) string {
	v, _, _ = strings.Cut(v, " #")
	v = strings.TrimSpace(v)
	if len(v) >= 2 && (v[0] == '"' || v[0] == '\'') && v[len(v)-1] == v[0] {
		v = v[1 : len(v)-1]
	}
	return v
}
