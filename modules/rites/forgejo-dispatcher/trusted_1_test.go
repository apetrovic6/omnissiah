package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

type trustHarness struct {
	t             *testing.T
	root          string
	stateDir      string
	vmDir         string
	credentialDir string
	trustDir      string
	sources       string
	patFile       string
	pause         string
	pool          *Pool
	forge         *FakeForge
	system        *FakeSystemctl
	config        string
	slotctls      []*SlotctlProcess
	clock         *FakeClock
	logs          *bytes.Buffer
	trusted       bool
	egress        bool
	vmDeadline    int64
	dispatcher    *Dispatcher
	id            SlotIdentity
}

type trustBuildOpts struct {
	Trusted    bool
	HasTrusted bool
	Pool       *Pool
	Egress     bool
	SccacheRO  bool
	ForgeOpts  fakeForgeOpts
}

func newTrustHarness(t *testing.T, opts trustBuildOpts) *trustHarness {
	t.Helper()
	trusted := true
	if opts.HasTrusted {
		trusted = opts.Trusted
	}
	root := t.TempDir()
	id := mustConfigure(defaultSlot, defaultMachine)
	stateDir := filepath.Join(root, "state")
	vmDir := filepath.Join(root, "vm")
	credParent := filepath.Join(root, "credentials")
	credDir := filepath.Join(credParent, id.Slot)
	trustDir := filepath.Join(credParent, id.Slot+"-trust")
	sources := filepath.Join(root, "sources")
	for _, d := range []string{stateDir, vmDir, credParent, sources} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			t.Fatal(err)
		}
		_ = os.Chmod(d, 0o700)
	}
	if err := os.WriteFile(filepath.Join(sources, "trusted-ci-signing-key"), testSigningKey, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(sources, "trusted-ncps-netrc"), testNetrc, 0o600); err != nil {
		t.Fatal(err)
	}
	patFile := filepath.Join(root, "forgejo-pat")
	_ = os.WriteFile(patFile, []byte(testPAT), 0o600)

	pool := opts.Pool
	if pool == nil {
		pool = mustPool(t, "ugalabugala", pilotPoolMap(nil))
	}
	forge := newFakeForge(t, opts.ForgeOpts)
	forge.Tasks = []map[string]any{makeTask(70, 6, nil), makeTask(0, 0, nil)}
	forge.Runs = []map[string]any{makeRun(6, map[string]any{"commit_sha": "old"}), makeRun(0, nil)}

	system := newFakeSystemctl(id)
	config := writeSlotctlConfig(t, filepath.Join(root, "slotctl.json"), id.Slot, vmDir, credDir, slotctlConfigOptions{
		TrustDir:      trustDir,
		Deliver:       trusted,
		TrustedEgress: opts.Egress,
		SccacheRO:     opts.SccacheRO,
	})

	logs := &bytes.Buffer{}
	prevWriter := logWriter
	logWriter = logs
	t.Cleanup(func() {
		logWriter = prevWriter
	})

	th := &trustHarness{
		t:             t,
		root:          root,
		stateDir:      stateDir,
		vmDir:         vmDir,
		credentialDir: credDir,
		trustDir:      trustDir,
		sources:       sources,
		patFile:       patFile,
		pause:         filepath.Join(root, "pause"),
		pool:          pool,
		forge:         forge,
		system:        system,
		config:        config,
		clock:         &FakeClock{},
		logs:          logs,
		trusted:       trusted,
		egress:        opts.Egress,
		vmDeadline:    stdDeadline,
		id:            id,
	}
	th.restart()

	t.Cleanup(func() {
		checkNoLeakedSecrets(t, th.logs.String(), th.system, th.slotctls, th.stateDir, []string{
			testPAT, testToken, testSigningSecret, testNetrcPassword, testSccacheKey, testSccacheROKey,
		})
	})
	return th
}

func (th *trustHarness) restart() {
	th.t.Helper()
	slot, sc := makeCommandSlot(th.t, th.id, th.config, th.system.Run, nil)
	th.slotctls = append(th.slotctls, sc)
	var tr *Trust
	if th.trusted {
		tr = &Trust{Sources: th.sources}
	}
	q := makeTestQueue(
		th.t,
		th.pool,
		th.forge,
		slot,
		map[string]string{th.id.Slot: th.stateDir},
		th.root,
		th.clock,
		th.patFile,
		tr,
		th.vmDeadline,
		th.egress,
	)
	d, err := newDispatcher([]*Queue{q}, DispatcherOptions{
		Monotonic: th.clock.Monotonic,
		Pause:     th.pause,
	})
	if err != nil {
		th.t.Fatal(err)
	}
	th.dispatcher = d
}

func (th *trustHarness) tick(advance float64) float64 {
	th.t.Helper()
	th.clock.Now += advance
	w, err := th.dispatcher.Tick()
	if err != nil {
		th.t.Fatalf("Tick: %v", err)
	}
	return w
}

func (th *trustHarness) boot() {
	th.t.Helper()
	th.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	th.tick(0)
	th.system.Set("", unitStateOpts{Active: "active"})
}

func (th *trustHarness) pickUp(taskID int64, advance float64) float64 {
	th.t.Helper()
	if taskID == 0 {
		taskID = 71
	}
	th.forge.Jobs = []map[string]any{makeJob(0, "", map[string]any{"status": "running", "task_id": taskID})}
	return th.tick(advance)
}

func (th *trustHarness) delivered() (map[string][]byte, bool) {
	th.t.Helper()
	if !fileExists(th.trustDir) {
		return nil, false
	}
	entries, err := os.ReadDir(th.trustDir)
	if err != nil {
		th.t.Fatal(err)
	}
	out := make(map[string][]byte, len(entries))
	for _, e := range entries {
		b, err := os.ReadFile(filepath.Join(th.trustDir, e.Name()))
		if err != nil {
			th.t.Fatal(err)
		}
		out[e.Name()] = b
	}
	return out, true
}

func (th *trustHarness) polls() int {
	return countPath(th.forge.Paths("GET"), testJobsPath)
}

func (th *trustHarness) assertSettledCadence() {
	th.t.Helper()
	th.tick(poll)
	p := th.polls()
	th.tick(poll)
	if th.polls() != p {
		th.t.Fatal("expected settled busy cadence")
	}
}

func (th *trustHarness) lookups() []string {
	var out []string
	for _, p := range th.forge.Paths("GET") {
		if strings.HasPrefix(p, "/api/v1/repos/") {
			out = append(out, p)
		}
	}
	return out
}

func (th *trustHarness) verbs() []string {
	var out []string
	for _, sc := range th.slotctls {
		sc.mu.Lock()
		for _, c := range sc.Calls {
			// argv: BINARY --slot SLOT VERB ...
			out = append(out, c[3])
		}
		sc.mu.Unlock()
	}
	return out
}

func assertDeliveredStandard(t *testing.T, th *trustHarness) {
	t.Helper()
	del, exists := th.delivered()
	if !exists || len(del) != 2 || !bytes.Equal(del["ncps-netrc"], testNetrc) || !bytes.Equal(del["ci-signing-key"], testSigningKey) {
		t.Fatalf("delivered = %v (exists=%v)", del, exists)
	}
}

func assertDeliveredEmpty(t *testing.T, th *trustHarness) {
	t.Helper()
	del, exists := th.delivered()
	if !exists || len(del) != 0 {
		t.Fatalf("expected empty trust_dir, got %v (exists=%v)", del, exists)
	}
}

func TestTrustedJob_boots_untrusted_and_delivers_after_exact_trusted_pickup(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.boot()
	assertDeliveredEmpty(t, th)
	st, _ := os.Stat(th.trustDir)
	if st.Mode().Perm() != 0o700 {
		t.Fatalf("trustDir perm = %v", st.Mode().Perm())
	}
	p := th.polls()
	th.tick(poll)
	if th.polls() != p+1 || len(th.lookups()) != 0 {
		t.Fatal("expected fast poll without repo lookups")
	}
	p = th.polls()
	th.pickUp(71, poll)
	assertDeliveredStandard(t, th)
	entries, _ := os.ReadDir(th.trustDir)
	for _, e := range entries {
		var fst syscall.Stat_t
		_ = syscall.Stat(filepath.Join(th.trustDir, e.Name()), &fst)
		if (fst.Mode&0o7777) != 0o400 || fst.Uid != uint32(os.Getuid()) {
			t.Fatalf("unexpected trust file stat on %s", e.Name())
		}
	}
	wantLookups := []string{
		testRepositoryPath, tasksPath(1), runPath(7), keysPath(1), collaboratorsPath(1), testProtectionsPath, runPath(7),
	}
	if !slices.Equal(th.lookups(), wantLookups) {
		t.Fatalf("lookups = %v, want %v", th.lookups(), wantLookups)
	}
	if th.polls() != p+2 || !strings.Contains(th.logs.String(), "trusted: run #7 (push); delivered CI upload credentials") {
		t.Fatal("pre-delivery recheck or log mismatch")
	}
	th.assertSettledCadence()
	if len(th.lookups()) != 7 || len(th.system.Mutations("stop")) != 0 {
		t.Fatal("unexpected extra lookups or stop")
	}
	th.system.SetDefault()
	th.tick(poll)
	if fileExists(th.trustDir) || fileExists(th.credentialDir) {
		t.Fatal("expected scrubbed")
	}
}

func TestTrustedJob_a_job_taken_by_another_runner_gets_no_delivery_or_egress(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{Egress: true})
	th.boot()
	th.forge.RunnerStatus = "idle"
	th.pickUp(71, poll)
	msg := "target running; this slot's pickup unconfirmed (runner 100 idle); nothing delivered"
	assertDeliveredEmpty(t, th)
	if len(th.lookups()) != 0 || slices.Contains(th.verbs(), "deliver") || slices.Contains(th.verbs(), "egress") ||
		len(th.system.EgressCalls("start")) != 0 || !strings.Contains(th.logs.String(), msg) ||
		strings.Contains(th.logs.String(), "trusted: run") {
		t.Fatal("unconfirmed pickup should deliver nothing")
	}
	for _, status := range []string{"offline", "idle"} {
		th.forge.RunnerStatus = status
		th.tick(poll)
	}
	if strings.Count(th.logs.String(), "pickup unconfirmed") != 1 {
		t.Fatal("expected logged once per run")
	}
	assertDeliveredEmpty(t, th)

	th.forge.mu.Lock()
	savedRunner := th.forge.Runners[100]
	th.forge.deleteRunnerLocked(100)
	th.forge.mu.Unlock()
	th.tick(poll)
	assertDeliveredEmpty(t, th)

	th.forge.mu.Lock()
	th.forge.Runners[100] = savedRunner
	th.forge.RunnerOrder = append(th.forge.RunnerOrder, 100)
	th.forge.RunnerStatus = "active"
	th.forge.mu.Unlock()

	th.tick(poll)
	assertDeliveredStandard(t, th)
	var deVerbs []string
	for _, v := range th.verbs() {
		if v == "deliver" || v == "egress" {
			deVerbs = append(deVerbs, v)
		}
	}
	if !slices.Equal(deVerbs, []string{"deliver", "egress"}) || !strings.Contains(th.logs.String(), "trusted: run #7 (push); delivered CI upload credentials") {
		t.Fatal("expected deliver then egress")
	}
	th.forge.RunnerStatus = "idle"
	th.tick(busyPoll)
	assertDeliveredStandard(t, th)
}

func TestTrustedJob_a_confirmed_pickup_is_not_rechecked_before_a_deferred_delivery(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.boot()
	_ = os.Chmod(th.trustDir, 0o755)
	th.pickUp(71, poll)
	if !strings.Contains(th.logs.String(), "delivery pending: trust directory has unexpected ownership or mode") {
		t.Fatal("expected delivery pending")
	}
	th.forge.RunnerStatus = "idle"
	_ = os.Chmod(th.trustDir, 0o700)
	th.tick(poll)
	assertDeliveredStandard(t, th)
	if countPath(th.forge.Paths("GET"), testRunnersPath+"/100") != 1 {
		t.Fatal("expected runner status checked only once")
	}
}

func TestTrustedJob_an_unconfirmed_pickup_gives_up_untrusted_at_the_trust_deadline(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.boot()
	th.forge.RunnerStatus = "idle"
	th.pickUp(71, poll)
	th.tick(trustDeadline)
	if !strings.Contains(th.logs.String(), "untrusted: trust lookup gave up after 10 min (trust lookup deadline reached)") {
		t.Fatalf("logs = %s", th.logs.String())
	}
	th.forge.RunnerStatus = "active"
	th.tick(poll)
	assertDeliveredEmpty(t, th)
	if len(th.lookups()) != 0 {
		t.Fatal("expected 0 lookups")
	}
}

func TestTrustedJob_a_mismatched_runner_status_row_is_not_a_pickup(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.boot()
	th.forge.mu.Lock()
	th.forge.Runners[100]["uuid"] = uuidFor(999)
	th.forge.mu.Unlock()
	th.pickUp(71, poll)
	assertDeliveredEmpty(t, th)
	if !strings.Contains(th.logs.String(), "trust lookup pending: Forgejo runner status: invalid or mismatched runner") {
		t.Fatal("expected mismatched runner log")
	}
}

func TestTrustedJob_sccache_delivery_is_late_trusted_and_pool_opt_in(t *testing.T) {
	for _, tc := range []struct {
		optedIn bool
		fork    bool
	}{{true, false}, {true, true}, {false, false}} {
		t.Run(fmt.Sprintf("opt_%v_fork_%v", tc.optedIn, tc.fork), func(t *testing.T) {
			p := mustPool(t, "ugalabugala", pilotPoolMap(map[string]any{"sccache": tc.optedIn}))
			th := newTrustHarness(t, trustBuildOpts{Pool: p, Egress: true})
			_ = os.WriteFile(filepath.Join(th.sources, "sccache-credentials"), testSccacheCreds, 0o400)
			th.forge.Runs[len(th.forge.Runs)-1]["is_fork_pull_request"] = tc.fork
			th.boot()
			assertDeliveredEmpty(t, th)
			th.pickUp(71, poll)
			del, _ := th.delivered()
			if tc.fork {
				if len(del) != 0 || len(th.system.EgressCalls("start")) != 0 {
					t.Fatal("fork should get nothing")
				}
			} else {
				wantCount := 2
				if tc.optedIn {
					wantCount = 3
					if !bytes.Equal(del["sccache-credentials"], testSccacheCreds) {
						t.Fatal("missing sccache-credentials")
					}
				}
				if len(del) != wantCount || len(th.system.EgressCalls("start")) == 0 {
					t.Fatal("trusted delivery mismatch")
				}
			}
			th.system.SetDefault()
			th.tick(poll)
			if fileExists(th.trustDir) {
				t.Fatal("expected trustDir scrubbed")
			}
		})
	}
}

func TestTrustedJob_bad_trust_source_is_named_and_blocks_sccache_delivery(t *testing.T) {
	for _, source := range []string{"trusted-ncps-netrc", "trusted-ci-signing-key", "sccache-credentials"} {
		t.Run(source, func(t *testing.T) {
			p := mustPool(t, "ugalabugala", pilotPoolMap(map[string]any{"sccache": true}))
			th := newTrustHarness(t, trustBuildOpts{Pool: p, Egress: true})
			if err := os.WriteFile(filepath.Join(th.sources, "sccache-credentials"), testSccacheCreds, 0o600); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(th.sources, source), []byte("invalid credential"), 0o600); err != nil {
				t.Fatal(err)
			}
			th.boot()
			th.pickUp(71, poll)
			assertDeliveredEmpty(t, th)
			if len(th.system.EgressCalls("start")) != 0 ||
				!strings.Contains(th.logs.String(), fmt.Sprintf("untrusted: %s credential missing or malformed; withheld", source)) {
				t.Fatal("expected bad trust source named and withheld")
			}
		})
	}
}

func TestStageSccacheRO_five_field_compat_and_six_field_with_distinct_guard(t *testing.T) {
	// Gate-off contract: when sccacheReadOnly is false, stage payload has exact 5 fields.
	t.Run("gate_off_five_fields", func(t *testing.T) {
		var captured map[string]any
		id := mustConfigure(defaultSlot, defaultMachine)
		slot := &CommandSlot{
			Command:  []string{"slotctl"},
			Identity: &id,
			Run: func(argv []string, input []byte, _ []int, _ time.Duration) (SlotRunResult, error) {
				if err := json.Unmarshal(input, &captured); err != nil {
					t.Fatal(err)
				}
				return SlotRunResult{ReturnCode: 0}, nil
			},
		}
		if err := slot.StageWithSccacheRO(testSlotRun, uuidFor(10), testToken, "h-1", pilotURL, testLabel, ""); err != nil {
			t.Fatal(err)
		}
		if len(captured) != 5 {
			t.Fatalf("expected 5 fields, got %d: %v", len(captured), captured)
		}
		if _, has := captured[sccacheROFile]; has {
			t.Fatal("unexpected sccache-ro-credentials field in 5-field payload")
		}
	})

	t.Run("pool_gate_off_with_distinct_ro_file", func(t *testing.T) {
		p := mustPool(t, "ugalabugala", pilotPoolMap(map[string]any{"sccache": true, "sccacheReadOnly": false}))
		th := newTrustHarness(t, trustBuildOpts{Pool: p, Egress: true})
		if err := os.WriteFile(filepath.Join(th.sources, sccacheFile), testSccacheCreds, 0o400); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(th.sources, sccacheROFile), testSccacheROCreds, 0o400); err != nil {
			t.Fatal(err)
		}

		var stages []map[string]string
		slot := th.dispatcher.Queues[0].Slot
		run := slot.Run
		slot.Run = func(argv []string, input []byte, passFDs []int, timeout time.Duration) (SlotRunResult, error) {
			if slices.Contains(argv, "stage") {
				var fields map[string]string
				if err := json.Unmarshal(input, &fields); err != nil {
					t.Fatal(err)
				}
				stages = append(stages, fields)
			}
			return run(argv, input, passFDs, timeout)
		}
		th.boot()
		if readText(t, filepath.Join(th.credentialDir, "runner-token")) != testToken {
			t.Fatal("expected slotctl to stage the runner token")
		}

		if len(stages) != 1 {
			t.Fatalf("expected one stage call, got %d", len(stages))
		}
		if len(stages[0]) != 5 {
			t.Fatalf("expected 5 stage fields, got %d", len(stages[0]))
		}
		if _, has := stages[0][sccacheROFile]; has {
			t.Fatal("unexpected sccache-ro-credentials stage field")
		}
		if _, err := os.Lstat(filepath.Join(th.credentialDir, sccacheROFile)); !os.IsNotExist(err) {
			t.Fatalf("expected no sccache-ro-credentials file, stat error: %v", err)
		}
	})

	// All pools with sccacheReadOnly (including untrusted org pools with empty trust.repos)
	// stage the RO credential on 6-field stage, while /run/ci-trust stays empty for untrusted runs.
	t.Run("untrusted_org_pool_stages_ro_and_trust_stays_empty", func(t *testing.T) {
		p := mustPool(t, "noosphere-org", map[string]any{
			"forge":           "noosphere",
			"host":            "forge.noosphere.uk",
			"login":           "manjo",
			"scope":           map[string]any{"org": testOrg},
			"labels":          []any{testLabel},
			"dispatch":        "owner",
			"maxSlots":        1,
			"sccacheReadOnly": true,
			"trust":           map[string]any{"repos": map[string]any{}, "users": []any{}},
		})
		th := newTrustHarness(t, trustBuildOpts{
			Pool:      p,
			Egress:    true,
			SccacheRO: true,
			ForgeOpts: fakeForgeOpts{Scope: testOrg, Labels: testLabel},
		})
		if err := os.WriteFile(filepath.Join(th.sources, sccacheFile), testSccacheCreds, 0o400); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(th.sources, sccacheROFile), testSccacheROCreds, 0o400); err != nil {
			t.Fatal(err)
		}
		th.forge.Jobs = []map[string]any{makeJob(0, "", map[string]any{"owner_id": testOrgID})}
		th.tick(0)
		th.system.Set("", unitStateOpts{Active: "active"})
		gotRO, err := os.ReadFile(filepath.Join(th.credentialDir, sccacheROFile))
		if err != nil || !bytes.Equal(gotRO, testSccacheROCreds) {
			t.Fatalf("expected RO creds staged, got %q err=%v", gotRO, err)
		}
		assertDeliveredEmpty(t, th)
	})

	// Wiring-mistake guard: if RO bytes OR access key ID match RW, refuse to stage RO (fallback to 5 fields -> none\n).
	sameIDDiffSecret := []byte("[default]\naws_access_key_id = GK" + strings.Repeat("22", 12) + "\naws_secret_access_key = " + testSccacheROKey + "\n")
	for _, tc := range []struct {
		name    string
		roBytes []byte
		wantLog string
	}{
		{"identical_to_rw", testSccacheCreds, "sccache-ro-credentials matches RW credential; withheld"},
		{"same_key_id_as_rw", sameIDDiffSecret, "sccache-ro-credentials matches RW credential; withheld"},
		{"malformed_ro", []byte("not-a-cred"), "sccache-ro-credentials missing or malformed; staging without RO cache"},
		{"missing_ro", nil, "sccache-ro-credentials missing or malformed; staging without RO cache"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := mustPool(t, "ugalabugala", pilotPoolMap(map[string]any{"sccache": true, "sccacheReadOnly": true}))
			th := newTrustHarness(t, trustBuildOpts{Pool: p, Egress: true, SccacheRO: true})
			if err := os.WriteFile(filepath.Join(th.sources, sccacheFile), testSccacheCreds, 0o400); err != nil {
				t.Fatal(err)
			}
			if tc.roBytes != nil {
				if err := os.WriteFile(filepath.Join(th.sources, sccacheROFile), tc.roBytes, 0o400); err != nil {
					t.Fatal(err)
				}
			}
			th.boot()
			gotRO, err := os.ReadFile(filepath.Join(th.credentialDir, sccacheROFile))
			if err != nil || string(gotRO) != "none\n" {
				t.Fatalf("expected none\\n fallback, got %q err=%v", gotRO, err)
			}
			if !strings.Contains(th.logs.String(), tc.wantLog) {
				t.Fatalf("expected log %q, got:\n%s", tc.wantLog, th.logs.String())
			}
		})
	}
}

func TestTrustedJob_org_trust_allowlist_and_schedule_identity(t *testing.T) {
	repoObj := map[string]any{"id": testRepoID, "name": "inanna", "default_branch": "master", "owner": map[string]any{"id": testOrgID, "login": testOrg}}
	cases := []struct {
		repoID    int64
		schedules bool
		overrides map[string]any
		expected  string
	}{
		{testRepoID + 1, false, nil, "repository not in the trust allowlist"},
		{testRepoID, false, map[string]any{"repository": mergeMap(repoObj, map[string]any{"owner": map[string]any{"id": testOrgID, "login": "other-org"}})}, "repository mismatch"},
		{testRepoID, false, map[string]any{"trigger_user": map[string]any{"id": testHermesID, "login": "hermes"}}, "push user not in the trust allowlist"},
		{testRepoID, false, map[string]any{"event": "workflow_dispatch", "trigger_event": "workflow_dispatch"}, ""},
		{testRepoID, false, map[string]any{"event": "", "trigger_event": "workflow_dispatch"}, ""},
		{testRepoID, false, map[string]any{"trigger_event": "schedule", "ScheduleID": int64(1)}, "schedule not triggered by forgejo-actions"},
		{testRepoID, false, map[string]any{"trigger_event": "schedule", "ScheduleID": int64(1), "trigger_user": map[string]any{"id": int64(-2)}}, "schedule trust not enabled for this repository"},
		{testRepoID, true, map[string]any{"trigger_event": "schedule", "ScheduleID": int64(1), "trigger_user": map[string]any{"id": int64(-2)}}, ""},
		{testRepoID, false, nil, ""},
	}
	for i, tc := range cases {
		t.Run(fmt.Sprintf("case_%d", i), func(t *testing.T) {
			trust := map[string]any{
				"repos": map[string]any{
					strconv.FormatInt(testRepoID, 10): map[string]any{"owner": testOrg, "name": "inanna", "schedules": tc.schedules, "pullRequests": false},
				},
				"users": []any{"manjo"},
			}
			p := mustPool(t, "monolith-softworks", orgPoolMap(map[string]any{"trust": trust}))
			th := newTrustHarness(t, trustBuildOpts{Pool: p, ForgeOpts: fakeForgeOpts{Scope: testOrg, RepoName: "inanna"}})
			th.forge.Runs = []map[string]any{makeRun(0, mergeMap(map[string]any{"repository": repoObj}, tc.overrides))}
			waiting := makeJob(0, "", map[string]any{"repo_id": tc.repoID, "owner_id": testOrgID})
			th.forge.Jobs = []map[string]any{waiting}
			th.tick(0)
			assertDeliveredEmpty(t, th)
			th.system.Set("", unitStateOpts{Active: "active"})
			th.forge.Jobs = []map[string]any{mergeMap(waiting, map[string]any{"status": "running", "task_id": int64(71)})}
			th.tick(poll)
			if tc.expected == "" {
				assertDeliveredStandard(t, th)
			} else {
				assertDeliveredEmpty(t, th)
				if !strings.Contains(th.logs.String(), tc.expected) {
					t.Fatalf("missing %q in %s", tc.expected, th.logs.String())
				}
			}
			if tc.repoID != testRepoID {
				if len(th.lookups()) != 0 {
					t.Fatal("expected 0 lookups")
				}
			} else {
				root := "/api/v1/repos/" + testOrg + "/inanna"
				if th.lookups()[0] != root {
					t.Fatalf("first lookup = %q", th.lookups()[0])
				}
			}
		})
	}
}

func TestTrustedJob_trusted_schedules_and_manual_dispatches(t *testing.T) {
	for i, fields := range []map[string]any{
		{"trigger_event": "schedule", "ScheduleID": int64(3), "trigger_user": map[string]any{"id": int64(actionsUser)}},
		{"event": "schedule", "trigger_event": "schedule", "ScheduleID": int64(3), "trigger_user": map[string]any{"id": int64(-2)}},
		{"event": "workflow_dispatch", "trigger_event": "workflow_dispatch", "prettyref": "master"},
		{"event": "", "trigger_event": "workflow_dispatch", "prettyref": "master"},
	} {
		t.Run(fmt.Sprintf("case_%d", i), func(t *testing.T) {
			p := mustPool(t, "ugalabugala", schedulePoolMap(nil))
			th := newTrustHarness(t, trustBuildOpts{Pool: p})
			th.forge.Runs = []map[string]any{makeRun(0, fields)}
			th.boot()
			th.pickUp(71, poll)
			assertDeliveredStandard(t, th)
		})
	}
}

func TestTrustedJob_untrusted_runs_get_nothing_and_keep_running(t *testing.T) {
	fork := map[string]any{"is_fork_pull_request": true, "event": "pull_request", "trigger_event": "pull_request"}
	type rc struct {
		reason string
		fields map[string]any
	}
	cases := []rc{
		{"pull request trust not enabled for this repository", mergeMap(fork, map[string]any{"trigger_user": map[string]any{"id": testHermesID}})},
		{"pull request trust not enabled for this repository", mergeMap(fork, map[string]any{"trigger_user": map[string]any{"id": testOwnerID}})},
		{"pull request trust not enabled for this repository", mergeMap(fork, map[string]any{"trigger_user": map[string]any{"id": testHermesID}, "approved_by": testOwnerID})},
		{"awaiting approval", map[string]any{"need_approval": true}},
		{"push user not in the trust allowlist", map[string]any{"trigger_user": map[string]any{"id": testHermesID, "login": "hermes"}}},
		{"pull request trust not enabled for this repository", map[string]any{"event": "pull_request", "trigger_event": "pull_request"}},
		{"event is not push", map[string]any{"event": "pull_request", "trigger_event": "pull_request_target"}},
		{"event is not push", map[string]any{"event": "issue_comment", "trigger_event": "issue_comment"}},
	}
	for _, ref := range []string{"pull/5/head", "#12", "0123456789abcdef0123456789abcdef01234567", "v1.0", "feature", "Master"} {
		cases = append(cases, rc{"dispatch not on the default branch", map[string]any{"event": "workflow_dispatch", "trigger_event": "workflow_dispatch", "prettyref": ref}})
	}
	cases = append(cases,
		rc{"push not on the default branch", map[string]any{"prettyref": "feature"}},
		rc{"push not on the default branch", map[string]any{"prettyref": "v1.0"}},
		rc{"schedule not on the default branch", map[string]any{"trigger_event": "schedule", "ScheduleID": int64(4), "trigger_user": map[string]any{"id": int64(-2)}, "prettyref": "old"}},
		rc{"invalid run metadata", map[string]any{"repository": map[string]any{"id": testRepoID, "default_branch": "", "owner": map[string]any{"id": testOwnerID, "login": "manjo"}}}},
		rc{"invalid run metadata", map[string]any{"repository": map[string]any{"id": testRepoID, "default_branch": nil, "owner": map[string]any{"id": testOwnerID, "login": "manjo"}}}},
		rc{"invalid run metadata", map[string]any{"prettyref": ""}},
		rc{"dispatch user not in the trust allowlist", map[string]any{"event": "workflow_dispatch", "trigger_event": "workflow_dispatch", "trigger_user": map[string]any{"id": testHermesID, "login": "hermes"}}},
		rc{"dispatch user not in the trust allowlist", map[string]any{"event": "", "trigger_event": "workflow_dispatch", "trigger_user": map[string]any{"id": testHermesID, "login": "hermes"}}},
		rc{"dispatch not on the default branch", map[string]any{"event": "", "trigger_event": "workflow_dispatch", "prettyref": "feature"}},
		rc{"event is not push", map[string]any{"event": "", "trigger_event": "push"}},
		rc{"event is not push", map[string]any{"event": "", "trigger_event": "pull_request"}},
		rc{"event is not push", map[string]any{"event": "", "trigger_event": ""}},
		rc{"push run carries a schedule", map[string]any{"ScheduleID": int64(4)}},
		rc{"schedule run without a schedule", map[string]any{"trigger_event": "schedule", "trigger_user": map[string]any{"id": int64(-2)}}},
		rc{"schedule not triggered by forgejo-actions", map[string]any{"trigger_event": "schedule", "ScheduleID": int64(4)}},
		rc{"repository mismatch", map[string]any{"repository": map[string]any{"id": testRepoID + 1, "default_branch": "master", "owner": map[string]any{"id": testOwnerID, "login": "manjo"}}}},
		rc{"repository mismatch", map[string]any{"repository": map[string]any{"id": testRepoID, "default_branch": "master", "owner": map[string]any{"id": testOwnerID, "login": "hermes"}}}},
		rc{"invalid run metadata", map[string]any{"is_fork_pull_request": nil}},
		rc{"invalid run metadata", map[string]any{"ScheduleID": "0"}},
		rc{"invalid run metadata", map[string]any{"trigger_user": nil}},
		rc{"task and run disagree", map[string]any{"commit_sha": "other"}},
		rc{"task and run disagree", map[string]any{"workflow_id": "other.yml"}},
	)

	for i, tc := range cases {
		t.Run(fmt.Sprintf("case_%d_%s", i, tc.reason), func(t *testing.T) {
			th := newTrustHarness(t, trustBuildOpts{})
			th.forge.Runs = []map[string]any{makeRun(0, tc.fields)}
			th.boot()
			th.pickUp(71, poll)
			assertDeliveredEmpty(t, th)
			if !strings.Contains(th.logs.String(), "untrusted: run #7 ("+tc.reason) {
				t.Fatalf("missing reason %q in %s", tc.reason, th.logs.String())
			}
			lu := len(th.lookups())
			th.tick(busyPollFast)
			if len(th.lookups()) != lu || len(th.system.Mutations("stop")) != 0 {
				t.Fatal("unexpected lookup retry or stop")
			}
		})
	}
}

func TestTrustedJob_missing_fields_are_untrusted(t *testing.T) {
	for _, missing := range []string{"ScheduleID", "event", "trigger_event", "need_approval", "prettyref", "repository"} {
		t.Run(missing, func(t *testing.T) {
			th := newTrustHarness(t, trustBuildOpts{})
			entry := makeRun(0, nil)
			delete(entry, missing)
			th.forge.Runs = []map[string]any{entry}
			th.boot()
			th.pickUp(71, poll)
			assertDeliveredEmpty(t, th)
			if !strings.Contains(th.logs.String(), "untrusted: run #7 (invalid run metadata)") {
				t.Fatalf("logs = %s", th.logs.String())
			}
		})
	}
}

func TestTrustedJob_lookup_failures_withhold_then_give_up_at_deadline(t *testing.T) {
	cases := []struct {
		endpoint string
		status   int
		body     any
	}{
		{testRepositoryPath, 403, map[string]any{"message": testPAT}},
		{tasksPath(1), 500, nil},
		{tasksPath(1), 200, map[string]any{"total_count": 0, "workflow_runs": []any{}}},
		{tasksPath(1), 200, []byte("{" + testToken)},
		{tasksPath(1), 200, map[string]any{"total_count": 1, "workflow_runs": []any{makeTask(0, 0, map[string]any{"run_number": "7"})}}},
		{runPath(7), 200, map[string]any{"total_count": 2, "workflow_runs": []any{makeRun(0, nil), makeRun(0, nil)}}},
		{runPath(7), 200, map[string]any{"total_count": 1, "workflow_runs": []any{makeRun(8, nil)}}},
		{runPath(7), 404, nil},
		{keysPath(1), 403, nil},
		{keysPath(1), 200, []any{map[string]any{"id": 3, "read_only": true}}},
		{keysPath(1), 200, map[string]any{"keys": []any{}}},
	}
	for i, tc := range cases {
		t.Run(fmt.Sprintf("case_%d", i), func(t *testing.T) {
			th := newTrustHarness(t, trustBuildOpts{})
			for range 200 {
				th.forge.ReplyOnce("GET", tc.endpoint, tc.status, tc.body, nil)
			}
			th.boot()
			th.pickUp(71, poll)
			assertDeliveredEmpty(t, th)
			if !strings.Contains(th.logs.String(), "trust lookup pending") {
				t.Fatal("missing pending log")
			}
			if tc.status == 403 && !strings.Contains(th.logs.String(), "read:repository") {
				t.Fatal("missing scope hint")
			}
			p := th.polls()
			th.tick(poll)
			if th.polls() != p+1 {
				t.Fatal("expected fast polling while pending")
			}
			th.tick(trustDeadline - 2*poll)
			if strings.Contains(th.logs.String(), "gave up") {
				t.Fatal("gave up early")
			}
			th.tick(poll)
			if !strings.Contains(th.logs.String(), "untrusted: trust lookup gave up after 10 min") {
				t.Fatal("missing gave up log")
			}
			th.assertSettledCadence()
			assertDeliveredEmpty(t, th)
			lu := len(th.lookups())
			th.forge.ClearFaults()
			th.tick(busyPoll)
			if len(th.lookups()) != lu || len(th.system.Mutations("stop")) != 0 {
				t.Fatal("unexpected lookup after deadline")
			}
		})
	}
}

func TestTrustedJob_recovers_from_a_transient_lookup_error_before_the_deadline(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.boot()
	th.forge.ReplyOnce("GET", tasksPath(1), 503, nil, nil)
	th.pickUp(71, poll)
	assertDeliveredEmpty(t, th)
	th.tick(poll)
	assertDeliveredStandard(t, th)
}

func TestTrustedJob_task_lookup_pages_and_stops_at_older_tasks(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	var tasks []map[string]any
	for n := int64(0); n < 60; n++ {
		tasks = append(tasks, makeTask(1000+n, 900+n, nil))
	}
	tasks = append(tasks, makeTask(0, 0, nil))
	th.forge.Tasks = tasks
	th.forge.Runs = []map[string]any{makeRun(0, nil)}
	th.boot()
	th.pickUp(71, poll)
	assertDeliveredStandard(t, th)
	if !slices.Contains(th.lookups(), tasksPath(2)) {
		t.Fatal("expected page 2 lookup")
	}

	th2 := newTrustHarness(t, trustBuildOpts{})
	th2.forge.Tasks = []map[string]any{makeTask(10, 7, nil)}
	th2.boot()
	th2.pickUp(71, poll)
	if !slices.Equal(th2.lookups(), []string{testRepositoryPath, tasksPath(1)}) ||
		!strings.Contains(th2.logs.String(), "job's task is not listed") {
		t.Fatal("expected early stop at older task")
	}
}

func TestTrustedJob_recheck_catches_a_changed_job_or_run_before_delivery(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.boot()
	th.forge.ReplyOnce("GET", testJobsPath, 200, []map[string]any{makeJob(0, "", map[string]any{"status": "running", "task_id": int64(71)})}, nil)
	th.forge.ReplyOnce("GET", testJobsPath, 200, []map[string]any{makeJob(0, "", map[string]any{"status": "running", "task_id": int64(72)})}, nil)
	th.pickUp(71, poll)
	assertDeliveredEmpty(t, th)
	if !strings.Contains(th.logs.String(), "job changed before delivery") {
		t.Fatal("missing job changed log")
	}

	th2 := newTrustHarness(t, trustBuildOpts{})
	th2.boot()
	th2.forge.ReplyOnce("GET", runPath(7), 200, map[string]any{"total_count": 1, "workflow_runs": []any{makeRun(0, nil)}}, nil)
	th2.forge.ReplyOnce("GET", runPath(7), 200, map[string]any{"total_count": 1, "workflow_runs": []any{makeRun(0, map[string]any{"is_fork_pull_request": true})}}, nil)
	th2.pickUp(71, poll)
	assertDeliveredEmpty(t, th2)
	if !strings.Contains(th2.logs.String(), "untrusted: run #7 (fork or AGit pull request)") {
		t.Fatal("missing fork log on recheck")
	}

	th3 := newTrustHarness(t, trustBuildOpts{})
	th3.boot()
	th3.forge.ReplyOnce("GET", runPath(7), 200, map[string]any{"total_count": 1, "workflow_runs": []any{makeRun(0, nil)}}, nil)
	th3.forge.ReplyOnce("GET", runPath(7), 200, map[string]any{"total_count": 1, "workflow_runs": []any{makeRun(0, map[string]any{"id": int64(999)})}}, nil)
	th3.pickUp(71, poll)
	assertDeliveredEmpty(t, th3)
	if !strings.Contains(th3.logs.String(), "run changed before delivery") {
		t.Fatal("missing run changed log")
	}
}

func TestTrustedJob_job_finishing_before_pickup_is_seen_delivers_nothing(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.boot()
	th.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	th.tick(poll)
	th.system.SetDefault()
	th.tick(poll)
	if fileExists(th.trustDir) || len(th.lookups()) != 0 {
		t.Fatal("expected nothing delivered")
	}
}

func TestTrustedJob_bad_credential_sources_withhold(t *testing.T) {
	for i, tc := range []struct {
		name  string
		value []byte
		rm    bool
	}{
		{"trusted-ci-signing-key", []byte{}, false},
		{"trusted-ci-signing-key", []byte("no-colon-here"), false},
		{"trusted-ncps-netrc", []byte("machine evil.example\nlogin x\npassword y\n"), false},
		{"trusted-ncps-netrc", nil, true},
	} {
		t.Run(fmt.Sprintf("case_%d", i), func(t *testing.T) {
			th := newTrustHarness(t, trustBuildOpts{})
			p := filepath.Join(th.sources, tc.name)
			if tc.rm {
				if err := os.Remove(p); err != nil {
					t.Fatal(err)
				}
			} else {
				if err := os.WriteFile(p, tc.value, 0o600); err != nil {
					t.Fatal(err)
				}
			}
			th.boot()
			th.pickUp(71, poll)
			assertDeliveredEmpty(t, th)
			if !strings.Contains(th.logs.String(), "credential missing or malformed; withheld") {
				t.Fatal("missing malformed credential log")
			}
		})
	}
}

func TestTrustedJob_restart_after_65_minutes_withdraws_and_revalidates_the_same_run(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.boot()
	th.pickUp(71, poll)
	assertDeliveredStandard(t, th)
	th.tick(testUntrustedLimit + 5*60)
	if err := th.dispatcher.Withdraw(); err != nil {
		t.Fatal(err)
	}
	assertDeliveredEmpty(t, th)
	th.restart()
	th.tick(poll)
	assertDeliveredStandard(t, th)
	if len(th.system.Mutations("stop")) != 0 {
		t.Fatal("unexpected stop")
	}
	th.forge.Runs = []map[string]any{makeRun(0, map[string]any{"is_fork_pull_request": true})}
	if err := th.dispatcher.Withdraw(); err != nil {
		t.Fatal(err)
	}
	th.restart()
	th.tick(poll)
	assertDeliveredEmpty(t, th)
	if len(th.system.Mutations("stop")) != 1 || !strings.Contains(th.logs.String(), "previously trusted job failed revalidation") {
		t.Fatal("expected stop on failed revalidation")
	}
}

func TestTrustedJob_revalidation_timeout_cannot_be_reset_by_further_restarts(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.boot()
	th.pickUp(71, poll)
	th.tick(testUntrustedLimit)
	th.restart()
	if err := th.dispatcher.Withdraw(); err != nil {
		t.Fatal(err)
	}
	th.forge.ReplyOnce("GET", testUserPath, 503, nil, nil)
	th.tick(poll)
	if len(th.system.Mutations("stop")) != 0 {
		t.Fatal("stopped early")
	}
	assertDeliveredEmpty(t, th)
	th.restart()
	if err := th.dispatcher.Withdraw(); err != nil {
		t.Fatal(err)
	}
	th.forge.ReplyOnce("GET", testUserPath, 503, nil, nil)
	th.tick(trustDeadline - poll - 1)
	if len(th.system.Mutations("stop")) != 0 {
		t.Fatal("stopped 1s early")
	}
	th.tick(1)
	if len(th.system.Mutations("stop")) != 1 || !strings.Contains(th.logs.String(), "trust revalidation timed out") {
		t.Fatal("expected revalidation timeout stop")
	}
}

func TestTrustedJob_restart_refuses_different_task_even_if_it_has_an_eligible_run(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.boot()
	th.pickUp(71, poll)
	th.tick(testUntrustedLimit)
	th.restart()
	if err := th.dispatcher.Withdraw(); err != nil {
		t.Fatal(err)
	}
	th.forge.Tasks = []map[string]any{makeTask(72, 7, nil)}
	th.pickUp(72, poll)
	assertDeliveredEmpty(t, th)
	if len(th.system.Mutations("stop")) != 1 || !strings.Contains(th.logs.String(), "task changed since delivery") {
		t.Fatal("expected stop on changed task")
	}
}

func TestTrustedJob_trust_dir_is_fresh_for_every_boot(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	_ = os.MkdirAll(th.trustDir, 0o700)
	_ = os.WriteFile(filepath.Join(th.trustDir, "ci-signing-key"), testSigningKey, 0o400)
	_ = os.WriteFile(filepath.Join(th.trustDir, ".ncps-netrc.tmp"), testNetrc, 0o400)
	th.boot()
	assertDeliveredEmpty(t, th)

	th2 := newTrustHarness(t, trustBuildOpts{})
	_ = os.MkdirAll(th2.trustDir, 0o700)
	_ = os.WriteFile(filepath.Join(th2.trustDir, "unexpected"), nil, 0o600)
	th2.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	th2.tick(0)
	if !strings.Contains(th2.logs.String(), "cannot scrub") || len(th2.forge.Paths("POST")) != 0 || len(th2.system.Mutations("")) != 0 {
		t.Fatal("expected scrub failure on unexpected file in trust_dir")
	}
}

func TestTrustedJob_delivery_refuses_a_trust_dir_with_the_wrong_mode(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.boot()
	_ = os.Chmod(th.trustDir, 0o755)
	th.pickUp(71, poll)
	assertDeliveredEmpty(t, th)
	if !strings.Contains(th.logs.String(), "trust directory has unexpected ownership or mode") {
		t.Fatal("expected trust-dir-unsafe message")
	}
}

func TestTrustedJob_stopped_slot_gets_nothing_even_if_trusted(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.boot()
	th.system.OnShow = func(_ string) {
		if slices.Contains(th.lookups(), tasksPath(1)) {
			th.system.SetDefault()
		}
	}
	th.pickUp(71, poll)
	assertDeliveredEmpty(t, th)
	th.tick(poll)
	if _, exists := th.delivered(); exists {
		t.Fatal("expected trustDir scrubbed")
	}
}

func TestTrustedJob_write_deploy_keys_disable_trust(t *testing.T) {
	var many []map[string]any
	for n := int64(1); n < 60; n++ {
		many = append(many, map[string]any{"id": n, "read_only": true})
	}
	many = append(many, map[string]any{"id": int64(99), "read_only": false})

	for i, keys := range [][]map[string]any{
		{{"id": int64(3), "read_only": false}},
		{{"id": int64(3), "read_only": true}, {"id": int64(4)}},
		{{"id": int64(3), "read_only": true}, {"id": int64(4), "read_only": "true"}},
		many,
	} {
		t.Run(fmt.Sprintf("case_%d", i), func(t *testing.T) {
			th := newTrustHarness(t, trustBuildOpts{})
			th.forge.Keys = keys
			th.boot()
			th.pickUp(71, poll)
			assertDeliveredEmpty(t, th)
			if !strings.Contains(th.logs.String(), "untrusted: run #7 (repository has a write deploy key)") {
				t.Fatal("expected write deploy key refusal")
			}
		})
	}
}

func TestTrustedJob_read_only_deploy_keys_across_pages_keep_trust(t *testing.T) {
	var sixty []map[string]any
	for n := int64(1); n <= 60; n++ {
		sixty = append(sixty, map[string]any{"id": n, "read_only": true})
	}
	var lastTH *trustHarness
	for _, keys := range [][]map[string]any{{}, sixty} {
		th := newTrustHarness(t, trustBuildOpts{})
		th.forge.Keys = keys
		th.boot()
		th.pickUp(71, poll)
		assertDeliveredStandard(t, th)
		lastTH = th
	}
	if !slices.Contains(lastTH.lookups(), keysPath(2)) {
		t.Fatal("expected keys page 2")
	}
}
