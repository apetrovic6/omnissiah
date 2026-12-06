package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

type inspectProcRecord struct {
	Argv   []string `json:"argv"`
	FDs    []int    `json:"fds"`
	FD3Dev uint64   `json:"fd3_dev"`
	FD3Ino uint64   `json:"fd3_ino"`
	SigIgn string   `json:"sig_ign"`
}

func runInspectProcHelper() {
	fds := inheritedNonCloexecFDs()
	var fd3Dev, fd3Ino uint64
	var st syscall.Stat_t
	if syscall.Fstat(3, &st) == nil {
		fd3Dev = uint64(st.Dev)
		fd3Ino = st.Ino
	}
	var sigIgn string
	if statusBytes, err := os.ReadFile("/proc/self/status"); err == nil {
		for _, line := range strings.Split(string(statusBytes), "\n") {
			if after, ok := strings.CutPrefix(line, "SigIgn:"); ok {
				sigIgn = strings.TrimSpace(after)
				break
			}
		}
	}
	if outPath := os.Getenv("DISPATCHER_INSPECT_OUT"); outPath != "" {
		rec, _ := json.Marshal(inspectProcRecord{
			Argv:   os.Args[1:],
			FDs:    fds,
			FD3Dev: fd3Dev,
			FD3Ino: fd3Ino,
			SigIgn: sigIgn,
		})
		f, err := os.OpenFile(outPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		if err == nil {
			_, _ = f.Write(append(rec, '\n'))
			_ = f.Close()
		}
	}

	slot := "ryza-eph-1"
	verb := ""
	args := os.Args[1:]
	for i := 0; i < len(args); {
		switch args[i] {
		case "--slot":
			slot = args[i+1]
			i += 2
		case "--hold-fd":
			i += 2
		default:
			verb = args[i]
			i = len(args)
		}
	}
	if verb == "observe" {
		sup := make([][2]any, 0, len(supportUnits))
		for _, kind := range supportUnits {
			sup = append(sup, [2]any{fmt.Sprintf("microvm-%s@%s.service", kind, slot), true})
		}
		obs, _ := json.Marshal(map[string]any{
			"vm":      []any{true, "success"},
			"support": sup,
			"again":   []any{true, "success"},
			"run":     nil,
		})
		_, _ = os.Stdout.Write(obs)
	}
	os.Exit(0)
}

func TestDecodeStrictJSON_SurrogateBoundary_L1(t *testing.T) {
	for _, bad := range []string{
		`"\ud800"`,
		`"\udbff"`,
		`"\udc00"`,
		`"\udfff"`,
		`"\udbff\ud800"`,
		`"\udbffx"`,
	} {
		if _, err := decodeStrictJSON([]byte(bad)); err == nil {
			t.Fatalf("decodeStrictJSON accepted unpaired surrogate %s", bad)
		}
	}

	valMin, err := decodeStrictJSON([]byte(`"\udbff\udc00"`))
	if err != nil || valMin != "\U0010fc00" {
		t.Fatalf("\\udbff\\udc00 got (%q, %v)", valMin, err)
	}
	if handleOK(valMin.(string)) {
		t.Fatal("private-use U+10FC00 must not pass handleOK")
	}

	valMax, err := decodeStrictJSON([]byte(`"\udbff\udfff"`))
	if err != nil || valMax != "\U0010ffff" {
		t.Fatalf("\\udbff\\udfff got (%q, %v)", valMax, err)
	}
	if handleOK(valMax.(string)) {
		t.Fatal("noncharacter U+10FFFF must not pass handleOK")
	}

	valEmoji, err := decodeStrictJSON([]byte(`"\ud83d\ude00"`))
	if err != nil || valEmoji != "\U0001f600" || !handleOK(valEmoji.(string)) {
		t.Fatalf("\\ud83d\\ude00 got (%q, %v)", valEmoji, err)
	}
}

func TestProcessMain_CloexecSweepAndSIGPIPE(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}

	t.Run("cloexec_sweep_and_child_sigpipe_default", func(t *testing.T) {
		root := t.TempDir()
		stateDir := filepath.Join(root, "state")
		claimRoot := filepath.Join(root, "claims")
		pauseFile := filepath.Join(root, "pause")
		if err := os.Mkdir(stateDir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Mkdir(claimRoot, 0o700); err != nil {
			t.Fatal(err)
		}
		// Pause so Tick() inspects local state without needing a live HTTPS Forgejo.
		if err := os.WriteFile(pauseFile, nil, 0o600); err != nil {
			t.Fatal(err)
		}
		poolsPath := filepath.Join(root, "pools.json")
		poolsRaw, _ := json.Marshal(map[string]any{"ugalabugala": pilotPoolMap(nil)})
		_ = os.WriteFile(poolsPath, poolsRaw, 0o600)

		claimsMapPath := filepath.Join(root, "claim-states.json")
		claimsRaw, _ := json.Marshal(map[string]string{"ryza-eph-1": stateDir})
		_ = os.WriteFile(claimsMapPath, claimsRaw, 0o600)

		inspectBin := filepath.Join(root, "inspect-slotctl")
		if err := os.Symlink(exe, inspectBin); err != nil {
			t.Fatal(err)
		}
		inspectOut := filepath.Join(root, "inspect.jsonl")

		// Pass an extra inherited descriptor via ExtraFiles (FD 3 with FD_CLOEXEC clear on entry).
		rExtra, wExtra, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		defer rExtra.Close()
		defer wExtra.Close()

		cmd := exec.Command(
			exe,
			"--slot", "ryza-eph-1",
			"--machine", "ryza",
			"--slotctl", inspectBin,
			"--pools", poolsPath,
			"--state-dir", stateDir,
			"--pause-file", pauseFile,
			"--host-pause-file", filepath.Join(root, "host-pause"),
			"--claim-states", claimsMapPath,
			"--vm-deadline", "11820",
			"--untrusted-limit", "5400",
		)
		// Two stray descriptors (fd 3 and 4): slotctl's hold-fd duplicate lands on fd 3 and would
		// hide a single leaked fd 3, so fd 4 is what proves the sweep ran (Fable N1, HOM-62 round 2).
		cmd.ExtraFiles = []*os.File{rExtra, wExtra}
		cmd.Env = append(
			os.Environ(),
			"DISPATCHER_PROCESS_MAIN_TEST=1",
			"DISPATCHER_TEST_CLAIM_ROOT="+claimRoot,
			"DISPATCHER_TEST_MAX_TICKS=1",
			"DISPATCHER_INSPECT_OUT="+inspectOut,
		)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("dispatcher subprocess failed: %v\noutput: %s", err, string(out))
		}

		var lockStat syscall.Stat_t
		if err := syscall.Stat(filepath.Join(stateDir, "state.lock"), &lockStat); err != nil {
			t.Fatal(err)
		}

		rawLines, err := os.ReadFile(inspectOut)
		if err != nil {
			t.Fatal(err)
		}
		lines := strings.Split(strings.TrimSpace(string(rawLines)), "\n")
		if len(lines) == 0 || lines[0] == "" {
			t.Fatal("expected at least one slotctl invocation")
		}
		for i, line := range lines {
			var rec inspectProcRecord
			if err := json.Unmarshal([]byte(line), &rec); err != nil {
				t.Fatal(err)
			}
			// Only FD 3 (--hold-fd state.lock) may be inherited; rExtra must have been swept FD_CLOEXEC!
			if !slices.Equal(rec.FDs, []int{3}) {
				t.Fatalf("call %d inherited unexpected FDs %v (argv=%v)", i, rec.FDs, rec.Argv)
			}
			if rec.FD3Dev != uint64(lockStat.Dev) || rec.FD3Ino != lockStat.Ino {
				t.Fatalf("call %d FD 3 (dev=%d, ino=%d) != state.lock (dev=%d, ino=%d)", i, rec.FD3Dev, rec.FD3Ino, lockStat.Dev, lockStat.Ino)
			}
			mask, err := strconv.ParseUint(rec.SigIgn, 16, 64)
			if err != nil {
				t.Fatalf("call %d invalid SigIgn %q: %v", i, rec.SigIgn, err)
			}
			sigpipeBit := uint64(1) << (uint(syscall.SIGPIPE) - 1)
			if mask&sigpipeBit != 0 {
				t.Fatalf("call %d child inherited SIGPIPE ignored (SigIgn=%s)", i, rec.SigIgn)
			}
		}
	})

	t.Run("broken_stderr_pipe_exits_cleanly_not_sigpipe", func(t *testing.T) {
		root := t.TempDir()
		rPipe, wPipe, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		_ = rPipe.Close() // Close read end immediately so writes hit EPIPE/SIGPIPE.

		cmd := exec.Command(
			exe,
			"--slot", "ryza-eph-1",
			"--machine", "ryza",
			"--slotctl", "/nonexistent/slotctl",
			"--pools", filepath.Join(root, "missing-pools.json"),
			"--state-dir", filepath.Join(root, "state"),
			"--claim-states", filepath.Join(root, "missing-claims.json"),
			"--vm-deadline", "11820",
			"--untrusted-limit", "5400",
		)
		cmd.Stderr = wPipe
		cmd.Env = append(
			os.Environ(),
			"DISPATCHER_PROCESS_MAIN_TEST=1",
			"DISPATCHER_TEST_CLAIM_ROOT="+root,
		)
		runErr := cmd.Run()
		_ = wPipe.Close()

		var exitErr *exec.ExitError
		if !errors.As(runErr, &exitErr) {
			t.Fatalf("expected ExitError(1), got %v", runErr)
		}
		ws := exitErr.Sys().(syscall.WaitStatus)
		if ws.Signaled() {
			t.Fatalf("dispatcher died from signal %v instead of catching SIGPIPE", ws.Signal())
		}
		if exitErr.ExitCode() != 1 {
			t.Fatalf("expected exit status 1, got %d", exitErr.ExitCode())
		}
	})
}

func TestCommandSlot_LocalTimeoutAndWaitDelay(t *testing.T) {
	// Verify configured per-verb timeouts (observe: 80s, scrub: 90s, withdraw: 90s, default: 40s, remote: 120s).
	if slotctlTimeouts["observe"] != 80 || slotctlTimeouts["scrub"] != 90 || slotctlTimeouts["withdraw"] != 90 {
		t.Fatalf("unexpected slotctlTimeouts: %v", slotctlTimeouts)
	}
	id := mustConfigure(defaultSlot, defaultMachine)
	var seenTimeouts []time.Duration
	probeSlot := &CommandSlot{
		Command:  []string{"/test/slotctl"},
		Identity: &id,
		Run: func(_ []string, _ []byte, _ []int, timeout time.Duration) (SlotRunResult, error) {
			seenTimeouts = append(seenTimeouts, timeout)
			return SlotRunResult{ReturnCode: 0}, nil
		},
	}
	_, _ = probeSlot.call("observe", nil, nil)
	_, _ = probeSlot.call("scrub", nil, nil)
	_, _ = probeSlot.call("withdraw", nil, nil)
	_, _ = probeSlot.call("start", nil, nil)
	probeSlot.Remote = true
	_, _ = probeSlot.call("observe", nil, nil)
	wantTimeouts := []time.Duration{80 * time.Second, 90 * time.Second, 90 * time.Second, 40 * time.Second, 120 * time.Second}
	if !slices.Equal(seenTimeouts, wantTimeouts) {
		t.Fatalf("verb timeouts = %v, want %v", seenTimeouts, wantTimeouts)
	}

	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	hangBin := filepath.Join(root, "hang-slotctl")
	if err := os.Symlink(exe, hangBin); err != nil {
		t.Fatal(err)
	}
	grandchildBin := filepath.Join(root, "grandchild-slotctl")
	if err := os.Symlink(exe, grandchildBin); err != nil {
		t.Fatal(err)
	}

	// 1. defaultLocalRun enforces its timeout and kills a hung local slotctl child.
	start := time.Now()
	_, err = defaultLocalRun([]string{hangBin, "--slot", "ryza-eph-1", "observe"}, nil, nil, 150*time.Millisecond)
	elapsed := time.Since(start)
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected DeadlineExceeded, got %v", err)
	}
	if elapsed > 5*time.Second {
		t.Fatalf("local timeout took too long (%v)", elapsed)
	}

	// 2. CommandSlot with Remote=false and Run=nil uses defaultLocalRun and handles a grandchild
	// holding stdout open for 300ms (> old 100ms WaitDelay, < new 3s WaitDelay) without ErrWaitDelay.
	slot := &CommandSlot{
		Command:  []string{grandchildBin},
		Identity: &id,
	}
	obs, err := slot.Observe()
	if err != nil || !obs.VMIdle {
		t.Fatalf("Observe with 300ms pipe-holding grandchild failed: obs=%+v err=%v", obs, err)
	}
}

func TestForgejo_HTTPSWireProtocolAndLimits_L4(t *testing.T) {
	var (
		gotProto     atomic.Value
		gotUA        atomic.Value
		gotEncoding  atomic.Value
		gotConnClose atomic.Bool
		mode         atomic.Int32 // 0 = normal, 1 = oversized, 2 = stall
	)

	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotProto.Store(r.Proto)
		gotUA.Store(r.Header.Get("User-Agent"))
		gotEncoding.Store(r.Header.Get("Accept-Encoding"))
		gotConnClose.Store(r.Close)

		switch mode.Load() {
		case 1:
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`"` + strings.Repeat("a", maxResponse) + `"`))
		case 2:
			<-r.Context().Done()
		default:
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`[]`))
		}
	}))
	srv.EnableHTTP2 = true
	srv.StartTLS()
	defer srv.Close()

	dir := t.TempDir()
	patFile := filepath.Join(dir, "pat")
	_ = os.WriteFile(patFile, []byte(testPAT+"\n"), 0o600)
	pool := mustPool(t, "ugalabugala", pilotPoolMap(nil))

	// 1. Default system-CA client rejects the untrusted self-signed TLS server (TLS verification stays enabled).
	untrustedAPI := &Forgejo{
		Pool:     pool,
		PatFile:  patFile,
		SlotName: defaultSlot,
		BaseURL:  srv.URL,
	}
	if _, err := untrustedAPI.Jobs(testOwnerID); err == nil || !strings.Contains(err.Error(), "Forgejo jobs: connection failed or timed out") {
		t.Fatalf("expected untrusted TLS cert failure, got %v", err)
	}

	// 2. Same production transport settings with test server RootCA added: must negotiate HTTP/1.1 (not HTTP/2),
	// send fixed User-Agent, send Accept-Encoding: identity (no gzip), and close connections.
	prodClient := newDirectHTTPClient()
	tr := prodClient.Transport.(*http.Transport).Clone()
	roots := x509.NewCertPool()
	roots.AddCert(srv.Certificate())
	tr.TLSClientConfig = &tls.Config{RootCAs: roots}
	// Preserve exact TLSNextProto non-nil empty map from newDirectHTTPClient (Clone sets nil if empty in some Go versions).
	tr.TLSNextProto = make(map[string]func(string, *tls.Conn) http.RoundTripper)
	prodClient.Transport = tr

	api := &Forgejo{
		Pool:           pool,
		PatFile:        patFile,
		SlotName:       defaultSlot,
		BaseURL:        srv.URL,
		Client:         prodClient,
		RequestTimeout: 0.2,
	}

	jobs, err := api.Jobs(testOwnerID)
	if err != nil || len(jobs) != 0 {
		t.Fatalf("HTTPS Jobs failed: jobs=%v err=%v", jobs, err)
	}
	if gotProto.Load() != "HTTP/1.1" {
		t.Fatalf("expected HTTP/1.1 over TLS, got %v", gotProto.Load())
	}
	if gotUA.Load() != "forgejo-dispatcher/"+dispatcherVersion {
		t.Fatalf("expected User-Agent forgejo-dispatcher/%s, got %v", dispatcherVersion, gotUA.Load())
	}
	if gotEncoding.Load() != "identity" {
		t.Fatalf("expected Accept-Encoding identity, got %v", gotEncoding.Load())
	}
	if !gotConnClose.Load() {
		t.Fatal("expected DisableKeepAlives Connection: close")
	}

	// 3. Oversized body (> maxResponse) fails closed.
	mode.Store(1)
	if _, err := api.Jobs(testOwnerID); err == nil || !strings.Contains(err.Error(), "Forgejo jobs: oversized response") {
		t.Fatalf("expected oversized response error, got %v", err)
	}

	// 4. Stalled server handler is aborted by client context timeout without server closing socket.
	mode.Store(2)
	t0 := time.Now()
	if _, err := api.Jobs(testOwnerID); err == nil || !strings.Contains(err.Error(), "Forgejo jobs: connection failed or timed out") {
		t.Fatalf("expected client timeout error, got %v", err)
	}
	if time.Since(t0) > 3*time.Second {
		t.Fatalf("client timeout took too long: %v", time.Since(t0))
	}
}

func TestInheritedGaps_ReviewRound2(t *testing.T) {
	// 1. --trusted-jobs on, --trusted-egress off: delivers credentials, never calls slotctl egress.
	t.Run("trusted_jobs_on_trusted_egress_off_never_opens_egress", func(t *testing.T) {
		th := newTrustHarness(t, trustBuildOpts{Egress: false})
		th.boot()
		th.pickUp(71, poll)
		assertDeliveredStandard(t, th)
		if th.dispatcher.Queues[0].Store.Data.Active == nil || th.dispatcher.Queues[0].Store.Data.Active.Trusted == nil {
			t.Fatalf("expected trusted proof persisted, got %+v", th.dispatcher.Queues[0].Store.Data.Active)
		}
		for _, proc := range th.slotctls {
			for _, argv := range proc.Calls {
				if slices.Contains(argv, "egress") {
					t.Fatalf("unexpected slotctl egress call with --trusted-egress off: %v", argv)
				}
			}
		}
	})

	// 2. Delivery guards when untrusted limit expires during resolution or VM becomes idle before deliver.
	t.Run("delivery_guards_on_untrusted_limit_and_idle_vm", func(t *testing.T) {
		// 2a. VM becomes idle right before final Observe() in settleTrust (queue.go:903).
		thIdle := newTrustHarness(t, trustBuildOpts{})
		thIdle.boot()
		thIdle.forge.Jobs = []map[string]any{makeJob(0, "", map[string]any{"status": "running", "task_id": int64(71)})}
		// Keep VM active for Queue.Tick's initial Observe(), then mark inactive for settleTrust's pre-Deliver Observe().
		showCalls := 0
		thIdle.system.OnShow = func(unit string) {
			if unit == thIdle.id.VM {
				showCalls++
				if showCalls >= 3 {
					thIdle.system.Set("", unitStateOpts{Active: "inactive"})
				}
			}
		}
		thIdle.tick(poll)
		assertDeliveredEmpty(t, thIdle)

		// 2b. Clock crosses untrustedLimit right before pre-Deliver Observe() check (queue.go:906).
		thLateDeliver := newTrustHarness(t, trustBuildOpts{})
		thLateDeliver.boot()
		thLateDeliver.forge.Jobs = []map[string]any{makeJob(0, "", map[string]any{"status": "running", "task_id": int64(71)})}
		obsCount := 0
		thLateDeliver.system.OnShow = func(unit string) {
			if unit == thLateDeliver.id.VM {
				obsCount++
				if obsCount == 3 {
					thLateDeliver.clock.Now += testUntrustedLimit + 1
				}
			}
		}
		thLateDeliver.tick(poll)
		assertDeliveredEmpty(t, thLateDeliver)
	})

	// 3. "run changed since delivery" on restart revalidation stops the VM (queue.go:828).
	t.Run("run_changed_since_delivery_stops_vm", func(t *testing.T) {
		th := newTrustHarness(t, trustBuildOpts{})
		th.boot()
		th.pickUp(71, poll)
		assertDeliveredStandard(t, th)

		th.clock.Now += testUntrustedLimit + 60
		th.restart()
		if err := th.dispatcher.Withdraw(); err != nil {
			t.Fatal(err)
		}
		// Change run["id"] while keeping index_in_repo, commit_sha, and workflow_id valid.
		th.forge.Runs = []map[string]any{makeRun(0, map[string]any{"id": int64(9999)})}
		th.tick(poll)
		assertDeliveredEmpty(t, th)
		if !strings.Contains(th.logs.String(), "untrusted: run #7 (run changed since delivery); CI upload credentials withheld") {
			t.Fatalf("expected run changed since delivery log, got %s", th.logs.String())
		}
		if len(th.system.Mutations("stop")) != 1 {
			t.Fatal("expected VM stop after failed revalidation")
		}
	})

	// 4. User pool schedule where repository owner is outside trust.users (queue.go:1068).
	t.Run("user_pool_owner_outside_trust_users", func(t *testing.T) {
		pm := pilotPoolMap(nil)
		pm["trust"] = map[string]any{
			"repos": map[string]any{
				strconv.FormatInt(testRepoID, 10): map[string]any{"owner": "manjo", "name": testRepoName, "schedules": true},
			},
			"users": []any{"hermes"},
		}
		p := mustPool(t, "ugalabugala", pm)
		th := newTrustHarness(t, trustBuildOpts{Pool: p})
		th.forge.Users["hermes"] = map[string]any{"id": testHermesID, "login": "hermes"}
		th.forge.Protections = []map[string]any{
			makeProtection("master", map[string]any{
				"push_whitelist_usernames":  []string{"hermes"},
				"merge_whitelist_usernames": []string{"hermes"},
			}),
		}
		th.forge.Runs = []map[string]any{makeRun(0, map[string]any{
			"event":         "schedule",
			"trigger_event": "schedule",
			"ScheduleID":    int64(5),
			"trigger_user":  map[string]any{"id": int64(-2), "login": "forgejo-actions"},
		})}
		th.boot()
		th.pickUp(71, poll)
		assertDeliveredEmpty(t, th)
		if !strings.Contains(th.logs.String(), "untrusted: run #7 (repository owner is outside trust.users)") {
			t.Fatalf("expected repository owner outside trust.users, got %s", th.logs.String())
		}
	})

	// 5. PAT account ID differs from pinned trust user once pins are ready (queue.go:1030).
	t.Run("pat_account_mismatch_against_pinned_user", func(t *testing.T) {
		p := mustPool(t, "monolith-softworks", orgPoolMap(nil))
		th := newTrustHarness(t, trustBuildOpts{Pool: p, ForgeOpts: fakeForgeOpts{Scope: testOrg, RepoName: "inanna"}})
		// First tick pins manjo -> testOwnerID (42).
		th.tick(0)
		// Now PAT /api/v1/user answers a different account ID for login "manjo".
		th.forge.Identity = map[string]any{"login": "manjo", "id": int64(999)}
		waiting := makeJob(0, "", map[string]any{"owner_id": testOrgID})
		th.forge.Jobs = []map[string]any{waiting}
		th.tick(poll)
		th.system.Set("", unitStateOpts{Active: "active"})
		th.forge.Jobs = []map[string]any{mergeMap(waiting, map[string]any{"status": "running", "task_id": int64(71)})}
		th.tick(poll)
		assertDeliveredEmpty(t, th)
		if !strings.Contains(th.logs.String(), "PAT account ID differs from the pinned trust user; reconcile the account") {
			t.Fatalf("expected PAT pin mismatch log, got %s", th.logs.String())
		}
	})

	// 6. Org repository with an empty team list fails closed (forgejo.go:652).
	t.Run("org_repo_empty_teams_fails_closed", func(t *testing.T) {
		p := mustPool(t, "monolith-softworks", orgPoolMap(nil))
		th := newTrustHarness(t, trustBuildOpts{Pool: p, ForgeOpts: fakeForgeOpts{Scope: testOrg, RepoName: "inanna"}})
		th.forge.Teams = []map[string]any{}
		repoObj := map[string]any{"id": testRepoID, "name": "inanna", "default_branch": "master", "owner": map[string]any{"id": testOrgID, "login": testOrg}}
		th.forge.Runs = []map[string]any{makeRun(0, map[string]any{"repository": repoObj})}
		waiting := makeJob(0, "", map[string]any{"owner_id": testOrgID})
		th.forge.Jobs = []map[string]any{waiting}
		th.tick(0)
		th.system.Set("", unitStateOpts{Active: "active"})
		th.forge.Jobs = []map[string]any{mergeMap(waiting, map[string]any{"status": "running", "task_id": int64(71)})}
		th.tick(poll)
		assertDeliveredEmpty(t, th)
		if !strings.Contains(th.logs.String(), "Forgejo repository teams: missing organization teams") {
			t.Fatalf("expected missing organization teams error, got %s", th.logs.String())
		}
	})

	// 7. Peer slot's refusals block handle (state.go:687), claim-states self-mismatch refused (dispatcher.go:915),
	// and schedule trigger_event with non-push/schedule event refused (forgejo.go:956).
	t.Run("peer_refusals_claim_states_and_schedule_event", func(t *testing.T) {
		h := newDispHarness(t)
		peerDir := h.stateDirs["ryza-eph-2"]
		_ = os.MkdirAll(peerDir, 0o700)
		peerState, _ := json.Marshal(map[string]any{
			"version":   2,
			"slot":      "ryza-eph-2",
			"owner_id":  testOwnerID,
			"active":    nil,
			"ambiguous": map[string]any{},
			"retired":   []string{},
			"refusals": map[string]any{
				"peer-refused-handle": map[string]any{"first_at": 100.0, "count": 1},
			},
			"unpicked": map[string]any{},
		})
		_ = os.WriteFile(filepath.Join(peerDir, "state.json"), peerState, 0o600)
		h.forge.Jobs = []map[string]any{
			makeJob(1, "peer-refused-handle", nil),
			makeJob(2, "second-clean-handle", nil),
		}
		h.tick(0)
		if h.state().Active == nil || h.state().Active.Handle != "second-clean-handle" {
			t.Fatalf("expected peer refusal to defer peer-refused-handle and claim second-clean-handle, got %+v", h.state().Active)
		}

		// loadClaimStates must reject a map whose entry for this slot points to a different directory.
		csPath := filepath.Join(h.root, "bad-self-claims.json")
		csRaw, _ := json.Marshal(map[string]string{"ryza-eph-1": filepath.Join(h.root, "wrong-dir")})
		_ = os.WriteFile(csPath, csRaw, 0o600)
		if _, err := loadClaimStates(csPath, h.stateDir, "ryza-eph-1"); err == nil {
			t.Fatal("expected loadClaimStates error when own slot maps to wrong directory")
		}

		// Schedule trigger_event with event="pull_request" must be refused.
		reason := trustedRun(
			makeRun(0, map[string]any{
				"event":         "pull_request",
				"trigger_event": "schedule",
				"ScheduleID":    int64(5),
				"trigger_user":  map[string]any{"id": int64(-2), "login": "forgejo-actions"},
			}),
			testRepoID,
			testOwnerID,
			mustPool(t, "ugalabugala", pilotPoolMap(nil)),
			map[string]int64{"manjo": testOwnerID},
		)
		if reason != "event is not push, schedule or workflow_dispatch" {
			t.Fatalf("unexpected reason for mismatched schedule event: %q", reason)
		}
	})
}
