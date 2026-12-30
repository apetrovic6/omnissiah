package main

import (
	"cmp"
	"fmt"
	"slices"
	"strings"
)

// marker finds the comment again. It is the first line of every summary.
const marker = "<!-- closure-diff -->"

const minLimit = 4000

type result struct {
	Machine       string
	Problem       string // why there is no comparison
	Changes       []change
	Before, After int64
}

// important are the packages worth seeing first: kernel, drivers, cluster and databases.
var important = []string{
	"linux", "nvidia-x11", "rke2", "containerd", "etcd", "systemd", "glibc", "openssl", "openssh", "nix",
	"postgresql", "forgejo", "home-assistant", "homeassistant", "zfs-user", "zfs-kernel", "longhorn", "caddy",
}

func render(results []result, limit int) string {
	var b strings.Builder
	b.WriteString(marker + "\n### Package changes per machine\n\n")
	b.WriteString("| Machine | Updated | Added | Removed | Size |\n| --- | ---: | ---: | ---: | ---: |\n")

	machines := map[change][]string{}
	var compared []string
	for _, r := range results {
		if r.Problem != "" {
			fmt.Fprintf(&b, "| %s | not compared: %s | | | |\n", r.Machine, r.Problem)
			continue
		}
		compared = append(compared, r.Machine)
		var updated, added, removed int
		for _, c := range r.Changes {
			machines[c] = append(machines[c], r.Machine)
			switch {
			case c.Before == "":
				added++
			case c.After == "":
				removed++
			default:
				updated++
			}
		}
		fmt.Fprintf(&b, "| %s | %d | %d | %d | %s (%s) |\n", r.Machine, updated, added, removed, size(r.After), delta(r.After-r.Before))
	}

	var all []change
	for c := range machines {
		all = append(all, c)
	}
	slices.SortFunc(all, func(x, y change) int {
		return cmp.Or(strings.Compare(x.Name, y.Name), strings.Compare(x.Before, y.Before), strings.Compare(x.After, y.After))
	})
	row := func(c change) string {
		return fmt.Sprintf("| `%s` | %s | %s | %s |\n", c.Name, versions(c.Before), versions(c.After), where(machines[c], compared))
	}
	const header = "| Package | Before | After | Machines |\n| --- | --- | --- | --- |\n"

	var first strings.Builder
	for _, c := range all {
		if slices.Contains(important, c.Name) {
			first.WriteString(row(c))
		}
	}
	if first.Len() > 0 {
		b.WriteString("\n" + header + first.String())
	}

	for _, group := range []struct {
		title string
		in    func(change) bool
	}{
		{"Updated", func(c change) bool { return c.Before != "" && c.After != "" }},
		{"Added", func(c change) bool { return c.Before == "" }},
		{"Removed", func(c change) bool { return c.After == "" }},
	} {
		var rows []string
		for _, c := range all {
			if group.in(c) {
				rows = append(rows, row(c))
			}
		}
		if len(rows) == 0 {
			continue
		}
		open := fmt.Sprintf("\n<details><summary>%s: %d</summary>\n\n%s", group.title, len(rows), header)
		const cut, end = "\nThis list is cut; the comment would be too long.\n", "\n</details>\n"
		if b.Len()+len(open)+len(cut)+len(end)+tail > limit {
			fmt.Fprintf(&b, "\n%s: %d, left out because the comment would be too long.\n", group.title, len(rows))
			continue
		}
		b.WriteString(open)
		for _, text := range rows {
			if b.Len()+len(text)+len(cut)+len(end)+tail > limit {
				b.WriteString(cut)
				break
			}
			b.WriteString(text)
		}
		b.WriteString(end)
	}
	b.WriteString(footer)
	return b.String()
}

const footer = "\nOnly packages with a version are listed. A rebuild of the same version doesn't show.\n"

// tail is room kept for the footer and for one-line notes about groups that no longer fit.
const tail = len(footer) + 300

func versions(v string) string {
	if v == "" {
		return "–"
	}
	return "`" + v + "`"
}

func where(on, compared []string) string {
	if len(on) == len(compared) && len(on) > 1 {
		return "all"
	}
	return strings.Join(on, ", ")
}

func size(n int64) string { return fmt.Sprintf("%.1f GiB", float64(n)/(1<<30)) }

func delta(n int64) string { return fmt.Sprintf("%+.0f MiB", float64(n)/(1<<20)) }
