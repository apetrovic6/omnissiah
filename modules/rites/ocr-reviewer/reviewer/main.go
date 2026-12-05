package main

import (
	"context"
	"encoding/base64"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const maxFailuresPerHead = 2

// Runner executes one complete review pass across all configured forges, repos,
// pull requests, and reviewers.
type Runner struct {
	cfg           *Config
	now           func() time.Time
	logOut        io.Writer
	httpClient    *http.Client
	reviewTimeout time.Duration // optional override for tests; defaults to ReviewTimeoutMinutes
	knownSecrets  []string
}

func newRunner(cfg *Config) *Runner {
	return &Runner{
		cfg:        cfg,
		now:        time.Now,
		logOut:     os.Stderr,
		httpClient: &http.Client{Timeout: httpRequestTimeout},
	}
}

func (r *Runner) addSecret(vals ...string) {
	for _, v := range vals {
		if v == "" {
			continue
		}
		r.knownSecrets = append(r.knownSecrets, v)
	}
}

func (r *Runner) logf(format string, args ...any) {
	line := fmt.Sprintf(format, args...)
	line = redactSecrets(line, r.knownSecrets...)
	fmt.Fprintln(r.logOut, line)
}

func (r *Runner) statePath() string {
	return filepath.Join(r.cfg.StateDir, "state.json")
}

func (r *Runner) persistState(st *State) error {
	if err := saveState(r.statePath(), st); err != nil {
		return fmt.Errorf("persist state: %w", err)
	}
	return nil
}

func (r *Runner) ocrTimeout() time.Duration {
	if r.reviewTimeout > 0 {
		return r.reviewTimeout
	}
	return time.Duration(r.cfg.ReviewTimeoutMinutes) * time.Minute
}

func (r *Runner) findReviewer(name string) *ReviewerConfig {
	for i := range r.cfg.Reviewers {
		if r.cfg.Reviewers[i].Name == name {
			return &r.cfg.Reviewers[i]
		}
	}
	return nil
}

func (r *Runner) findForge(name string) *ForgeConfig {
	for i := range r.cfg.Forges {
		if r.cfg.Forges[i].Name == name {
			return &r.cfg.Forges[i]
		}
	}
	return nil
}

func (r *Runner) RunPass(ctx context.Context) error {
	if err := os.MkdirAll(r.cfg.StateDir, 0o700); err != nil {
		return fmt.Errorf("create state_dir %q: %w", r.cfg.StateDir, err)
	}
	st, err := loadState(r.statePath())
	if err != nil {
		return err
	}

	// Recover any leftover in-flight attempt from a previously killed pass:
	// count it as a failure and charge a conservative cost estimate so kills
	// cannot bypass either the failure cap or the monthly budget.
	if st.InFlight != nil {
		inf := st.InFlight
		count := st.recordFailure(inf.Key, inf.Reviewer, inf.Head)
		var est float64
		if rev := r.findReviewer(inf.Reviewer); rev != nil && rev.Prices != nil {
			var ok bool
			est, ok = conservativeCostEstimate(r.cfg.tokensBudget(*rev), rev.Prices)
			if ok && est > 0 {
				ts := inf.StartedAt
				if ts.IsZero() {
					ts = r.now()
				}
				st.addSpend(ts.UTC().Format("2006-01"), inf.Reviewer, est)
			}
		}
		st.InFlight = nil
		r.logf("%s %s: recovered interrupted attempt (%d/%d, est $%.2f)", inf.Key, inf.Reviewer, count, maxFailuresPerHead, est)
	}

	// Verify state is writable before doing any work or spending LLM tokens.
	if err := r.persistState(st); err != nil {
		return err
	}

	// Prune ocr session files older than 7 days to keep state_dir bounded.
	now := r.now()
	for _, rev := range r.cfg.Reviewers {
		ocrHome := filepath.Join(r.cfg.StateDir, "ocr-home", rev.Name)
		cleanupOldSessions(ocrHome, now)
	}

	// Cache forge clients/passwords across pending flush and normal polling.
	forgeClients := make(map[string]*ForgejoClient, len(r.cfg.Forges))
	forgePasswords := make(map[string]string, len(r.cfg.Forges))
	getForgeClient := func(forge ForgeConfig) (*ForgejoClient, string, error) {
		if c, ok := forgeClients[forge.Name]; ok {
			return c, forgePasswords[forge.Name], nil
		}
		pw, err := readSecretFile(forge.PasswordFile)
		if err != nil {
			return nil, "", err
		}
		b64 := base64.StdEncoding.EncodeToString([]byte(forge.Username + ":" + pw))
		r.addSecret(pw, b64)
		c := newForgejoClient(forge.URL, forge.Username, pw, r.httpClient)
		forgeClients[forge.Name] = c
		forgePasswords[forge.Name] = pw
		return c, pw, nil
	}

	// Re-post any pending reviews saved from an earlier pass before running ocr.
	if err := r.flushPendingReviews(ctx, st, getForgeClient); err != nil {
		return err
	}

	for _, forge := range r.cfg.Forges {
		if err := r.processForge(ctx, forge, st, getForgeClient); err != nil {
			return err
		}
	}
	return nil
}

func (r *Runner) flushPendingReviews(
	ctx context.Context,
	st *State,
	getForgeClient func(ForgeConfig) (*ForgejoClient, string, error),
) error {
	dir := pendingDir(r.cfg.StateDir)
	entries, err := os.ReadDir(dir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		r.logf("pending: read dir failed: %v", err)
		return nil
	}

	type pendingEntry struct {
		name    string
		path    string
		pending *PendingReview
	}
	var items []pendingEntry
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".json") || strings.HasPrefix(e.Name(), ".tmp-") {
			continue
		}
		pPath := filepath.Join(dir, e.Name())
		pending, err := loadPendingReview(pPath)
		if err != nil {
			r.logf("pending: unreadable file %s: %v; dropping", e.Name(), err)
			_ = os.Remove(pPath)
			continue
		}
		items = append(items, pendingEntry{name: e.Name(), path: pPath, pending: pending})
	}

	// Flush oldest pending reviews first so an older head never overwrites a
	// newer head's handled state.
	sort.Slice(items, func(i, j int) bool {
		ti, tj := items[i].pending.CreatedAt, items[j].pending.CreatedAt
		if !ti.Equal(tj) {
			return ti.Before(tj)
		}
		return items[i].name < items[j].name
	})

	for _, item := range items {
		pending := item.pending
		pPath := item.path
		if st.isHandled(pending.Key, pending.Reviewer, pending.Head) {
			_ = os.Remove(pPath)
			continue
		}
		if st.isSupersededByNewerHead(pending.Key, pending.Reviewer, pending.Head, pending.CreatedAt) {
			r.logf("%s %s: dropping stale pending review for %s (newer head already handled)", pending.Key, pending.Reviewer, shortSHA(pending.Head))
			_ = os.Remove(pPath)
			continue
		}
		forge := r.findForge(pending.Forge)
		if forge == nil {
			r.logf("%s %s: pending review for unconfigured forge %q; deleting", pending.Key, pending.Reviewer, pending.Forge)
			_ = os.Remove(pPath)
			continue
		}
		client, _, err := getForgeClient(*forge)
		if err != nil {
			r.logf("%s: error: %v", forge.Name, err)
			continue
		}
		if err := r.attemptPostPending(ctx, client, pPath, pending, st); err != nil {
			return err
		}
	}
	return nil
}

func (r *Runner) attemptPostPending(
	ctx context.Context,
	client *ForgejoClient,
	pPath string,
	pending *PendingReview,
	st *State,
) error {
	if st.isHandled(pending.Key, pending.Reviewer, pending.Head) {
		_ = os.Remove(pPath)
		return nil
	}
	if st.isSupersededByNewerHead(pending.Key, pending.Reviewer, pending.Head, pending.CreatedAt) {
		r.logf("%s %s: dropping stale pending review for %s (newer head already handled)", pending.Key, pending.Reviewer, shortSHA(pending.Head))
		_ = os.Remove(pPath)
		return nil
	}

	now := r.now().UTC()
	handledAt := pending.CreatedAt
	if handledAt.IsZero() {
		handledAt = now
	}
	// Recover a completed review from pending if the runner stopped before
	// saving the baseline. Retrying an older post must not roll it back.
	last := st.lastReview(pending.Key, pending.Reviewer)
	if last.Head == "" || handledAt.After(last.At) {
		st.recordReviewed(pending.Key, pending.Reviewer, pending.Head, handledAt)
		if err := r.persistState(st); err != nil {
			return err
		}
	}
	if !pending.CreatedAt.IsZero() && now.Sub(pending.CreatedAt) >= maxPendingAge {
		r.logf("%s %s: pending review for %s expired (>24h), dropping", pending.Key, pending.Reviewer, shortSHA(pending.Head))
		st.markHandled(pending.Key, pending.Reviewer, pending.Head, handledAt)
		if err := r.persistState(st); err != nil {
			return err
		}
		_ = os.Remove(pPath)
		return nil
	}

	bodyOnly := pending.UseBodyOnly
	payload := buildReviewPayload(pending.Label, pending.Head, pending.IncrementalFrom, &pending.Result, pending.Cost, pending.HasCost, bodyOnly)
	postErr := client.CreateReview(ctx, pending.Owner, pending.Repo, pending.PRNumber, payload)
	if postErr != nil && !bodyOnly && len(payload.Comments) > 0 {
		var apiErr *APIError
		if errors.As(postErr, &apiErr) {
			if apiErr.StatusCode >= 400 && apiErr.StatusCode < 500 {
				// 4xx with inline comments: retry body-only immediately in the same pass.
				fallback := buildReviewPayload(pending.Label, pending.Head, pending.IncrementalFrom, &pending.Result, pending.Cost, pending.HasCost, true)
				postErr = client.CreateReview(ctx, pending.Owner, pending.Repo, pending.PRNumber, fallback)
			} else if apiErr.StatusCode >= 500 {
				// 5xx with inline comments: do not double-post in the same pass;
				// keep pending and use body-only on the next pass.
				pending.UseBodyOnly = true
			}
		}
	}

	if postErr != nil {
		var apiErr *APIError
		if errors.As(postErr, &apiErr) {
			pending.PostAttempts++
			if pending.PostAttempts >= maxPendingPostTry {
				r.logf("%s %s: post review failed (%d/%d), dropping pending result: %v", pending.Key, pending.Reviewer, pending.PostAttempts, maxPendingPostTry, postErr)
				st.markHandled(pending.Key, pending.Reviewer, pending.Head, handledAt)
				if err := r.persistState(st); err != nil {
					return err
				}
				_ = os.Remove(pPath)
				return nil
			}
			if err := savePendingReview(pPath, pending); err != nil {
				return fmt.Errorf("update pending review %q: %w", pPath, err)
			}
			r.logf("%s %s: post review failed (%d/%d), will retry next pass: %v", pending.Key, pending.Reviewer, pending.PostAttempts, maxPendingPostTry, postErr)
			return nil
		}
		// Transport error (connection refused, timeout, DNS): keep pending
		// without counting toward the HTTP 5-attempt cap; 24h expiry bounds lifetime.
		r.logf("%s %s: post review transport error (not counted toward retry cap), will retry next pass: %v", pending.Key, pending.Reviewer, postErr)
		return nil
	}

	st.markHandled(pending.Key, pending.Reviewer, pending.Head, handledAt)
	if err := r.persistState(st); err != nil {
		return err
	}
	// Delete the pending file only after the post succeeded and state is on disk.
	_ = os.Remove(pPath)

	findingCount := pending.Result.Summary.Comments
	if findingCount == 0 && len(pending.Result.Comments) > 0 {
		findingCount = len(pending.Result.Comments)
	}
	r.logf("%s %s: posted (%d findings, %d tokens, $%.2f)", pending.Key, pending.Reviewer, findingCount, pending.Result.Summary.TotalTokens, pending.Cost)
	return nil
}

func (r *Runner) processForge(
	ctx context.Context,
	forge ForgeConfig,
	st *State,
	getForgeClient func(ForgeConfig) (*ForgejoClient, string, error),
) error {
	client, password, err := getForgeClient(forge)
	if err != nil {
		r.logf("%s: error: %v", forge.Name, err)
		return nil
	}
	authEnv := gitAuthEnv(forge.URL, forge.Username, password)
	localEnv := gitLocalEnv()

	for _, repoSpec := range forge.Repos {
		owner, repo, err := splitRepo(repoSpec)
		if err != nil {
			r.logf("%s/%s: error: %v", forge.Name, repoSpec, err)
			continue
		}
		if err := r.processRepo(ctx, forge, owner, repo, client, authEnv, localEnv, st); err != nil {
			return err
		}
	}
	return nil
}

func (r *Runner) processRepo(
	ctx context.Context,
	forge ForgeConfig,
	owner, repo string,
	client *ForgejoClient,
	authEnv, localEnv []string,
	st *State,
) error {
	prs, err := client.ListOpenPulls(ctx, owner, repo)
	if err != nil {
		r.logf("%s/%s/%s: list pulls failed: %v", forge.Name, owner, repo, err)
		return nil
	}

	repoSpec := owner + "/" + repo
	cloneURL := fmt.Sprintf("%s/%s/%s.git", forge.URL, owner, repo)
	if override, ok := forge.CloneURLOverride[repoSpec]; ok && override != "" {
		cloneURL = override
	}
	repoDir := filepath.Join(r.cfg.StateDir, "repos", forge.Name, owner, repo)

	openKeys := make(map[string]bool, len(prs))
	for _, pr := range prs {
		openKeys[prKey(forge.Name, owner, repo, pr.Number)] = true
	}
	if changed, closedPRNums := st.pruneRepo(forge.Name, owner, repo, openKeys, r.now()); changed {
		if err := r.persistState(st); err != nil {
			return err
		}
		if _, err := os.Stat(filepath.Join(repoDir, ".git")); err == nil {
			for _, prNum := range closedPRNums {
				_ = deleteRef(ctx, r.cfg.Git, repoDir, fmt.Sprintf("refs/ocr/pr-%d", prNum), localEnv, r.knownSecrets)
			}
		}
	}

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

		now := r.now().UTC()
		month := now.Format("2006-01")
		day := now.Format("2006-01-02")
		if !r.hasPendingWork(st, key, pr.Head.SHA, month, day) {
			continue
		}

		// A budget notice needs no git work unless the reviewer must first pass
		// a gate. Gate-rejected PRs never receive a notice.
		needGit := false
		for _, rev := range r.cfg.Reviewers {
			if r.reviewerBlocked(st, key, pr.Head.SHA, rev) {
				continue
			}
			if rev.MonthlyBudgetUSD != nil && st.spendFor(month, rev.Name) >= *rev.MonthlyBudgetUSD {
				if st.isBudgetNotified(key, rev.Name, month) {
					continue
				}
				if !needsGate(st, key, pr.Head.SHA, rev) {
					if err := r.handleBudgetExceeded(ctx, client, owner, repo, pr.Number, key, rev, month, st); err != nil {
						return err
					}
					continue
				}
			} else if st.dailyRunCount(key, rev.Name, day) >= r.cfg.maxReviewsPerDay() {
				r.logf("%s %s: daily review cap (%d) reached; skipping", key, rev.Name, r.cfg.maxReviewsPerDay())
				continue
			}
			needGit = true
		}
		if !needGit {
			continue
		}

		if !cloned {
			if err := ensureClone(ctx, r.cfg.Git, cloneURL, repoDir, authEnv, localEnv, r.knownSecrets); err != nil {
				r.logf("%s/%s/%s: git clone failed: %v", forge.Name, owner, repo, err)
				return nil
			}
			cloned = true
		}

		if err := fetchPR(ctx, r.cfg.Git, repoDir, pr.Base.Ref, pr.Number, authEnv, r.knownSecrets); err != nil {
			r.logf("%s: git fetch failed: %v", key, err)
			continue
		}
		prRef := fmt.Sprintf("refs/ocr/pr-%d", pr.Number)
		fetchedSHA, err := revParse(ctx, r.cfg.Git, repoDir, prRef, localEnv, r.knownSecrets)
		if err != nil {
			r.logf("%s: git rev-parse %s failed: %v", key, prRef, err)
			continue
		}
		if fetchedSHA != pr.Head.SHA {
			r.logf("%s: PR head moved during fetch (expected %s, got %s); skipping this pass", key, shortSHA(pr.Head.SHA), shortSHA(fetchedSHA))
			continue
		}
		baseRef := fmt.Sprintf("refs/remotes/origin/%s", pr.Base.Ref)
		baseCommit, err := mergeBase(ctx, r.cfg.Git, repoDir, baseRef, prRef, localEnv, r.knownSecrets)
		if err != nil {
			r.logf("%s: git merge-base failed: %v", key, err)
			continue
		}

		var stats diffStats
		var statsErr error
		diffLoaded := false
		loadDiff := func() (diffStats, error) {
			if !diffLoaded {
				stats, statsErr = fullDiffStats(ctx, r.cfg.Git, repoDir, baseCommit, fetchedSHA, localEnv, r.knownSecrets)
				diffLoaded = true
			}
			return stats, statsErr
		}
		review := func(rev ReviewerConfig) error {
			return r.processReviewer(ctx, client, forge.Name, owner, repo, pr, key, repoDir, baseCommit, rev, localEnv, st, loadDiff)
		}
		var awaitingFallback []ReviewerConfig
		for _, rev := range r.cfg.Reviewers {
			if err := review(rev); err != nil {
				return err
			}
			if rev.Gate != nil && rev.Gate.FallbackFor != "" &&
				st.gateSkipped(key, rev.Name, fetchedSHA) && needsGate(st, key, fetchedSHA, rev) {
				awaitingFallback = append(awaitingFallback, rev)
			}
		}
		// A later reviewer may have just hit its cap on this head.
		for _, rev := range awaitingFallback {
			if !needsGate(st, key, fetchedSHA, rev) {
				if err := review(rev); err != nil {
					return err
				}
			}
		}
	}
	return nil
}

func needsGate(st *State, key, head string, rev ReviewerConfig) bool {
	return rev.Gate != nil && st.lastReview(key, rev.Name).Head == "" &&
		(rev.Gate.FallbackFor == "" || st.failureCount(key, rev.Gate.FallbackFor, head) < maxFailuresPerHead)
}

func (r *Runner) reviewerBlocked(st *State, key, head string, rev ReviewerConfig) bool {
	return st.isHandled(key, rev.Name, head) ||
		st.failureCount(key, rev.Name, head) >= maxFailuresPerHead ||
		(st.gateSkipped(key, rev.Name, head) && needsGate(st, key, head, rev)) ||
		hasPendingReview(r.cfg.StateDir, key, rev.Name, head)
}

// gateSkipReason returns an empty reason when either diff criterion is met.
// The fallback is handled before doing any git diff work.
func (g *GateConfig) gateSkipReason(diff diffStats) string {
	if g.MinChangedLines != nil && diff.changedLines >= *g.MinChangedLines {
		return ""
	}
	for _, glob := range g.Paths {
		for _, name := range diff.paths {
			if matchGlob(glob, name) {
				return ""
			}
		}
	}
	if g.MinChangedLines != nil {
		reason := fmt.Sprintf("size %d < %d", diff.changedLines, *g.MinChangedLines)
		if len(g.Paths) != 0 {
			reason += ", no sensitive path"
		}
		return reason
	}
	if len(g.Paths) != 0 {
		return "no sensitive path"
	}
	return "fallback failure cap not reached"
}

func (r *Runner) hasPendingWork(st *State, key, headSHA, month, day string) bool {
	for _, rev := range r.cfg.Reviewers {
		if r.reviewerBlocked(st, key, headSHA, rev) {
			continue
		}
		if rev.MonthlyBudgetUSD != nil && st.spendFor(month, rev.Name) >= *rev.MonthlyBudgetUSD {
			if !st.isBudgetNotified(key, rev.Name, month) {
				return true
			}
			continue
		}
		if st.dailyRunCount(key, rev.Name, day) >= r.cfg.maxReviewsPerDay() {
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
) error {
	if st.isBudgetNotified(key, rev.Name, month) {
		return nil
	}
	msg := formatBudgetMessage(rev.Label, *rev.MonthlyBudgetUSD)
	if err := client.CreateIssueComment(ctx, owner, repo, prNumber, msg); err != nil {
		r.logf("%s %s: failed to post budget comment: %v", key, rev.Name, err)
		return nil
	}
	st.markBudgetNotified(key, rev.Name, month)
	if err := r.persistState(st); err != nil {
		return err
	}
	r.logf("%s %s: budget reached (%s); posted notice", key, rev.Name, formatBudgetUSD(*rev.MonthlyBudgetUSD))
	return nil
}

func (r *Runner) processReviewer(
	ctx context.Context,
	client *ForgejoClient,
	forgeName, owner, repo string,
	pr PullRequest,
	key string,
	repoDir string,
	baseCommit string,
	rev ReviewerConfig,
	localEnv []string,
	st *State,
	loadDiff func() (diffStats, error),
) error {
	headSHA := pr.Head.SHA
	now := r.now().UTC()
	month := now.Format("2006-01")
	day := now.Format("2006-01-02")

	if r.reviewerBlocked(st, key, headSHA, rev) {
		return nil
	}
	overBudget := rev.MonthlyBudgetUSD != nil && st.spendFor(month, rev.Name) >= *rev.MonthlyBudgetUSD
	if overBudget && st.isBudgetNotified(key, rev.Name, month) {
		return nil
	}
	if !overBudget && st.dailyRunCount(key, rev.Name, day) >= r.cfg.maxReviewsPerDay() {
		r.logf("%s %s: daily review cap (%d) reached; skipping", key, rev.Name, r.cfg.maxReviewsPerDay())
		return nil
	}

	if needsGate(st, key, headSHA, rev) {
		var diff diffStats
		if rev.Gate.MinChangedLines != nil || len(rev.Gate.Paths) > 0 {
			var err error
			diff, err = loadDiff()
			if err != nil {
				r.logf("%s %s: gate diff failed: %v", key, rev.Name, err)
				return nil
			}
		}
		if reason := rev.Gate.gateSkipReason(diff); reason != "" {
			st.markGateSkipped(key, rev.Name, headSHA)
			if err := r.persistState(st); err != nil {
				return err
			}
			r.logf("%s %s: gate skipped %s: %s", key, rev.Name, shortSHA(headSHA), reason)
			return nil
		}
	}
	if overBudget {
		return r.handleBudgetExceeded(ctx, client, owner, repo, pr.Number, key, rev, month, st)
	}

	from, incrementalFrom := baseCommit, ""
	lastHead := st.lastReview(key, rev.Name).Head
	if canReviewIncrementally(ctx, r.cfg.Git, repoDir, lastHead, headSHA, localEnv, r.knownSecrets) {
		from, incrementalFrom = lastHead, lastHead
	}

	token, err := readSecretFile(rev.TokenFile)
	if err != nil {
		count := st.recordFailure(key, rev.Name, headSHA)
		if perr := r.persistState(st); perr != nil {
			return perr
		}
		r.logf("%s %s: failure (%d/%d): %v", key, rev.Name, count, maxFailuresPerHead, err)
		return nil
	}
	r.addSecret(token)

	// Check out the exact head commit before invoking ocr (it may read the work
	// tree). PR code is never built or executed.
	if err := checkoutDetached(ctx, r.cfg.Git, repoDir, headSHA, localEnv, r.knownSecrets); err != nil {
		count := st.recordFailure(key, rev.Name, headSHA)
		if perr := r.persistState(st); perr != nil {
			return perr
		}
		r.logf("%s %s: failure (%d/%d): git checkout: %v", key, rev.Name, count, maxFailuresPerHead, err)
		return nil
	}

	// Remove any PR-controlled .opencodereview directory so the PR cannot supply
	// custom review rules or invalid rule.json to bypass/break ocr.
	if err := os.RemoveAll(filepath.Join(repoDir, ".opencodereview")); err != nil {
		count := st.recordFailure(key, rev.Name, headSHA)
		if perr := r.persistState(st); perr != nil {
			return perr
		}
		r.logf("%s %s: failure (%d/%d): remove .opencodereview: %v", key, rev.Name, count, maxFailuresPerHead, err)
		return nil
	}

	// Persist in-flight marker and daily run count BEFORE invoking ocr so a
	// crash/kill still accounts for the attempt and charges a conservative cost.
	st.InFlight = &InFlightRecord{
		Key:       key,
		Reviewer:  rev.Name,
		Head:      headSHA,
		StartedAt: now,
	}
	st.recordDailyRun(key, rev.Name, day)
	if err := r.persistState(st); err != nil {
		return err
	}

	res, parsed, runErr := runOCR(ctx, r.cfg, rev, token, repoDir, from, headSHA, pr, r.ocrTimeout(), r.knownSecrets)

	var cost float64
	var hasCost bool
	if parsed && res != nil && res.Summary.hasTokens() {
		cost, hasCost = calculateCost(res.Summary, rev.Prices)
	} else if runErr != nil || (res != nil && !isUsableStatus(res.Status) && res.Status != "skipped") {
		// Failure without a parsed token summary: charge a conservative estimate.
		cost, hasCost = conservativeCostEstimate(r.cfg.tokensBudget(rev), rev.Prices)
	} else if rev.Prices != nil {
		// Usable/skipped zero-token result still reports $0.00 when prices are set.
		hasCost = true
	}
	if hasCost && cost > 0 {
		st.addSpend(month, rev.Name, cost)
	}

	if runErr != nil {
		st.InFlight = nil
		count := st.recordFailure(key, rev.Name, headSHA)
		if perr := r.persistState(st); perr != nil {
			return perr
		}
		r.logf("%s %s: failure (%d/%d): %v", key, rev.Name, count, maxFailuresPerHead, runErr)
		return nil
	}

	if res.Status == "skipped" {
		st.InFlight = nil
		st.markHandled(key, rev.Name, headSHA, r.now())
		if perr := r.persistState(st); perr != nil {
			return perr
		}
		r.logf("%s %s: skipped (%d tokens, $%.2f)", key, rev.Name, res.Summary.TotalTokens, cost)
		return nil
	}

	if !isUsableStatus(res.Status) {
		st.InFlight = nil
		count := st.recordFailure(key, rev.Name, headSHA)
		if perr := r.persistState(st); perr != nil {
			return perr
		}
		r.logf("%s %s: failure (%d/%d): status=%s", key, rev.Name, count, maxFailuresPerHead, snippet(res.Status, 64, r.knownSecrets...))
		return nil
	}

	// Save the usable result to pending/ before posting so Forgejo failures
	// retry posting on the next pass without rerunning ocr.
	pending := &PendingReview{
		Forge:           forgeName,
		Owner:           owner,
		Repo:            repo,
		PRNumber:        pr.Number,
		Key:             key,
		Reviewer:        rev.Name,
		Label:           rev.Label,
		Head:            headSHA,
		IncrementalFrom: incrementalFrom,
		CreatedAt:       r.now().UTC(),
		Result:          *res,
		Cost:            cost,
		HasCost:         hasCost,
	}
	pPath := pendingPath(r.cfg.StateDir, key, rev.Name, headSHA)
	if err := savePendingReview(pPath, pending); err != nil {
		return fmt.Errorf("save pending review %q: %w", pPath, err)
	}

	st.recordReviewed(key, rev.Name, headSHA, pending.CreatedAt)
	st.InFlight = nil
	if err := r.persistState(st); err != nil {
		return err
	}

	return r.attemptPostPending(ctx, client, pPath, pending, st)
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
