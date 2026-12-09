package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"renovate-artifacts/internal/proto"
)

func TestFormatRenderNixError(t *testing.T) {
	tests := []struct {
		name     string
		out      string
		wantNcps bool
	}{
		{
			name:     "nix 2.35 chart FOD missing from ncps",
			out:      "error: Cannot build '/nix/store/aaaa-helm-chart-foo-1.0.drv'.\nReason: builder failed with exit code 1.\n> Error: helm pull failed: no such host\n",
			wantNcps: true,
		},
		{
			name:     "classic nix builder failed on chart",
			out:      "error: builder for '/nix/store/aaaa-helm-chart-bar.drv' failed with exit code 1;\nCould not resolve host: charts.example.org\n",
			wantNcps: true,
		},
		{
			name:     "ordinary eval syntax error",
			out:      "error: syntax error, unexpected ';'\n",
			wantNcps: false,
		},
		{
			name:     "drift check failure without network/chart hint",
			out:      "error: Cannot build '/nix/store/aaaa-nixidy-manifests-prod.drv'.\n1 file(s) in manifests/prod are not what prod renders.\n",
			wantNcps: false,
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			err := formatRenderNixError(1, []byte(tc.out))
			hasNcps := strings.Contains(err.Error(), "missing from ncps")
			if hasNcps != tc.wantNcps {
				t.Fatalf("err=%q wantNcps=%v", err, tc.wantNcps)
			}
		})
	}
}

func TestParseProviderHashMismatch(t *testing.T) {
	wantHash := "sha256-nqtdLyIRKh0OFKycGjUB5CUP2b5joFNLSZ65M8GRhqI="
	nixLog := []byte(
		"error: hash mismatch in fixed-output derivation '/nix/store/3hr0cv611ngrkk2j78k1gbr77dkbbmsr-opentofu-fetch-provider-spec-hashicorp-local.drv':\n" +
			"         specified: " + string(fakeHash) + "\n" +
			"            got:    " + wantHash + "\n",
	)
	got, err := parseProviderHashMismatch("hashicorp/local", nixLog)
	if err != nil {
		t.Fatalf("parseProviderHashMismatch failed: %v", err)
	}
	if string(got) != wantHash {
		t.Fatalf("got=%q want=%q", got, wantHash)
	}
	if _, err := parseProviderHashMismatch("other/provider", nixLog); err == nil {
		t.Fatal("expected error when derivation name does not match provider")
	}
}

func TestManifestPathsRejectsSymlinksAndUnexpectedFiles(t *testing.T) {
	origWD, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.Chdir(origWD) }()

	t.Run("accepts ordinary yaml files", func(t *testing.T) {
		dir := t.TempDir()
		appDir := filepath.Join(dir, proto.RenderRoot, "app")
		if err := os.MkdirAll(appDir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(appDir, "a.yaml"), []byte("a"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.Chdir(dir); err != nil {
			t.Fatal(err)
		}
		got, err := manifestPaths()
		if err != nil || len(got) != 1 || got[0] != proto.RenderRoot+"/app/a.yaml" {
			t.Fatalf("got=%v err=%v", got, err)
		}
	})

	t.Run("rejects symlink directory inside manifests", func(t *testing.T) {
		dir := t.TempDir()
		root := filepath.Join(dir, proto.RenderRoot)
		if err := os.MkdirAll(filepath.Join(root, "real"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink("real", filepath.Join(root, "link")); err != nil {
			t.Fatal(err)
		}
		if err := os.Chdir(dir); err != nil {
			t.Fatal(err)
		}
		if _, err := manifestPaths(); err == nil || !strings.Contains(err.Error(), "symlink") {
			t.Fatalf("expected symlink dir error, got: %v", err)
		}
	})

	t.Run("rejects non-yaml output", func(t *testing.T) {
		dir := t.TempDir()
		appDir := filepath.Join(dir, proto.RenderRoot, "app")
		if err := os.MkdirAll(appDir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(appDir, "bad.txt"), []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.Chdir(dir); err != nil {
			t.Fatal(err)
		}
		if _, err := manifestPaths(); err == nil || !strings.Contains(err.Error(), "unexpected render output") {
			t.Fatalf("expected unexpected render output error, got: %v", err)
		}
	})
}
