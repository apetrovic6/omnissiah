package main

import (
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
)

// Config names the two repositories. The bot is whoever the token belongs to (GET /user).
type Config struct {
	Fork     string // the bot's fork, owner/name
	Upstream string // the repository the pull requests are for, owner/name
	Base     string // upstream branch the pull requests target
	Prefix   string // Renovate's branch prefix, e.g. "renovate/"
}

type Mirror struct {
	API *Client
	Cfg Config
	Log io.Writer

	me   User
	fork Repo
}

func (m *Mirror) logf(format string, args ...any) {
	fmt.Fprintf(m.Log, "renovate-mirror: "+format+"\n", args...)
}

// asciiLower folds A-Z only: logins and repository names are ASCII on Forgejo, and no Unicode folding is wanted.
func asciiLower(s string) string {
	b := []byte(s)
	for i, c := range b {
		if c >= 'A' && c <= 'Z' {
			b[i] = c + ('a' - 'A')
		}
	}
	return string(b)
}

func sameName(a, b string) bool { return asciiLower(a) == asciiLower(b) }

// check loads the bot's account and its fork and refuses to go on unless the fork is the bot's own fork of
// the upstream repository. Everything else relies on that.
func (m *Mirror) check() error {
	me, err := m.API.CurrentUser()
	if err != nil {
		return err
	}
	fork, err := m.API.Repo(m.Cfg.Fork)
	if err != nil {
		return err
	}
	switch {
	case !fork.Fork || fork.Parent == nil:
		return fmt.Errorf("%s is not a fork", m.Cfg.Fork)
	case !sameName(fork.Parent.FullName, m.Cfg.Upstream):
		return fmt.Errorf("%s is a fork of %s, not of %s", m.Cfg.Fork, fork.Parent.FullName, m.Cfg.Upstream)
	case fork.Owner.ID != me.ID || !sameName(fork.Owner.Login, me.Login):
		return fmt.Errorf("%s does not belong to the token's account %s", m.Cfg.Fork, me.Login)
	case fork.DefaultBranch != m.Cfg.Base:
		// Renovate targets the fork's default branch; the mirror targets -base upstream. They must agree.
		return fmt.Errorf("%s's default branch is %q, not %q", m.Cfg.Fork, fork.DefaultBranch, m.Cfg.Base)
	}
	m.me, m.fork = me, fork
	return nil
}

// forkUnits is what the fork keeps: pull requests and issues (Renovate's PRs and Dependency Dashboard). No
// Actions, so its pushes queue no CI jobs; nothing else it doesn't need.
var forkUnits = map[string]any{
	"has_actions":       false,
	"has_wiki":          false,
	"has_projects":      false,
	"has_packages":      false,
	"has_releases":      false,
	"has_issues":        true,
	"has_pull_requests": true,
}

func unitsMatch(r Repo) bool {
	return !r.HasActions && !r.HasWiki && !r.HasProjects && !r.HasPackages && !r.HasReleases && r.HasIssues && r.HasPulls
}

// Prepare runs before Renovate: it switches the fork's unneeded units off (Actions first, before anything is
// pushed) and fast-forwards the fork's default branch to upstream's with Forgejo's sync_fork. A fork branch
// that diverged from upstream is an error, never forced.
func (m *Mirror) Prepare() error {
	if err := m.check(); err != nil {
		return err
	}
	if !unitsMatch(m.fork) {
		edited, err := m.API.EditRepo(m.Cfg.Fork, forkUnits)
		if err != nil {
			return err
		}
		if !unitsMatch(edited) {
			return fmt.Errorf("%s: units still not as configured after the edit", m.Cfg.Fork)
		}
		m.logf("switched %s's Actions, wiki, projects, packages and releases off", m.Cfg.Fork)
	}
	info, err := m.API.SyncForkInfo(m.Cfg.Fork)
	if err != nil {
		return err
	}
	if info.ForkCommit != "" && info.ForkCommit == info.BaseCommit {
		m.logf("%s %s is up to date with %s", m.Cfg.Fork, m.fork.DefaultBranch, m.Cfg.Upstream)
		return nil
	}
	if !info.Allowed {
		return fmt.Errorf("%s %s can't be fast-forwarded to %s (diverged or missing); reset it by hand", m.Cfg.Fork, m.fork.DefaultBranch, m.Cfg.Upstream)
	}
	if err := m.API.SyncFork(m.Cfg.Fork); err != nil {
		return err
	}
	after, err := m.API.SyncForkInfo(m.Cfg.Fork)
	if err != nil {
		return err
	}
	if after.ForkCommit == "" || after.ForkCommit != after.BaseCommit {
		return fmt.Errorf("%s %s still differs from %s after sync", m.Cfg.Fork, m.fork.DefaultBranch, m.Cfg.Upstream)
	}
	m.logf("fast-forwarded %s %s to %s", m.Cfg.Fork, m.fork.DefaultBranch, shortSHA(after.BaseCommit))
	return nil
}

func shortSHA(s string) string {
	if len(s) > 10 {
		return s[:10]
	}
	return s
}

// isForkPR: a Renovate pull request inside the fork (its branch, the bot as author, the fork's default branch
// as base).
func (m *Mirror) isForkPR(pr PR) bool {
	return pr.User != nil && pr.User.ID == m.me.ID &&
		pr.Head != nil && pr.Head.Repo != nil && sameName(pr.Head.Repo.FullName, m.Cfg.Fork) &&
		strings.HasPrefix(pr.Head.Ref, m.Cfg.Prefix) &&
		pr.Base != nil && pr.Base.Repo != nil && sameName(pr.Base.Repo.FullName, m.Cfg.Fork) &&
		pr.Base.Ref == m.fork.DefaultBranch
}

// ownUpstream is the one guard for every write upstream: only a pull request the bot opened, from a
// Renovate branch of its own fork, into the configured base branch. Anything else upstream is never edited.
func (m *Mirror) ownUpstream(pr PR) bool {
	return pr.User != nil && pr.User.ID == m.me.ID && sameName(pr.User.Login, m.me.Login) &&
		pr.Head != nil && pr.Head.Repo != nil && sameName(pr.Head.Repo.FullName, m.Cfg.Fork) &&
		strings.HasPrefix(pr.Head.Ref, m.Cfg.Prefix) &&
		pr.Base != nil && pr.Base.Repo != nil && sameName(pr.Base.Repo.FullName, m.Cfg.Upstream) &&
		pr.Base.Ref == m.Cfg.Base
}

func (m *Mirror) editUpstream(pr PR, fields map[string]any) error {
	if !m.ownUpstream(pr) {
		return fmt.Errorf("refusing to edit %s#%d: not a pull request of this mirror", m.Cfg.Upstream, pr.Number)
	}
	_, err := m.API.EditPull(m.Cfg.Upstream, pr.Number, fields)
	return err
}

// The first line of every upstream body ties the upstream PR to exactly one fork PR and the fork head it
// last mirrored. Renovate reuses branch names and titles (a group PR is "update cargo non-breaking" every
// week), and Forgejo reports a cross-repository PR's head.sha from the live fork branch even after the PR
// is closed or merged, so neither identifies what an upstream PR was for. This line does.
var markerRe = regexp.MustCompile(`\A<!-- renovate-mirror fork-pr=([1-9][0-9]{0,17}) head=([0-9a-f]{40,64}) -->\n`)

type marker struct {
	forkPR int64
	head   string
}

func parseMarker(body string) (marker, bool) {
	m := markerRe.FindStringSubmatch(body)
	if m == nil {
		return marker{}, false
	}
	n, err := strconv.ParseInt(m[1], 10, 64)
	if err != nil {
		return marker{}, false
	}
	return marker{forkPR: n, head: m[2]}, true
}

// upstreamBody is the marker, a line that says where the PR comes from, Renovate's artifact problem if it
// has one, and the fork PR's body.
func (m *Mirror) upstreamBody(fork PR, problem string) string {
	held := ""
	if problem != "" {
		held = "> [!WARNING]\n> Renovate could not update this branch's artifacts (its comment on the fork's " +
			"pull request, quoted below), so the change is incomplete: a nixidy bump without its render, a " +
			"lock file left behind. The title starts with `" + wipPrefix + "` so Forgejo refuses the merge. " +
			"Renovate retries when the branch needs an update (or on the fork PR's retry checkbox); once its " +
			"comment is gone, the next mirror run drops the prefix.\n\n" + problem + "\n\n---\n\n"
	}
	return fmt.Sprintf("<!-- renovate-mirror fork-pr=%d head=%s -->\n"+
		"> Mirrored from %s (Renovate in %s, its pull request #%d). Merge or close it here: "+
		"a close here also closes the fork's, so Renovate skips this update. The checkboxes below work "+
		"only in the fork's pull request.\n\n%s%s", fork.Number, fork.Head.Sha, fork.HTMLURL, m.Cfg.Fork, fork.Number, held, fork.Body)
}

// Renovate's comment when postUpgradeTasks or a lock file update fails ("You probably do not want to merge
// this PR as-is"). Renovate deletes it once the artifacts succeed, so a present one is current.
const artifactProblemHeading = "### ⚠️ Artifact update problem"

// Forgejo's default work-in-progress prefix: a PR titled with it can't be merged.
const wipPrefix = "WIP: "

// artifactProblem is the bot's own artifact-problem comment on the fork PR, or "". Only the bot's comments
// count: anyone who can comment on the fork must not be able to hold or release an upstream PR.
func (m *Mirror) artifactProblem(fpr PR) (string, error) {
	comments, err := m.API.Comments(m.Cfg.Fork, fpr.Number)
	if err != nil {
		return "", err
	}
	problem := ""
	for _, c := range comments {
		if c.User != nil && c.User.ID == m.me.ID && strings.HasPrefix(strings.TrimSpace(c.Body), artifactProblemHeading) {
			problem = strings.TrimSpace(c.Body) // the latest one wins
		}
	}
	return problem, nil
}

func upstreamTitle(fpr PR, problem string) string {
	if problem != "" {
		return wipPrefix + fpr.Title
	}
	return fpr.Title
}

var shaRe = regexp.MustCompile(`\A[0-9a-f]{40,64}\z`)

// Mirror makes upstream match the fork's open Renovate pull requests. For each fork PR, in this order:
//   - an open upstream PR for its branch (Forgejo allows one per head and base) follows its title and body;
//   - an upstream PR marked for this fork PR and closed without merge closes the fork PR, so Renovate treats
//     the update as declined;
//   - an upstream PR marked for this fork PR at this same head and merged means there is nothing left to do
//     (Renovate closes the fork PR once the fork's default branch has the change);
//   - otherwise a new upstream PR (head <bot>:<branch>). A new fork PR on a reused branch and title is new.
//     If someone else's open upstream PR already uses that head (Forgejo: 409), the branch is skipped and
//     reported: the run fails at the end, after every other branch is done.
//
// An open upstream PR whose fork PR is gone (closed, merged) or whose branch is gone is closed; an error
// checking the branch keeps it open. It pushes nothing. Its only writes are POST/PATCH on upstream pull
// requests that pass ownUpstream, and PATCH state=closed on the fork's own Renovate PRs.
func (m *Mirror) Mirror() error {
	if err := m.check(); err != nil {
		return err
	}
	forkPRs, err := m.API.Pulls(m.Cfg.Fork, "open", "")
	if err != nil {
		return err
	}
	rows, err := m.API.Pulls(m.Cfg.Upstream, "all", m.me.Login)
	if err != nil {
		return err
	}
	var upstream []PR
	for _, pr := range rows {
		if m.ownUpstream(pr) {
			upstream = append(upstream, pr)
		}
	}

	var errs []error
	var blocked []string      // branches someone else's upstream PR keeps the mirror from opening its own
	live := map[string]bool{} // branches with an open fork PR whose branch still exists
	for _, fpr := range forkPRs {
		if !m.isForkPR(fpr) {
			continue
		}
		branch := fpr.Head.Ref
		if !shaRe.MatchString(fpr.Head.Sha) {
			errs = append(errs, fmt.Errorf("%s#%d: unexpected head commit", m.Cfg.Fork, fpr.Number))
			live[branch] = true
			continue
		}
		exists, err := m.API.BranchExists(m.Cfg.Fork, branch)
		if err != nil {
			errs = append(errs, err)
			live[branch] = true // unknown: don't close its upstream PR on an error
			continue
		}
		if !exists {
			continue
		}
		live[branch] = true
		err = m.mirrorOne(fpr, upstream)
		var b *blockedError
		switch {
		case errors.As(err, &b):
			blocked = append(blocked, b.Error())
		case err != nil:
			errs = append(errs, fmt.Errorf("%s: %w", branch, err))
		}
	}

	for _, pr := range upstream {
		if pr.State != "open" || live[pr.Head.Ref] {
			continue
		}
		if err := m.editUpstream(pr, map[string]any{"state": "closed"}); err != nil {
			errs = append(errs, err)
			continue
		}
		m.logf("closed %s#%d: its fork pull request or branch %s is gone", m.Cfg.Upstream, pr.Number, pr.Head.Ref)
	}
	// A blocked branch is not an API error, but nobody sees a journal WARNING: the run fails at the end, after
	// every other branch is done, so RenovateRunFailed fires.
	if len(blocked) > 0 {
		summary := fmt.Sprintf("%d branch(es) blocked by someone else's pull request (close it to let the mirror open its own): %s",
			len(blocked), strings.Join(blocked, "; "))
		m.logf("%s", summary)
		errs = append(errs, errors.New(summary))
	}
	return errors.Join(errs...)
}

// syncUpstream brings an open upstream PR's title and body in line with its fork PR.
func (m *Mirror) syncUpstream(pr, fpr PR, problem string) error {
	fields := map[string]any{}
	if title := upstreamTitle(fpr, problem); pr.Title != title {
		fields["title"] = title
	}
	if body := m.upstreamBody(fpr, problem); pr.Body != body {
		fields["body"] = body
	}
	if len(fields) == 0 {
		return nil
	}
	if err := m.editUpstream(pr, fields); err != nil {
		return err
	}
	m.logf("updated %s#%d from %s#%d", m.Cfg.Upstream, pr.Number, m.Cfg.Fork, fpr.Number)
	return nil
}

func (m *Mirror) mirrorOne(fpr PR, upstream []PR) error {
	branch := fpr.Head.Ref
	for _, pr := range upstream {
		if pr.Head.Ref == branch && pr.State == "open" {
			problem, err := m.artifactProblem(fpr)
			if err != nil {
				return err
			}
			return m.syncUpstream(pr, fpr, problem)
		}
	}
	for _, pr := range upstream {
		mk, ok := parseMarker(pr.Body)
		if pr.Head.Ref != branch || pr.State == "open" || !ok || mk.forkPR != fpr.Number {
			continue
		}
		if !pr.Merged {
			if _, err := m.API.EditPull(m.Cfg.Fork, fpr.Number, map[string]any{"state": "closed"}); err != nil {
				return err
			}
			m.logf("closed %s#%d: %s#%d was closed without merge, so Renovate skips this update", m.Cfg.Fork, fpr.Number, m.Cfg.Upstream, pr.Number)
			return nil
		}
		if mk.head == fpr.Head.Sha {
			return nil // Merged; Renovate closes the fork PR once the fork's default branch has the change.
		}
		// Merged, but Renovate has since moved this fork PR on (a newer release): a new upstream PR below.
	}
	// Listed only now: a fork PR whose upstream one was declined or merged at this head needs no comments.
	problem, err := m.artifactProblem(fpr)
	if err != nil {
		return err
	}
	created, err := m.API.CreatePull(m.Cfg.Upstream, map[string]any{
		"head":  m.me.Login + ":" + branch,
		"base":  m.Cfg.Base,
		"title": upstreamTitle(fpr, problem),
		"body":  m.upstreamBody(fpr, problem),
	})
	if isStatus(err, http.StatusConflict) {
		return m.conflict(fpr, problem)
	}
	if err != nil {
		return err
	}
	m.logf("opened %s#%d for %s#%d (%s)", m.Cfg.Upstream, created.Number, m.Cfg.Fork, fpr.Number, branch)
	return nil
}

// blockedError: someone else's open upstream PR uses the bot's branch, so the mirror can't open its own.
type blockedError struct {
	branch, upstream, poster string
	number                   int64
}

func (e *blockedError) Error() string {
	return fmt.Sprintf("%s by %s#%d (%s)", e.branch, e.upstream, e.number, e.poster)
}

// conflict handles Forgejo's 409: an open upstream PR from <bot>:<branch> into the base exists that the
// poster-filtered listing didn't show. Anyone who can read the fork can open one. The mirror adopts it only
// if it is its own (ownUpstream); anyone else's is left alone and logged, and the branch is reported as
// blocked (Mirror fails the run once the other branches are done).
func (m *Mirror) conflict(fpr PR, problem string) error {
	open, err := m.API.Pulls(m.Cfg.Upstream, "open", "")
	if err != nil {
		return err
	}
	for _, pr := range open {
		if pr.Head == nil || pr.Head.Repo == nil || !sameName(pr.Head.Repo.FullName, m.Cfg.Fork) ||
			pr.Head.Ref != fpr.Head.Ref || pr.Base == nil || pr.Base.Ref != m.Cfg.Base {
			continue
		}
		if m.ownUpstream(pr) {
			m.logf("adopting %s#%d for %s#%d", m.Cfg.Upstream, pr.Number, m.Cfg.Fork, fpr.Number)
			return m.syncUpstream(pr, fpr, problem)
		}
		poster := "?"
		if pr.User != nil {
			poster = pr.User.Login
		}
		m.logf("WARNING: skipped %s: %s#%d by %s already uses %s:%s; close it to let the mirror open its own",
			fpr.Head.Ref, m.Cfg.Upstream, pr.Number, poster, m.me.Login, fpr.Head.Ref)
		return &blockedError{branch: fpr.Head.Ref, upstream: m.Cfg.Upstream, number: pr.Number, poster: poster}
	}
	return fmt.Errorf("Forgejo answered 409 for %s:%s but lists no open pull request for it", m.me.Login, fpr.Head.Ref)
}
