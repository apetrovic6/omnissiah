// closure-diff compares which packages the machines run at two commits and writes a Markdown summary: per
// machine the number of changed packages and the size, then every version change with its machines.
//
// It downloads and builds nothing. Nix evaluates each machine's system path at both commits, and the binary
// cache lists what is in it. A machine that fails to evaluate or isn't in the cache is reported as such.
//
// The work is split so that the token never meets the evaluation of new flake inputs:
//
//	closure-diff -base <commit> -head <commit> -machines '["a","b"]' > summary.md
//	closure-diff -post summary.md -head <commit>
package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"regexp"
	"strings"

	"manifest-diff/internal/forge"
)

var (
	commitRE  = regexp.MustCompile(`^[0-9a-f]{40}$`)
	machineRE = regexp.MustCompile(`^[a-z][a-z0-9-]*$`)
)

func main() {
	if err := run(os.Args[1:], os.Getenv, nix, os.Stdout, os.Stderr); err != nil {
		fmt.Fprintln(os.Stderr, "closure-diff:", err)
		os.Exit(1)
	}
}

// nix runs one nix command and returns its output.
func nix(args ...string) ([]byte, error) {
	cmd := exec.Command("nix", args...)
	var stderr strings.Builder
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		lines := strings.Split(strings.TrimSpace(stderr.String()), "\n")
		return nil, fmt.Errorf("nix %s: %w: %s", args[0], err, lines[len(lines)-1])
	}
	return out, nil
}

func run(args []string, getenv func(string) string, nix func(...string) ([]byte, error), out, log io.Writer) error {
	fs := flag.NewFlagSet("closure-diff", flag.ContinueOnError)
	repo := fs.String("repo", ".", "git checkout holding both commits")
	base := fs.String("base", "", "commit to compare with")
	head := fs.String("head", "", "commit to describe")
	list := fs.String("machines", "", "JSON array of names; those that aren't machines are skipped")
	store := fs.String("store", "https://ncps.noosphere.uk", "binary cache that holds the systems")
	limit := fs.Int("limit", 60000, "largest summary, in bytes")
	post := fs.String("post", "", "post this summary on the open pull request of -head (FORGE_URL, REPOSITORY, COMMENT_TOKEN)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 0 || !commitRE.MatchString(*head) {
		return errors.New("-head must be a full commit, and there are no other arguments")
	}
	if *post != "" {
		return postSummary(*post, *head, getenv, out)
	}
	if !commitRE.MatchString(*base) {
		return errors.New("-base must be a full commit")
	}
	if *limit < minLimit {
		return fmt.Errorf("-limit must be at least %d", minLimit)
	}

	path, err := absolute(*repo)
	if err != nil {
		return err
	}
	flake := func(commit string) string { return "git+file://" + path + "?rev=" + commit }

	var wanted, known []string
	if err := json.Unmarshal([]byte(*list), &wanted); err != nil {
		return errors.New("-machines is not a JSON array of names")
	}
	raw, err := nix("eval", "--json", flake(*head)+"#nixosConfigurations", "--apply", "builtins.attrNames")
	if err != nil {
		return err
	}
	if err := json.Unmarshal(raw, &known); err != nil {
		return fmt.Errorf("the list of machines: %w", err)
	}

	system := func(commit, machine string) (closure, error) {
		// One process per machine: together they need more memory than a slot has.
		// A store in memory spares the slot's slow disk. It can't build, which the workstations' evaluation
		// needs, so those get the real store (the same as rituals/machines-to-build.sh).
		attr := flake(commit) + "#checks.x86_64-linux." + machine + ".outPath"
		out, err := nix("eval", "--store", "dummy://?read-only=false", "--raw", attr)
		if err != nil {
			out, err = nix("eval", "--raw", attr)
		}
		if err != nil {
			return nil, err
		}
		top := string(out)
		raw, err := nix("path-info", "--store", *store, "--recursive", "--json", "--json-format", "1", top)
		if err != nil {
			return nil, err
		}
		return parseClosure(raw, top)
	}

	var results []result
	for _, name := range intersect(wanted, known) {
		if !machineRE.MatchString(name) {
			return errors.New("unexpected machine name")
		}
		fmt.Fprintf(log, "%s\n", name)
		r := result{Machine: name}
		var before, after closure
		// Nix's message goes to the log only: it can quote anything from the new inputs.
		if after, err = system(*head, name); err != nil {
			fmt.Fprintf(log, "  after: %v\n", err)
			r.Problem = "the new system is not in the cache"
		} else if before, err = system(*base, name); err != nil {
			fmt.Fprintf(log, "  before: %v\n", err)
			r.Problem = "the current system is not in the cache"
		} else {
			r.Changes, r.Before, r.After = compare(before, after), before.size(), after.size()
		}
		results = append(results, r)
	}
	if len(results) == 0 {
		return errors.New("none of -machines is a machine")
	}
	_, err = io.WriteString(out, render(results, *limit))
	return err
}

func postSummary(file, head string, getenv func(string) string, out io.Writer) error {
	raw, err := os.ReadFile(file)
	if err != nil {
		return err
	}
	body := string(raw)
	if !strings.HasPrefix(body, marker+"\n") {
		return errors.New("that file is not a closure-diff summary")
	}
	token := getenv("COMMENT_TOKEN")
	if token == "" {
		return errors.New("COMMENT_TOKEN is not set")
	}
	client, err := forge.NewClient(getenv("FORGE_URL"), token, getenv("REPOSITORY"))
	if err != nil {
		return err
	}
	number, err := client.OpenPullRequest(head)
	if err != nil {
		return err
	}
	if number == 0 {
		fmt.Fprintln(out, "no open pull request has this commit; nothing to comment on")
		return nil
	}
	action, err := client.Upsert(number, marker, body, true)
	if err != nil {
		return err
	}
	fmt.Fprintf(out, "comment on #%d: %s\n", number, action)
	return nil
}
