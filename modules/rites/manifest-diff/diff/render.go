package main

import (
	"fmt"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"
)

// marker finds the comment again. It is the first line of every body.
const marker = "<!-- manifest-diff -->"

const (
	minLimit = 2000
	// maxLine keeps one minified dashboard or CRD from using up a whole app's share.
	maxLine = 400
	maxName = 120
)

// Text from the pull request appears in two places only, and is inert in both:
//   - names go through clean(), which leaves nothing Markdown, HTML or a mention could be made of, and sit in
//     a code span;
//   - diff lines go through visible() and sit in a fence longer than any run of backticks inside. Forgejo
//     looks for mentions and issue references outside code only (modules/markup/mdstripper, 17.0.5).

// clean keeps the characters Kubernetes names, kinds and file names need.
func clean(s string) string {
	s = strings.Map(func(r rune) rune {
		if r < utf8.RuneSelf && (unicode.IsLetter(r) || unicode.IsDigit(r) || strings.ContainsRune("._:/-() ", r)) {
			return r
		}
		return '?'
	}, s)
	if len(s) > maxName {
		s = s[:maxName] + "..."
	}
	return s
}

func code(s string) string { return "`" + clean(s) + "`" }

// visible spells out control and invisible characters (a carriage return, a bidi override) and cuts long lines.
func visible(line string) string {
	var b strings.Builder
	for _, r := range line {
		if b.Len() > maxLine {
			b.WriteString(" [line cut]")
			break
		}
		if r != '\t' && (unicode.IsControl(r) || unicode.Is(unicode.Cf, r) || r == '\u2028' || r == '\u2029' || r == utf8.RuneError) {
			fmt.Fprintf(&b, "<U+%04X>", r)
			continue
		}
		b.WriteRune(r)
	}
	return b.String()
}

func fenceFor(lines []string) string {
	longest := 2
	for _, l := range lines {
		run := 0
		for _, r := range l {
			if r == '`' {
				run++
				longest = max(longest, run)
			} else {
				run = 0
			}
		}
	}
	return strings.Repeat("`", longest+1)
}

// lost are the kinds whose removal deletes data or everything in a namespace.
func lost(r resource) bool {
	switch r.Kind {
	case "PersistentVolumeClaim", "GarageBucket", "GarageKey", "Namespace":
		return true
	case "Cluster":
		return r.Group == "postgresql.cnpg.io"
	}
	return false
}

func risky(r resource) bool {
	switch r.Kind {
	case "CustomResourceDefinition", "Namespace", "PersistentVolumeClaim",
		"Role", "ClusterRole", "RoleBinding", "ClusterRoleBinding",
		"Secret", "SopsSecret", unrecognised:
		return true
	}
	return false
}

func short(commit string) string { return commit[:min(len(commit), 12)] }

func plural(n int, one string) string {
	if n == 1 {
		return "1 " + one
	}
	return fmt.Sprintf("%d %ss", n, one)
}

// render returns the comment, at most limit bytes. The summary comes first and is only cut if it alone would
// not fit; the diffs share what is left.
func render(rep report, limit int) string {
	head := marker + "\n### Rendered manifest changes\n\n"
	span := fmt.Sprintf("Merge base `%s` to `%s`", short(rep.Base), short(rep.Head))
	if len(rep.Apps) == 0 {
		return head + span + ": no change to the rendered manifests.\n"
	}

	var all []change
	for _, a := range rep.Apps {
		all = append(all, a.Changes...)
	}
	total := appDiff{Changes: all}
	head += fmt.Sprintf("%s: %s, %d added, %d removed, %d changed.\n", span,
		plural(len(rep.Apps), "app"), total.count(added), total.count(removed), total.count(changed))

	var summary []string
	section := func(title string, lines []string) {
		if len(lines) > 0 {
			summary = append(summary, "", title, "")
			summary = append(summary, lines...)
		}
	}
	var gone []string
	byKind := map[string]map[action][]string{}
	for _, c := range all {
		if c.Action == removed && lost(c.Res) {
			line := fmt.Sprintf("- %s %s in %s", clean(c.Res.Kind), code(c.Res.label()), code(c.App))
			if c.Other != "" {
				line += fmt.Sprintf(", moved to %s: check that ArgoCD won't prune it on the way", code(c.Other))
			}
			gone = append(gone, line)
			continue
		}
		if risky(c.Res) {
			if byKind[c.Res.Kind] == nil {
				byKind[c.Res.Kind] = map[action][]string{}
			}
			byKind[c.Res.Kind][c.Action] = append(byKind[c.Res.Kind][c.Action], code(c.Res.label()))
		}
	}
	section("**Removed. Pruning these deletes data or a whole namespace:**", gone)
	var kinds []string
	for kind := range byKind {
		kinds = append(kinds, kind)
	}
	slices.Sort(kinds)
	var lines []string
	for _, kind := range kinds {
		for _, act := range []action{removed, added, changed} {
			if names := byKind[kind][act]; len(names) > 0 {
				lines = append(lines, fmt.Sprintf("- %s %s: %s", clean(kind), act, strings.Join(names, ", ")))
			}
		}
	}
	section("**Look closely:**", lines)
	lines = nil
	for _, a := range rep.Apps {
		lines = append(lines, fmt.Sprintf("| %s | %d | %d | %d |", code(a.Name), a.count(added), a.count(removed), a.count(changed)))
	}
	summary = append(summary, "", "| App | Added | Removed | Changed |", "| --- | ---: | ---: | ---: |")
	body := strings.Join(append(summary, lines...), "\n") + "\n"

	const cutNote = "\n**This summary is cut: it does not fit in a comment. Read the pull request's Files changed tab.**\n"
	if room := limit - len(head) - len(cutNote); len(body) > room {
		return head + body[:strings.LastIndexByte(body[:room], '\n')+1] + cutNote
	}
	return head + body + details(rep.Apps, limit-len(head)-len(body))
}

// details renders one collapsed block per app within budget. Small apps come out whole and leave their unused
// share to the larger ones. If not even the cut blocks fit, the smallest win and a last line says so.
func details(apps []appDiff, budget int) string {
	const omitted = "\nThe diffs of %d more app(s) are left out: the comment is full. Read the Files changed tab.\n"
	budget -= len(omitted) + 10
	order := make([]int, len(apps))
	full := make([]string, len(apps))
	for i := range apps {
		order[i], full[i] = i, block(apps[i], -1)
	}
	slices.SortStableFunc(order, func(x, y int) int { return len(full[x]) - len(full[y]) })

	out, missing := make([]string, len(apps)), 0
	for n, i := range order {
		share := max(budget, 0) / (len(order) - n)
		text := full[i]
		if len(text) > share {
			text = block(apps[i], share)
		}
		if text == "" {
			missing++
			continue
		}
		out[i] = text
		budget -= len(text)
	}
	result := strings.Join(out, "")
	if missing > 0 {
		result += fmt.Sprintf(omitted, missing)
	}
	return result
}

// block renders one app. budget is in bytes, -1 for no limit; "" means that nothing useful fits.
func block(a appDiff, budget int) string {
	var lines, hidden []string
	for _, f := range a.Files {
		if f.Hidden {
			hidden = append(hidden, code(f.Path))
			continue
		}
		lines = append(lines, "# "+clean(f.Path))
		for _, l := range f.Lines {
			lines = append(lines, visible(l))
		}
	}
	open := fmt.Sprintf("\n<details><summary>%s: %d added, %d removed, %d changed</summary>\n",
		clean(a.Name), a.count(added), a.count(removed), a.count(changed))
	var notes []string
	for _, c := range a.Changes {
		if c.Other != "" {
			from, to := c.Other, c.App
			if c.Action == removed {
				from, to = to, from
			}
			notes = append(notes, fmt.Sprintf("- %s %s moved from %s to %s", clean(c.Res.Kind), code(c.Res.label()), code(from), code(to)))
		}
	}
	if len(hidden) > 0 {
		notes = append(notes, "- Content not shown (secret or unrecognised): "+strings.Join(hidden, ", "))
	}
	if len(notes) > 0 {
		open += "\n" + strings.Join(notes, "\n") + "\n"
	}
	const end = "\n</details>\n"
	if len(lines) == 0 {
		if budget >= 0 && len(open)+len(end) > budget {
			return ""
		}
		return open + end
	}
	fence := fenceFor(lines)
	open += "\n" + fence + "diff\n"
	shut := fence + "\n"
	if budget >= 0 {
		const note = "\nDiff cut: %d of %d lines shown. Read the rest in the Files changed tab.\n"
		size, keep := len(open)+len(shut)+len(note)+20+len(end), 0
		for _, l := range lines {
			if size += len(l) + 1; size > budget {
				break
			}
			keep++
		}
		if keep == 0 {
			return ""
		}
		if keep < len(lines) {
			shut += fmt.Sprintf(note, keep, len(lines))
			lines = lines[:keep]
		}
	}
	return open + strings.Join(lines, "\n") + "\n" + shut + end
}
