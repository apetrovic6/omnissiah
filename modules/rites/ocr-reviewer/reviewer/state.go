package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const (
	stateVersion      = 1
	prRetentionPeriod = 30 * 24 * time.Hour
	maxPendingPostTry = 5
	maxPendingAge     = 24 * time.Hour
)

// State persists handled PR heads, retry counts, daily caps, budget
// notifications, in-flight attempt markers, and monthly spend across timer runs.
type State struct {
	Version  int                           `json:"version"`
	InFlight *InFlightRecord               `json:"in_flight,omitempty"`
	PRs      map[string]*PRState           `json:"prs"`
	Spend    map[string]map[string]float64 `json:"spend"`
}

// InFlightRecord marks an ocr invocation currently running so an abrupt kill
// (SIGKILL, OOM, reboot) still charges a conservative estimate and increments
// the failure count on the next pass.
type InFlightRecord struct {
	Key       string    `json:"key"`
	Reviewer  string    `json:"reviewer"`
	Head      string    `json:"head"`
	StartedAt time.Time `json:"started_at"`
}

// PRState tracks per-reviewer state for one pull request key ("forge/owner/repo#N").
type PRState struct {
	Handled        map[string]string          `json:"handled,omitempty"`
	HandledAt      map[string]time.Time       `json:"handled_at,omitempty"`
	Reviewed       map[string]reviewRecord    `json:"reviewed,omitempty"`
	GateSkipped    map[string]string          `json:"gate_skipped,omitempty"`
	Failures       map[string]*FailureRecord  `json:"failures,omitempty"`
	BudgetNotified map[string]string          `json:"budget_notified,omitempty"`
	DailyRuns      map[string]*DailyRunRecord `json:"daily_runs,omitempty"`
	ClosedAt       *time.Time                 `json:"closed_at,omitempty"`
}

// reviewRecord separates a posted review from a complete, trusted delta baseline.
type reviewRecord struct {
	Head   string    `json:"head"`
	At     time.Time `json:"at"`
	Posted bool      `json:"posted,omitempty"`
}

// FailureRecord counts consecutive failed attempts for a specific head SHA.
type FailureRecord struct {
	SHA             string `json:"sha"`
	Count           int    `json:"count"`
	PRSpecificCount int    `json:"pr_specific_count,omitempty"`
}

type failureKind bool

const (
	failureUnclassified failureKind = false
	failurePRSpecific   failureKind = true
)

// DailyRunRecord counts ocr invocations for one (PR, reviewer) on a UTC day.
type DailyRunRecord struct {
	Day   string `json:"day"`
	Count int    `json:"count"`
}

// PendingReview stores a usable ocr result on disk before posting to Forgejo so
// transient Forgejo errors retry posting without re-spending LLM tokens.
type PendingReview struct {
	Forge           string    `json:"forge"`
	Owner           string    `json:"owner"`
	Repo            string    `json:"repo"`
	PRNumber        int       `json:"pr_number"`
	Key             string    `json:"key"`
	Reviewer        string    `json:"reviewer"`
	Label           string    `json:"label"`
	Head            string    `json:"head"`
	IncrementalFrom string    `json:"incremental_from,omitempty"`
	ScopeVerified   bool      `json:"scope_verified,omitempty"`
	CreatedAt       time.Time `json:"created_at"`
	Result          OCRResult `json:"result"`
	Cost            float64   `json:"cost"`
	HasCost         bool      `json:"has_cost"`
	PostAttempts    int       `json:"post_attempts"`
	UseBodyOnly     bool      `json:"use_body_only,omitempty"`
}

func newState() *State {
	return &State{
		Version: stateVersion,
		PRs:     make(map[string]*PRState),
		Spend:   make(map[string]map[string]float64),
	}
}

func loadState(path string) (*State, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return newState(), nil
		}
		return nil, fmt.Errorf("read state %q: %w", path, err)
	}
	var st State
	if err := json.Unmarshal(data, &st); err != nil {
		return nil, fmt.Errorf("parse state %q: %w", path, err)
	}
	if st.Version != stateVersion {
		return nil, fmt.Errorf("unsupported state version %d in %q", st.Version, path)
	}
	if st.PRs == nil {
		st.PRs = make(map[string]*PRState)
	}
	if st.Spend == nil {
		st.Spend = make(map[string]map[string]float64)
	}
	return &st, nil
}

// writeJSONAtomic writes JSON to path via a 0600 temp file in the same
// directory, fsync, and rename so an interrupted run never corrupts the file.
func writeJSONAtomic(path string, v any) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create dir %q: %w", dir, err)
	}
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal json: %w", err)
	}
	data = append(data, '\n')

	tmp, err := os.CreateTemp(dir, ".tmp-*.json")
	if err != nil {
		return fmt.Errorf("create temp file: %w", err)
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()

	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("chmod temp file: %w", err)
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("fsync temp file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp file: %w", err)
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return fmt.Errorf("rename temp file: %w", err)
	}
	cleanup = false
	return nil
}

func saveState(path string, st *State) error {
	st.Version = stateVersion
	return writeJSONAtomic(path, st)
}

func pendingDir(stateDir string) string {
	return filepath.Join(stateDir, "pending")
}

func sanitizeKeyForFilename(key string) string {
	var b strings.Builder
	b.Grow(len(key))
	for _, r := range key {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '.' || r == '_' || r == '-' {
			b.WriteRune(r)
		} else {
			b.WriteByte('_')
		}
	}
	return b.String()
}

func pendingPath(stateDir, key, reviewer, head string) string {
	name := fmt.Sprintf("%s-%s-%s.json", sanitizeKeyForFilename(key), reviewer, head)
	return filepath.Join(pendingDir(stateDir), name)
}

func savePendingReview(path string, p *PendingReview) error {
	return writeJSONAtomic(path, p)
}

func loadPendingReview(path string) (*PendingReview, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var p PendingReview
	if err := json.Unmarshal(data, &p); err != nil {
		return nil, err
	}
	return &p, nil
}

func hasPendingReview(stateDir, key, reviewer, head string) bool {
	_, err := os.Stat(pendingPath(stateDir, key, reviewer, head))
	return err == nil
}

func (s *State) ensurePR(key string) *PRState {
	ps := s.PRs[key]
	if ps == nil {
		ps = &PRState{}
		s.PRs[key] = ps
	}
	return ps
}

func (s *State) isHandled(key, reviewer, head string) bool {
	ps := s.PRs[key]
	if ps == nil || ps.Handled == nil {
		return false
	}
	return ps.Handled[reviewer] == head
}

func (s *State) lastReview(key, reviewer string) reviewRecord {
	if ps := s.PRs[key]; ps != nil {
		if rec := ps.Reviewed[reviewer]; rec.Posted {
			return rec
		}
	}
	// Legacy handled entries and the first incremental release's reviewed
	// entries cannot prove that the review was posted in full.
	return reviewRecord{}
}

func (s *State) recordReviewPosted(p *PendingReview, at time.Time) {
	ps := s.ensurePR(p.Key)
	last := s.lastReview(p.Key, p.Reviewer)
	last.Posted = true
	// A partial review leaves uncovered changes. So can a delta prepared
	// by the old runner, which did not require a posted baseline.
	if p.Result.Status != "partial" && (p.IncrementalFrom == "" || p.ScopeVerified) {
		last.Head, last.At = p.Head, at.UTC()
	}
	reviewer := p.Reviewer
	if ps.Reviewed == nil {
		ps.Reviewed = make(map[string]reviewRecord)
	}
	ps.Reviewed[reviewer] = last
	delete(ps.GateSkipped, reviewer)
}

func (s *State) gateSkipped(key, reviewer, head string) bool {
	ps := s.PRs[key]
	return ps != nil && ps.GateSkipped[reviewer] == head
}

func (s *State) markGateSkipped(key, reviewer, head string) {
	ps := s.ensurePR(key)
	if ps.GateSkipped == nil {
		ps.GateSkipped = make(map[string]string)
	}
	ps.GateSkipped[reviewer] = head
}

func (s *State) markHandled(key, reviewer, head string, at time.Time) {
	ps := s.ensurePR(key)
	if ps.Handled == nil {
		ps.Handled = make(map[string]string)
	}
	if ps.HandledAt == nil {
		ps.HandledAt = make(map[string]time.Time)
	}
	ps.Handled[reviewer] = head
	ps.HandledAt[reviewer] = at.UTC()
	if ps.Failures != nil {
		delete(ps.Failures, reviewer)
	}
}

// isSupersededByNewerHead reports whether a different head SHA was handled for
// (key, reviewer) strictly after pendingCreatedAt, making the pending review stale.
func (s *State) isSupersededByNewerHead(key, reviewer, pendingHead string, pendingCreatedAt time.Time) bool {
	ps := s.PRs[key]
	if ps == nil || ps.Handled == nil {
		return false
	}
	handledHead := ps.Handled[reviewer]
	if handledHead == "" || handledHead == pendingHead {
		return false
	}
	if ps.HandledAt == nil {
		return false
	}
	handledAt, ok := ps.HandledAt[reviewer]
	if !ok || handledAt.IsZero() {
		return false
	}
	return handledAt.After(pendingCreatedAt)
}

func (s *State) failureCount(key, reviewer, head string) int {
	rec := s.headFailure(key, reviewer, head)
	if rec == nil {
		return 0
	}
	return rec.Count
}

func (s *State) prSpecificFailureCount(key, reviewer, head string) int {
	rec := s.headFailure(key, reviewer, head)
	if rec == nil {
		return 0
	}
	return rec.PRSpecificCount
}

func (s *State) headFailure(key, reviewer, head string) *FailureRecord {
	ps := s.PRs[key]
	if ps != nil {
		if rec := ps.Failures[reviewer]; rec != nil && rec.SHA == head {
			return rec
		}
	}
	return nil
}

func (s *State) recordFailure(key, reviewer, head string, kind failureKind) int {
	ps := s.ensurePR(key)
	if ps.Failures == nil {
		ps.Failures = make(map[string]*FailureRecord)
	}
	rec := ps.Failures[reviewer]
	if rec == nil || rec.SHA != head {
		rec = &FailureRecord{SHA: head, Count: 0}
		ps.Failures[reviewer] = rec
	}
	rec.Count++
	if kind == failurePRSpecific {
		rec.PRSpecificCount++
	}
	return rec.Count
}

func (s *State) dailyRunCount(key, reviewer, day string) int {
	ps := s.PRs[key]
	if ps == nil || ps.DailyRuns == nil {
		return 0
	}
	rec := ps.DailyRuns[reviewer]
	if rec == nil || rec.Day != day {
		return 0
	}
	return rec.Count
}

func (s *State) recordDailyRun(key, reviewer, day string) int {
	ps := s.ensurePR(key)
	if ps.DailyRuns == nil {
		ps.DailyRuns = make(map[string]*DailyRunRecord)
	}
	rec := ps.DailyRuns[reviewer]
	if rec == nil || rec.Day != day {
		rec = &DailyRunRecord{Day: day, Count: 0}
		ps.DailyRuns[reviewer] = rec
	}
	rec.Count++
	return rec.Count
}

func (s *State) spendFor(month, reviewer string) float64 {
	m := s.Spend[month]
	if m == nil {
		return 0
	}
	return m[reviewer]
}

func (s *State) addSpend(month, reviewer string, amount float64) {
	if amount <= 0 {
		return
	}
	if s.Spend[month] == nil {
		s.Spend[month] = make(map[string]float64)
	}
	s.Spend[month][reviewer] += amount
}

func (s *State) isBudgetNotified(key, reviewer, month string) bool {
	ps := s.PRs[key]
	if ps == nil || ps.BudgetNotified == nil {
		return false
	}
	return ps.BudgetNotified[reviewer] == month
}

func (s *State) markBudgetNotified(key, reviewer, month string) {
	ps := s.ensurePR(key)
	if ps.BudgetNotified == nil {
		ps.BudgetNotified = make(map[string]string)
	}
	ps.BudgetNotified[reviewer] = month
}

// pruneRepo marks closed PR entries with closed_at and retains them for 30 days
// so closing and reopening a PR (or pagination jitter) does not re-review the
// same head. Entries closed for >= 30 days are removed. Returns whether state
// changed and the PR numbers whose local refs can be cleaned up.
func (s *State) pruneRepo(forge, owner, repo string, openKeys map[string]bool, now time.Time) (bool, []int) {
	prefix := fmt.Sprintf("%s/%s/%s#", forge, owner, repo)
	nowUTC := now.UTC()
	changed := false
	var closedPRNums []int

	for key, ps := range s.PRs {
		if !strings.HasPrefix(key, prefix) {
			continue
		}
		if openKeys[key] {
			if ps.ClosedAt != nil {
				ps.ClosedAt = nil
				changed = true
			}
			continue
		}

		numStr := strings.TrimPrefix(key, prefix)
		prNum, numErr := strconv.Atoi(numStr)

		if ps.ClosedAt == nil {
			t := nowUTC
			ps.ClosedAt = &t
			changed = true
			if numErr == nil {
				closedPRNums = append(closedPRNums, prNum)
			}
		} else if nowUTC.Sub(*ps.ClosedAt) >= prRetentionPeriod {
			delete(s.PRs, key)
			changed = true
			if numErr == nil {
				closedPRNums = append(closedPRNums, prNum)
			}
		}
	}
	return changed, closedPRNums
}
