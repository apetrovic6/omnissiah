package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

const stateVersion = 1

// State persists handled PR heads, retry counts, budget notifications, and
// monthly spend across timer runs.
type State struct {
	Version int                           `json:"version"`
	PRs     map[string]*PRState           `json:"prs"`
	Spend   map[string]map[string]float64 `json:"spend"`
}

// PRState tracks per-reviewer state for one pull request key ("forge/owner/repo#N").
type PRState struct {
	Handled        map[string]string         `json:"handled,omitempty"`
	Failures       map[string]*FailureRecord `json:"failures,omitempty"`
	BudgetNotified map[string]string         `json:"budget_notified,omitempty"`
}

// FailureRecord counts consecutive failed attempts for a specific head SHA.
type FailureRecord struct {
	SHA   string `json:"sha"`
	Count int    `json:"count"`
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

// saveState writes state.json atomically via a temp file in the same directory,
// fsync, and rename so an interrupted run never leaves a half-written state file.
func saveState(path string, st *State) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create state dir %q: %w", dir, err)
	}
	st.Version = stateVersion
	data, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal state: %w", err)
	}
	data = append(data, '\n')

	tmp, err := os.CreateTemp(dir, "state-*.json.tmp")
	if err != nil {
		return fmt.Errorf("create temp state file: %w", err)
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
		return fmt.Errorf("chmod temp state file: %w", err)
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp state file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("fsync temp state file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp state file: %w", err)
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return fmt.Errorf("rename state file: %w", err)
	}
	cleanup = false
	return nil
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

func (s *State) markHandled(key, reviewer, head string) {
	ps := s.ensurePR(key)
	if ps.Handled == nil {
		ps.Handled = make(map[string]string)
	}
	ps.Handled[reviewer] = head
	if ps.Failures != nil {
		delete(ps.Failures, reviewer)
	}
}

func (s *State) failureCount(key, reviewer, head string) int {
	ps := s.PRs[key]
	if ps == nil || ps.Failures == nil {
		return 0
	}
	rec := ps.Failures[reviewer]
	if rec == nil || rec.SHA != head {
		return 0
	}
	return rec.Count
}

func (s *State) recordFailure(key, reviewer, head string) int {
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

// pruneRepo drops PR entries under forge/owner/repo# that are no longer open.
// Monthly spend is never pruned here so budget accounting survives closed PRs.
func (s *State) pruneRepo(forge, owner, repo string, openKeys map[string]bool) bool {
	prefix := fmt.Sprintf("%s/%s/%s#", forge, owner, repo)
	pruned := false
	for key := range s.PRs {
		if strings.HasPrefix(key, prefix) && !openKeys[key] {
			delete(s.PRs, key)
			pruned = true
		}
	}
	return pruned
}
