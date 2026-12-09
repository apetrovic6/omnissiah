package main

import (
	"bytes"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"renovate-artifacts/internal/proto"
)

func TestNormalizeRender(t *testing.T) {
	tests := []struct {
		name   string
		path   string
		before string
		after  string
		equal  bool
	}{
		{
			name:   "image tag and digest change allowed",
			path:   proto.AppRoot + "lexicanum/searxng/default.nix",
			before: "  image = \"docker.io/searxng/searxng:2026.1.1-abcdef0\";\n",
			after:  "  image = \"docker.io/searxng/searxng:2026.1.2-1234567@sha256:" + strings.Repeat("a", 64) + "\";\n",
			equal:  true,
		},
		{
			name:   "non-image edit rejected",
			path:   proto.AppRoot + "lexicanum/searxng/default.nix",
			before: "  image = \"docker.io/searxng/searxng:2026.1.1-abcdef0\";\n  replicas = 1;\n",
			after:  "  image = \"docker.io/searxng/searxng:2026.1.2-1234567\";\n  replicas = 2;\n",
			equal:  false,
		},
		{
			name:   "repository tag file allowed with intervening comment",
			path:   proto.AppRoot + "cogitator/obsidian/default.nix",
			before: "  repository = \"busybox\";\n  # pinned\n  tag = \"1.36.1\";\n",
			after:  "  repository = \"busybox\";\n  # pinned\n  tag = \"1.37.0\";\n",
			equal:  true,
		},
		{
			name:   "repository tag rejected outside allowlisted file",
			path:   proto.AppRoot + "other/app/default.nix",
			before: "  repository = \"busybox\";\n  tag = \"1.36.1\";\n",
			after:  "  repository = \"busybox\";\n  tag = \"1.37.0\";\n",
			equal:  false,
		},
		{
			name:   "bare tag allowed in allowlisted file",
			path:   proto.AppRoot + "pharos/pocket-id/default.nix",
			before: "  imageTag = \"1.0.0\";\n",
			after:  "  imageTag = \"1.0.1\";\n",
			equal:  true,
		},
		{
			name:   "bare tag rejected outside allowlisted file",
			path:   proto.AppRoot + "other/app/default.nix",
			before: "  imageTag = \"1.0.0\";\n",
			after:  "  imageTag = \"1.0.1\";\n",
			equal:  false,
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			a := normalizeRender(tc.path, []byte(tc.before))
			b := normalizeRender(tc.path, []byte(tc.after))
			if bytes.Equal(a, b) != tc.equal {
				t.Fatalf("equal=%v want %v\na=%q\nb=%q", bytes.Equal(a, b), tc.equal, a, b)
			}
		})
	}
}

func setupGitRepo(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	must := func(args ...string) {
		t.Helper()
		cmd := exec.Command("git", args...)
		cmd.Dir = dir
		cmd.Env = []string{
			"PATH=" + os.Getenv("PATH"),
			"GIT_CONFIG_NOSYSTEM=1",
			"GIT_CONFIG_GLOBAL=/dev/null",
		}
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
	}
	appFile := filepath.Join(dir, proto.AppRoot, "fixture/default.nix")
	manifestKeep := filepath.Join(dir, proto.RenderRoot, "example/keep.yaml")
	manifestDel := filepath.Join(dir, proto.RenderRoot, "example/remove.yaml")
	for _, p := range []string{appFile, manifestKeep, manifestDel} {
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(appFile, []byte("image = \"example/test:1\";\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(manifestKeep, []byte("keep\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(manifestDel, []byte("remove\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "untracked-secret"), []byte("secret\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	must("init", "-q")
	must("add", proto.AppRoot, proto.RenderRoot)
	must("-c", "user.name=Test", "-c", "user.email=test@invalid", "-c", "commit.gpgsign=false", "commit", "-qm", "base")
	return dir
}

func TestClientEndToEndAndRejections(t *testing.T) {
	gitBin, err := exec.LookPath("git")
	if err != nil {
		t.Skip("git not in PATH")
	}

	t.Run("accepts valid render and excludes untracked files", func(t *testing.T) {
		repo := setupGitRepo(t)
		appFile := filepath.Join(repo, proto.AppRoot, "fixture/default.nix")
		if err := os.WriteFile(appFile, []byte("image = \"example/test:2\";\n"), 0o644); err != nil {
			t.Fatal(err)
		}

		sockPath := filepath.Join(t.TempDir(), "broker.sock")
		ln, err := net.Listen("unix", sockPath)
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()

		var sawUntracked bool
		serverErr := make(chan error, 1)
		go func() {
			conn, err := ln.Accept()
			if err != nil {
				serverErr <- err
				return
			}
			defer conn.Close()
			hdr, err := proto.ReadExact(conn, 5)
			if err != nil || string(hdr[:4]) != "REQ1" || hdr[4] != 0 {
				serverErr <- err
				return
			}
			recs, err := proto.Decode(conn, proto.RequestLimit-5, map[byte]bool{
				proto.KindRegular: true, proto.KindExecutable: true, proto.KindSymlink: true,
			})
			if err != nil {
				serverErr <- err
				return
			}
			for _, r := range recs {
				if r.Name == "untracked-secret" || strings.Contains(r.Name, ".git") {
					sawUntracked = true
				}
			}
			if _, err := proto.Decode(conn, proto.RequestLimit, map[byte]bool{
				proto.KindRegular: true, proto.KindDelete: true,
			}); err != nil {
				serverErr <- err
				return
			}
			serverErr <- proto.WriteReply(conn, []proto.Record{
				{Name: proto.RenderRoot + "/example/new.yaml", Kind: proto.KindRegular, Data: []byte("new-content\n")},
				{Name: proto.RenderRoot + "/example/remove.yaml", Kind: proto.KindDelete},
			})
		}()

		origWD, err := os.Getwd()
		if err != nil {
			t.Fatal(err)
		}
		if err := os.Chdir(repo); err != nil {
			t.Fatal(err)
		}
		defer func() { _ = os.Chdir(origWD) }()

		cfg := Config{Git: gitBin, BrokerSocket: sockPath, ClientSeconds: 10}
		if err := run(cfg, []string{"render"}); err != nil {
			t.Fatalf("run failed: %v", err)
		}
		if err := <-serverErr; err != nil {
			t.Fatalf("server err: %v", err)
		}
		if sawUntracked {
			t.Fatal("snapshot leaked untracked or .git file")
		}
		got, err := os.ReadFile(filepath.Join(repo, proto.RenderRoot, "example/new.yaml"))
		if err != nil || string(got) != "new-content\n" {
			t.Fatalf("new.yaml got=%q err=%v", got, err)
		}
		if _, err := os.Stat(filepath.Join(repo, proto.RenderRoot, "example/remove.yaml")); !os.IsNotExist(err) {
			t.Fatalf("remove.yaml still exists: %v", err)
		}
	})

	t.Run("rejects non-image change before contacting broker", func(t *testing.T) {
		repo := setupGitRepo(t)
		appFile := filepath.Join(repo, proto.AppRoot, "fixture/default.nix")
		if err := os.WriteFile(appFile, []byte("replicas = 99;\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		sockPath := filepath.Join(t.TempDir(), "broker.sock")
		ln, err := net.Listen("unix", sockPath)
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()
		go func() {
			conn, err := ln.Accept()
			if err == nil {
				_ = conn.Close()
			}
		}()

		origWD, _ := os.Getwd()
		_ = os.Chdir(repo)
		defer func() { _ = os.Chdir(origWD) }()

		cfg := Config{Git: gitBin, BrokerSocket: sockPath, ClientSeconds: 10}
		err = run(cfg, []string{"render"})
		if err == nil || !strings.Contains(err.Error(), "non-image input change") {
			t.Fatalf("expected non-image input rejection, got: %v", err)
		}
	})

	t.Run("rejects mode change", func(t *testing.T) {
		repo := setupGitRepo(t)
		appFile := filepath.Join(repo, proto.AppRoot, "fixture/default.nix")
		if err := os.Chmod(appFile, 0o755); err != nil {
			t.Fatal(err)
		}
		sockPath := filepath.Join(t.TempDir(), "broker.sock")
		ln, err := net.Listen("unix", sockPath)
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()
		go func() {
			conn, err := ln.Accept()
			if err == nil {
				_ = conn.Close()
			}
		}()

		origWD, _ := os.Getwd()
		_ = os.Chdir(repo)
		defer func() { _ = os.Chdir(origWD) }()

		cfg := Config{Git: gitBin, BrokerSocket: sockPath, ClientSeconds: 10}
		err = run(cfg, []string{"render"})
		if err == nil || !strings.Contains(err.Error(), "pending mode change") {
			t.Fatalf("expected pending mode change error, got: %v", err)
		}
	})
}
