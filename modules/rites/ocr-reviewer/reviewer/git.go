package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const (
	gitNetworkTimeout = 5 * time.Minute
	gitLocalTimeout   = 30 * time.Second
)

// gitAuthEnv prepares git's environment so HTTPS auth travels via
// GIT_CONFIG_* instead of command-line arguments (which are visible in ps).
func gitAuthEnv(username, password string) []string {
	basic := base64.StdEncoding.EncodeToString([]byte(username + ":" + password))
	env := make([]string, 0, len(os.Environ())+4)
	for _, kv := range os.Environ() {
		if strings.HasPrefix(kv, "GIT_CONFIG_COUNT=") ||
			strings.HasPrefix(kv, "GIT_CONFIG_KEY_0=") ||
			strings.HasPrefix(kv, "GIT_CONFIG_VALUE_0=") ||
			strings.HasPrefix(kv, "GIT_TERMINAL_PROMPT=") {
			continue
		}
		env = append(env, kv)
	}
	env = append(env,
		"GIT_CONFIG_COUNT=1",
		"GIT_CONFIG_KEY_0=http.extraHeader",
		"GIT_CONFIG_VALUE_0=Authorization: Basic "+basic,
		"GIT_TERMINAL_PROMPT=0",
	)
	return env
}

func runGit(ctx context.Context, gitBin, dir string, env []string, timeout time.Duration, args ...string) (string, error) {
	cmdCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	cmd := exec.CommandContext(cmdCtx, gitBin, args...)
	cmd.Dir = dir
	cmd.Env = env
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

	if err := cmd.Run(); err != nil {
		errSnippet := truncateRunes(strings.TrimSpace(stderr.String()), maxErrorBodyBytes)
		if errSnippet != "" {
			return "", fmt.Errorf("git %s: %w: %s", args[0], err, errSnippet)
		}
		return "", fmt.Errorf("git %s: %w", args[0], err)
	}
	return strings.TrimSpace(stdout.String()), nil
}

func ensureClone(ctx context.Context, gitBin, cloneURL, repoDir string, env []string) error {
	if _, err := os.Stat(filepath.Join(repoDir, ".git")); err == nil {
		return nil
	}
	// Remove any partial directory left by an earlier interrupted clone.
	if err := os.RemoveAll(repoDir); err != nil {
		return fmt.Errorf("clean incomplete repo dir %q: %w", repoDir, err)
	}
	if err := os.MkdirAll(filepath.Dir(repoDir), 0o700); err != nil {
		return fmt.Errorf("create repo parent dir: %w", err)
	}
	if _, err := runGit(ctx, gitBin, filepath.Dir(repoDir), env, gitNetworkTimeout, "clone", cloneURL, repoDir); err != nil {
		_ = os.RemoveAll(repoDir)
		return err
	}
	return nil
}

func fetchPR(ctx context.Context, gitBin, repoDir, baseRef string, prNum int, env []string) error {
	baseSpec := fmt.Sprintf("+refs/heads/%s:refs/remotes/origin/%s", baseRef, baseRef)
	prSpec := fmt.Sprintf("+refs/pull/%d/head:refs/ocr/pr-%d", prNum, prNum)
	_, err := runGit(ctx, gitBin, repoDir, env, gitNetworkTimeout, "fetch", "--no-tags", "origin", baseSpec, prSpec)
	return err
}

func revParse(ctx context.Context, gitBin, repoDir, ref string, env []string) (string, error) {
	return runGit(ctx, gitBin, repoDir, env, gitLocalTimeout, "rev-parse", "--verify", ref)
}

func mergeBase(ctx context.Context, gitBin, repoDir, baseRef, prRef string, env []string) (string, error) {
	return runGit(ctx, gitBin, repoDir, env, gitLocalTimeout, "merge-base", baseRef, prRef)
}

func checkoutDetached(ctx context.Context, gitBin, repoDir, sha string, env []string) error {
	_, err := runGit(ctx, gitBin, repoDir, env, gitLocalTimeout, "checkout", "--force", "--detach", sha)
	return err
}
