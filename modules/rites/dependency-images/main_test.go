package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func TestManifestImagesExtractsOnlyStructuredFields(t *testing.T) {
	blob := []byte(`kind: Deployment
x-image: &migrate ghcr.io/example/migrate:2
spec:
  template:
    spec:
      initContainers:
        - {name: migrate, image: *migrate}
---
kind: Cluster
spec:
  imageName: 'postgres:17'
---
kind: CustomResourceDefinition
spec:
  schema:
    example: {image: ghcr.io/example/not-deployed:1}
---
kind: ConfigMap
note: |
  image: ghcr.io/example/only-text:1
`)
	got, err := manifestImages(blob)
	if err != nil {
		t.Fatalf("manifestImages failed: %v", err)
	}
	want := map[string]struct{}{
		"ghcr.io/example/migrate:2": {},
		"postgres:17":               {},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got=%v want=%v", got, want)
	}
}

func TestChangedManifestsIgnoresRenameButChecksNewUses(t *testing.T) {
	origWD, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	repo := t.TempDir()
	if err := os.Chdir(repo); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.Chdir(origWD) }()

	git := func(args ...string) string {
		t.Helper()
		cmd := exec.Command("git", args...)
		cmd.Env = []string{
			"PATH=" + os.Getenv("PATH"),
			"GIT_CONFIG_NOSYSTEM=1",
			"GIT_CONFIG_GLOBAL=/dev/null",
		}
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}

	git("init", "--quiet")
	git("config", "user.name", "Dependency fixtures")
	git("config", "user.email", "fixtures@localhost")
	git("config", "commit.gpgsign", "false")

	fixtureDir := filepath.Join(manifestsDir, "fixture")
	if err := os.MkdirAll(fixtureDir, 0o755); err != nil {
		t.Fatal(err)
	}
	moved := filepath.Join(fixtureDir, "moved.yaml")
	updated := filepath.Join(fixtureDir, "updated.yaml")
	deleted := filepath.Join(fixtureDir, "deleted.yaml")
	if err := os.WriteFile(moved, []byte("kind: Pod\nspec: {containers: [{image: example/moved:1}]}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(updated, []byte("kind: Pod\nspec: {containers: [{image: example/updated:1}]}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(deleted, []byte("kind: Pod\nspec: {containers: [{image: example/reused:2}]}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	git("add", ".")
	git("commit", "--quiet", "-m", "base")
	base := git("rev-parse", "HEAD")

	if err := os.Rename(moved, filepath.Join(fixtureDir, "new name.yaml")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(updated, []byte("kind: Pod\nspec: {containers: [{image: example/reused:2}]}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(deleted); err != nil {
		t.Fatal(err)
	}
	git("add", "-A")
	git("commit", "--quiet", "-m", "merge result")

	got, err := changedManifests(base)
	if err != nil {
		t.Fatalf("changedManifests failed: %v", err)
	}
	want := []refTarget{{ref: "example/reused:2", platform: platform{OS: "linux", Arch: "amd64"}}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got=%v want=%v", got, want)
	}
}

func TestSplitRef(t *testing.T) {
	digest := "sha256:" + strings.Repeat("a", 64)
	tests := []struct {
		name       string
		ref        string
		wantRepo   string
		wantTag    string
		wantHasTag bool
		wantDigest string
		wantErr    bool
	}{
		{
			name:       "digest-only with registry port",
			ref:        "registry.example:5000/project/image@" + digest,
			wantRepo:   "registry.example:5000/project/image",
			wantHasTag: false,
			wantDigest: digest,
		},
		{
			name:       "tag and digest with port",
			ref:        "registry.example:5000/project/image:1.2.3@" + digest,
			wantRepo:   "registry.example:5000/project/image",
			wantTag:    "1.2.3",
			wantHasTag: true,
			wantDigest: digest,
		},
		{
			name:       "unqualified tag",
			ref:        "busybox:1.37.0",
			wantRepo:   "busybox",
			wantTag:    "1.37.0",
			wantHasTag: true,
		},
		{
			name:    "bad digest",
			ref:     "busybox@sha256:short",
			wantErr: true,
		},
		{
			name:    "empty tag",
			ref:     "busybox:",
			wantErr: true,
		},
		{
			name:    "invalid character",
			ref:     "busybox:1.0;rm",
			wantErr: true,
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			repo, tag, hasTag, dig, err := splitRef(tc.ref)
			if (err != nil) != tc.wantErr {
				t.Fatalf("splitRef(%q) err=%v wantErr=%v", tc.ref, err, tc.wantErr)
			}
			if tc.wantErr {
				return
			}
			if repo != tc.wantRepo || tag != tc.wantTag || hasTag != tc.wantHasTag || dig != tc.wantDigest {
				t.Fatalf("got=(%q,%q,%v,%q) want=(%q,%q,%v,%q)",
					repo, tag, hasTag, dig, tc.wantRepo, tc.wantTag, tc.wantHasTag, tc.wantDigest)
			}
		})
	}
}

func TestParseArgs(t *testing.T) {
	tests := []struct {
		name    string
		args    []string
		want    cliOptions
		wantErr bool
	}{
		{
			name: "base before flags",
			args: []string{"abc123", "--manifests", "--host", "phalanx", "--host=cerberus"},
			want: cliOptions{base: "abc123", manifests: true, hosts: []string{"phalanx", "cerberus"}},
		},
		{
			name: "flags before base",
			args: []string{"--manifests", "abc123"},
			want: cliOptions{base: "abc123", manifests: true},
		},
		{
			name:    "unknown host",
			args:    []string{"abc123", "--host", "ryza"},
			wantErr: true,
		},
		{
			name:    "missing base",
			args:    []string{"--manifests"},
			wantErr: true,
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got, err := parseArgs(tc.args)
			if (err != nil) != tc.wantErr {
				t.Fatalf("parseArgs(%v) err=%v wantErr=%v", tc.args, err, tc.wantErr)
			}
			if !tc.wantErr && !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("got=%+v want=%+v", got, tc.want)
			}
		})
	}
}

func TestInspectImage(t *testing.T) {
	rawManifest := []byte(`{"schemaVersion":2}`)
	sum := sha256.Sum256(rawManifest)
	goodDigest := "sha256:" + hex.EncodeToString(sum[:])
	badDigest := "sha256:" + strings.Repeat("0", 64)

	t.Run("skips first-party image", func(t *testing.T) {
		var out bytes.Buffer
		called := false
		err := inspectImage(&out, "harbor.noosphere.uk/pilot/api:1.0", []platform{{OS: "linux", Arch: "amd64"}}, t.TempDir(), func(string, []string, string, string) ([]byte, error) {
			called = true
			return nil, nil
		})
		if err != nil || called || !strings.Contains(out.String(), "First-party image") {
			t.Fatalf("err=%v called=%v out=%q", err, called, out.String())
		}
	})

	t.Run("accepts matching digest and platform", func(t *testing.T) {
		var out bytes.Buffer
		err := inspectImage(&out, "docker.io/library/busybox:1.37@"+goodDigest, []platform{{OS: "linux", Arch: "amd64"}}, t.TempDir(), func(_ string, _ []string, mode, _ string) ([]byte, error) {
			if mode == "--raw" {
				return rawManifest, nil
			}
			return []byte(`{"os":"linux","architecture":"amd64"}`), nil
		})
		if err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
	})

	t.Run("rejects digest mismatch", func(t *testing.T) {
		var out bytes.Buffer
		err := inspectImage(&out, "docker.io/library/busybox:1.37@"+badDigest, []platform{{OS: "linux", Arch: "amd64"}}, t.TempDir(), func(_ string, _ []string, mode, _ string) ([]byte, error) {
			return rawManifest, nil
		})
		if err == nil || !strings.Contains(err.Error(), "resolved to") {
			t.Fatalf("expected digest mismatch error, got %v", err)
		}
	})

	t.Run("rejects wrong architecture", func(t *testing.T) {
		var out bytes.Buffer
		err := inspectImage(&out, "docker.io/library/busybox:1.37", []platform{{OS: "linux", Arch: "amd64"}}, t.TempDir(), func(_ string, _ []string, mode, _ string) ([]byte, error) {
			if mode == "--raw" {
				return rawManifest, nil
			}
			return []byte(`{"os":"linux","architecture":"arm64"}`), nil
		})
		if err == nil || !strings.Contains(err.Error(), "image is linux/arm64, need linux/amd64") {
			t.Fatalf("expected arch mismatch error, got %v", err)
		}
	})
}
