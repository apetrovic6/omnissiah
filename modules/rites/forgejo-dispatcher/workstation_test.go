package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func newTrustedOnlyHarness(t *testing.T, opts trustBuildOpts) *trustHarness {
	t.Helper()
	th := newTrustHarness(t, opts)
	th.dispatcher.LocalQueue.TrustedOnly = true
	return th
}

func TestWorkstationFlags_CLIAndQueueValidation(t *testing.T) {
	resetPilotSlot(t)

	// --trusted-only requires --trusted-jobs.
	if _, err := parseArguments(append(makeCLIArgs(nil), "--trusted-only")); err == nil {
		t.Fatal("expected --trusted-only without --trusted-jobs to be rejected")
	}

	args, err := parseArguments(append(makeCLIArgs(nil), "--trusted-jobs", "--trusted-egress", "--trusted-only", "--allow-offline"))
	if err != nil {
		t.Fatalf("parseArguments failed: %v", err)
	}
	if !args.TrustedJobs || !args.TrustedEgress || !args.TrustedOnly || !args.AllowOffline {
		t.Fatalf("unexpected parsed flags: %+v", args)
	}

	// Queue rejects TrustedOnly without Trust.
	h := newDispHarness(t)
	st, err := loadStore(h.stateDir, h.pool.StateFile, h.id.Slot)
	if err != nil {
		t.Fatal(err)
	}
	_, err = newQueue(
		&Forgejo{Pool: h.pool, PatFile: h.patFile, SlotName: h.id.Slot, BaseURL: h.forge.URL()},
		h.dispatcher.LocalQueue.Slot,
		st,
		newClaims(h.root, h.stateDirs, h.pool, h.id.Slot),
		QueueOptions{
			VMDeadline:     stdDeadline,
			UntrustedLimit: testUntrustedLimit,
			TrustedOnly:    true,
		},
	)
	var stateErr *StateError
	if !errors.As(err, &stateErr) {
		t.Fatalf("expected StateError when TrustedOnly without Trust, got %v", err)
	}
}

// Forgejo v15 omits run_id (RunID == 0): a trusted-only slot must fail closed, make zero run
// lookups, reserve no claim, boot no VM, deduplicate its log, and claim as soon as v16 supplies run_id.
func TestTrustedOnly_v15MissingRunIDFailsClosed(t *testing.T) {
	th := newTrustedOnlyHarness(t, trustBuildOpts{})
	th.forge.Runs = []map[string]any{makeRun(7, nil)}
	th.forge.Jobs = []map[string]any{makeJob(14, "v15-job", nil)} // no run_id -> 0

	th.tick(0)
	th.tick(poll)
	if st, err := loadStore(th.stateDir, "state.json", th.id.Slot); err != nil || st.Data.Active != nil {
		t.Fatalf("expected no claim on v15 job, active=%+v err=%v", st.Data.Active, err)
	}
	if len(th.system.Mutations("start")) != 0 {
		t.Fatalf("expected zero VM starts on v15 job, got %v", th.system.Mutations("start"))
	}
	if len(probePaths(th.forge)) != 0 {
		t.Fatalf("expected zero RunByID calls when run_id is absent, got %v", probePaths(th.forge))
	}
	if count := strings.Count(th.logs.String(), "waiting job has no run_id (Forgejo < 16); refusing claim"); count != 1 {
		t.Fatalf("expected exactly one missing-run_id log, got %d in:\n%s", count, th.logs.String())
	}

	// Once Forgejo v16 supplies run_id on the waiting job, the slot claims and boots it.
	th.forge.Jobs = []map[string]any{makeJob(14, "v16-job", map[string]any{"run_id": int64(507)})}
	th.tick(poll)
	if got := claimedHandle(t, th.stateDir, th.id); got != "v16-job" {
		t.Fatalf("claimed %q, want v16-job", got)
	}
	if len(th.system.Mutations("start")) != 1 {
		t.Fatalf("expected 1 VM start after v16 run_id appeared, got %d", len(th.system.Mutations("start")))
	}
}

// Untrusted runs (PRs, fork PRs, wrong branch, untrusted user, unallowlisted repo) are never
// claimed or booted; immutable rejections are cached per (job_id, run_id); trusted runs in a
// mixed queue are still claimed and delivered.
func TestTrustedOnly_RejectsUntrustedAndClaimsTrustedInMixedQueue(t *testing.T) {
	th := newTrustedOnlyHarness(t, trustBuildOpts{})
	hermes := map[string]any{"id": testHermesID, "login": "hermes"}
	th.forge.Runs = []map[string]any{
		prRun(1), // 501: same-repo PR
		makeRun(2, map[string]any{"event": "pull_request", "trigger_event": "pull_request", "is_fork_pull_request": true}), // 502: fork PR
		makeRun(3, map[string]any{"prettyref": "feature"}),                                                                 // 503: non-default branch
		makeRun(4, map[string]any{"trigger_user": hermes}),                                                                 // 504: untrusted user push
		makeRun(7, nil), // 507: trusted manjo master push
	}
	untrustedJobs := []map[string]any{
		makeJob(10, "unlisted-repo", map[string]any{"repo_id": testRepoID + 99, "run_id": int64(507)}),
		makeJob(11, "pr-job", map[string]any{"run_id": int64(501)}),
		makeJob(12, "fork-pr-job", map[string]any{"run_id": int64(502)}),
		makeJob(13, "branch-job", map[string]any{"run_id": int64(503)}),
		makeJob(14, "hermes-push", map[string]any{"run_id": int64(504)}),
	}
	th.forge.Jobs = untrustedJobs

	th.tick(0)
	if st, err := loadStore(th.stateDir, "state.json", th.id.Slot); err != nil || st.Data.Active != nil {
		t.Fatalf("expected zero claims for untrusted jobs, active=%+v err=%v", st.Data.Active, err)
	}
	if len(th.system.Mutations("start")) != 0 {
		t.Fatal("expected zero VM starts for untrusted jobs")
	}
	if len(th.forge.Runners) != 0 {
		t.Fatalf("expected zero runner registrations, got %d", len(th.forge.Runners))
	}
	probesAfterFirst := len(probePaths(th.forge))
	if probesAfterFirst != 4 {
		t.Fatalf("expected 4 RunByID probes (unlisted repo skipped), got %d: %v", probesAfterFirst, probePaths(th.forge))
	}

	// Second tick with the same untrusted queue makes zero extra RunByID probes (cached).
	th.tick(poll)
	if got := len(probePaths(th.forge)); got != probesAfterFirst {
		t.Fatalf("expected cached untrusted rejections (still %d probes), got %d", probesAfterFirst, got)
	}

	// Add a trusted master push behind the PRs: only the trusted job is claimed, booted, and delivered.
	trustedJob := makeJob(20, "master-push", map[string]any{"run_id": int64(507)})
	th.forge.Jobs = append(slices.Clone(untrustedJobs), trustedJob)
	th.tick(poll)
	if got := claimedHandle(t, th.stateDir, th.id); got != "master-push" {
		t.Fatalf("claimed %q, want master-push", got)
	}
	th.system.Set("", unitStateOpts{Active: "active"})
	th.forge.Jobs = append(slices.Clone(untrustedJobs), mergeMap(trustedJob, map[string]any{"status": "running", "task_id": int64(71)}))
	th.tick(poll)
	assertDeliveredStandard(t, th)
}

// Live repository policy checks (write deploy key, missing branch protection, API 500) fail closed
// pre-claim and recover without caching a permanent rejection once the repository policy is fixed.
func TestTrustedOnly_LiveRepoPolicyAndAPIErrorsFailClosed(t *testing.T) {
	th := newTrustedOnlyHarness(t, trustBuildOpts{})
	th.forge.Runs = []map[string]any{makeRun(7, nil)}
	th.forge.Jobs = []map[string]any{makeJob(14, "master-push", map[string]any{"run_id": int64(507)})}

	// 1. Transient RunByID 500 -> fail closed, no claim.
	th.forge.ReplyOnce("GET", testRepositoryPath+"/actions/runs/507", 500, nil, nil)
	th.tick(0)
	if st, _ := loadStore(th.stateDir, "state.json", th.id.Slot); st.Data.Active != nil {
		t.Fatal("claimed despite RunByID 500")
	}

	// 2. Write deploy key -> fail closed, no claim, not permanently cached.
	th.forge.Keys = []map[string]any{{"id": int64(1), "read_only": false}}
	th.tick(poll)
	if st, _ := loadStore(th.stateDir, "state.json", th.id.Slot); st.Data.Active != nil {
		t.Fatal("claimed despite write deploy key")
	}
	if !strings.Contains(th.logs.String(), "repository has a write deploy key") {
		t.Fatalf("expected deploy key policy refusal log, got:\n%s", th.logs.String())
	}

	// 3. Remove write deploy key, remove branch protection -> still fails closed.
	th.forge.Keys = nil
	savedProt := th.forge.Protections
	th.forge.Protections = []map[string]any{}
	th.tick(poll)
	if st, _ := loadStore(th.stateDir, "state.json", th.id.Slot); st.Data.Active != nil {
		t.Fatal("claimed despite missing branch protection")
	}

	// 4. Restore branch protection -> next tick immediately claims the same job!
	th.forge.Protections = savedProt
	th.tick(poll)
	if got := claimedHandle(t, th.stateDir, th.id); got != "master-push" {
		t.Fatalf("claimed %q after fixing policy, want master-push", got)
	}
}

// Defense-in-depth: if repo policy breaks between pre-claim and pickup, post-pickup settleTrust
// resolves untrusted and Monitor immediately queues a VM stop on a trusted-only slot.
func TestTrustedOnly_StopsVMImmediatelyIfPostPickupBecomesUntrusted(t *testing.T) {
	th := newTrustedOnlyHarness(t, trustBuildOpts{})
	th.forge.Runs = []map[string]any{makeRun(7, nil)}
	waiting := makeJob(14, "master-push", map[string]any{"run_id": int64(507)})
	th.forge.Jobs = []map[string]any{waiting}

	// Pre-claim passes and boots the VM.
	th.tick(0)
	if got := claimedHandle(t, th.stateDir, th.id); got != "master-push" {
		t.Fatalf("claimed %q, want master-push", got)
	}

	// Before pickup, a write deploy key appears on the repo.
	th.forge.Keys = []map[string]any{{"id": int64(9), "read_only": false}}
	th.system.Set("", unitStateOpts{Active: "active"})
	th.forge.Jobs = []map[string]any{mergeMap(waiting, map[string]any{"status": "running", "task_id": int64(71)})}
	th.tick(poll)

	assertDeliveredEmpty(t, th)
	if len(th.system.Mutations("stop")) != 1 {
		t.Fatalf("expected immediate VM stop on trusted-only untrusted verdict, got %d stops", len(th.system.Mutations("stop")))
	}
	if !strings.Contains(th.logs.String(), "trusted-only slot resolved job as untrusted") {
		t.Fatalf("missing stop reason log:\n%s", th.logs.String())
	}
}

// --allow-offline: startup Withdraw hitting SSH exit 255 does not exit 1, defers Withdraw until
// the host returns, backs off 15->30->60 with once-per-transition logging, claims nothing while
// offline, and runs deferred Withdraw before local()/idle() on recovery.
func TestAllowOffline_DeferredWithdrawBackoffAndRecovery(t *testing.T) {
	resetPilotSlot(t)
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(1, "job-after-wake", nil)}

	online := false
	var verbs []string
	realSlot := h.dispatcher.LocalQueue.Slot
	realRunner := realSlot.Run
	realSlot.Remote = true
	realSlot.Run = func(argv []string, input []byte, passFDs []int, timeout time.Duration) (SlotRunResult, error) {
		if len(argv) < 2 {
			t.Fatalf("remote argv too short: %v", argv)
		}
		fields := strings.Fields(argv[len(argv)-1])
		if len(fields) >= 3 {
			verbs = append(verbs, fields[2])
		}
		if !online {
			return SlotRunResult{ReturnCode: 255}, nil
		}
		localArgv := append(slices.Clone(argv[:len(argv)-1]), fields...)
		return realRunner(localArgv, input, passFDs, timeout)
	}
	h.dispatcher.AllowOffline = true

	// Simulate startup Withdraw() failing with TransportError (SSH exit 255).
	err := h.dispatcher.Withdraw()
	var transportErr *TransportError
	if !errors.As(err, &transportErr) {
		t.Fatalf("expected *TransportError on SSH exit 255, got %v", err)
	}
	// TransportError still unwraps to *SlotError for non-allow-offline callers.
	var slotErr *SlotError
	if !errors.As(err, &slotErr) {
		t.Fatalf("expected *TransportError to unwrap to *SlotError")
	}
	h.dispatcher.deferWithdraw()

	// Subsequent ticks while offline back off 30 -> 60 -> 60 (startup logged once at 15s) and claim nothing.
	waits := []float64{
		h.tick(15),
		h.tick(30),
		h.tick(60),
	}
	wantWaits := []float64{30, 60, 60}
	if !slices.Equal(waits, wantWaits) {
		t.Fatalf("offline backoff waits = %v, want %v", waits, wantWaits)
	}
	if h.state().Active != nil {
		t.Fatalf("offline host claimed a job: %+v", h.state().Active)
	}
	if count := strings.Count(h.logs.String(), "slot host unreachable; treating as offline (no capacity)"); count != 1 {
		t.Fatalf("expected 1 offline transition log, got %d in:\n%s", count, h.logs.String())
	}

	// Host wakes up: deferred Withdraw runs FIRST, then observe/check-space/stage/start claims the job!
	verbs = nil
	online = true
	w := h.tick(60)
	if w != poll {
		t.Fatalf("post-recovery wait = %v, want %v", w, poll)
	}
	if len(verbs) < 2 || verbs[0] != "observe" || verbs[1] != "withdraw" {
		t.Fatalf("expected deferred Withdraw (observe -> withdraw) first on recovery, got verbs=%v", verbs)
	}
	if !strings.Contains(h.logs.String(), "slot host reachable again") {
		t.Fatalf("missing reachable transition log:\n%s", h.logs.String())
	}
	if got := claimedHandle(t, h.stateDir, h.id); got != "job-after-wake" {
		t.Fatalf("claimed %q after wake, want job-after-wake", got)
	}
}

// runMain with --allow-offline stays alive (returns 0 at MaxTicks) when startup Withdraw sees
// SSH exit 255, whereas without --allow-offline it exits 1.
func TestAllowOffline_RunMainStartupDoesNotCrashLoop(t *testing.T) {
	resetPilotSlot(t)
	root := t.TempDir()
	stateDir := filepath.Join(root, "state")
	claimRoot := filepath.Join(root, "claims")
	if err := os.Mkdir(stateDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(claimRoot, 0o700); err != nil {
		t.Fatal(err)
	}
	poolsPath := filepath.Join(root, "pools.json")
	poolsRaw, _ := json.Marshal(map[string]any{"ugalabugala": pilotPoolMap(nil)})
	_ = os.WriteFile(poolsPath, poolsRaw, 0o600)
	claimsPath := filepath.Join(root, "claim-states.json")
	claimsRaw, _ := json.Marshal(map[string]string{"phalanx-eph-1": stateDir})
	_ = os.WriteFile(claimsPath, claimsRaw, 0o600)

	// Fake SSH command that always exits 255 (unreachable host).
	sshFail := filepath.Join(root, "ssh-255")
	if err := os.WriteFile(sshFail, []byte("#!/bin/sh\nexit 255\n"), 0o700); err != nil {
		t.Fatal(err)
	}

	baseArgs := []string{
		"--slot", "phalanx-eph-1",
		"--machine", "phalanx",
		"--ssh-command", sshFail,
		"--pools", poolsPath,
		"--state-dir", stateDir,
		"--pause-file", filepath.Join(root, "pause"),
		"--host-pause-file", filepath.Join(root, "host-pause"),
		"--claim-states", claimsPath,
		"--vm-deadline", "22620",
		"--untrusted-limit", "5400",
	}
	uid := uint32(os.Getuid())

	// Without --allow-offline: exits 1 on startup Withdraw failure.
	var out1, err1 bytes.Buffer
	code := runMain(baseArgs, &out1, &err1, MainOptions{
		ClaimRoot:   claimRoot,
		ExpectedUID: &uid,
		MaxTicks:    2,
		Sleep:       func(float64) {},
	})
	if code != 1 {
		t.Fatalf("without --allow-offline exited %d, want 1; stderr=%s", code, err1.String())
	}

	// With --allow-offline: enters tick loop, sleeps backoff, exits cleanly at MaxTicks.
	var out2, err2 bytes.Buffer
	var slept []float64
	code = runMain(append(slices.Clone(baseArgs), "--allow-offline"), &out2, &err2, MainOptions{
		ClaimRoot:   claimRoot,
		ExpectedUID: &uid,
		MaxTicks:    2,
		Sleep:       func(s float64) { slept = append(slept, s) },
	})
	if code != 0 {
		t.Fatalf("with --allow-offline exited %d, want 0; stderr=%s", code, err2.String())
	}
	if !slices.Equal(slept, []float64{30}) {
		t.Fatalf("expected single 30s sleep between tick 1 and tick 2, got %v", slept)
	}
	if count := strings.Count(err2.String(), "slot host unreachable; treating as offline (no capacity)"); count != 1 {
		t.Fatalf("expected 1 offline log line, got %d in:\n%s", count, err2.String())
	}
}

// Observe JSON parsing and host-side pause: accepts 4-key (legacy) and 5-key ("paused": bool),
// rejects invalid 5th keys, skips new claims when paused without killing a running VM, and resumes cleanly.
func TestObservePaused_ParsingAndClaimGating(t *testing.T) {
	resetPilotSlot(t)
	h := newDispHarness(t)

	// 1. Snapshot JSON validation: invalid 5th key or non-bool paused must fail Observe().
	badPayloads := []string{
		`{"vm":[true,"success"],"support":[["microvm-tap-interfaces@ryza-eph-1.service",true],["microvm-macvtap-interfaces@ryza-eph-1.service",true],["microvm-pci-devices@ryza-eph-1.service",true],["microvm-virtiofsd@ryza-eph-1.service",true],["microvm-set-booted@ryza-eph-1.service",true]],"again":[true,"success"],"run":null,"paused":"yes"}`,
		`{"vm":[true,"success"],"support":[["microvm-tap-interfaces@ryza-eph-1.service",true],["microvm-macvtap-interfaces@ryza-eph-1.service",true],["microvm-pci-devices@ryza-eph-1.service",true],["microvm-virtiofsd@ryza-eph-1.service",true],["microvm-set-booted@ryza-eph-1.service",true]],"again":[true,"success"],"run":null,"extra":true}`,
	}
	for i, raw := range badPayloads {
		stub := &CommandSlot{
			Command:  []string{"/stub"},
			Identity: &h.id,
			Run: func([]string, []byte, []int, time.Duration) (SlotRunResult, error) {
				return SlotRunResult{ReturnCode: 0, Stdout: []byte(raw)}, nil
			},
		}
		if _, err := stub.Observe(); err == nil {
			t.Fatalf("case %d: Observe accepted malformed JSON %s", i, raw)
		}
	}

	// 2. Host pause blocks new claims while idle, logs once on transitions, and resumes cleanly.
	hostPaused := true
	realSlot := h.dispatcher.LocalQueue.Slot
	realRunner := realSlot.Run
	realSlot.Run = func(argv []string, input []byte, passFDs []int, timeout time.Duration) (SlotRunResult, error) {
		res, err := realRunner(argv, input, passFDs, timeout)
		if err == nil && res.ReturnCode == 0 && slices.Contains(argv, "observe") {
			var obj map[string]any
			if jerr := json.Unmarshal(res.Stdout, &obj); jerr == nil {
				obj["paused"] = hostPaused
				if b, merr := json.Marshal(obj); merr == nil {
					res.Stdout = b
				}
			}
		}
		return res, err
	}

	job1 := makeJob(1, "job-1", nil)
	job2 := makeJob(2, "job-2", nil)
	h.forge.Jobs = []map[string]any{job1}

	h.tick(0)
	h.tick(poll)
	if h.state().Active != nil {
		t.Fatalf("host-paused slot claimed a job: %+v", h.state().Active)
	}
	if count := strings.Count(h.logs.String(), "slot host paused; skipping new claims"); count != 1 {
		t.Fatalf("expected 1 paused log line, got %d in:\n%s", count, h.logs.String())
	}

	// Unpause -> claims job-1 and boots VM.
	hostPaused = false
	h.tick(poll)
	if got := claimedHandle(t, h.stateDir, h.id); got != "job-1" {
		t.Fatalf("claimed %q after resume, want job-1", got)
	}
	if !strings.Contains(h.logs.String(), "slot host resumed; accepting new claims") {
		t.Fatalf("missing resumed log:\n%s", h.logs.String())
	}

	// Pause again while job-1 is running: must NOT stop the running VM; finishes cleanly, then refuses job-2.
	hostPaused = true
	h.system.Set("", unitStateOpts{Active: "active"})
	h.forge.Jobs = []map[string]any{mergeMap(job1, map[string]any{"status": "running", "task_id": int64(71)}), job2}
	h.tick(poll)
	if len(h.system.Mutations("stop")) != 0 {
		t.Fatalf("host pause killed a running VM: %v", h.system.Mutations("stop"))
	}

	// Job-1 finishes and VM powers off; host stays paused -> scrubs and cleans up job-1, refuses job-2.
	h.system.SetDefault()
	h.forge.Jobs = []map[string]any{job2}
	h.tick(poll)
	if h.state().Active != nil {
		t.Fatalf("expected job-1 cleaned up and job-2 NOT claimed while paused, active=%+v", h.state().Active)
	}
}

// End-to-end integration test exercising the real forgejo-slotctl binary with pause_file configured.
func TestObservePaused_EndToEndWithRealSlotctl(t *testing.T) {
	resetPilotSlot(t)
	h := newDispHarness(t)
	hostPausePath := filepath.Join(h.root, "slot-host-pause", "paused")
	if err := os.MkdirAll(filepath.Dir(hostPausePath), 0o700); err != nil {
		t.Fatal(err)
	}
	writeSlotctlConfig(t, h.config, h.id.Slot, h.vmDir, h.credentialDir, slotctlConfigOptions{
		MinFreeBytes: 1,
		PauseFile:    hostPausePath,
	})
	h.restart()

	job1 := makeJob(1, "job-e2e-1", nil)
	job2 := makeJob(2, "job-e2e-2", nil)
	h.forge.Jobs = []map[string]any{job1}

	// Create pause file on disk -> real slotctl reports paused=true -> dispatcher skips claim.
	if err := os.WriteFile(hostPausePath, []byte{}, 0o600); err != nil {
		t.Fatal(err)
	}
	h.tick(0)
	if h.state().Active != nil {
		t.Fatalf("claimed job despite real slotctl pause_file: %+v", h.state().Active)
	}

	// Remove pause file -> real slotctl reports paused=false -> dispatcher claims job1.
	if err := os.Remove(hostPausePath); err != nil {
		t.Fatal(err)
	}
	h.tick(poll)
	if got := claimedHandle(t, h.stateDir, h.id); got != "job-e2e-1" {
		t.Fatalf("claimed %q after removing pause_file, want job-e2e-1", got)
	}

	// Recreate pause file while VM is running -> active VM is NOT stopped; after finish, job2 is skipped.
	if err := os.WriteFile(hostPausePath, []byte{}, 0o600); err != nil {
		t.Fatal(err)
	}
	h.system.Set("", unitStateOpts{Active: "active"})
	h.forge.Jobs = []map[string]any{mergeMap(job1, map[string]any{"status": "running", "task_id": int64(71)}), job2}
	h.tick(poll)
	if len(h.system.Mutations("stop")) != 0 {
		t.Fatalf("real slotctl pause_file killed a running VM: %v", h.system.Mutations("stop"))
	}

	h.system.SetDefault()
	h.forge.Jobs = []map[string]any{job2}
	h.tick(poll)
	if h.state().Active != nil {
		t.Fatalf("expected job-e2e-1 cleaned up and job-e2e-2 NOT claimed while paused, active=%+v", h.state().Active)
	}
}
