package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

// hangingRemote accepts connections and never answers. Its URL carries a
// password, which must never be stored or printed.
func hangingRemote(t *testing.T) string {
	t.Helper()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			t.Cleanup(func() { conn.Close() })
		}
	}()
	return "http://fixture:hunter2-secret@" + listener.Addr().String() + "/repository.git"
}

func stores(t *testing.T, dir string) []string {
	t.Helper()
	found, err := filepath.Glob(filepath.Join(dir, "flake-ancestry-history-*"))
	if err != nil {
		t.Fatal(err)
	}
	return found
}

func TestTemporaryStoreIsRemoved(t *testing.T) {
	tmp := t.TempDir()
	t.Setenv("TMPDIR", tmp)
	g := fixtureRepo(t)
	fork := fixtureCommit(t, g, twoInputs(t, revA, revA), "fork")
	master := fixtureCommit(t, g, twoInputs(t, revB, revA), "master advances a")
	fixtureGit(t, g, "switch", "--quiet", "-c", "stale", fork)
	stale := fixtureCommit(t, g, twoInputs(t, revA, revB), "stale branch advances b")
	g.remote = "file://" + g.dir
	if _, err := runMerge(t, g, master, stale); err != nil {
		t.Fatal(err)
	}
	if err := g.checkPair(t.Context(), fork, stale, func(gitRepo, string, string) error { return nil }); err != nil {
		t.Fatal(err)
	}
	if left := stores(t, tmp); len(left) != 0 {
		t.Fatalf("temporary stores left behind: %v", left)
	}
}

func TestHangingPushRemoteTimesOutWithoutItsDiagnostics(t *testing.T) {
	tmp := t.TempDir()
	t.Setenv("TMPDIR", tmp)
	limit := historyFetchTimeout
	historyFetchTimeout = time.Second
	defer func() { historyFetchTimeout = limit }()
	g := fixtureRepo(t)
	candidate := fixtureCommit(t, g, oneInput(t, "project", revA), "candidate")
	for _, tc := range []struct{ name, remote, want string }{
		{"hanging", hangingRemote(t), "timed out after 1s"},
		// A fake password, so that the test can prove it is never printed.
		{"unreachable", "http://fixture:hunter2-secret@127.0.0.1:1/repository.git", "from the push remote: failed"}, // gitleaks:allow
	} {
		t.Run(tc.name, func(t *testing.T) {
			g.remote = tc.remote
			start := time.Now()
			// The base is a commit the clone does not have.
			err := g.checkPair(t.Context(), revB, candidate, func(gitRepo, string, string) error { return nil })
			if err == nil || !strings.HasSuffix(err.Error(), tc.want) || strings.Contains(err.Error(), "hunter2") {
				t.Fatalf("got %v, want an error ending in %q without the URL", err, tc.want)
			}
			if elapsed := time.Since(start); elapsed > 10*time.Second {
				t.Fatalf("a hanging push remote held the check for %s", elapsed)
			}
		})
	}
}

// The --merge flag selects the merge check: a stale branch that advances
// another input passes, while the same tip compared directly does not.
func TestMergeFlag(t *testing.T) {
	g := fixtureRepo(t)
	fork := fixtureCommit(t, g, twoInputs(t, revA, revA), "fork")
	master := fixtureCommit(t, g, twoInputs(t, revB, revA), "master advances a")
	fixtureGit(t, g, "switch", "--quiet", "-c", "stale", fork)
	stale := fixtureCommit(t, g, twoInputs(t, revA, revB), "stale branch advances b")
	t.Chdir(g.dir)
	for _, tc := range []struct {
		args []string
		want int
	}{
		{[]string{"--merge", master, stale}, 0},
		{[]string{master, stale}, 1},
		{[]string{"--merge", master}, 2},
	} {
		var stderr bytes.Buffer
		if got := realMain(tc.args, byRevision, io.Discard, &stderr); got != tc.want {
			t.Errorf("flake-ancestry %v: exit %d, want %d\n%s", tc.args, got, tc.want, &stderr)
		}
	}
}

// A check interrupted during a fetch removes its temporary store. The push
// URL, password included, is never written to the store's files.
func TestTerminatedCheckRemovesItsStore(t *testing.T) {
	if args := os.Getenv("FLAKE_ANCESTRY_TEST_MAIN"); args != "" {
		var argv []string
		if err := json.Unmarshal([]byte(args), &argv); err != nil {
			t.Fatal(err)
		}
		os.Exit(realMain(argv, byRevision, os.Stdout, os.Stderr))
	}
	tmp := t.TempDir()
	g := fixtureRepo(t)
	candidate := fixtureCommit(t, g, oneInput(t, "project", revA), "candidate")
	remote := hangingRemote(t)
	argv, _ := json.Marshal([]string{"--remote", remote, revB, candidate})
	cmd := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^TestTerminatedCheckRemovesItsStore$")
	cmd.Dir = g.dir
	cmd.Env = append(g.env, "TMPDIR="+tmp, "FLAKE_ANCESTRY_TEST_MAIN="+string(argv))
	var output bytes.Buffer
	cmd.Stdout, cmd.Stderr = &output, &output
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(10 * time.Second)
	var store []string
	for len(store) == 0 {
		if time.Now().After(deadline) {
			cmd.Process.Kill()
			t.Fatalf("the check never created its store:\n%s", &output)
		}
		time.Sleep(20 * time.Millisecond)
		// Wait until the store is configured: the fetch is under way.
		if found := stores(t, tmp); len(found) != 0 {
			if _, err := os.Stat(filepath.Join(found[0], "refs", "caller")); err == nil {
				store = found
			}
		}
	}
	time.Sleep(200 * time.Millisecond)
	filepath.WalkDir(store[0], func(path string, entry os.DirEntry, err error) error {
		if err == nil && !entry.IsDir() {
			if content, err := os.ReadFile(path); err == nil && bytes.Contains(content, []byte("hunter2")) {
				t.Errorf("%s holds the push URL's password", path)
			}
		}
		return nil
	})
	if err := cmd.Process.Signal(syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	err := cmd.Wait()
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.ExitCode() != 1 {
		t.Fatalf("terminated check: %v\n%s", err, &output)
	}
	if left := stores(t, tmp); len(left) != 0 || strings.Contains(output.String(), "hunter2") {
		t.Fatalf("terminated check left %v or printed the URL:\n%s", left, &output)
	}
}
