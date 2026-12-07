// forge-collab-audit: lists every account that can write to a forge repository it does not own (a
// collaborator grant at write or above, or membership of an organisation team that grants write), plus every
// site administrator, and exits 1 when one of them is not on the allow list.
//
//	forge-collab-audit -forge URL -token-file FILE [-allow LOGIN | -allow OWNER/NAME:LOGIN]...
//
// Why it exists: Forgejo lets a plain code writer rename a protected default branch, which moves the
// protection to the new name and frees the old one (a private report is pending upstream). On this forge
// nobody but the owner holds write anywhere, so the hole has no way in; this keeps it that way by failing
// the moment a write grant appears. The token must belong to a site administrator and needs only read
// scopes: read:user, read:repository, read:organization and read:admin.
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
	loginRe = regexp.MustCompile(`\A[A-Za-z0-9][A-Za-z0-9._-]{0,39}\z`)
	repoRe  = regexp.MustCompile(`\A[A-Za-z0-9][A-Za-z0-9._-]{0,39}/[A-Za-z0-9._-]{1,100}\z`)
)

type allowFlag []string

func (a *allowFlag) String() string     { return strings.Join(*a, ",") }
func (a *allowFlag) Set(v string) error { *a = append(*a, v); return nil }

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

func run(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("forge-collab-audit", flag.ContinueOnError)
	fs.SetOutput(stderr)
	forge := fs.String("forge", "", "Forgejo base URL (https, or http to a loopback address)")
	tokenFile := fs.String("token-file", "", "file holding a site administrator's read-only API token")
	var allowList allowFlag
	fs.Var(&allowList, "allow", "expected writer: LOGIN (everywhere) or OWNER/NAME:LOGIN (one repository); repeatable")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if fs.NArg() != 0 || *forge == "" || *tokenFile == "" {
		fmt.Fprintln(stderr, "usage: forge-collab-audit -forge URL -token-file FILE [-allow LOGIN|OWNER/NAME:LOGIN]...")
		return 2
	}
	allow, err := parseAllow(allowList)
	if err != nil {
		fmt.Fprintf(stderr, "forge-collab-audit: %v\n", err)
		return 2
	}
	raw, err := os.ReadFile(*tokenFile)
	if err != nil {
		fmt.Fprintln(stderr, "forge-collab-audit: cannot read the token file")
		return 1
	}
	c, err := newClient(*forge, strings.TrimSpace(string(raw)))
	if err != nil {
		fmt.Fprintf(stderr, "forge-collab-audit: %v\n", err)
		return 1
	}
	res, err := Audit(c, allow)
	if err != nil {
		fmt.Fprintf(stderr, "forge-collab-audit: audit failed: %v\n", err)
		return 1
	}
	for _, f := range res.Findings {
		fmt.Fprintf(stdout, "UNEXPECTED WRITER %s\n", f)
	}
	summary := fmt.Sprintf("%d repositories, %d collaborator grants, %d organisations, %d teams",
		res.Repos, res.Collaborator, res.Orgs, res.Teams)
	if len(res.Findings) > 0 {
		fmt.Fprintf(stdout, "forge-collab-audit: %d unexpected writer(s) across %s\n", len(res.Findings), summary)
		return 1
	}
	fmt.Fprintf(stdout, "forge-collab-audit: clean: %s\n", summary)
	return 0
}
