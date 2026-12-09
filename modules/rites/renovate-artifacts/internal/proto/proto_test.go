package proto

import (
	"bytes"
	"encoding/binary"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
)

func TestParts(t *testing.T) {
	tests := []struct {
		name    string
		path    string
		wantErr bool
	}{
		{name: "simple file", path: "flake.nix"},
		{name: "nested yaml", path: RenderRoot + "/app/Deployment-app.yaml"},
		{name: "allowed punctuation", path: "dir/foo+bar@1.0_(test).nix"},
		{name: "empty", path: "", wantErr: true},
		{name: "leading slash", path: "/etc/passwd", wantErr: true},
		{name: "trailing slash", path: "dir/", wantErr: true},
		{name: "double slash", path: "a//b", wantErr: true},
		{name: "dot", path: "./a", wantErr: true},
		{name: "dotdot", path: "a/../b", wantErr: true},
		{name: "git lower", path: ".git/config", wantErr: true},
		{name: "git upper", path: "sub/.GIT/hooks", wantErr: true},
		{name: "space", path: "a/b c.yaml", wantErr: true},
		{name: "too long", path: strings.Repeat("a", MaxPathLen+1), wantErr: true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			_, err := Parts(tc.path)
			if (err != nil) != tc.wantErr {
				t.Fatalf("Parts(%q) err=%v wantErr=%v", tc.path, err, tc.wantErr)
			}
		})
	}
}

func TestSafeLink(t *testing.T) {
	tests := []struct {
		name    string
		link    string
		target  []byte
		wantErr bool
	}{
		{name: "relative sibling", link: "a/b/link", target: []byte("target.yaml")},
		{name: "relative parent inside root", link: "a/b/link", target: []byte("../c/target.yaml")},
		{name: "escapes root", link: "a/link", target: []byte("../../etc/passwd"), wantErr: true},
		{name: "absolute path", link: "a/b/link", target: []byte("/etc/passwd"), wantErr: true},
		{name: "points into .git", link: "a/link", target: []byte("../.git/config"), wantErr: true},
		{name: "non-ascii", link: "a/link", target: []byte{0xff}, wantErr: true},
		{name: "empty", link: "a/link", target: []byte(""), wantErr: true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			err := SafeLink(tc.link, tc.target)
			if (err != nil) != tc.wantErr {
				t.Fatalf("SafeLink(%q, %q) err=%v wantErr=%v", tc.link, tc.target, err, tc.wantErr)
			}
		})
	}
}

func TestProviderChange(t *testing.T) {
	base := []byte(`          providers = {
            "hashicorp/local" = {
              version = "2.9.1";
              hash = "sha256-nqtdLyIRKh0OFKycGjUB5CUP2b5joFNLSZ65M8GRhqI=";
            };
            "goharbor/harbor" = {
              version = "3.12.5";
              hash = "sha256-mbFowZuYGVRKyZLp6AX1G89bBvbhYSY/OCW38gx7nss=";
            };
          };
`)
	good := bytes.Replace(base, []byte(`"2.9.1"`), []byte(`"2.9.2"`), 1)
	pin, err := ProviderChange(base, good)
	if err != nil {
		t.Fatalf("ProviderChange good failed: %v", err)
	}
	if pin.Name != "hashicorp/local" || string(pin.Version) != "2.9.2" {
		t.Fatalf("unexpected pin: %+v", pin)
	}

	bothChanged := bytes.Replace(good, []byte(`"3.12.5"`), []byte(`"3.12.6"`), 1)
	extraEdit := append(append([]byte(nil), good...), []byte("# extra\n")...)
	hashChanged := bytes.Replace(good, []byte("sha256-nqtdLyIRKh0OFKycGjUB5CUP2b5joFNLSZ65M8GRhqI="), []byte("sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="), 1)

	for _, tc := range []struct {
		name  string
		after []byte
	}{
		{name: "no change", after: base},
		{name: "two providers", after: bothChanged},
		{name: "extra edit", after: extraEdit},
		{name: "hash also changed", after: hashChanged},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := ProviderChange(base, tc.after); err == nil {
				t.Fatalf("expected error for %s", tc.name)
			}
		})
	}
}

func TestReplyRecords(t *testing.T) {
	renderPath := RenderRoot + "/app/svc.yaml"
	var okRender bytes.Buffer
	if err := WriteReply(&okRender, []Record{
		{Name: renderPath, Kind: KindRegular, Data: []byte("kind: Service\n")},
		{Name: RenderRoot + "/app/old.yaml", Kind: KindDelete},
	}); err != nil {
		t.Fatal(err)
	}
	got, err := ReplyRecords(OpRender, bytes.NewReader(okRender.Bytes()))
	if err != nil || len(got) != 2 {
		t.Fatalf("ReplyRecords render got=%d err=%v", len(got), err)
	}

	var errFrame bytes.Buffer
	if err := WriteErr(&errFrame, "line1\nline2\x00"); err != nil {
		t.Fatal(err)
	}
	_, err = ReplyRecords(OpRender, bytes.NewReader(errFrame.Bytes()))
	if err == nil || err.Error() != "guest task failed: line1 line2 " {
		t.Fatalf("unexpected ERR1 err: %v", err)
	}

	var badPath bytes.Buffer
	if err := WriteReply(&badPath, []Record{
		{Name: "not-an-output.txt", Kind: KindRegular, Data: []byte("x")},
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := ReplyRecords(OpRender, bytes.NewReader(badPath.Bytes())); err == nil || !strings.Contains(err.Error(), "guest output path not allowed") {
		t.Fatalf("expected path rejection, got: %v", err)
	}

	var incompleteTofu bytes.Buffer
	if err := WriteReply(&incompleteTofu, []Record{
		{Name: TofuFile, Kind: KindRegular, Data: []byte("x")},
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := ReplyRecords(OpTofu, bytes.NewReader(incompleteTofu.Bytes())); err == nil || !strings.Contains(err.Error(), "incomplete provider artifacts") {
		t.Fatalf("expected incomplete tofu rejection, got: %v", err)
	}

	var deleteWithData bytes.Buffer
	deleteWithData.WriteString("OUT1")
	var hdr [HeaderSize]byte
	hdr[0] = KindDelete
	binary.BigEndian.PutUint16(hdr[1:3], uint16(len(renderPath)))
	binary.BigEndian.PutUint32(hdr[3:7], 3)
	deleteWithData.Write(hdr[:])
	deleteWithData.WriteString(renderPath)
	deleteWithData.WriteString("abc")
	_ = WriteTerminator(&deleteWithData)
	if _, err := ReplyRecords(OpRender, bytes.NewReader(deleteWithData.Bytes())); err == nil || !strings.Contains(err.Error(), "deletion contains file data") {
		t.Fatalf("expected deletion payload rejection, got: %v", err)
	}
}

func TestParentAtAndReadRegularRejectSymlinks(t *testing.T) {
	dir := t.TempDir()
	realSub := filepath.Join(dir, "real")
	if err := os.Mkdir(realSub, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(realSub, "file.yaml"), []byte("hello"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(realSub, "exec.sh"), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("real", filepath.Join(dir, "linkdir")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("file.yaml", filepath.Join(realSub, "linkfile.yaml")); err != nil {
		t.Fatal(err)
	}

	rootFD, err := syscall.Open(dir, syscall.O_RDONLY|syscall.O_DIRECTORY|syscall.O_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer syscall.Close(rootFD)

	fd, leaf, err := ParentAt(rootFD, "real/file.yaml", false)
	if err != nil {
		t.Fatalf("ParentAt regular failed: %v", err)
	}
	kind, data, err := ReadRegular(fd, leaf)
	_ = syscall.Close(fd)
	if err != nil || kind != KindRegular || string(data) != "hello" {
		t.Fatalf("ReadRegular regular got kind=%d data=%q err=%v", kind, data, err)
	}

	fd, leaf, err = ParentAt(rootFD, "real/exec.sh", false)
	if err != nil {
		t.Fatal(err)
	}
	kind, _, err = ReadRegular(fd, leaf)
	_ = syscall.Close(fd)
	if err != nil || kind != KindExecutable {
		t.Fatalf("ReadRegular exec got kind=%d err=%v", kind, err)
	}

	if fd, _, err := ParentAt(rootFD, "linkdir/file.yaml", false); err == nil {
		_ = syscall.Close(fd)
		t.Fatal("ParentAt followed symlink directory")
	}

	fd, leaf, err = ParentAt(rootFD, "real/linkfile.yaml", false)
	if err != nil {
		t.Fatal(err)
	}
	_, _, err = ReadRegular(fd, leaf)
	_ = syscall.Close(fd)
	if err == nil || !strings.Contains(err.Error(), "not an ordinary file") {
		t.Fatalf("ReadRegular symlink err=%v", err)
	}
}
