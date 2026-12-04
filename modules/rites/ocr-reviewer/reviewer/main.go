package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const maxFailuresPerHead = 2

// Runner executes one complete review pass across all configured forges, repos,
// pull requests, and reviewers.
type Runner struct {
	cfg        *Config
	now        func() time.Time
	logOut     io.Writer
	httpClient *http.Client
}

func newRunner(cfg *Config) *Runner {
	return &Runner{
		cfg:        cfg,
		now:        time.Now,
		logOut:     os.Stderr,
		httpClient: &http.Client{Timeout: httpRequestTimeout},
	}
}

func (r *Runner) logf(format string, args ...any) {
	fmt.Fprintf(r.logOut, format+"\n", args...)
}

func (r *Runner) statePath() string {
	return filepath.Join(r.cfg.StateDir, "state.json")
}

func (r *Runner) persistState(st *State) {
	if err := saveState(r.statePath(), st); err != nil {
		r.logf("error: save state: %v", err)
	}
}

func (r *Runner) RunPass(ctx context.Context) error {
	if err := os.MkdirAll(r.cfg.StateDir, 0o700); err != nil {
		return fmt.Errorf("create state_dir %q: %w", r.cfg.StateDir, err)
	}
	st, err := loadState(r.statePath())
	if err != nil {
		return err
	}

	for _, forge := range r.cfg.Forges {
		r.processForge(ctx, forge, st)
	}
	return nil
}

func (r *Runner) processForge(ctx context.Context, forge ForgeConfig, st *State) {
	password, err := readSecretFile(forge.PasswordFile)
	if err != nil {
		r.logf("%s: error: %v", forge.Name, err)
		return
	}
	client := newForgejoClient(forge.URL, forge.Username, password, r.httpClient)
	gitEnv := gitAuthEnv(forge.Username, password)

	for _, repoSpec := range forge.Repos {
		owner, repo, err := splitRepo(repoSpec)
		if err != nil {
			r.logf("%s/%s: error: %v", forge.Name, repoSpec, err)
			continue
		}
		r.processRepo(ctx, forge, owner, repo, client, gitEnv, st)
	}
}

func (r *Runner) processRepo(
	ctx context.Context,
	forge ForgeConfig,
	owner, repo string,
	client *ForgejoClient,
	gitEnv []string,
	st *State,
) {
	prs, err := client.ListOpenPulls(ctx, owner, repo)
	if err != nil {
		r.logf("%s/%s/%s: list pulls failed: %v", forge.Name, owner, repo, err)
		return
	}

	openKeys := make(map[string]bool, len(prs))
	for _, pr := range prs {
		openKeys[prKey(forge.Name, owner, repo, pr.Number)] = true
	}
	if st.pruneRepo(forge.Name, owner, repo, openKeys) {
		r.persistState(st)
	}

	repoSpec := owner + "/" + repo
	cloneURL := fmt.Sprintf("%s/%s/%s.git", forge.URL, owner, repo)
	if override, ok := forge.CloneURLOverride[repoSpec]; ok && override != "" {
		cloneURL = override
	}
	repoDir := filepath.Join(r.cfg.StateDir, "repos", forge.Name, owner, repo)
	cloned := false

	for _, pr := range prs {
		key := prKey(forge.Name, owner, repo, pr.Number)
		if shouldSkipPR(pr) {
			continue
		}
		if pr.Head.SHA == "" || pr.Base.Ref == "" {
			r.logf("%s: skipping PR with missing head.sha or base.ref", key)
			continue
		}

		month := r.now().UTC().Format("2006-01")
		if !r.hasPendingWork(st, key, pr.Head.SHA, month) {
			continue
		}

		// Handle reviewers that only need a budget notification even before git
		// work, and check whether any reviewer still needs to run ocr.
		needGit := false
		for _, rev := range r.cfg.Reviewers {
			if st.isHandled(key, rev.Name, pr.Head.SHA) {
				continue
			}
			if st.failureCount(key, rev.Name, pr.Head.SHA) >= maxFailuresPerHead {
				continue
			}
			if rev.MonthlyBudgetUSD != nil && st.spendFor(month, rev.Name) >= *rev.MonthlyBudgetUSD {
				r.handleBudgetExceeded(ctx, client, owner, repo, pr.Number, key, rev, month, st)
				continue
			}
			needGit = true
		}
		if !needGit {
			continue
		}

		if !cloned {
			if err := ensureClone(ctx, r.cfg.Git, cloneURL, repoDir, gitEnv); err != nil {
				r.logf("%s/%s/%s: git clone failed: %v", forge.Name, owner, repo, err)
				return
			}
			cloned = true
		}

		if err := fetchPR(ctx, r.cfg.Git, repoDir, pr.Base.Ref, pr.Number, gitEnv); err != nil {
			r.logf("%s: git fetch failed: %v", key, err)
			continue
		}
		prRef := fmt.Sprintf("refs/ocr/pr-%d", pr.Number)
		fetchedSHA, err := revParse(ctx, r.cfg.Git, repoDir, prRef, gitEnv)
		if err != nil {
			r.logf("%s: git rev-parse %s failed: %v", key, prRef, err)
			continue
		}
		if fetchedSHA != pr.Head.SHA {
			r.logf("%s: PR head moved during fetch (expected %s, got %s); skipping this pass", key, shortSHA(pr.Head.SHA), shortSHA(fetchedSHA))
			continue
		}
		baseRef := fmt.Sprintf("refs/remotes/origin/%s", pr.Base.Ref)
		baseCommit, err := mergeBase(ctx, r.cfg.Git, repoDir, baseRef, prRef, gitEnv)
		if err != nil {
			r.logf("%s: git merge-base failed: %v", key, err)
			continue
		}

		for _, rev := range r.cfg.Reviewers {
			r.processReviewer(ctx, client, owner, repo, pr, key, repoDir, baseCommit, rev, gitEnv, st)
		}
	}
}

func (r *Runner) hasPendingWork(st *State, key, headSHA, month string) bool {
	for _, rev := range r.cfg.Reviewers {
		if st.isHandled(key, rev.Name, headSHA) {
			continue
		}
		if st.failureCount(key, rev.Name, headSHA) >= maxFailuresPerHead {
			continue
		}
		if rev.MonthlyBudgetUSD != nil && st.spendFor(month, rev.Name) >= *rev.MonthlyBudgetUSD {
			if !st.isBudgetNotified(key, rev.Name, month) {
				return true
			}
			continue
		}
		return true
	}
	return false
}

func (r *Runner) handleBudgetExceeded(
	ctx context.Context,
	client *ForgejoClient,
	owner, repo string,
	prNumber int,
	key string,
	rev ReviewerConfig,
	month string,
	st *State,
) {
	if st.isBudgetNotified(key, rev.Name, month) {
		return
	}
	msg := formatBudgetMessage(rev.Label, *rev.MonthlyBudgetUSD)
	if err := client.CreateIssueComment(ctx, owner, repo, prNumber, msg); err != nil {
		r.logf("%s %s: failed to post budget comment: %v", key, rev.Name, err)
		return
	}
	st.markBudgetNotified(key, rev.Name, month)
	r.persistState(st)
	r.logf("%s %s: budget reached (%s); posted notice", key, rev.Name, formatBudgetUSD(*rev.MonthlyBudgetUSD))
}

func (r *Runner) processReviewer(
	ctx context.Context,
	client *ForgejoClient,
	owner, repo string,
	pr PullRequest,
	key string,
	repoDir string,
	baseCommit string,
	rev ReviewerConfig,
	gitEnv []string,
	st *State,
) {
	headSHA := pr.Head.SHA
	month := r.now().UTC().Format("2006-01")

	if st.isHandled(key, rev.Name, headSHA) {
		return
	}
	if st.failureCount(key, rev.Name, headSHA) >= maxFailuresPerHead {
		return
	}
	if rev.MonthlyBudgetUSD != nil && st.spendFor(month, rev.Name) >= *rev.MonthlyBudgetUSD {
		r.handleBudgetExceeded(ctx, client, owner, repo, pr.Number, key, rev, month, st)
		return
	}

	token, err := readSecretFile(rev.TokenFile)
	if err != nil {
		count := st.recordFailure(key, rev.Name, headSHA)
		r.persistState(st)
		r.logf("%s %s: failure (%d/%d): %v", key, rev.Name, count, maxFailuresPerHead, err)
		return
	}

	// Check out the exact head commit before invoking ocr (it may read the work
	// tree). PR code is never built or executed.
	if err := checkoutDetached(ctx, r.cfg.Git, repoDir, headSHA, gitEnv); err != nil {
		count := st.recordFailure(key, rev.Name, headSHA)
		r.persistState(st)
		r.logf("%s %s: failure (%d/%d): git checkout: %v", key, rev.Name, count, maxFailuresPerHead, err)
		return
	}

	res, parsed, runErr := runOCR(ctx, r.cfg, rev, token, repoDir, baseCommit, headSHA, pr)

	var cost float64
	var hasCost bool
	if parsed && res != nil {
		cost, hasCost = calculateCost(res.Summary, rev.Prices)
		if hasCost && cost > 0 {
			st.addSpend(month, rev.Name, cost)
		}
	}

	if runErr != nil {
		count := st.recordFailure(key, rev.Name, headSHA)
		r.persistState(st)
		r.logf("%s %s: failure (%d/%d): %v", key, rev.Name, count, maxFailuresPerHead, runErr)
		return
	}

	if res.Status == "skipped" {
		st.markHandled(key, rev.Name, headSHA)
		r.persistState(st)
		r.logf("%s %s: skipped (%d tokens, $%.2f)", key, rev.Name, res.Summary.TotalTokens, cost)
		return
	}

	if !isUsableStatus(res.Status) {
		count := st.recordFailure(key, rev.Name, headSHA)
		r.persistState(st)
		r.logf("%s %s: failure (%d/%d): status=%s", key, rev.Name, count, maxFailuresPerHead, res.Status)
		return
	}

	payload := buildReviewPayload(rev, headSHA, res, cost, hasCost, false)
	postErr := client.CreateReview(ctx, owner, repo, pr.Number, payload)
	if postErr != nil && len(payload.Comments) > 0 {
		var apiErr *APIError
		if errors.As(postErr, &apiErr) && apiErr.StatusCode >= 400 && apiErr.StatusCode < 500 {
			// Forgejo rejects inline comments when a line falls outside the diff
			// hunk; retry once with every finding placed in the review body.
			fallback := buildReviewPayload(rev, headSHA, res, cost, hasCost, true)
			postErr = client.CreateReview(ctx, owner, repo, pr.Number, fallback)
		}
	}

	if postErr != nil {
		count := st.recordFailure(key, rev.Name, headSHA)
		r.persistState(st)
		r.logf("%s %s: failure (%d/%d): post review: %v", key, rev.Name, count, maxFailuresPerHead, postErr)
		return
	}

	st.markHandled(key, rev.Name, headSHA)
	r.persistState(st)
	findingCount := res.Summary.Comments
	if findingCount == 0 && len(res.Comments) > 0 {
		findingCount = len(res.Comments)
	}
	r.logf("%s %s: posted (%d findings, %d tokens, $%.2f)", key, rev.Name, findingCount, res.Summary.TotalTokens, cost)
}

func prKey(forge, owner, repo string, prNum int) string {
	return fmt.Sprintf("%s/%s/%s#%d", forge, owner, repo, prNum)
}

func shouldSkipPR(pr PullRequest) bool {
	if pr.Draft {
		return true
	}
	return strings.Contains(strings.ToLower(pr.Title), "[skip-review]")
}

func shortSHA(sha string) string {
	if len(sha) > 8 {
		return sha[:8]
	}
	return sha
}

func main() {
	var configPath string
	flag.StringVar(&configPath, "config", "", "path to ocr-reviewer JSON config file")
	flag.Parse()

	if configPath == "" {
		fmt.Fprintln(os.Stderr, "error: --config is required")
		os.Exit(2)
	}

	cfg, err := loadConfig(configPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		os.Exit(1)
	}

	runner := newRunner(cfg)
	if err := runner.RunPass(context.Background()); err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		os.Exit(1)
	}
}
