// manifest-diff compares the rendered cluster manifests of a pull request with its merge base and writes a
// Markdown summary: apps, resources, risky kinds, and one collapsed diff per app.
//
// Without -post it only prints the summary. With -post (the CI step) it also adds the summary to the job
// summary and keeps one comment on the pull request up to date, using the run's automatic token.
//
// Everything read from the pull request is untrusted text: see render.go for how it is kept inert.
package main

import (
	"flag"
	"fmt"
	"io"
	"os"
	"strconv"

	"manifest-diff/internal/forge"
)

const defaultManifests = "modules/noosphere/taghmata/nixidy/manifests/prod"

func main() {
	if err := run(os.Args[1:], os.Getenv, os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, "manifest-diff:", err)
		os.Exit(1)
	}
}

func run(args []string, getenv func(string) string, out io.Writer) error {
	fs := flag.NewFlagSet("manifest-diff", flag.ContinueOnError)
	repo := fs.String("repo", ".", "git checkout holding both commits")
	base := fs.String("base", "", "base commit; the comparison starts at its merge base with -head")
	head := fs.String("head", "HEAD", "head commit")
	manifests := fs.String("manifests", defaultManifests, "directory of the rendered manifests")
	limit := fs.Int("limit", 60000, "largest comment, in bytes")
	post := fs.Bool("post", false, "update the pull request's comment (FORGE_URL, REPOSITORY, PR_NUMBER, COMMENT_TOKEN)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *base == "" || fs.NArg() != 0 {
		return fmt.Errorf("usage: manifest-diff [-post] -base <commit> [-head <commit>]")
	}
	if *limit < minLimit {
		return fmt.Errorf("-limit must be at least %d", minLimit)
	}

	report, err := compare(gitRepo(*repo), *base, *head, *manifests)
	if err != nil {
		return err
	}
	body := render(report, *limit)
	fmt.Fprint(out, body)
	if !*post {
		return nil
	}

	// The job summary is the fallback when the comment can't be posted, so it comes first.
	if path := getenv("GITHUB_STEP_SUMMARY"); path != "" {
		if err := appendFile(path, body); err != nil {
			return err
		}
	}
	token := getenv("COMMENT_TOKEN")
	if token == "" {
		fmt.Fprintln(out, "::notice::no comment token for this pull request; the summary is in the job summary only")
		return nil
	}
	number, err := strconv.ParseInt(getenv("PR_NUMBER"), 10, 64)
	if err != nil || number <= 0 {
		return fmt.Errorf("PR_NUMBER is not a pull request number")
	}
	client, err := forge.NewClient(getenv("FORGE_URL"), token, getenv("REPOSITORY"))
	if err != nil {
		return err
	}
	action, err := client.Upsert(number, marker, body, len(report.Apps) > 0)
	if err != nil {
		return err
	}
	fmt.Fprintf(out, "comment: %s\n", action)
	return nil
}

func appendFile(path, text string) error {
	f, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	if _, err := f.WriteString(text + "\n"); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}
