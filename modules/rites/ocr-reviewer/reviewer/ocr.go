package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode"
)

const (
	maxInlineComments  = 30
	maxCommentChars    = 4000
	maxReviewBodyChars = 60000
	truncatedMarker    = "…(truncated)"
	sessionRetention   = 7 * 24 * time.Hour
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

func (s OCRSummary) hasTokens() bool {
	return s.TotalTokens > 0 || s.InputTokens > 0 || s.OutputTokens > 0 || s.CacheReadTokens > 0 || s.CacheWriteTokens > 0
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

// cleanupOldSessions removes ocr session files older than 7 days under
// OCR_HOME/sessions (verified in ocr v1.14.9 internal/session/persist.go).
func cleanupOldSessions(ocrHome string, now time.Time) {
	sessionsDir := filepath.Join(ocrHome, "sessions")
	cutoff := now.Add(-sessionRetention)
	var subdirs []string

	_ = filepath.WalkDir(sessionsDir, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			if path != sessionsDir {
				subdirs = append(subdirs, path)
			}
			return nil
		}
		info, err := d.Info()
		if err != nil {
			return nil
		}
		if info.ModTime().Before(cutoff) {
			_ = os.Remove(path)
		}
		return nil
	})

	// Remove now-empty per-repo session subdirectories bottom-up.
	for i := len(subdirs) - 1; i >= 0; i-- {
		_ = os.Remove(subdirs[i])
	}
}

func runOCR(
	ctx context.Context,
	cfg *Config,
	r ReviewerConfig,
	token string,
	repoDir string,
	fromCommit string,
	headSHA string,
	pr PullRequest,
	timeout time.Duration,
	secrets []string,
) (*OCRResult, failureKind, error) {
	ocrHome := filepath.Join(cfg.StateDir, "ocr-home", r.Name)
	if err := os.MkdirAll(ocrHome, 0o700); err != nil {
		return nil, failureUnclassified, fmt.Errorf("create ocr home: %w", err)
	}

	// Remove ocr's config.json before each run (verified in ocr v1.14.9
	// cmd/opencodereview/config_cmd.go:defaultConfigPath) so switching
	// extra_body back to null clears any previously saved setting.
	cfgPath := filepath.Join(ocrHome, "config.json")
	if err := os.Remove(cfgPath); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, failureUnclassified, fmt.Errorf("remove ocr config.json: %w", err)
	}

	env := ocrMinimalEnv(ocrHome, cfg.Git, r, token)
	runCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	allSecrets := append(append([]string{}, secrets...), token)

	if extraJSON, hasExtra, err := compactExtraBody(r.ExtraBody); err != nil {
		return nil, failureUnclassified, fmt.Errorf("compact extra_body: %w", err)
	} else if hasExtra {
		_, stderr, err := runCmdWithProcessGroup(runCtx, cfg.OCR, repoDir, env, "config", "set", "llm.extra_body", extraJSON)
		if err != nil {
			errSnip := snippet(string(stderr), maxErrorBodyBytes, allSecrets...)
			if errSnip != "" {
				return nil, failureUnclassified, fmt.Errorf("ocr config set llm.extra_body: %w: %s", err, errSnip)
			}
			return nil, failureUnclassified, fmt.Errorf("ocr config set llm.extra_body: %w", err)
		}
	}

	background := buildBackground(pr.Title, pr.Body)
	args := []string{
		"review",
		"--from", fromCommit,
		"--to", headSHA,
		"--rule", cfg.RuleFile,
		"--format", "json",
		"--audience", "agent",
		"--background", background,
		"--max-tokens-budget", strconv.Itoa(cfg.tokensBudget(r)),
	}

	stdout, stderr, runErr := runCmdWithProcessGroup(runCtx, cfg.OCR, repoDir, env, args...)

	// Always try to parse stdout even when ocr exited non-zero, because a failed
	// run may still report token usage in its summary for budget accounting.
	var output struct {
		OCRResult
		Error     json.RawMessage `json:"error"`
		ErrorCode json.RawMessage `json:"error_code"`
	}
	var res *OCRResult
	kind := failureUnclassified
	if len(bytes.TrimSpace(stdout)) > 0 && json.Unmarshal(stdout, &output) == nil {
		res = &output.OCRResult
		var exitErr *exec.ExitError
		// OCR uses non-zero exits for review failures. Signals and context
		// cancellation are not OCR results, even if they left JSON behind.
		normalExit := runErr == nil || (errors.As(runErr, &exitErr) && exitErr.ExitCode() >= 0)
		if normalExit && runCtx.Err() == nil && isPRSpecificFailure(res, stderr, output.Error, output.ErrorCode) {
			kind = failurePRSpecific
		}
	}

	if runErr != nil {
		errSnip := snippet(string(stderr), maxErrorBodyBytes, allSecrets...)
		if errSnip != "" {
			return res, kind, fmt.Errorf("ocr review: %w: %s", runErr, errSnip)
		}
		return res, kind, fmt.Errorf("ocr review: %w", runErr)
	}

	if res == nil {
		outSnip := snippet(string(stdout), maxErrorBodyBytes, allSecrets...)
		return nil, failureUnclassified, fmt.Errorf("ocr review produced invalid JSON: %s", outSnip)
	}

	return res, kind, nil
}

// OCR can return status=failed and usage from earlier calls even when the
// final error came from the provider. Treat known infrastructure diagnostics
// as unclassified instead of taking the failure status alone as evidence.
var infrastructureFailure = regexp.MustCompile(
	`(?i)\b(?:http(?:[ _-]+(?:status|error|response))?|status(?:[ _-]+code)?|(?:error[ _-]+)?code)["':= \t]+[45][0-9]{2}\b` +
		`|^\s*"?[45][0-9]{2}"?\s*$` +
		`|\b(?:[45][0-9]{2}\s+(?:too many requests|internal server error|bad gateway|service unavailable|gateway timeout)|` +
		`(?:insufficient[ _-]*)?quota(?:[ _-]*(?:exceeded|exhausted))?|rate[ _-]*limit(?:ed|ing)?|` +
		`insufficient[ _-]*(?:balance|credits)|resource[ _-]*exhausted|too many requests|` +
		`service[ _-]*unavailable|(?:server|provider)[ _-]*(?:error|unavailable|outage)|bad gateway|` +
		`(?:network|transport)(?:[ _-]*error)?|timed? out|timeout|deadline exceeded|context cancel(?:ed|led)|` +
		`connection (?:refused|reset|closed)|no such host|(?:unexpected )?eof|tls handshake|` +
		`unauthorized|authentication failed)\b`,
)

func isPRSpecificFailure(res *OCRResult, stderr, detail, code []byte) bool {
	if res.Status != "budget_exceeded" && res.Status != "failed" {
		return false
	}
	budgetExceeded := res.Status == "budget_exceeded" ||
		bytes.Equal(code, []byte(`"budget_exceeded"`)) || strings.TrimSpace(res.Message) == "budget_exceeded"
	if !budgetExceeded && res.Summary.FilesReviewed <= 0 && !res.Summary.hasTokens() {
		return false
	}
	if infrastructureFailure.MatchString(res.Message) || infrastructureFailure.Match(stderr) ||
		infrastructureFailure.Match(detail) || infrastructureFailure.Match(code) {
		return false
	}
	if len(res.Warnings) != 0 {
		// They came from JSON, so they can be encoded again.
		warnings, _ := json.Marshal(res.Warnings)
		return !infrastructureFailure.Match(warnings)
	}
	return true
}

func isUsableStatus(status string) bool {
	switch status {
	case "complete", "success", "completed_with_warnings", "partial":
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

// conservativeCostEstimate returns an upper-bound input-token cost for an ocr
// run that crashed, timed out, or failed without a parseable token summary.
func conservativeCostEstimate(maxTokensBudget int, prices *PriceConfig) (float64, bool) {
	if prices == nil || maxTokensBudget <= 0 {
		return 0, false
	}
	return float64(maxTokensBudget) * prices.Input / 1e6, true
}

// stripControlKeepNewlineTab strips NUL and other control characters (except
// \n and \t) so PR text cannot cause exec EINVAL or inject control sequences.
func stripControlKeepNewlineTab(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for _, r := range s {
		if r == '\n' || r == '\t' {
			b.WriteRune(r)
			continue
		}
		if r == 0 || r < 0x20 || r == 0x7f || unicode.IsControl(r) {
			continue
		}
		b.WriteRune(r)
	}
	return b.String()
}

func buildBackground(title, body string) string {
	cleanTitle := stripControlKeepNewlineTab(title)
	cleanBody := stripControlKeepNewlineTab(body)
	text := cleanTitle
	if cleanBody != "" {
		text = cleanTitle + "\n\n" + cleanBody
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

// unclosedFenceDelimiter returns the opening backtick fence delimiter (such as
// "```" or "````") if s ends inside an unclosed fenced code block, or "" if all
// fences are balanced.
func unclosedFenceDelimiter(s string) string {
	openFence := ""
	for _, line := range strings.Split(s, "\n") {
		trimmed := strings.TrimLeft(line, " ")
		if !strings.HasPrefix(trimmed, "```") {
			continue
		}
		ticks := 0
		for ticks < len(trimmed) && trimmed[ticks] == '`' {
			ticks++
		}
		delim := trimmed[:ticks]
		rest := strings.TrimSpace(trimmed[ticks:])
		if openFence == "" {
			openFence = delim
		} else if ticks >= len(openFence) && rest == "" {
			openFence = ""
		}
	}
	return openFence
}

// truncateMarkdownWithMarker caps s at maxRunes runes with truncatedMarker and
// closes any unclosed fenced code block before the marker so following markdown
// (other findings, footer) is not swallowed into the code block.
func truncateMarkdownWithMarker(s string, maxRunes int) string {
	runes := []rune(s)
	if len(runes) <= maxRunes {
		return s
	}
	marker := []rune(truncatedMarker)
	if maxRunes <= len(marker) {
		return string(marker[:maxRunes])
	}

	cut := maxRunes - len(marker)
	prefix := string(runes[:cut])
	openFence := unclosedFenceDelimiter(prefix)
	if openFence == "" {
		return prefix + truncatedMarker
	}

	// Reserve room for "\n" + openFence + "\n" + truncatedMarker.
	closingSuffix := "\n" + openFence + "\n" + truncatedMarker
	suffixRunes := len([]rune(closingSuffix))
	if maxRunes <= suffixRunes {
		return string(marker[:min(maxRunes, len(marker))])
	}
	cut2 := maxRunes - suffixRunes
	prefix2 := string(runes[:cut2])
	if openFence2 := unclosedFenceDelimiter(prefix2); openFence2 != "" {
		return prefix2 + "\n" + openFence2 + "\n" + truncatedMarker
	}
	return prefix2 + truncatedMarker
}

// neutralizeMentions breaks Forgejo @mentions by inserting a zero-width space
// after every '@' in bot-posted text. Idempotent so repeated calls never stack
// zero-width spaces.
func neutralizeMentions(s string) string {
	return strings.ReplaceAll(strings.ReplaceAll(s, "@\u200b", "@"), "@", "@\u200b")
}

func inlineCode(s string) string {
	clean := strings.ReplaceAll(strings.ReplaceAll(s, "\r", " "), "\n", " ")
	delim := "`"
	for strings.Contains(clean, delim) {
		delim += "`"
	}
	if strings.HasPrefix(clean, "`") || strings.HasSuffix(clean, "`") {
		return delim + " " + clean + " " + delim
	}
	return delim + clean + delim
}

func codeFence(code string) string {
	fence := "```"
	for strings.Contains(code, fence) {
		fence += "`"
	}
	return fence
}

func formatCommentMarkdown(c OCRComment) string {
	// Neutralize @mentions only in prose; suggestion code inside a fence must
	// remain byte-identical so decorators (@property) or Nix args@{...} parse.
	body := neutralizeMentions(strings.TrimSpace(c.Content))
	if strings.TrimSpace(c.SuggestionCode) != "" {
		fence := codeFence(c.SuggestionCode)
		suggestion := strings.TrimRight(c.SuggestionCode, "\n")
		body += "\n\nSuggested change:\n" + fence + "\n" + suggestion + "\n" + fence
	}
	return truncateMarkdownWithMarker(body, maxCommentChars)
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
		return truncateMarkdownWithMarker("- "+content, maxCommentChars)
	}
	loc := neutralizeMentions(c.Path)
	if includeLine {
		line := commentLine(c)
		if c.StartLine > 0 && c.EndLine > 0 && c.StartLine != c.EndLine {
			loc = fmt.Sprintf("%s:%d-%d", loc, c.StartLine, c.EndLine)
		} else if line > 0 {
			loc = fmt.Sprintf("%s:%d", loc, line)
		}
	}
	return truncateMarkdownWithMarker(fmt.Sprintf("- %s: %s", inlineCode(loc), content), maxCommentChars)
}

func buildReviewPayload(
	label string,
	headSHA string,
	incrementalFrom string,
	res *OCRResult,
	cost float64,
	hasCost bool,
	bodyOnly bool,
) ReviewPayload {
	inline := make([]ReviewCommentPayload, 0)
	var bodyFindings []string
	omittedInline := 0

	for _, c := range res.Comments {
		line := commentLine(c)
		if !bodyOnly && c.Path != "" && line > 0 {
			if len(inline) < maxInlineComments {
				inline = append(inline, ReviewCommentPayload{
					Path:        c.Path,
					NewPosition: line,
					Body:        formatCommentMarkdown(c),
				})
			} else {
				omittedInline++
			}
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
		metrics += " · " + neutralizeMentions(elapsed)
	}
	if hasCost {
		metrics += fmt.Sprintf(" · ~$%.2f", cost)
	}

	shortHead := shortSHA(headSHA)
	scope := "Full review"
	if incrementalFrom != "" {
		scope = "Incremental review of " + shortSHA(incrementalFrom) + ".." + shortHead
	}

	sections := []string{
		fmt.Sprintf("### 🤖 %s review", neutralizeMentions(label)),
		scope,
	}
	if res.Status == "partial" {
		sections = append(sections, "Incomplete review (token budget reached)")
	}
	if msg := strings.TrimSpace(res.Message); msg != "" {
		sections = append(sections, neutralizeMentions(msg))
	}
	sections = append(sections, metrics)
	if len(bodyFindings) > 0 {
		sections = append(sections, strings.Join(bodyFindings, "\n"))
	}
	if omittedInline > 0 {
		sections = append(sections, fmt.Sprintf("%d more findings not shown", omittedInline))
	}
	sections = append(sections, fmt.Sprintf("<sub>open-code-review · commit %s · advisory review, not a merge gate</sub>", shortHead))

	// Each prose section is already neutralized individually so fenced
	// suggestion blocks inside bodyFindings stay byte-identical.
	body := truncateMarkdownWithMarker(strings.Join(sections, "\n\n"), maxReviewBodyChars)

	return ReviewPayload{
		CommitID: headSHA,
		Event:    "COMMENT",
		Body:     body,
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
	return neutralizeMentions(fmt.Sprintf("%s review skipped: monthly budget of %s reached; resumes next month.", label, formatBudgetUSD(budget)))
}
