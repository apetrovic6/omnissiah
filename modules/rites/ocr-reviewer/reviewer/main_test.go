package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeForgejo implements the subset of Forgejo's HTTP API that ocr-reviewer uses.
type fakeForgejo struct {
	mu           sync.Mutex
	expectedUser string
	expectedPass string
	pullsByRepo  map[string][]PullRequest
	pageSize     int

	rejectInlineStatus int // if non-zero, POST /reviews with len(comments)>0 returns this status
	reviews            []recordedReview
	issueComments      []recordedIssueComment
	listCalls          int
}

type recordedReview struct {
	Repo    string
	PRNum   int
	Payload ReviewPayload
}

type recordedIssueComment struct {
	Repo  string
	PRNum int
	Body  string
}

func newFakeForgejo(user, pass string) *fakeForgejo {
	return &fakeForgejo{
		expectedUser: user,
		expectedPass: pass,
		pullsByRepo:  make(map[string][]PullRequest),
		pageSize:     50,
	}
}

func (f *fakeForgejo) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	u, p, ok := r.BasicAuth()
	if !ok || u != f.expectedUser || p != f.expectedPass {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"message":"unauthorized"}`))
		return
	}

	path := strings.TrimPrefix(r.URL.Path, "/api/v1/repos/")
	parts := strings.Split(path, "/")
	if len(parts) < 3 {
		http.NotFound(w, r)
		return
	}
	repoKey := parts[0] + "/" + parts[1]

	f.mu.Lock()
	defer f.mu.Unlock()

	// GET /api/v1/repos/{owner}/{repo}/pulls
	if r.Method == http.MethodGet && len(parts) == 3 && parts[2] == "pulls" {
		f.listCalls++
		page, _ := strconv.Atoi(r.URL.Query().Get("page"))
		if page <= 0 {
			page = 1
		}
		all := f.pullsByRepo[repoKey]
		pageSize := f.pageSize
		if pageSize <= 0 {
			pageSize = 50
		}
		start := (page - 1) * pageSize
		var slice []PullRequest
		if start < len(all) {
			end := start + pageSize
			if end > len(all) {
				end = len(all)
			}
			slice = all[start:end]
		} else {
			slice = []PullRequest{}
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(slice)
		return
	}

	// POST /api/v1/repos/{owner}/{repo}/pulls/{n}/reviews
	if r.Method == http.MethodPost && len(parts) == 5 && parts[2] == "pulls" && parts[4] == "reviews" {
		prNum, err := strconv.Atoi(parts[3])
		if err != nil {
			http.Error(w, "bad pr number", http.StatusBadRequest)
			return
		}
		var payload ReviewPayload
		if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
			http.Error(w, "bad json", http.StatusBadRequest)
			return
		}
		if f.rejectInlineStatus != 0 && len(payload.Comments) > 0 {
			w.WriteHeader(f.rejectInlineStatus)
			_, _ = w.Write([]byte(`{"message":"line not in diff hunk"}`))
			return
		}
		f.reviews = append(f.reviews, recordedReview{
			Repo:    repoKey,
			PRNum:   prNum,
			Payload: payload,
		})
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"id":1}`))
		return
	}

	// POST /api/v1/repos/{owner}/{repo}/issues/{n}/comments
	if r.Method == http.MethodPost && len(parts) == 5 && parts[2] == "issues" && parts[4] == "comments" {
		prNum, err := strconv.Atoi(parts[3])
		if err != nil {
			http.Error(w, "bad pr number", http.StatusBadRequest)
			return
		}
		var payload struct {
			Body string `json:"body"`
		}
		if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
			http.Error(w, "bad json", http.StatusBadRequest)
			return
		}
		f.issueComments = append(f.issueComments, recordedIssueComment{
			Repo:  repoKey,
			PRNum: prNum,
			Body:  payload.Body,
		})
		w.WriteHeader(http.StatusCreated)
		_, _ = w.Write([]byte(`{"id":1}`))
		return
	}

	http.NotFound(w, r)
}

// testGitRepo creates a bare remote repo with a master branch and helper methods
// to add pull request refs (refs/pull/{n}/head).
type testGitRepo struct {
	t        *testing.T
	gitBin   string
	bareDir  string
	workDir  string
	baseSHA  string
	commitNo int
}

func newTestGitRepo(t *testing.T) *testGitRepo {
	t.Helper()
	gitBin, err := exec.LookPath("git")
	if err != nil {
		t.Fatalf("git not found in PATH: %v", err)
	}
	root := t.TempDir()
	bareDir := filepath.Join(root, "remote.git")
	workDir := filepath.Join(root, "work")

	r := &testGitRepo{
		t:       t,
		gitBin:  gitBin,
		bareDir: bareDir,
		workDir: workDir,
	}

	r.run(root, "init", "--bare", bareDir)
	r.run(root, "clone", bareDir, workDir)
	r.run(workDir, "config", "user.name", "Test User")
	r.run(workDir, "config", "user.email", "test@example.com")
	r.run(workDir, "checkout", "-B", "master")
	r.writeFile("main.go", "package main\n\nfunc main() {}\n")
	r.run(workDir, "add", "main.go")
	r.run(workDir, "commit", "-m", "initial commit")
	r.run(workDir, "push", "-u", "origin", "master")
	r.baseSHA = r.run(workDir, "rev-parse", "HEAD")
	return r
}

func (r *testGitRepo) run(dir string, args ...string) string {
	r.t.Helper()
	cmd := exec.Command(r.gitBin, args...)
	cmd.Dir = dir
	out, err := cmd.CombinedOutput()
	if err != nil {
		r.t.Fatalf("git %v failed: %v\n%s", args, err, string(out))
	}
	return strings.TrimSpace(string(out))
}

func (r *testGitRepo) writeFile(name, content string) {
	r.t.Helper()
	p := filepath.Join(r.workDir, name)
	if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
		r.t.Fatalf("write %s: %v", p, err)
	}
}

// pushPRCommit creates a commit branched from master (or extending an existing branch)
// and pushes it to refs/pull/{prNum}/head on the bare remote.
func (r *testGitRepo) pushPRCommit(prNum int, filename, content, message string) string {
	r.t.Helper()
	r.commitNo++
	branch := fmt.Sprintf("pr-%d-v%d", prNum, r.commitNo)
	r.run(r.workDir, "checkout", "-B", branch, "master")
	r.writeFile(filename, content)
	r.run(r.workDir, "add", filename)
	r.run(r.workDir, "commit", "-m", message)
	sha := r.run(r.workDir, "rev-parse", "HEAD")
	r.run(r.workDir, "push", "origin", fmt.Sprintf("HEAD:refs/pull/%d/head", prNum), "--force")
	return sha
}

// writeFakeOCR creates a small shell script that records every invocation's args
// and environment to logDir and emits canned stdout/stderr/exit code.
func writeFakeOCR(t *testing.T, scriptBody string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "fake-ocr")
	full := "#!/bin/sh\nset -eu\n" + scriptBody + "\n"
	if err := os.WriteFile(path, []byte(full), 0o755); err != nil {
		t.Fatalf("write fake ocr: %v", err)
	}
	return path
}

func writeTempSecret(t *testing.T, name, content string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(p, []byte(content), 0o600); err != nil {
		t.Fatalf("write secret %s: %v", name, err)
	}
	return p
}

func writeTempRule(t *testing.T) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "rule.json")
	if err := os.WriteFile(p, []byte(`{"include":["**/*_test.*"]}`), 0o644); err != nil {
		t.Fatalf("write rule file: %v", err)
	}
	return p
}

func floatPtr(v float64) *float64 {
	return &v
}

func TestCalculateCost(t *testing.T) {
	if cost, ok := calculateCost(OCRSummary{InputTokens: 1000, OutputTokens: 500}, nil); ok || cost != 0 {
		t.Fatalf("nil prices: got (%v, %v), want (0, false)", cost, ok)
	}

	prices := &PriceConfig{
		Input:      4.0,
		Output:     20.0,
		CacheRead:  0.2,
		CacheWrite: 5.0,
	}

	// Normal case: 1_000_000 total input = 500k uncached + 300k cache_read + 200k cache_write; 100k output.
	// Cost = (0.5*4.0) + (0.3*0.2) + (0.2*5.0) + (0.1*20.0) = 2.0 + 0.06 + 1.0 + 2.0 = 5.06.
	cost, ok := calculateCost(OCRSummary{
		InputTokens:      1_000_000,
		OutputTokens:     100_000,
		CacheReadTokens:  300_000,
		CacheWriteTokens: 200_000,
	}, prices)
	if !ok {
		t.Fatal("expected ok=true")
	}
	if math.Abs(cost-5.06) > 1e-9 {
		t.Fatalf("normal cost: got %.9f, want 5.06", cost)
	}

	// Clamping case: cache_read + cache_write > input_tokens; uncached must clamp to 0.
	// Cost = 0*4.0 + 0.5*0.2 + 0.2*5.0 + 0.05*20.0 = 0.1 + 1.0 + 1.0 = 2.10.
	cost, ok = calculateCost(OCRSummary{
		InputTokens:      400_000,
		OutputTokens:     50_000,
		CacheReadTokens:  500_000,
		CacheWriteTokens: 200_000,
	}, prices)
	if !ok {
		t.Fatal("expected ok=true")
	}
	if math.Abs(cost-2.10) > 1e-9 {
		t.Fatalf("clamped cost: got %.9f, want 2.10", cost)
	}
}

func TestStateRoundTripAndAtomicWrite(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "state.json")

	// Missing state file loads cleanly as empty v1 state.
	st, err := loadState(path)
	if err != nil {
		t.Fatalf("load missing state: %v", err)
	}
	if st.Version != 1 || len(st.PRs) != 0 || len(st.Spend) != 0 {
		t.Fatalf("unexpected initial state: %+v", st)
	}

	st.markHandled("forge/org/repo#1", "qwen", "sha1111")
	st.markHandled("forge/org/repo#2", "qwen", "sha2222")
	st.recordFailure("forge/org/repo#1", "claude", "sha1111")
	st.markBudgetNotified("forge/org/repo#1", "claude", "2026-12")
	st.addSpend("2026-12", "claude", 12.34)

	if err := saveState(path, st); err != nil {
		t.Fatalf("save state: %v", err)
	}

	// Verify no leftover temp files exist in dir.
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("readdir: %v", err)
	}
	if len(entries) != 1 || entries[0].Name() != "state.json" {
		t.Fatalf("unexpected files in state dir: %v", entries)
	}

	loaded, err := loadState(path)
	if err != nil {
		t.Fatalf("reload state: %v", err)
	}
	if !loaded.isHandled("forge/org/repo#1", "qwen", "sha1111") {
		t.Fatal("expected #1 qwen handled")
	}
	if loaded.failureCount("forge/org/repo#1", "claude", "sha1111") != 1 {
		t.Fatalf("expected failure count 1, got %d", loaded.failureCount("forge/org/repo#1", "claude", "sha1111"))
	}
	if !loaded.isBudgetNotified("forge/org/repo#1", "claude", "2026-12") {
		t.Fatal("expected budget notified")
	}
	if math.Abs(loaded.spendFor("2026-12", "claude")-12.34) > 1e-9 {
		t.Fatalf("unexpected spend: %v", loaded.spendFor("2026-12", "claude"))
	}

	// Prune #2 (no longer open); #1 and monthly spend must remain.
	pruned := loaded.pruneRepo("forge", "org", "repo", map[string]bool{
		"forge/org/repo#1": true,
	})
	if !pruned {
		t.Fatal("expected pruned=true")
	}
	if _, ok := loaded.PRs["forge/org/repo#2"]; ok {
		t.Fatal("expected #2 to be pruned")
	}
	if _, ok := loaded.PRs["forge/org/repo#1"]; !ok {
		t.Fatal("expected #1 to remain")
	}
	if math.Abs(loaded.spendFor("2026-12", "claude")-12.34) > 1e-9 {
		t.Fatal("expected spend to survive PR pruning")
	}
}

func TestNormalReviewSkipDraftAndRereviewOnNewHead(t *testing.T) {
	repo := newTestGitRepo(t)
	sha1 := repo.pushPRCommit(10, "feature.go", "package main\n\nfunc f() int { return 1 }\n", "add feature")
	skipSHA := repo.pushPRCommit(11, "skip.go", "package main\n", "skip me")
	draftSHA := repo.pushPRCommit(12, "draft.go", "package main\n", "draft work")

	forge := newFakeForgejo("review-bot", "forge-secret-pass")
	forge.pullsByRepo["manjo/app"] = []PullRequest{
		{
			Number: 10,
			Title:  "Add feature",
			Body:   "Implements feature f",
			Head: struct {
				SHA string `json:"sha"`
			}{SHA: sha1},
			Base: struct {
				Ref string `json:"ref"`
			}{Ref: "master"},
		},
		{
			Number: 11,
			Title:  "WIP [Skip-Review] experimental",
			Body:   "should be skipped",
			Head: struct {
				SHA string `json:"sha"`
			}{SHA: skipSHA},
			Base: struct {
				Ref string `json:"ref"`
			}{Ref: "master"},
		},
		{
			Number: 12,
			Title:  "Draft PR",
			Draft:  true,
			Head: struct {
				SHA string `json:"sha"`
			}{SHA: draftSHA},
			Base: struct {
				Ref string `json:"ref"`
			}{Ref: "master"},
		},
	}
	srv := httptest.NewServer(forge)
	defer srv.Close()

	recordDir := t.TempDir()
	fakeOCR := writeFakeOCR(t, fmt.Sprintf(`
case "${1:-}" in
  config)
    printf '%%s\n' "$*" >> %q/config-calls.log
    exit 0
    ;;
  review)
    count_file=%q/review-count
    n=0
    [ -f "$count_file" ] && n=$(cat "$count_file")
    n=$((n + 1))
    printf '%%s' "$n" > "$count_file"
    printf '%%s\n' "$*" > %q/review-args-$n.log
    env | sort > %q/review-env-$n.log
    cat <<'EOF'
{
  "status": "complete",
  "message": "Looks mostly good.",
  "unknown_top_level": {"nested": true},
  "summary": {
    "files_reviewed": 2,
    "comments": 2,
    "total_tokens": 120000,
    "input_tokens": 100000,
    "output_tokens": 20000,
    "cache_read_tokens": 50000,
    "cache_write_tokens": 10000,
    "elapsed": "14s"
  },
  "comments": [
    {
      "path": "feature.go",
      "content": "Consider renaming f to something descriptive.",
      "start_line": 2,
      "end_line": 3,
      "existing_code": "func f() int { return 1 }",
      "suggestion_code": "func feature() int { return 1 }"
    },
    {
      "path": "feature.go",
      "content": "Add package doc comment.",
      "start_line": 0,
      "end_line": 0
    }
  ],
  "warnings": []
}
EOF
    ;;
  *)
    echo "unexpected subcommand: $*" >&2
    exit 2
    ;;
esac
`, recordDir, recordDir, recordDir, recordDir))

	t.Setenv("UNRELATED_PARENT_SECRET", "must-not-leak-into-ocr")

	stateDir := t.TempDir()
	cfg := &Config{
		StateDir:             stateDir,
		OCR:                  fakeOCR,
		Git:                  repo.gitBin,
		RuleFile:             writeTempRule(t),
		MaxTokensBudget:      400000,
		ReviewTimeoutMinutes: 5,
		Forges: []ForgeConfig{
			{
				Name:             "ugalabugala",
				URL:              srv.URL,
				Username:         "review-bot",
				PasswordFile:     writeTempSecret(t, "forge-pass", "forge-secret-pass\n"),
				Repos:            []string{"manjo/app"},
				CloneURLOverride: map[string]string{"manjo/app": repo.bareDir},
			},
		},
		Reviewers: []ReviewerConfig{
			{
				Name:      "qwen",
				Label:     "Qwen 3.8 Max",
				Protocol:  "openai",
				URL:       "https://example.invalid/v1",
				Model:     "qwen3.8-max",
				TokenFile: writeTempSecret(t, "qwen-tok", "  qwen-secret-token \n"),
			},
			{
				Name:             "claude",
				Label:            "Claude Opus 5.5",
				Protocol:         "anthropic",
				URL:              "https://example.invalid",
				Model:            "claude-opus-5-5",
				TokenFile:        writeTempSecret(t, "claude-tok", "claude-secret-token\n"),
				ExtraBody:        json.RawMessage(`{ "output_config": { "effort": "high" } }`),
				MonthlyBudgetUSD: floatPtr(95),
				Prices: &PriceConfig{
					Input:      4.0,
					Output:     20.0,
					CacheRead:  0.2,
					CacheWrite: 5.0,
				},
			},
		},
	}

	var logs bytes.Buffer
	runner := newRunner(cfg)
	runner.logOut = &logs
	runner.now = func() time.Time { return time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC) }

	// Pass 1: reviews PR #10 with both reviewers, skips #11 ([Skip-Review]) and #12 (draft).
	if err := runner.RunPass(context.Background()); err != nil {
		t.Fatalf("pass 1 failed: %v", err)
	}

	if len(forge.reviews) != 2 {
		t.Fatalf("expected 2 reviews (one per reviewer), got %d\nlogs:\n%s", len(forge.reviews), logs.String())
	}

	// Verify both reviews targeted PR #10 and commit sha1.
	for i, rev := range forge.reviews {
		if rev.PRNum != 10 {
			t.Fatalf("review %d targeted PR #%d, want #10", i, rev.PRNum)
		}
		if rev.Payload.CommitID != sha1 {
			t.Fatalf("review %d commit_id=%q, want %q", i, rev.Payload.CommitID, sha1)
		}
		if rev.Payload.Event != "COMMENT" {
			t.Fatalf("review %d event=%q, want COMMENT", i, rev.Payload.Event)
		}
		if len(rev.Payload.Comments) != 1 {
			t.Fatalf("review %d inline comments=%d, want 1", i, len(rev.Payload.Comments))
		}
		ic := rev.Payload.Comments[0]
		if ic.Path != "feature.go" || ic.NewPosition != 3 {
			t.Fatalf("review %d inline comment = %+v, want feature.go:3", i, ic)
		}
		if !strings.Contains(ic.Body, "Suggested change:\n```\nfunc feature() int { return 1 }\n```") {
			t.Fatalf("review %d inline body missing suggestion block:\n%s", i, ic.Body)
		}
		if !strings.Contains(rev.Payload.Body, "- `feature.go`: Add package doc comment.") {
			t.Fatalf("review %d summary missing unlined finding:\n%s", i, rev.Payload.Body)
		}
		if !strings.Contains(rev.Payload.Body, "commit "+sha1[:8]) {
			t.Fatalf("review %d summary missing short commit:\n%s", i, rev.Payload.Body)
		}
	}

	// Qwen has no prices -> no cost suffix; Claude has prices -> cost suffix present.
	if strings.Contains(forge.reviews[0].Payload.Body, "~$") {
		t.Fatalf("qwen review should not include cost:\n%s", forge.reviews[0].Payload.Body)
	}
	if !strings.Contains(forge.reviews[1].Payload.Body, "~$0.62") {
		// uncached=40k*4=0.16, cache_read=50k*0.2=0.01, cache_write=10k*5=0.05, out=20k*20=0.40 => 0.62
		t.Fatalf("claude review expected ~$0.62:\n%s", forge.reviews[1].Payload.Body)
	}

	// Verify extra_body was configured only for claude with compact JSON.
	cfgCalls, err := os.ReadFile(filepath.Join(recordDir, "config-calls.log"))
	if err != nil {
		t.Fatalf("read config-calls.log: %v", err)
	}
	wantCfgCall := `config set llm.extra_body {"output_config":{"effort":"high"}}`
	if strings.TrimSpace(string(cfgCalls)) != wantCfgCall {
		t.Fatalf("config calls = %q, want %q", strings.TrimSpace(string(cfgCalls)), wantCfgCall)
	}

	// Verify ocr review CLI flags (from merge-base, to head, rule, format, audience, budget).
	args1Bytes, err := os.ReadFile(filepath.Join(recordDir, "review-args-1.log"))
	if err != nil {
		t.Fatalf("read review-args-1.log: %v", err)
	}
	args1 := string(args1Bytes)
	for _, want := range []string{
		"review",
		"--from " + repo.baseSHA,
		"--to " + sha1,
		"--rule " + cfg.RuleFile,
		"--format json",
		"--audience agent",
		"--max-tokens-budget 400000",
		"Add feature",
		"Implements feature f",
	} {
		if !strings.Contains(args1, want) {
			t.Fatalf("ocr review args missing %q:\n%s", want, args1)
		}
	}

	// Verify ocr child env has trimmed token and NO unrelated parent env vars.
	env1Bytes, err := os.ReadFile(filepath.Join(recordDir, "review-env-1.log"))
	if err != nil {
		t.Fatalf("read review-env-1.log: %v", err)
	}
	env1 := string(env1Bytes)
	if !strings.Contains(env1, "OCR_LLM_TOKEN=qwen-secret-token\n") {
		t.Fatalf("ocr env missing trimmed token:\n%s", env1)
	}
	if strings.Contains(env1, "UNRELATED_PARENT_SECRET") {
		t.Fatalf("ocr env leaked unrelated parent env var:\n%s", env1)
	}
	if !strings.Contains(env1, "PATH="+filepath.Dir(repo.gitBin)) {
		t.Fatalf("ocr env PATH does not start with git dir:\n%s", env1)
	}

	// Verify logs never contain tokens or passwords.
	logText := logs.String()
	for _, secret := range []string{"forge-secret-pass", "qwen-secret-token", "claude-secret-token"} {
		if strings.Contains(logText, secret) {
			t.Fatalf("secret %q leaked into logs:\n%s", secret, logText)
		}
	}

	// Pass 2 (same head): already handled -> no new reviews.
	if err := runner.RunPass(context.Background()); err != nil {
		t.Fatalf("pass 2 failed: %v", err)
	}
	if len(forge.reviews) != 2 {
		t.Fatalf("expected still 2 reviews after pass 2, got %d", len(forge.reviews))
	}

	// Pass 3 (new head pushed to PR #10): reviewed again by both reviewers.
	sha2 := repo.pushPRCommit(10, "feature.go", "package main\n\nfunc feature() int { return 2 }\n", "rename feature")
	forge.pullsByRepo["manjo/app"][0].Head.SHA = sha2
	if err := runner.RunPass(context.Background()); err != nil {
		t.Fatalf("pass 3 failed: %v", err)
	}
	if len(forge.reviews) != 4 {
		t.Fatalf("expected 4 reviews after new head, got %d", len(forge.reviews))
	}
	if forge.reviews[2].Payload.CommitID != sha2 || forge.reviews[3].Payload.CommitID != sha2 {
		t.Fatalf("expected new reviews to target %s", sha2)
	}
}

func TestInlineRejectionBodyOnlyRetry(t *testing.T) {
	repo := newTestGitRepo(t)
	sha := repo.pushPRCommit(20, "app.go", "package main\n\nvar x = 1\n", "add var")

	forge := newFakeForgejo("bot", "pw")
	forge.rejectInlineStatus = http.StatusUnprocessableEntity
	forge.pullsByRepo["org/repo"] = []PullRequest{
		{
			Number: 20,
			Title:  "Add var",
			Head: struct {
				SHA string `json:"sha"`
			}{SHA: sha},
			Base: struct {
				Ref string `json:"ref"`
			}{Ref: "master"},
		},
	}
	srv := httptest.NewServer(forge)
	defer srv.Close()

	fakeOCR := writeFakeOCR(t, `
cat <<'EOF'
{
  "status": "completed_with_warnings",
  "message": "One issue found.",
  "summary": { "files_reviewed": 1, "comments": 1, "total_tokens": 5000, "elapsed": "3s" },
  "comments": [
    {
      "path": "app.go",
      "content": "Avoid global mutable variable.",
      "start_line": 3,
      "end_line": 3
    }
  ]
}
EOF
`)

	cfg := &Config{
		StateDir:             t.TempDir(),
		OCR:                  fakeOCR,
		Git:                  repo.gitBin,
		RuleFile:             writeTempRule(t),
		MaxTokensBudget:      100000,
		ReviewTimeoutMinutes: 5,
		Forges: []ForgeConfig{
			{
				Name:             "f",
				URL:              srv.URL,
				Username:         "bot",
				PasswordFile:     writeTempSecret(t, "pw", "pw"),
				Repos:            []string{"org/repo"},
				CloneURLOverride: map[string]string{"org/repo": repo.bareDir},
			},
		},
		Reviewers: []ReviewerConfig{
			{
				Name:      "qwen",
				Label:     "Qwen",
				Protocol:  "openai",
				URL:       "https://example.invalid/v1",
				Model:     "qwen",
				TokenFile: writeTempSecret(t, "tok", "tok"),
			},
		},
	}

	var logs bytes.Buffer
	runner := newRunner(cfg)
	runner.logOut = &logs

	if err := runner.RunPass(context.Background()); err != nil {
		t.Fatalf("run pass: %v", err)
	}

	if len(forge.reviews) != 1 {
		t.Fatalf("expected 1 fallback review, got %d\nlogs:\n%s", len(forge.reviews), logs.String())
	}
	got := forge.reviews[0].Payload
	if len(got.Comments) != 0 {
		t.Fatalf("expected empty inline comments on retry, got %d", len(got.Comments))
	}
	if !strings.Contains(got.Body, "- `app.go:3`: Avoid global mutable variable.") {
		t.Fatalf("expected finding with line number in body:\n%s", got.Body)
	}

	// Verify it was marked handled (second pass does not re-post).
	if err := runner.RunPass(context.Background()); err != nil {
		t.Fatalf("second pass: %v", err)
	}
	if len(forge.reviews) != 1 {
		t.Fatalf("expected still 1 review, got %d", len(forge.reviews))
	}
}

func TestFailureLimitStopsAfterTwoAttempts(t *testing.T) {
	repo := newTestGitRepo(t)
	sha := repo.pushPRCommit(30, "fail.go", "package main\n", "trigger fail")

	forge := newFakeForgejo("bot", "pw")
	forge.pullsByRepo["org/repo"] = []PullRequest{
		{
			Number: 30,
			Title:  "Failing PR",
			Head: struct {
				SHA string `json:"sha"`
			}{SHA: sha},
			Base: struct {
				Ref string `json:"ref"`
			}{Ref: "master"},
		},
	}
	srv := httptest.NewServer(forge)
	defer srv.Close()

	countFile := filepath.Join(t.TempDir(), "calls")
	fakeOCR := writeFakeOCR(t, fmt.Sprintf(`
n=0
[ -f %q ] && n=$(cat %q)
n=$((n + 1))
printf '%%s' "$n" > %q
cat <<'EOF'
{
  "status": "failed",
  "summary": { "input_tokens": 100000, "output_tokens": 10000 }
}
EOF
exit 1
`, countFile, countFile, countFile))

	stateDir := t.TempDir()
	cfg := &Config{
		StateDir:             stateDir,
		OCR:                  fakeOCR,
		Git:                  repo.gitBin,
		RuleFile:             writeTempRule(t),
		MaxTokensBudget:      100000,
		ReviewTimeoutMinutes: 5,
		Forges: []ForgeConfig{
			{
				Name:             "f",
				URL:              srv.URL,
				Username:         "bot",
				PasswordFile:     writeTempSecret(t, "pw", "pw"),
				Repos:            []string{"org/repo"},
				CloneURLOverride: map[string]string{"org/repo": repo.bareDir},
			},
		},
		Reviewers: []ReviewerConfig{
			{
				Name:      "claude",
				Label:     "Claude",
				Protocol:  "anthropic",
				URL:       "https://example.invalid",
				Model:     "claude",
				TokenFile: writeTempSecret(t, "tok", "tok"),
				Prices:    &PriceConfig{Input: 4.0, Output: 20.0},
			},
		},
	}

	var logs bytes.Buffer
	runner := newRunner(cfg)
	runner.logOut = &logs
	runner.now = func() time.Time { return time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC) }

	// Run 4 passes; ocr must only be invoked twice for this head.
	for pass := 1; pass <= 4; pass++ {
		if err := runner.RunPass(context.Background()); err != nil {
			t.Fatalf("pass %d: %v", pass, err)
		}
	}

	rawCount, err := os.ReadFile(countFile)
	if err != nil {
		t.Fatalf("read count file: %v", err)
	}
	if strings.TrimSpace(string(rawCount)) != "2" {
		t.Fatalf("ocr invoked %s times, want 2", strings.TrimSpace(string(rawCount)))
	}
	if len(forge.reviews) != 0 {
		t.Fatalf("expected 0 reviews posted on failures, got %d", len(forge.reviews))
	}

	// Verify cost from failed runs with summary was still recorded (2 * (0.4 + 0.2) = 1.20).
	st, err := loadState(filepath.Join(stateDir, "state.json"))
	if err != nil {
		t.Fatalf("load state: %v", err)
	}
	if got := st.spendFor("2026-12", "claude"); math.Abs(got-1.20) > 1e-9 {
		t.Fatalf("expected spend 1.20 from failed runs, got %v", got)
	}
}

func TestMonthlyBudgetSkipsOCRAndNotifiesOncePerMonth(t *testing.T) {
	repo := newTestGitRepo(t)
	sha := repo.pushPRCommit(40, "budget.go", "package main\n", "budget test")

	forge := newFakeForgejo("bot", "pw")
	forge.pullsByRepo["org/repo"] = []PullRequest{
		{
			Number: 40,
			Title:  "Budget PR",
			Head: struct {
				SHA string `json:"sha"`
			}{SHA: sha},
			Base: struct {
				Ref string `json:"ref"`
			}{Ref: "master"},
		},
	}
	srv := httptest.NewServer(forge)
	defer srv.Close()

	ocrRanFile := filepath.Join(t.TempDir(), "ocr-ran")
	fakeOCR := writeFakeOCR(t, fmt.Sprintf(`
touch %q
echo '{"status":"complete","message":"ok","summary":{"files_reviewed":1,"comments":0,"total_tokens":100,"elapsed":"1s"},"comments":[]}'
`, ocrRanFile))

	stateDir := t.TempDir()
	// Pre-populate state with December spend already at budget ($95).
	initial := newState()
	initial.addSpend("2026-12", "claude", 95.0)
	if err := saveState(filepath.Join(stateDir, "state.json"), initial); err != nil {
		t.Fatalf("save initial state: %v", err)
	}

	cfg := &Config{
		StateDir:             stateDir,
		OCR:                  fakeOCR,
		Git:                  repo.gitBin,
		RuleFile:             writeTempRule(t),
		MaxTokensBudget:      100000,
		ReviewTimeoutMinutes: 5,
		Forges: []ForgeConfig{
			{
				Name:             "f",
				URL:              srv.URL,
				Username:         "bot",
				PasswordFile:     writeTempSecret(t, "pw", "pw"),
				Repos:            []string{"org/repo"},
				CloneURLOverride: map[string]string{"org/repo": repo.bareDir},
			},
		},
		Reviewers: []ReviewerConfig{
			{
				Name:             "claude",
				Label:            "Claude Opus 5.5",
				Protocol:         "anthropic",
				URL:              "https://example.invalid",
				Model:            "claude",
				TokenFile:        writeTempSecret(t, "tok", "tok"),
				MonthlyBudgetUSD: floatPtr(95),
			},
		},
	}

	var logs bytes.Buffer
	now := time.Date(2026, 12, 15, 12, 0, 0, 0, time.UTC)
	runner := newRunner(cfg)
	runner.logOut = &logs
	runner.now = func() time.Time { return now }

	// Two passes in December: no ocr run, exactly one budget comment posted.
	for i := 0; i < 2; i++ {
		if err := runner.RunPass(context.Background()); err != nil {
			t.Fatalf("december pass %d: %v", i+1, err)
		}
	}

	if _, err := os.Stat(ocrRanFile); !os.IsNotExist(err) {
		t.Fatal("ocr should not have run while monthly budget is reached")
	}
	if len(forge.issueComments) != 1 {
		t.Fatalf("expected exactly 1 budget comment in December, got %d", len(forge.issueComments))
	}
	wantComment := "Claude Opus 5.5 review skipped: monthly budget of $95 reached; resumes next month."
	if forge.issueComments[0].Body != wantComment {
		t.Fatalf("budget comment = %q, want %q", forge.issueComments[0].Body, wantComment)
	}

	// Next month (January 2027): budget resets, ocr runs and posts review.
	now = time.Date(2027, 1, 1, 0, 5, 0, 0, time.UTC)
	if err := runner.RunPass(context.Background()); err != nil {
		t.Fatalf("january pass: %v", err)
	}
	if _, err := os.Stat(ocrRanFile); err != nil {
		t.Fatalf("expected ocr to run in January: %v", err)
	}
	if len(forge.reviews) != 1 {
		t.Fatalf("expected 1 review in January, got %d", len(forge.reviews))
	}
}

func TestSkippedStatusAndHeadMovedAndPagination(t *testing.T) {
	repo := newTestGitRepo(t)
	sha1 := repo.pushPRCommit(50, "a.go", "package main\n", "pr 50")
	_ = repo.pushPRCommit(51, "b.go", "package main\n", "pr 51")

	forge := newFakeForgejo("bot", "pw")
	forge.pageSize = 1 // force multiple pages
	forge.pullsByRepo["org/repo"] = []PullRequest{
		{
			Number: 50,
			Title:  "Skipped by ocr",
			Head: struct {
				SHA string `json:"sha"`
			}{SHA: sha1},
			Base: struct {
				Ref string `json:"ref"`
			}{Ref: "master"},
		},
		{
			Number: 51,
			Title:  "Head moved",
			Head: struct {
				SHA string `json:"sha"`
			}{SHA: "0000000000000000000000000000000000000000"},
			Base: struct {
				Ref string `json:"ref"`
			}{Ref: "master"},
		},
	}
	srv := httptest.NewServer(forge)
	defer srv.Close()

	callsFile := filepath.Join(t.TempDir(), "calls")
	fakeOCR := writeFakeOCR(t, fmt.Sprintf(`
echo call >> %q
echo '{"status":"skipped","summary":{"files_reviewed":0,"comments":0,"total_tokens":0}}'
`, callsFile))

	stateDir := t.TempDir()
	cfg := &Config{
		StateDir:             stateDir,
		OCR:                  fakeOCR,
		Git:                  repo.gitBin,
		RuleFile:             writeTempRule(t),
		MaxTokensBudget:      100000,
		ReviewTimeoutMinutes: 5,
		Forges: []ForgeConfig{
			{
				Name:             "f",
				URL:              srv.URL,
				Username:         "bot",
				PasswordFile:     writeTempSecret(t, "pw", "pw"),
				Repos:            []string{"org/repo"},
				CloneURLOverride: map[string]string{"org/repo": repo.bareDir},
			},
		},
		Reviewers: []ReviewerConfig{
			{
				Name:      "qwen",
				Label:     "Qwen",
				Protocol:  "openai",
				URL:       "https://example.invalid/v1",
				Model:     "qwen",
				TokenFile: writeTempSecret(t, "tok", "tok"),
			},
		},
	}

	var logs bytes.Buffer
	runner := newRunner(cfg)
	runner.logOut = &logs

	if err := runner.RunPass(context.Background()); err != nil {
		t.Fatalf("pass 1: %v", err)
	}

	// Pagination: 2 PRs with pageSize=1 => 3 GET calls (page 1, page 2, empty page 3).
	if forge.listCalls != 3 {
		t.Fatalf("expected 3 paginated list calls, got %d", forge.listCalls)
	}
	// PR #50 returned skipped -> posted nothing, marked handled; PR #51 head moved -> skipped without calling ocr.
	if len(forge.reviews) != 0 {
		t.Fatalf("expected 0 reviews posted, got %d", len(forge.reviews))
	}
	callsData, err := os.ReadFile(callsFile)
	if err != nil {
		t.Fatalf("read calls: %v", err)
	}
	if len(strings.Split(strings.TrimSpace(string(callsData)), "\n")) != 1 {
		t.Fatalf("expected ocr called once (only for #50), got:\n%s", string(callsData))
	}

	st, err := loadState(filepath.Join(stateDir, "state.json"))
	if err != nil {
		t.Fatalf("load state: %v", err)
	}
	if !st.isHandled("f/org/repo#50", "qwen", sha1) {
		t.Fatal("expected skipped PR #50 to be marked handled")
	}
}

func TestProcessGroupTimeout(t *testing.T) {
	// Spawn a shell that spawns a sleeping subshell; timing out the context
	// must kill the whole process group quickly instead of hanging on the child.
	script := writeFakeOCR(t, `
sleep 30 &
wait
`)
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()

	start := time.Now()
	_, _, err := runCmdWithProcessGroup(ctx, script, t.TempDir(), os.Environ())
	elapsed := time.Since(start)
	if err == nil {
		t.Fatal("expected timeout error, got nil")
	}
	if elapsed > 3*time.Second {
		t.Fatalf("process group kill took too long: %v", elapsed)
	}
}
