// renovate-mirror: Renovate works in the bot's own fork of a repository; this mirrors its pull requests
// upstream as cross-repository pull requests, so the bot never needs write access upstream.
//
//	renovate-mirror [flags] prepare   before Renovate: fork units off, fork default branch fast-forwarded
//	renovate-mirror [flags] mirror    after Renovate: upstream pull requests follow the fork's
//
// The token (from -token-file) belongs to the bot, which owns the fork and has read access upstream.
package main

import (
	"flag"
	"fmt"
	"io"
	"os"
	"regexp"
	"strings"
)

var (
	repoRe   = regexp.MustCompile(`\A[A-Za-z0-9][A-Za-z0-9._-]{0,39}/[A-Za-z0-9._-]{1,100}\z`)
	branchRe = regexp.MustCompile(`\A[A-Za-z0-9][A-Za-z0-9._/-]{0,199}\z`)
)

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

func run(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("renovate-mirror", flag.ContinueOnError)
	fs.SetOutput(stderr)
	forge := fs.String("forge", "", "Forgejo base URL (https)")
	tokenFile := fs.String("token-file", "", "file holding the bot's API token")
	fork := fs.String("fork", "", "the bot's fork, owner/name")
	upstream := fs.String("upstream", "", "the upstream repository, owner/name")
	base := fs.String("base", "master", "upstream branch the pull requests target")
	prefix := fs.String("branch-prefix", "renovate/", "Renovate's branch prefix")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if fs.NArg() != 1 || (fs.Arg(0) != "prepare" && fs.Arg(0) != "mirror") {
		fmt.Fprintln(stderr, "usage: renovate-mirror -forge URL -token-file FILE -fork OWNER/NAME -upstream OWNER/NAME [-base BRANCH] [-branch-prefix PREFIX] prepare|mirror")
		return 2
	}
	if !repoRe.MatchString(*fork) || !repoRe.MatchString(*upstream) || sameName(*fork, *upstream) ||
		!branchRe.MatchString(*base) || !strings.HasSuffix(*prefix, "/") || !branchRe.MatchString(*prefix) {
		fmt.Fprintln(stderr, "renovate-mirror: invalid -fork, -upstream, -base or -branch-prefix")
		return 2
	}
	raw, err := os.ReadFile(*tokenFile)
	if err != nil {
		fmt.Fprintln(stderr, "renovate-mirror: cannot read the token file")
		return 1
	}
	api, err := newClient(*forge, strings.TrimSpace(string(raw)))
	if err != nil {
		fmt.Fprintf(stderr, "renovate-mirror: %v\n", err)
		return 1
	}
	m := &Mirror{
		API: api,
		Cfg: Config{Fork: *fork, Upstream: *upstream, Base: *base, Prefix: *prefix},
		Log: stdout,
	}
	if fs.Arg(0) == "prepare" {
		err = m.Prepare()
	} else {
		err = m.Mirror()
	}
	if err != nil {
		fmt.Fprintf(stderr, "renovate-mirror: %v\n", err)
		return 1
	}
	return 0
}
