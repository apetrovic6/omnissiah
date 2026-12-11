package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"math/big"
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

		// The child that reports its fd table and signal dispositions must NOT be a Go program:
		// the Go runtime installs its own SIGPIPE handler at startup, masking the inherited
		// disposition, so a Go helper reads SigIgn=0 even when the parent used signal.Ignore
		// (Fable N2, HOM-62 round 2). This POSIX sh helper is launched exactly like a real
		// slotctl child (same argv shape, hold-fd on fd 3) and reports what /proc says.
		inspectBin := filepath.Join(root, "inspect-slotctl")
		inspectScript := `#!/bin/sh
slot=""
verb=""
prev=""
for arg in "$@"; do
	if [ -n "$prev" ]; then
		if [ "$prev" = "--slot" ]; then
			slot="$arg"
		fi
		prev=""
		continue
	fi
	case "$arg" in
	--slot | --hold-fd) prev="$arg"; continue ;;
	*) verb="$arg"; break ;;	esac
done
{
	ls -l /proc/self/fd 2>/dev/null | sed 's/^/FD /'
	printf 'CALL %s %s %s\n' "$verb" \
		"$(grep '^SigIgn:' /proc/self/status)" \
		"$(stat -L -c '%d %i' /proc/self/fd/3 2>/dev/null || echo missing)"
} >> "$DISPATCHER_INSPECT_OUT"
if [ "$verb" = "observe" ]; then
	printf '{"vm":[true,"success"],"support":[["microvm-tap-interfaces@%s.service",true],["microvm-macvtap-interfaces@%s.service",true],["microvm-pci-devices@%s.service",true],["microvm-virtiofsd@%s.service",true],["microvm-set-booted@%s.service",true]],"again":[true,"success"],"run":null}' \
		"$slot" "$slot" "$slot" "$slot" "$slot"
fi
exit 0
`
		if err := os.WriteFile(inspectBin, []byte(inspectScript), 0o700); err != nil {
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

		lockPath := filepath.Join(stateDir, "state.lock")
		if _, err := os.Stat(lockPath); err != nil {
			t.Fatal(err)
		}
		// Same stat invocation the child uses, so dev/ino encodings match on both sides.
		lockStatOut, err := exec.Command("stat", "-L", "-c", "%d %i", lockPath).Output()
		if err != nil {
			t.Fatalf("stat %s: %v", lockPath, err)
		}
		wantDevIno := strings.TrimSpace(string(lockStatOut))

		rawLines, err := os.ReadFile(inspectOut)
		if err != nil {
			t.Fatal(err)
		}
		var calls int
		var callFDs []int
		for _, line := range strings.Split(string(rawLines), "\n") {
			line = strings.TrimSpace(line)
			if line == "" {
				continue
			}
			if strings.HasPrefix(line, "FD ") {
				fields := strings.Fields(line)
				arrow := slices.Index(fields, "->")
				if arrow < 1 {
					continue // "total 0" or other header noise
				}
				fd, err := strconv.Atoi(fields[arrow-1])
				if err != nil || fd <= 2 {
					continue
				}
				target := strings.Join(fields[arrow+1:], " ")
				if strings.HasPrefix(target, "/proc/") {
					continue // ls's own directory fd, not an inherited one
				}
				callFDs = append(callFDs, fd)
				continue
			}
			if !strings.HasPrefix(line, "CALL ") {
				continue
			}
			calls++
			fields := strings.Fields(line)
			if len(fields) < 4 {
				t.Fatalf("call %d malformed record %q", calls, line)
			}
			// Only FD 3 (--hold-fd state.lock) may be inherited; rExtra must have been swept FD_CLOEXEC!
			if !slices.Equal(callFDs, []int{3}) {
				t.Fatalf("call %d inherited unexpected FDs %v (record=%q)", calls, callFDs, line)
			}
			callFDs = nil
			fd3DevIno := "missing"
			if len(fields) == 6 {
				fd3DevIno = fields[4] + " " + fields[5]
			}
			if fd3DevIno != wantDevIno {
				t.Fatalf("call %d FD 3 (%s) != state.lock (%s)", calls, fd3DevIno, wantDevIno)
			}
			mask, err := strconv.ParseUint(fields[3], 16, 64)
			if err != nil {
				t.Fatalf("call %d invalid SigIgn %q: %v", calls, fields[3], err)
			}
			sigpipeBit := uint64(1) << (uint(syscall.SIGPIPE) - 1)
			if mask&sigpipeBit != 0 {
				t.Fatalf("call %d child inherited SIGPIPE ignored (SigIgn=%s)", calls, fields[3])
			}
		}
		if calls == 0 {
			t.Fatal("expected at least one slotctl invocation")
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

	// Supply the test server's certificate the way production would see a system CA:
	// SSL_CERT_FILE pointing at its PEM, set before any TLS dial of this process (Go loads and
	// caches the system root pool exactly once, so it must be in place before the first one).
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw})
	caFile := filepath.Join(dir, "server-ca.pem")
	if err := os.WriteFile(caFile, certPEM, 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("SSL_CERT_FILE", caFile)

	// 1. The production client still rejects a TLS server whose certificate is not in the system
	// CA file (TLS verification stays enabled). Fresh self-signed certificate, distinct from the
	// httptest one that SSL_CERT_FILE now trusts.
	untrustedKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	untrustedTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(424242),
		Subject:               pkix.Name{Organization: []string{"Untrusted Test Server"}},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	untrustedDER, err := x509.CreateCertificate(rand.Reader, untrustedTmpl, untrustedTmpl, &untrustedKey.PublicKey, untrustedKey)
	if err != nil {
		t.Fatal(err)
	}
	untrustedSrv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))
	untrustedSrv.TLS = &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{untrustedDER}, PrivateKey: untrustedKey}}}
	untrustedSrv.StartTLS()
	defer untrustedSrv.Close()

	untrustedAPI := &Forgejo{
		Pool:     pool,
		PatFile:  patFile,
		SlotName: defaultSlot,
		BaseURL:  untrustedSrv.URL,
	}
	if _, err := untrustedAPI.Jobs(testOwnerID); err == nil || !strings.Contains(err.Error(), "Forgejo jobs: connection failed or timed out") {
		t.Fatalf("expected untrusted TLS cert failure, got %v", err)
	}

	// 2. The production client from newDirectHTTPClient used verbatim against the HTTP/2-capable
	// TLS server: must negotiate HTTP/1.1 (not HTTP/2), send fixed User-Agent, send
	// Accept-Encoding: identity (no gzip), and close connections. Either HTTP/1.1 pin removed
	// from newDirectHTTPClient must make this negotiate HTTP/2 and fail (Fable N3).
	prodClient := newDirectHTTPClient()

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
				strconv.FormatInt(testRepoID, 10): map[string]any{"owner": "manjo", "name": testRepoName, "schedules": true, "pullRequests": false},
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
