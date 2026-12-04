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

// gitLocalEnv prepares git's environment for local-only commands without any
// forge credentials.
func gitLocalEnv() []string {
	env := make([]string, 0, len(os.Environ())+1)
	for _, kv := range os.Environ() {
		if strings.HasPrefix(kv, "GIT_CONFIG_COUNT=") ||
			strings.HasPrefix(kv, "GIT_CONFIG_KEY_0=") ||
			strings.HasPrefix(kv, "GIT_CONFIG_VALUE_0=") ||
			strings.HasPrefix(kv, "GIT_TERMINAL_PROMPT=") {
			continue
		}
		env = append(env, kv)
	}
	env = append(env, "GIT_TERMINAL_PROMPT=0")
	return env
}

// gitAuthEnv prepares git's environment for network commands (clone/fetch) so
// HTTPS auth travels via a forge-scoped GIT_CONFIG_* key instead of CLI args.
func gitAuthEnv(forgeURL, username, password string) []string {
	scopedKey := fmt.Sprintf("http.%s/.extraHeader", strings.TrimRight(forgeURL, "/"))
	basic := base64.StdEncoding.EncodeToString([]byte(username + ":" + password))
	env := gitLocalEnv()
	env = append(env,
		"GIT_CONFIG_COUNT=1",
		"GIT_CONFIG_KEY_0="+scopedKey,
		"GIT_CONFIG_VALUE_0=Authorization: Basic "+basic,
	)
	return env
}

func runGit(ctx context.Context, gitBin, dir string, env []string, timeout time.Duration, secrets []string, args ...string) (string, error) {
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
		errSnippet := snippet(stderr.String(), maxErrorBodyBytes, secrets...)
		if errSnippet != "" {
			return "", fmt.Errorf("git %s: %w: %s", args[0], err, errSnippet)
		}
		return "", fmt.Errorf("git %s: %w", args[0], err)
	}
	return strings.TrimSpace(stdout.String()), nil
}

func ensureClone(ctx context.Context, gitBin, cloneURL, repoDir string, authEnv, localEnv, secrets []string) error {
	if _, err := os.Stat(filepath.Join(repoDir, ".git")); err == nil {
		// Ensure existing clones also keep symlinks disabled in repo config.
		_, err := runGit(ctx, gitBin, repoDir, localEnv, gitLocalTimeout, secrets, "config", "core.symlinks", "false")
		return err
	}
	// Remove any partial directory left by an earlier interrupted clone.
	if err := os.RemoveAll(repoDir); err != nil {
		return fmt.Errorf("clean incomplete repo dir %q: %w", repoDir, err)
	}
	if err := os.MkdirAll(filepath.Dir(repoDir), 0o700); err != nil {
		return fmt.Errorf("create repo parent dir: %w", err)
	}
	// Disable symlinks so PR trees cannot materialise symlinks pointing at
	// credentials or state files on the host.
	if _, err := runGit(ctx, gitBin, filepath.Dir(repoDir), authEnv, gitNetworkTimeout, secrets, "clone", "-c", "core.symlinks=false", cloneURL, repoDir); err != nil {
		_ = os.RemoveAll(repoDir)
		return err
	}
	return nil
}

func fetchPR(ctx context.Context, gitBin, repoDir, baseRef string, prNum int, authEnv, secrets []string) error {
	baseSpec := fmt.Sprintf("+refs/heads/%s:refs/remotes/origin/%s", baseRef, baseRef)
	prSpec := fmt.Sprintf("+refs/pull/%d/head:refs/ocr/pr-%d", prNum, prNum)
	_, err := runGit(ctx, gitBin, repoDir, authEnv, gitNetworkTimeout, secrets, "fetch", "--no-tags", "origin", baseSpec, prSpec)
	return err
}

func revParse(ctx context.Context, gitBin, repoDir, ref string, localEnv, secrets []string) (string, error) {
	return runGit(ctx, gitBin, repoDir, localEnv, gitLocalTimeout, secrets, "rev-parse", "--verify", ref)
}

func mergeBase(ctx context.Context, gitBin, repoDir, baseRef, prRef string, localEnv, secrets []string) (string, error) {
	return runGit(ctx, gitBin, repoDir, localEnv, gitLocalTimeout, secrets, "merge-base", baseRef, prRef)
}

func checkoutDetached(ctx context.Context, gitBin, repoDir, sha string, localEnv, secrets []string) error {
	_, err := runGit(ctx, gitBin, repoDir, localEnv, gitLocalTimeout, secrets, "checkout", "--force", "--detach", sha)
	return err
}

func deleteRef(ctx context.Context, gitBin, repoDir, ref string, localEnv, secrets []string) error {
	_, err := runGit(ctx, gitBin, repoDir, localEnv, gitLocalTimeout, secrets, "update-ref", "-d", ref)
	return err
}
