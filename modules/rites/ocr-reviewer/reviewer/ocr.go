package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// FlexString accepts a JSON string, number, or null so minor schema shifts
// in ocr's JSON output (such as elapsed) never break parsing.
type FlexString string

func (f *FlexString) UnmarshalJSON(data []byte) error {
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		*f = ""
		return nil
	}
	var s string
	if err := json.Unmarshal(trimmed, &s); err == nil {
		*f = FlexString(s)
		return nil
	}
	var num json.Number
	if err := json.Unmarshal(trimmed, &num); err == nil {
		*f = FlexString(num.String())
		return nil
	}
	*f = FlexString(string(trimmed))
	return nil
}

// OCRResult mirrors the JSON output of `ocr review --format json`.
type OCRResult struct {
	Status   string       `json:"status"`
	Message  string       `json:"message"`
	Summary  OCRSummary   `json:"summary"`
	Comments []OCRComment `json:"comments"`
	Warnings []any        `json:"warnings"`
}

type OCRSummary struct {
	FilesReviewed    int        `json:"files_reviewed"`
	Comments         int        `json:"comments"`
	TotalTokens      int        `json:"total_tokens"`
	InputTokens      int        `json:"input_tokens"`
	OutputTokens     int        `json:"output_tokens"`
	CacheReadTokens  int        `json:"cache_read_tokens"`
	CacheWriteTokens int        `json:"cache_write_tokens"`
	Elapsed          FlexString `json:"elapsed"`
}

type OCRComment struct {
	Path           string `json:"path"`
	Content        string `json:"content"`
	StartLine      int    `json:"start_line"`
	EndLine        int    `json:"end_line"`
	ExistingCode   string `json:"existing_code"`
	SuggestionCode string `json:"suggestion_code"`
}

func compactExtraBody(raw json.RawMessage) (string, bool, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return "", false, nil
	}
	var buf bytes.Buffer
	if err := json.Compact(&buf, trimmed); err != nil {
		return "", false, err
	}
	return buf.String(), true, nil
}

// ocrMinimalEnv builds a clean environment for the ocr child process so it
// receives only its own reviewer credentials and PATH (with git's directory).
func ocrMinimalEnv(ocrHome, gitBin string, r ReviewerConfig, token string) []string {
	gitDir := filepath.Dir(gitBin)
	pathEnv := gitDir
	if parentPath := os.Getenv("PATH"); parentPath != "" {
		pathEnv = gitDir + string(os.PathListSeparator) + parentPath
	}
	return []string{
		"OCR_HOME=" + ocrHome,
		"OCR_LLM_PROTOCOL=" + r.Protocol,
		"OCR_LLM_URL=" + r.URL,
		"OCR_LLM_MODEL=" + r.Model,
		"OCR_LLM_TOKEN=" + token,
		"HOME=" + ocrHome,
		"PATH=" + pathEnv,
	}
}

func runCmdWithProcessGroup(ctx context.Context, bin, dir string, env []string, args ...string) ([]byte, []byte, error) {
	cmd := exec.CommandContext(ctx, bin, args...)
	cmd.Dir = dir
	cmd.Env = env
	// Put ocr in its own process group so a timeout kills ocr and any children
	// (such as git subprocesses) together.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		if cmd.Process == nil {
			return nil
		}
		return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
	}
	cmd.WaitDelay = 5 * time.Second

	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	err := cmd.Run()
	return stdout.Bytes(), stderr.Bytes(), err
}

func runOCR(
	ctx context.Context,
	cfg *Config,
	r ReviewerConfig,
	token string,
	repoDir string,
	baseCommit string,
	headSHA string,
	pr PullRequest,
) (*OCRResult, bool, error) {
	ocrHome := filepath.Join(cfg.StateDir, "ocr-home", r.Name)
	if err := os.MkdirAll(ocrHome, 0o700); err != nil {
		return nil, false, fmt.Errorf("create ocr home: %w", err)
	}

	env := ocrMinimalEnv(ocrHome, cfg.Git, r, token)
	timeout := time.Duration(cfg.ReviewTimeoutMinutes) * time.Minute
	runCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	if extraJSON, hasExtra, err := compactExtraBody(r.ExtraBody); err != nil {
		return nil, false, fmt.Errorf("compact extra_body: %w", err)
	} else if hasExtra {
		_, stderr, err := runCmdWithProcessGroup(runCtx, cfg.OCR, repoDir, env, "config", "set", "llm.extra_body", extraJSON)
		if err != nil {
			snippet := truncateRunes(strings.TrimSpace(string(stderr)), maxErrorBodyBytes)
			if snippet != "" {
				return nil, false, fmt.Errorf("ocr config set llm.extra_body: %w: %s", err, snippet)
			}
			return nil, false, fmt.Errorf("ocr config set llm.extra_body: %w", err)
		}
	}

	background := buildBackground(pr.Title, pr.Body)
	args := []string{
		"review",
		"--from", baseCommit,
		"--to", headSHA,
		"--rule", cfg.RuleFile,
		"--format", "json",
		"--audience", "agent",
		"--background", background,
		"--max-tokens-budget", strconv.Itoa(cfg.MaxTokensBudget),
	}

	stdout, stderr, runErr := runCmdWithProcessGroup(runCtx, cfg.OCR, repoDir, env, args...)

	// Always try to parse stdout even when ocr exited non-zero, because a failed
	// run may still report token usage in its summary for budget accounting.
	var res OCRResult
	parsed := false
	if len(bytes.TrimSpace(stdout)) > 0 {
		if err := json.Unmarshal(stdout, &res); err == nil {
			parsed = true
		}
	}

	if runErr != nil {
		snippet := truncateRunes(strings.TrimSpace(string(stderr)), maxErrorBodyBytes)
		if snippet != "" {
			return &res, parsed, fmt.Errorf("ocr review: %w: %s", runErr, snippet)
		}
		return &res, parsed, fmt.Errorf("ocr review: %w", runErr)
	}

	if !parsed {
		snippet := truncateRunes(strings.TrimSpace(string(stdout)), maxErrorBodyBytes)
		return nil, false, fmt.Errorf("ocr review produced invalid JSON: %s", snippet)
	}

	return &res, true, nil
}

func isUsableStatus(status string) bool {
	switch status {
	case "complete", "success", "completed_with_warnings":
		return true
	default:
		return false
	}
}

// calculateCost computes USD spend from token counts and per-million-token prices.
// The uncached input term is clamped at >= 0 in case a provider reports cache
// tokens outside input_tokens.
func calculateCost(summary OCRSummary, prices *PriceConfig) (float64, bool) {
	if prices == nil {
		return 0, false
	}
	uncached := float64(summary.InputTokens - summary.CacheReadTokens - summary.CacheWriteTokens)
	if uncached < 0 {
		uncached = 0
	}
	cost := (uncached*prices.Input +
		float64(summary.CacheReadTokens)*prices.CacheRead +
		float64(summary.CacheWriteTokens)*prices.CacheWrite +
		float64(summary.OutputTokens)*prices.Output) / 1e6
	if cost < 0 {
		cost = 0
	}
	return cost, true
}

func buildBackground(title, body string) string {
	text := title
	if body != "" {
		text = title + "\n\n" + body
	}
	return truncateRunes(text, 4000)
}

func truncateRunes(s string, maxRunes int) string {
	if maxRunes <= 0 {
		return ""
	}
	runes := []rune(s)
	if len(runes) <= maxRunes {
		return s
	}
	return string(runes[:maxRunes])
}

func codeFence(code string) string {
	fence := "```"
	for strings.Contains(code, fence) {
		fence += "`"
	}
	return fence
}

func formatCommentMarkdown(c OCRComment) string {
	body := strings.TrimSpace(c.Content)
	if strings.TrimSpace(c.SuggestionCode) != "" {
		fence := codeFence(c.SuggestionCode)
		suggestion := strings.TrimRight(c.SuggestionCode, "\n")
		body += "\n\nSuggested change:\n" + fence + "\n" + suggestion + "\n" + fence
	}
	return body
}

func commentLine(c OCRComment) int {
	if c.EndLine > 0 {
		return c.EndLine
	}
	if c.StartLine > 0 {
		return c.StartLine
	}
	return 0
}

func formatFindingBullet(c OCRComment, includeLine bool) string {
	content := formatCommentMarkdown(c)
	if c.Path == "" {
		return "- " + content
	}
	loc := c.Path
	if includeLine {
		line := commentLine(c)
		if c.StartLine > 0 && c.EndLine > 0 && c.StartLine != c.EndLine {
			loc = fmt.Sprintf("%s:%d-%d", c.Path, c.StartLine, c.EndLine)
		} else if line > 0 {
			loc = fmt.Sprintf("%s:%d", c.Path, line)
		}
	}
	return fmt.Sprintf("- `%s`: %s", loc, content)
}

func buildReviewPayload(
	r ReviewerConfig,
	headSHA string,
	res *OCRResult,
	cost float64,
	hasCost bool,
	bodyOnly bool,
) ReviewPayload {
	inline := make([]ReviewCommentPayload, 0)
	var bodyFindings []string

	for _, c := range res.Comments {
		line := commentLine(c)
		if !bodyOnly && c.Path != "" && line > 0 {
			inline = append(inline, ReviewCommentPayload{
				Path:        c.Path,
				NewPosition: line,
				Body:        formatCommentMarkdown(c),
			})
		} else {
			bodyFindings = append(bodyFindings, formatFindingBullet(c, bodyOnly))
		}
	}

	findingCount := res.Summary.Comments
	if findingCount == 0 && len(res.Comments) > 0 {
		findingCount = len(res.Comments)
	}

	metrics := fmt.Sprintf(
		"%d finding(s) · %d file(s) · %d tokens",
		findingCount,
		res.Summary.FilesReviewed,
		res.Summary.TotalTokens,
	)
	if elapsed := strings.TrimSpace(string(res.Summary.Elapsed)); elapsed != "" {
		metrics += " · " + elapsed
	}
	if hasCost {
		metrics += fmt.Sprintf(" · ~$%.2f", cost)
	}

	shortHead := headSHA
	if len(shortHead) > 8 {
		shortHead = shortHead[:8]
	}

	sections := []string{
		fmt.Sprintf("### 🤖 %s review", r.Label),
	}
	if msg := strings.TrimSpace(res.Message); msg != "" {
		sections = append(sections, msg)
	}
	sections = append(sections, metrics)
	if len(bodyFindings) > 0 {
		sections = append(sections, strings.Join(bodyFindings, "\n"))
	}
	sections = append(sections, fmt.Sprintf("<sub>open-code-review · commit %s · advisory review, not a merge gate</sub>", shortHead))

	return ReviewPayload{
		CommitID: headSHA,
		Event:    "COMMENT",
		Body:     strings.Join(sections, "\n\n"),
		Comments: inline,
	}
}

func formatBudgetUSD(v float64) string {
	if v == math.Trunc(v) {
		return fmt.Sprintf("$%.0f", v)
	}
	return fmt.Sprintf("$%.2f", v)
}

func formatBudgetMessage(label string, budget float64) string {
	return fmt.Sprintf("%s review skipped: monthly budget of %s reached; resumes next month.", label, formatBudgetUSD(budget))
}
