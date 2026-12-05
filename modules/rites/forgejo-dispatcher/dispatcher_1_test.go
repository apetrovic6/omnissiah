package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"
)

type extraPool struct {
	Pool  *Pool
	Forge *FakeForge
}

type dispHarness struct {
	t             *testing.T
	root          string
	stateDir      string
	vmDir         string
	credentialDir string
	staging       string
	patFile       string
	pause         string
	hostPause     string
	claimRoot     string
	stateDirs     map[string]string
	forge         *FakeForge
	pool          *Pool
	morePools     []extraPool
	system        *FakeSystemctl
	config        string
	clock         *FakeClock
	logs          *bytes.Buffer
	slotctl       *SlotctlProcess
	slotctls      []*SlotctlProcess
	queue         *Queue
	dispatcher    *Dispatcher
	id            SlotIdentity
}

func newDispHarness(t *testing.T) *dispHarness {
	t.Helper()
	root := t.TempDir()
	id := mustConfigure(defaultSlot, defaultMachine)
	stateDir := filepath.Join(root, "state")
	vmDir := filepath.Join(root, "vm")
	credParent := filepath.Join(root, "credentials")
	credDir := filepath.Join(credParent, id.Slot)
	for _, d := range []string{stateDir, vmDir, credParent} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			t.Fatal(err)
		}
		_ = os.Chmod(d, 0o700)
	}
	claimRoot := filepath.Join(root, "claims")
	if err := os.MkdirAll(claimRoot, 0o700); err != nil {
		t.Fatal(err)
	}
	patFile := filepath.Join(root, "forgejo-pat")
	if err := os.WriteFile(patFile, []byte(testPAT+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	logs := &bytes.Buffer{}
	prevWriter := logWriter
	logWriter = logs
	t.Cleanup(func() {
		logWriter = prevWriter
	})

	h := &dispHarness{
		t:             t,
		root:          root,
		stateDir:      stateDir,
		vmDir:         vmDir,
		credentialDir: credDir,
		staging:       filepath.Join(credParent, "."+id.Slot+".staging"),
		patFile:       patFile,
		pause:         filepath.Join(root, "pause"),
		hostPause:     filepath.Join(root, "host-pause"),
		claimRoot:     claimRoot,
		stateDirs: map[string]string{
			id.Slot:      stateDir,
			"ryza-eph-2": filepath.Join(root, "state-2"),
		},
		forge:  newFakeForge(t, fakeForgeOpts{}),
		pool:   mustPool(t, "ugalabugala", pilotPoolMap(nil)),
		system: newFakeSystemctl(id),
		config: filepath.Join(root, "slotctl.json"),
		clock:  &FakeClock{},
		logs:   logs,
		id:     id,
	}
	h.writeConfig(vmDir, 1)
	h.restart()

	t.Cleanup(func() {
		checkNoLeakedSecrets(t, h.logs.String(), h.system, h.slotctls, h.stateDir, []string{testPAT, testToken})
	})
	return h
}

func (h *dispHarness) writeConfig(vmDir string, minFree uint64) {
	if vmDir == "" {
		vmDir = h.vmDir
	}
	writeSlotctlConfig(h.t, h.config, h.id.Slot, vmDir, h.credentialDir, slotctlConfigOptions{
		MinFreeBytes: minFree,
	})
}

func (h *dispHarness) queuesFor(slot *CommandSlot) []*Queue {
	var qs []*Queue
	qs = append(qs, makeTestQueue(h.t, h.pool, h.forge, slot, h.stateDirs, h.claimRoot, h.clock, h.patFile, nil, stdDeadline, false))
	for _, ep := range h.morePools {
		qs = append(qs, makeTestQueue(h.t, ep.Pool, ep.Forge, slot, h.stateDirs, h.claimRoot, h.clock, h.patFile, nil, stdDeadline, false))
	}
	return qs
}

func (h *dispHarness) restartErr() error {
	slot, sc := makeCommandSlot(h.t, h.id, h.config, h.system.Run, nil)
	h.slotctl = sc
	h.slotctls = append(h.slotctls, sc)

	var qs []*Queue
	pairs := append([]extraPool{{Pool: h.pool, Forge: h.forge}}, h.morePools...)
	for _, ep := range pairs {
		st, err := loadStore(h.stateDirs[h.id.Slot], ep.Pool.StateFile, h.id.Slot)
		if err != nil {
			return err
		}
		q, err := newQueue(
			&Forgejo{
				Pool:     ep.Pool,
				PatFile:  h.patFile,
				SlotName: h.id.Slot,
				BaseURL:  ep.Forge.URL(),
			},
			slot,
			st,
			newClaims(h.claimRoot, h.stateDirs, ep.Pool, h.id.Slot),
			QueueOptions{
				Monotonic:      h.clock.Monotonic,
				Wall:           h.clock.Wall,
				VMDeadline:     stdDeadline,
				UntrustedLimit: testUntrustedLimit,
			},
		)
		if err != nil {
			return err
		}
		qs = append(qs, q)
	}
	d, err := newDispatcher(qs, DispatcherOptions{
		Monotonic: h.clock.Monotonic,
		Pause:     h.pause,
		HostPause: h.hostPause,
	})
	if err != nil {
		return err
	}
	h.queue = qs[0]
	h.dispatcher = d
	return nil
}

func (h *dispHarness) restart() {
	h.t.Helper()
	if err := h.restartErr(); err != nil {
		h.t.Fatalf("restart failed: %v", err)
	}
}

func (h *dispHarness) addPool(name string, cfg map[string]any, opts fakeForgeOpts) *FakeForge {
	ff := newFakeForge(h.t, opts)
	h.morePools = append(h.morePools, extraPool{
		Pool:  mustPool(h.t, name, cfg),
		Forge: ff,
	})
	return ff
}

func (h *dispHarness) tick(advance float64) float64 {
	h.t.Helper()
	h.clock.Now += advance
	w, err := h.dispatcher.Tick()
	if err != nil {
		h.t.Fatalf("Tick failed: %v", err)
	}
	return w
}

func (h *dispHarness) state() StateData {
	h.t.Helper()
	st, err := loadStore(h.stateDir, "state.json", h.id.Slot)
	if err != nil {
		h.t.Fatalf("loadStore state.json: %v", err)
	}
	return st.Data
}

func (h *dispHarness) rawStateMap() map[string]any {
	h.t.Helper()
	raw, err := os.ReadFile(filepath.Join(h.stateDir, "state.json"))
	if err != nil {
		h.t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		h.t.Fatal(err)
	}
	return m
}

func (h *dispHarness) leaveImages() {
	for _, name := range []string{"nix-store-overlay.img", "var.img"} {
		if err := os.WriteFile(filepath.Join(h.vmDir, name), nil, 0o600); err != nil {
			h.t.Fatal(err)
		}
	}
}

func (h *dispHarness) assertScrubbed() {
	h.t.Helper()
	for _, p := range []string{
		filepath.Join(h.vmDir, "nix-store-overlay.img"),
		filepath.Join(h.vmDir, "var.img"),
		h.credentialDir,
		h.staging,
	} {
		if fileExists(p) {
			h.t.Fatalf("expected %s to be scrubbed", p)
		}
	}
}

func (h *dispHarness) claimFile(handle string) string {
	return filepath.Join(h.queue.Claims.Directory, handleDigest(handle))
}

func (h *dispHarness) secondSlot() (*Dispatcher, *FakeSystemctl) {
	h.t.Helper()
	peerID := mustConfigure("ryza-eph-2", "ryza")
	vm2 := filepath.Join(h.root, "vm-2")
	_ = os.MkdirAll(vm2, 0o700)
	state2 := h.stateDirs["ryza-eph-2"]
	_ = os.MkdirAll(state2, 0o700)
	cfg2 := writeSlotctlConfig(h.t, filepath.Join(h.root, "slotctl-2.json"), peerID.Slot, vm2, filepath.Join(filepath.Dir(h.credentialDir), peerID.Slot), slotctlConfigOptions{})
	sys2 := newFakeSystemctl(peerID)
	transport, sc2 := makeCommandSlot(h.t, peerID, cfg2, sys2.Run, nil)
	h.slotctls = append(h.slotctls, sc2)
	d, err := newDispatcher(h.queuesFor(transport), DispatcherOptions{
		Monotonic: h.clock.Monotonic,
		Pause:     filepath.Join(h.root, "pause-2"),
		HostPause: h.hostPause,
	})
	if err != nil {
		h.t.Fatal(err)
	}
	return d, sys2
}

func (h *dispHarness) cancelUntilStop() {
	h.t.Helper()
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	h.system.Set("", unitStateOpts{Active: "activating", Pending: "71"})
	h.leaveImages()
	h.tick(7)
	h.forge.Jobs = nil
	h.tick(busyPollFast)
	h.tick(busyPollFast)
	if got := len(h.system.Mutations("stop")); got != 1 {
		h.t.Fatalf("expected 1 stop mutation, got %d", got)
	}
}

func (h *dispHarness) missPickup() {
	h.t.Helper()
	h.system.Set("", unitStateOpts{Active: "active"})
	h.tick(poll)
	h.leaveImages()
	h.system.SetDefault()
	h.tick(poll)
}

func TestDispatcher_round_robin_uses_oldest_eligible_job_in_each_pool(t *testing.T) {
	h := newDispHarness(t)
	other := h.addPool("noosphere", pilotPoolMap(map[string]any{
		"forge":  "noosphere",
		"host":   "forge.noosphere.uk",
		"labels": []any{"nix-eph", "nix-nightly"},
	}), fakeForgeOpts{Labels: "nix-eph,nix-nightly"})

	first := makeJob(40, "pilot-oldest", nil)
	second := makeJob(50, "pilot-next", nil)
	h.forge.Jobs = []map[string]any{second, first}
	other.Jobs = []map[string]any{
		makeJob(4, "noosphere-next", nil),
		makeJob(3, "noosphere-oldest", map[string]any{"runs_on": []string{"nix-nightly"}}),
		makeJob(2, "multi-label", map[string]any{"runs_on": []string{"nix-eph", "nix-nightly"}}),
		makeJob(1, "unavailable-label", map[string]any{"runs_on": []string{"unavailable"}}),
	}
	h.restart()
	h.tick(0)
	if got := h.state().Active.Handle; got != "pilot-oldest" {
		t.Fatalf("active handle = %q, want pilot-oldest", got)
	}
	if got := readText(t, filepath.Join(h.credentialDir, "forgejo-url")); got != pilotURL {
		t.Fatalf("forgejo-url = %q, want %q", got, pilotURL)
	}
	h.forge.Jobs = []map[string]any{second}
	h.system.SetDefault()
	h.tick(poll)
	if got := other.Paths("POST"); !slices.Equal(got, []string{other.RunnersPath}) {
		t.Fatalf("other POST = %v", got)
	}
	if got := readText(t, filepath.Join(h.credentialDir, "job-handle")); got != "noosphere-oldest" {
		t.Fatalf("job-handle = %q", got)
	}
	if got := readText(t, filepath.Join(h.credentialDir, "forgejo-url")); got != noosphereURL {
		t.Fatalf("forgejo-url = %q", got)
	}
	if got := readText(t, filepath.Join(h.credentialDir, "runner-label")); got != "nix-nightly" {
		t.Fatalf("runner-label = %q", got)
	}
	if !slices.Contains(other.Paths("GET"), other.JobsPath) {
		t.Fatalf("missing %s in GET paths", other.JobsPath)
	}
	h.system.SetDefault()
	h.tick(poll)
	if got := h.state().Active.Handle; got != "pilot-next" {
		t.Fatalf("active handle = %q", got)
	}
	if !strings.Contains(h.logs.String(), "[noosphere] registering runner for job 3") {
		t.Fatalf("missing log: %s", h.logs.String())
	}
}

func TestDispatcher_machines_label_only_reaches_large_slotctl(t *testing.T) {
	h := newDispHarness(t)
	mixed := makeJob(1, "ambiguous-labels", map[string]any{"runs_on": []string{"nix", "nix-machines"}})
	machines := makeJob(2, "five-hour-machines", map[string]any{"runs_on": []string{"nix-machines"}})
	std := makeJob(3, "std-job", map[string]any{"runs_on": []string{"nix-vm"}})
	h.forge.Jobs = []map[string]any{machines, mixed, std}
	h.forge.JobsPath = testRunnersPath + "/jobs?labels=nix-vm,nix-eph"
	h.pool = mustPool(t, "ugalabugala", pilotPoolMap(map[string]any{"labels": []any{"nix-vm", "nix-eph"}}))
	h.restart()
	h.tick(0)
	if got := h.state().Active.Handle; got != "std-job" {
		t.Fatalf("active = %q", got)
	}
	if got := readText(t, filepath.Join(h.credentialDir, "runner-label")); got != "nix-vm" {
		t.Fatalf("runner-label = %q", got)
	}

	h.forge.Jobs = []map[string]any{mixed, machines}
	h.forge.JobsPath = testRunnersPath + "/jobs?labels=nix,nix-machines"
	h.pool = mustPool(t, "ugalabugala", pilotPoolMap(map[string]any{"labels": []any{"nix", "nix-machines"}}))
	large, sys2 := h.secondSlot()
	if _, err := large.Tick(); err != nil {
		t.Fatal(err)
	}
	cred2 := filepath.Join(filepath.Dir(h.credentialDir), "ryza-eph-2")
	if got := readText(t, filepath.Join(cred2, "job-handle")); got != "five-hour-machines" {
		t.Fatalf("job-handle = %q", got)
	}
	if got := readText(t, filepath.Join(cred2, "runner-label")); got != "nix-machines" {
		t.Fatalf("runner-label = %q", got)
	}
	if got := len(sys2.Mutations("start")); got != 1 {
		t.Fatalf("starts = %d", got)
	}
}

func TestDispatcher_pool_capacity_is_recovered_from_claims_without_blocking_other_pool(t *testing.T) {
	h := newDispHarness(t)
	h.pool = mustPool(t, "ugalabugala", pilotPoolMap(map[string]any{"maxSlots": int64(1)}))
	org := h.addPool("monolith-softworks", orgPoolMap(nil), fakeForgeOpts{Scope: testOrg})
	j1 := makeJob(0, "", nil)
	j2 := makeJob(2, "waiting-behind-cap", nil)
	h.forge.Jobs = []map[string]any{j1, j2}
	org.Jobs = []map[string]any{makeJob(0, "", map[string]any{"owner_id": testOrgID, "repo_id": int64(90)})}
	h.restart()
	h.tick(0)
	claim := h.claimFile(j1["handle"].(string))
	if err := os.Remove(claim); err != nil {
		t.Fatal(err)
	}
	peer, sys2 := h.secondSlot()
	if !isRegularFile(claim) {
		t.Fatalf("expected claim file %s to be recovered", claim)
	}
	if _, err := peer.Tick(); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(h.forge.Paths("POST"), []string{testRunnersPath}) {
		t.Fatalf("forge POST = %v", h.forge.Paths("POST"))
	}
	if !slices.Equal(org.Paths("POST"), []string{org.RunnersPath}) {
		t.Fatalf("org POST = %v", org.Paths("POST"))
	}
	if len(sys2.Mutations("start")) != 1 {
		t.Fatalf("peer starts = %d", len(sys2.Mutations("start")))
	}
	if peer.Queues[0].Store.Data.Active != nil {
		t.Fatalf("expected peer pool 0 active nil")
	}
	h.system.SetDefault()
	h.forge.Jobs = []map[string]any{j2}
	h.tick(poll)
	if !slices.Equal(h.forge.Paths("POST"), []string{testRunnersPath, testRunnersPath}) {
		t.Fatalf("forge POST = %v", h.forge.Paths("POST"))
	}
	if got := h.state().Active.Handle; got != "waiting-behind-cap" {
		t.Fatalf("active = %q", got)
	}
}

func TestDispatcher_org_scope_inventory_registration_jobs_and_cleanup_survive_restart(t *testing.T) {
	h := newDispHarness(t)
	org := h.addPool("monolith-softworks", orgPoolMap(nil), fakeForgeOpts{Scope: testOrg})
	h.forge.ReplyOnce("GET", testUserPath, 503, nil, nil)
	org.Jobs = []map[string]any{makeJob(0, "", map[string]any{"owner_id": testOrgID, "repo_id": int64(90)})}
	h.restart()
	h.tick(0)
	orgEndpoint := "/api/v1/orgs/" + testOrg
	runnerEndpoint := orgEndpoint + "/actions/runners"
	wantPaths := []string{
		testUserPath,
		orgEndpoint,
		runnerEndpoint + "?visible=false&page=1&limit=50",
		runnerEndpoint + "/jobs?labels=nix-eph",
		runnerEndpoint,
	}
	if got := org.Paths(""); !slices.Equal(got, wantPaths) {
		t.Fatalf("org paths = %v, want %v", got, wantPaths)
	}
	if len(h.forge.Paths("POST")) != 0 {
		t.Fatalf("unexpected forge POST")
	}
	err := checkRemovedPools(h.stateDir, []*Pool{h.pool}, h.id.Slot)
	if err == nil || !strings.Contains(err.Error(), "removed pool still owns registrations") {
		t.Fatalf("expected StateError on removed pool, got %v", err)
	}
	h.restart()
	if err := h.dispatcher.Withdraw(); err != nil {
		t.Fatal(err)
	}
	h.tick(poll)
	if len(h.system.Mutations("start")) != 1 {
		t.Fatalf("starts = %d", len(h.system.Mutations("start")))
	}
	if !slices.Equal(h.forge.Paths(""), []string{testUserPath}) {
		t.Fatalf("forge paths = %v", h.forge.Paths(""))
	}
	org.Jobs = []map[string]any{}
	h.system.SetDefault()
	h.tick(poll)
	if !slices.Equal(org.Paths("DELETE"), []string{runnerEndpoint + "/100"}) {
		t.Fatalf("org DELETE = %v", org.Paths("DELETE"))
	}
	if len(h.forge.Paths("DELETE")) != 0 {
		t.Fatalf("unexpected forge DELETE")
	}
	if err := checkRemovedPools(h.stateDir, []*Pool{h.pool}, h.id.Slot); err != nil {
		t.Fatalf("checkRemovedPools after drain: %v", err)
	}
}

func TestDispatcher_org_job_with_wrong_owner_is_not_dispatched(t *testing.T) {
	h := newDispHarness(t)
	org := h.addPool("monolith-softworks", orgPoolMap(nil), fakeForgeOpts{Scope: testOrg})
	org.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.restart()
	h.tick(0)
	if len(org.Paths("POST")) != 0 {
		t.Fatalf("unexpected POST")
	}
	if !strings.Contains(h.logs.String(), "unexpected job metadata") {
		t.Fatalf("missing log: %s", h.logs.String())
	}
}

func TestDispatcher_claim_collision_skips_to_next_job_and_cleanup_releases_claim(t *testing.T) {
	h := newDispHarness(t)
	first := makeJob(0, "", nil)
	second := makeJob(2, "attempt-2", nil)
	third := makeJob(3, "attempt-3", nil)
	h.forge.Jobs = []map[string]any{third, second, first}
	h.tick(0)
	if !isRegularFile(h.claimFile(first["handle"].(string))) {
		t.Fatal("expected first claim file")
	}
	peer, sys2 := h.secondSlot()
	if _, err := peer.Tick(); err != nil {
		t.Fatal(err)
	}
	active := peer.Queues[0].Store.Data.Active
	if active.Handle != "attempt-2" {
		t.Fatalf("peer active = %q", active.Handle)
	}
	matched, _ := regexp.MatchString(`^eph-[0-9a-f]{12}-ryza-eph-2-[0-9a-f]{32}$`, active.Name)
	if !matched {
		t.Fatalf("bad peer runner name %q", active.Name)
	}
	if len(sys2.Mutations("start")) != 1 || len(h.forge.Paths("POST")) != 2 {
		t.Fatalf("unexpected start/POST counts")
	}
	if !isRegularFile(h.claimFile("attempt-2")) {
		t.Fatal("expected second claim file")
	}
	h.forge.Jobs = []map[string]any{second, third}
	h.system.SetDefault()
	h.tick(0)
	if fileExists(h.claimFile(first["handle"].(string))) {
		t.Fatal("expected first claim file removed")
	}
	if h.state().Active.Handle != "attempt-3" || len(h.forge.Paths("POST")) != 3 {
		t.Fatalf("unexpected third dispatch")
	}
}

func TestDispatcher_peer_recovers_claim_before_previous_owner_restarts(t *testing.T) {
	h := newDispHarness(t)
	waiting := makeJob(0, "", nil)
	h.forge.Jobs = []map[string]any{waiting}
	h.tick(0)
	claim := h.claimFile(waiting["handle"].(string))
	_ = os.Remove(claim)
	peer, sys2 := h.secondSlot()
	if !isRegularFile(claim) {
		t.Fatal("expected claim recovered")
	}
	if _, err := peer.Tick(); err != nil {
		t.Fatal(err)
	}
	if peer.Queues[0].Store.Data.Active != nil || len(sys2.Mutations("")) != 0 {
		t.Fatal("peer should not have dispatched")
	}
	h.restart()
	h.tick(0)
	if len(h.forge.Paths("POST")) != 1 || len(h.system.Mutations("start")) != 1 {
		t.Fatal("expected single POST and start")
	}
}

func TestDispatcher_stale_claim_is_removed_without_removing_unresolved_registration(t *testing.T) {
	h := newDispHarness(t)
	waiting := makeJob(0, "", nil)
	h.forge.Jobs = []map[string]any{waiting}
	stale := h.claimFile("orphan-from-before-intent-save")
	_ = os.WriteFile(stale, nil, 0o600)
	h.forge.ReplyOnce("POST", testRunnersPath, 502, map[string]any{}, nil)
	h.tick(0)
	h.tick(inventoryPoll)
	if _, ok := h.state().Ambiguous[waiting["handle"].(string)]; !ok {
		t.Fatal("expected handle in ambiguous")
	}
	h.restart()
	if fileExists(stale) {
		t.Fatal("expected stale claim removed")
	}
	if !isRegularFile(h.claimFile(waiting["handle"].(string))) {
		t.Fatal("expected ambiguous claim preserved")
	}
}

func TestDispatcher_host_pause_blocks_both_slots_but_slot_pause_only_blocks_one(t *testing.T) {
	h := newDispHarness(t)
	waiting := makeJob(0, "", nil)
	h.forge.Jobs = []map[string]any{waiting}
	_ = os.WriteFile(h.hostPause, nil, 0o600)
	_ = os.WriteFile(h.pause, nil, 0o600)
	h.tick(0)
	peer, _ := h.secondSlot()
	if _, err := peer.Tick(); err != nil {
		t.Fatal(err)
	}
	if len(h.forge.Paths("POST")) != 0 {
		t.Fatal("expected no POST while host paused")
	}
	_ = os.Remove(h.hostPause)
	if _, err := peer.Tick(); err != nil {
		t.Fatal(err)
	}
	if peer.Queues[0].Store.Data.Active.Handle != waiting["handle"].(string) {
		t.Fatal("expected peer to claim job")
	}
	h.tick(0)
	if h.state().Active != nil || len(h.forge.Paths("POST")) != 1 {
		t.Fatal("slot 1 must remain paused")
	}
}

func TestDispatcher_ssh_failure_refuses_reuse_even_with_waiting_job(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	id := h.id
	h.queue.Slot = &CommandSlot{
		Command:  []string{"/nix/store/x-ssh-slotctl"},
		Identity: &id,
		Remote:   true,
		Run: func(argv []string, _ []byte, _ []int, _ time.Duration) (SlotRunResult, error) {
			return SlotRunResult{ReturnCode: 255, Stderr: []byte(testToken)}, nil
		},
	}
	h.tick(0)
	if !strings.Contains(h.logs.String(), "SSH transport failed") {
		t.Fatalf("missing SSH log: %s", h.logs.String())
	}
	if len(h.forge.Paths("")) != 0 {
		t.Fatalf("unexpected forge calls: %v", h.forge.Paths(""))
	}
}

func TestDispatcher_low_disk_space_leaves_waiting_job_unclaimed(t *testing.T) {
	h := newDispHarness(t)
	waiting := makeJob(0, "", nil)
	h.forge.Jobs = []map[string]any{waiting}
	h.writeConfig(h.vmDir, unreachableFreeSpace)
	h.tick(0)
	h.tick(poll)
	h.tick(poll)
	h.writeConfig(filepath.Join(h.root, "missing-vm"), 1)
	h.tick(poll)
	h.tick(poll)
	if strings.Count(h.logs.String(), "insufficient free space") != 1 {
		t.Fatalf("unexpected log count: %s", h.logs.String())
	}
	if strings.Count(h.logs.String(), "cannot check free space") != 1 {
		t.Fatalf("unexpected log count: %s", h.logs.String())
	}
	if h.state().Active != nil || fileExists(h.claimFile(waiting["handle"].(string))) {
		t.Fatal("expected unclaimed")
	}
	if len(h.forge.Paths("POST")) != 0 || len(h.system.Mutations("start")) != 0 {
		t.Fatal("expected no POST or start")
	}
	h.writeConfig(h.vmDir, 1)
	h.tick(poll)
	if strings.Count(h.logs.String(), "pre-claim check-space recovered") != 1 {
		t.Fatalf("missing recovery log: %s", h.logs.String())
	}
	if !slices.Equal(h.forge.Paths("POST"), []string{testRunnersPath}) || len(h.system.Mutations("start")) != 1 {
		t.Fatal("expected dispatch after space recovered")
	}
}

func TestDispatcher_disk_space_can_drop_after_registration_without_retiring_job(t *testing.T) {
	h := newDispHarness(t)
	waiting := makeJob(0, "", nil)
	handle := waiting["handle"].(string)
	h.forge.Jobs = []map[string]any{waiting}
	h.forge.ObservePost = func() {
		h.writeConfig(h.vmDir, unreachableFreeSpace)
	}
	h.tick(0)
	h.forge.ObservePost = nil
	h.writeConfig(h.vmDir, 1)
	if !slices.Equal(h.forge.Paths("POST"), []string{testRunnersPath}) || len(h.system.Mutations("start")) != 0 {
		t.Fatal("expected POST without start")
	}
	if !strings.Contains(h.logs.String(), "insufficient free space") {
		t.Fatalf("missing log: %s", h.logs.String())
	}
	h.restart()
	h.tick(poll)
	h.assertScrubbed()
	if fileExists(h.claimFile(handle)) || len(h.state().Retired) != 0 {
		t.Fatal("expected released without retiring")
	}
	if !slices.Equal(h.forge.Paths("DELETE"), []string{testRunnersPath + "/100"}) {
		t.Fatalf("DELETE = %v", h.forge.Paths("DELETE"))
	}
	if strings.Contains(h.logs.String(), "VM idle (success)") {
		t.Fatal("unexpected VM idle log")
	}
	h.tick(poll - 1)
	if len(h.forge.Paths("POST")) != 1 {
		t.Fatal("expected backoff")
	}
	h.tick(1)
	if len(h.forge.Paths("POST")) != 2 || len(h.system.Mutations("start")) != 1 {
		t.Fatal("expected retry after backoff")
	}
}

func TestDispatcher_start_refusal_backoff_is_slot_wide_capped_escalates_once_and_resets(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(1, "refusal-0", nil)}
	delays := []float64{7, 14, 28, 56, 112, 224, 448, 600, 600}

	realRun := h.slotctl.Run
	refuseStarts := true
	h.queue.Slot.Run = func(argv []string, input []byte, passFDs []int, timeout time.Duration) (SlotRunResult, error) {
		if refuseStarts && slices.Contains(argv, "start") {
			return SlotRunResult{ReturnCode: 1, Stderr: []byte("slot-busy\n")}, nil
		}
		return realRun(argv, input, passFDs, timeout)
	}

	for i, delay := range delays {
		adv := 0.0
		if i > 0 {
			adv = 1
		}
		h.tick(adv)
		if len(h.forge.Paths("POST")) != i+1 {
			t.Fatalf("step %d POST = %d", i, len(h.forge.Paths("POST")))
		}
		h.forge.Jobs = []map[string]any{makeJob(int64(i+2), fmt.Sprintf("refusal-%d", i+1), nil)}
		h.tick(delay - 1)
		if len(h.forge.Paths("DELETE")) != i+1 || len(h.forge.Paths("POST")) != i+1 {
			t.Fatalf("step %d cleanup/backoff mismatch", i)
		}
		if fileExists(h.claimFile(fmt.Sprintf("refusal-%d", i))) {
			t.Fatalf("step %d claim still exists", i)
		}
		if i < 4 && strings.Contains(h.logs.String(), "consecutive start refusals") {
			t.Fatalf("escalated too early at step %d", i)
		}
	}
	if strings.Count(h.logs.String(), "5 consecutive start refusals") != 1 {
		t.Fatalf("escalation count != 1: %s", h.logs.String())
	}
	if len(h.system.Mutations("start")) != 0 {
		t.Fatal("expected 0 starts during refusals")
	}
	refuseStarts = false
	h.tick(1)
	if len(h.system.Mutations("start")) != 1 {
		t.Fatal("expected start after backoff")
	}
	h.system.SetDefault()
	h.forge.Jobs = []map[string]any{makeJob(99, "fresh-refusal", nil)}
	refuseStarts = true
	h.tick(poll)
	refuseStarts = false
	h.forge.Jobs = []map[string]any{makeJob(100, "fresh-after-refusal", nil)}
	h.tick(6)
	if len(h.system.Mutations("start")) != 1 {
		t.Fatal("expected reset backoff to 7s")
	}
	h.tick(1)
	if len(h.system.Mutations("start")) != 2 {
		t.Fatal("expected 2nd start")
	}
	if strings.Count(h.logs.String(), "5 consecutive start refusals") != 1 {
		t.Fatal("unexpected second escalation")
	}
}

func TestDispatcher_pre_start_ssh_failure_releases_job_with_backoff(t *testing.T) {
	h := newDispHarness(t)
	realSlotctl := h.slotctl
	stageDrops := 0
	id := h.id
	h.queue.Slot = &CommandSlot{
		Command:  []string{"/nix/store/x-ssh-slotctl"},
		Identity: &id,
		Remote:   true,
		Run: func(argv []string, input []byte, passFDs []int, timeout time.Duration) (SlotRunResult, error) {
			parts := strings.Fields(argv[1])
			localArgv := append([]string{slotctlBinary}, parts...)
			reply, err := realSlotctl.Run(localArgv, input, passFDs, timeout)
			if err != nil {
				return reply, err
			}
			if parts[2] == "stage" && stageDrops < 2 {
				stageDrops++
				return SlotRunResult{ReturnCode: 255}, nil
			}
			return reply, nil
		},
	}
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	if !fileExists(h.credentialDir) {
		t.Fatal("expected staged credentialDir")
	}
	h.tick(poll)
	h.assertScrubbed()
	h.tick(poll)
	h.tick(poll)
	if len(h.forge.Paths("DELETE")) != 2 || len(h.state().Retired) != 0 {
		t.Fatal("expected 2 DELETEs and 0 retired")
	}
	if fileExists(h.claimFile("opaque/attempt-1")) || len(h.system.Mutations("start")) != 0 {
		t.Fatal("expected released without start")
	}
	h.tick(2*poll - 1)
	if len(h.forge.Paths("POST")) != 2 {
		t.Fatal("expected pre-start backoff")
	}
	h.tick(1)
	if len(h.forge.Paths("POST")) != 3 || len(h.system.Mutations("start")) != 1 || h.system.WatchdogTimerCount() != 1 {
		t.Fatal("expected successful third attempt")
	}
}

func TestDispatcher_unknown_run_marker_is_scrubbed_only_when_vm_is_idle(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	_ = os.WriteFile(h.pause, nil, 0o600)
	tokenPath := filepath.Join(h.credentialDir, "runner-token")
	markerPath := filepath.Join(filepath.Dir(h.credentialDir), h.id.Slot+".run")
	if err := h.queue.Slot.Stage(testSlotRun, uuidFor(99), testToken, "opaque/attempt-1", pilotURL, testLabel); err != nil {
		t.Fatal(err)
	}
	h.leaveImages()
	h.system.Set("", unitStateOpts{Pending: "71"})
	h.restart()
	if err := h.dispatcher.Withdraw(); err == nil || !strings.Contains(err.Error(), "unknown slot run") {
		t.Fatalf("expected unknown slot run error, got %v", err)
	}
	h.tick(0)
	if !fileExists(tokenPath) || !fileExists(markerPath) || len(h.forge.RecordedCalls()) != 0 {
		t.Fatal("must not scrub while pending")
	}
	h.system.SetDefault()
	if err := h.dispatcher.Withdraw(); err != nil {
		t.Fatalf("withdraw when idle: %v", err)
	}
	h.tick(0)
	h.assertScrubbed()
	if fileExists(markerPath) || !strings.Contains(h.logs.String(), "scrubbing idle slot with unknown run marker") {
		t.Fatal("expected unknown run marker scrubbed")
	}
	_ = os.Remove(h.pause)
	h.tick(poll)
	if !slices.Equal(h.forge.Paths("POST"), []string{testRunnersPath}) || len(h.system.Mutations("start")) != 1 {
		t.Fatal("expected normal dispatch after scrub")
	}
}

func TestDispatcher_contract_oldest_exact_waiting_handle_then_next(t *testing.T) {
	h := newDispHarness(t)
	first := makeJob(14, "", nil)
	second := makeJob(23, "another-attempt", nil)
	h.forge.Jobs = []map[string]any{
		second,
		first,
		first,
		makeJob(6, "wrong-label", map[string]any{"runs_on": []string{"nix-eph", "another"}}),
		makeJob(5, "wrong-repository", map[string]any{"repo_id": int64(55)}),
		makeJob(4, "already-assigned", map[string]any{"status": "running", "task_id": int64(8)}),
	}
	var posted, started []StateData
	h.forge.ObservePost = func() { posted = append(posted, h.state()) }
	h.system.OnStart = func() { started = append(started, h.state()) }
	h.tick(0)
	active := h.state().Active
	name := active.Name
	if !slices.Equal(h.forge.Paths(""), []string{testUserPath, listPath(1), testJobsPath, testRunnersPath}) {
		t.Fatalf("paths = %v", h.forge.Paths(""))
	}
	for _, c := range h.forge.RecordedCalls() {
		if c.Headers.Get("Authorization") != "token "+testPAT || c.Headers.Get("Accept") != "application/json" {
			t.Fatalf("unexpected headers: %v", c.Headers)
		}
	}
	calls := h.forge.RecordedCalls()
	lastCall := calls[len(calls)-1]
	if lastCall.Headers.Get("Content-Type") != "application/json" {
		t.Fatalf("Content-Type = %q", lastCall.Headers.Get("Content-Type"))
	}
	matched, _ := regexp.MatchString(`^eph-[0-9a-f]{12}-ryza-[0-9a-f]{32}$`, name)
	if !matched {
		t.Fatalf("bad name %q", name)
	}
	if *posted[0].OwnerID != testOwnerID || posted[0].Active.Phase != "intent" || posted[0].Active.Handle != first["handle"].(string) || posted[0].Active.Runner != nil {
		t.Fatalf("unexpected pre-POST state: %+v", posted[0])
	}
	if started[0].Active.Phase != "start" || active.Phase != "start" || active.Runner.ID != 100 || active.Runner.UUID != uuidFor(100) || *active.QueuedAt != h.clock.Wall() {
		t.Fatalf("unexpected start state: %+v", active)
	}
	stInfo, err := os.Stat(filepath.Join(h.stateDir, "state.json"))
	if err != nil || stInfo.Mode().Perm() != 0o600 {
		t.Fatalf("state.json mode = %v", stInfo.Mode().Perm())
	}
	credInfo, err := os.Stat(h.credentialDir)
	if err != nil || credInfo.Mode().Perm() != 0o700 {
		t.Fatalf("credDir mode = %v", credInfo.Mode().Perm())
	}
	entries, _ := os.ReadDir(h.credentialDir)
	var gotNames []string
	for _, e := range entries {
		gotNames = append(gotNames, e.Name())
		var st syscall.Stat_t
		if err := syscall.Stat(filepath.Join(h.credentialDir, e.Name()), &st); err != nil {
			t.Fatal(err)
		}
		if (st.Mode&0o7777) != 0o400 || st.Uid != uint32(os.Getuid()) || st.Gid != uint32(os.Getgid()) {
			t.Fatalf("unexpected credential file stat on %s", e.Name())
		}
	}
	slices.Sort(gotNames)
	if !slices.Equal(gotNames, guestCredentials) {
		t.Fatalf("cred names = %v, want %v", gotNames, guestCredentials)
	}
	if readText(t, filepath.Join(h.credentialDir, "runner-uuid")) != uuidFor(100) ||
		readText(t, filepath.Join(h.credentialDir, "runner-token")) != testToken ||
		readText(t, filepath.Join(h.credentialDir, "job-handle")) != first["handle"].(string) ||
		fileExists(h.staging) {
		t.Fatal("credential contents mismatch")
	}

	h.leaveImages()
	h.system.Set("", unitStateOpts{Active: "active"})
	h.forge.Jobs = []map[string]any{
		second,
		mergeMap(first, map[string]any{"status": "running", "task_id": int64(71)}),
	}
	h.tick(7)
	if len(h.system.Mutations("start")) != 1 {
		t.Fatal("expected still 1 start")
	}
	h.system.SetDefault()
	h.tick(7)
	if !slices.Equal(h.forge.Paths("DELETE"), []string{testRunnersPath + "/100"}) ||
		len(h.forge.Paths("POST")) != 2 ||
		readText(t, filepath.Join(h.credentialDir, "job-handle")) != "another-attempt" ||
		!slices.Equal(h.state().Retired, []string{first["handle"].(string)}) ||
		fileExists(filepath.Join(h.vmDir, "var.img")) {
		t.Fatal("second job transition mismatch")
	}
}

func TestDispatcher_null_and_bad_job_response_do_not_allocate(t *testing.T) {
	h := newDispHarness(t)
	h.tick(0)
	if !slices.Equal(h.forge.Paths(""), []string{testUserPath, listPath(1), testJobsPath}) {
		t.Fatalf("paths = %v", h.forge.Paths(""))
	}
	h.forge.Jobs = map[string]any{"error": testPAT}
	h.tick(7)
	if !strings.Contains(h.logs.String(), "unexpected response") || len(h.forge.Paths("POST")) != 0 || len(h.system.Mutations("")) != 0 {
		t.Fatal("expected unexpected response with no allocation")
	}
}

func TestDispatcher_no_pickup_evidence_does_not_grant_a_longer_budget(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	h.system.Set("", unitStateOpts{Active: "active"})
	h.leaveImages()
	h.restart()
	h.tick(testUntrustedLimit - 1)
	if len(h.system.Mutations("stop")) != 0 {
		t.Fatal("stopped too early")
	}
	h.forge.ReplyOnce("GET", testUserPath, 503, nil, nil)
	h.tick(1)
	if !fileExists(h.credentialDir) || !fileExists(filepath.Join(h.vmDir, "var.img")) || len(h.forge.Paths("DELETE")) != 0 || len(h.system.Mutations("stop")) != 1 {
		t.Fatal("expected stop without premature scrub")
	}
	if !strings.Contains(h.logs.String(), "untrusted job reached its 90 min limit") {
		t.Fatalf("missing log: %s", h.logs.String())
	}
	h.system.Set("", unitStateOpts{Active: "deactivating", Pending: "8", Result: "timeout"})
	h.tick(7)
	if !fileExists(h.credentialDir) {
		t.Fatal("scrubbed while deactivating")
	}
	h.system.Set("", unitStateOpts{Active: "failed", Result: "timeout"})
	h.forge.Jobs = []map[string]any{}
	h.tick(7)
	h.tick(poll)
	h.assertScrubbed()
	if !slices.Equal(h.forge.Paths("DELETE"), []string{testRunnersPath + "/100"}) ||
		!strings.Contains(h.logs.String(), "VM idle (timeout)") ||
		h.state().Active != nil {
		t.Fatal("cleanup after timeout failed")
	}
}

func TestDispatcher_cancelled_before_declare_stops_vm_at_busy_poll_then_cleans(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	h.system.Set("", unitStateOpts{Active: "activating", Pending: "71"})
	h.leaveImages()
	h.tick(7)
	h.forge.Jobs = nil
	calls := h.forge.Paths("")
	h.tick(busyPollFast - 1)
	if !slices.Equal(h.forge.Paths(""), calls) {
		t.Fatal("polled too early")
	}
	h.tick(1)
	if !slices.Equal(h.forge.Paths(""), append(slices.Clone(calls), testUserPath, testJobsPath)) || len(h.system.Mutations("stop")) != 0 {
		t.Fatal("expected 1 miss, no stop yet")
	}
	h.tick(busyPollFast)
	stops := h.system.Mutations("stop")
	if len(stops) != 1 || stops[0][len(stops[0])-1] != testVMUnit {
		t.Fatalf("stops = %v", stops)
	}
	if !strings.Contains(h.logs.String(), "target absent from consecutive job polls") {
		t.Fatalf("missing log: %s", h.logs.String())
	}
	h.tick(7)
	if !fileExists(filepath.Join(h.vmDir, "var.img")) || !fileExists(h.credentialDir) || len(h.forge.Paths("DELETE")) != 0 {
		t.Fatal("scrubbed before VM stopped")
	}
	h.system.SetDefault()
	h.tick(7)
	h.assertScrubbed()
	if h.state().Active != nil || !slices.Equal(h.forge.Paths("DELETE"), []string{testRunnersPath + "/100"}) {
		t.Fatal("expected cleaned after stop")
	}
}

func TestDispatcher_cancelled_after_declare_frees_slot_for_waiting_job(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil), makeJob(2, "other", nil)}
	h.tick(0)
	h.system.Set("", unitStateOpts{Active: "active"})
	h.forge.mu.Lock()
	h.forge.Runners[100]["status"] = "idle"
	h.forge.Runners[100]["version"] = "13.2.1"
	h.forge.Runners[100]["labels"] = []string{"nix-eph"}
	h.forge.mu.Unlock()
	h.forge.Jobs = []map[string]any{makeJob(2, "other", nil)}
	h.tick(7)
	if len(h.system.Mutations("stop")) != 0 {
		t.Fatal("expected no stop on first miss")
	}
	h.tick(busyPollFast)
	if len(h.system.Mutations("stop")) != 1 || len(h.forge.Paths("DELETE")) != 0 || len(h.forge.Paths("POST")) != 1 {
		t.Fatal("expected 1 stop, no DELETE yet")
	}
	if slices.Contains(h.forge.Paths("GET"), testRunnersPath+"/100") {
		t.Fatal("unexpected runner status GET")
	}
	h.system.SetDefault()
	h.tick(7)
	if !slices.Equal(h.forge.Paths("DELETE"), []string{testRunnersPath + "/100"}) ||
		len(h.forge.Paths("POST")) != 2 ||
		h.state().Active.Handle != "other" {
		t.Fatal("expected other job dispatched")
	}
}

func TestDispatcher_cancel_during_boot_queues_one_stop_then_resets_the_timeout_failure(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	h.system.Set("", unitStateOpts{Active: "activating", Pending: "71"})
	h.leaveImages()
	h.tick(7)
	h.forge.Jobs = nil
	h.tick(busyPollFast)
	h.tick(busyPollFast)
	if len(h.system.Mutations("stop")) != 1 {
		t.Fatal("expected 1 stop")
	}
	for range 3 {
		h.tick(busyPollFast)
	}
	if len(h.system.Mutations("stop")) != 1 || strings.Count(h.logs.String(), "queued VM stop") != 1 || len(h.system.Mutations("reset-failed")) != 0 {
		t.Fatal("expected no duplicate stop or early reset-failed")
	}
	var scrubbedFirst []bool
	h.system.OnReset = func() {
		scrubbedFirst = append(scrubbedFirst, !fileExists(filepath.Join(h.vmDir, "var.img")) && !fileExists(h.credentialDir))
	}
	h.system.Set("", unitStateOpts{Active: "failed", Result: "timeout"})
	h.tick(7)
	if !slices.Equal(scrubbedFirst, []bool{true}) {
		t.Fatalf("scrubbedFirst = %v", scrubbedFirst)
	}
	resets := h.system.Mutations("reset-failed")
	if len(resets) != 1 || !slices.Equal(resets[0], []string{systemctlPath, "--system", "--no-pager", "reset-failed", testVMUnit}) {
		t.Fatalf("resets = %v", resets)
	}
	if !strings.Contains(h.logs.String(), "reset "+testVMUnit+" after its cancellation stop timed out") ||
		strings.Contains(h.logs.String(), "left failed") {
		t.Fatalf("logs = %s", h.logs.String())
	}
	h.assertScrubbed()
	if !slices.Equal(h.forge.Paths("DELETE"), []string{testRunnersPath + "/100"}) || h.state().Active != nil {
		t.Fatal("cleanup mismatch")
	}
	h.tick(7)
	if len(h.system.Mutations("reset-failed")) != 1 {
		t.Fatal("expected no second reset-failed")
	}
}

func TestDispatcher_stop_is_requeued_only_if_the_slot_is_still_busy_after_the_retry_window(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	h.system.Set("", unitStateOpts{Active: "active"})
	h.tick(7)
	h.forge.Jobs = nil
	h.tick(busyPollFast)
	h.tick(busyPollFast)
	if len(h.system.Mutations("stop")) != 1 {
		t.Fatal("expected 1 stop")
	}
	h.system.Set("", unitStateOpts{Active: "active"})
	elapsed := 0.0
	for elapsed+busyPollFast < stopRetry {
		h.tick(busyPollFast)
		elapsed += busyPollFast
	}
	if len(h.system.Mutations("stop")) != 1 {
		t.Fatal("requeued before retry window")
	}
	h.tick(busyPollFast)
	if len(h.system.Mutations("stop")) != 2 || strings.Count(h.logs.String(), "queued VM stop") != 2 {
		t.Fatal("expected second stop after retry window")
	}
}

func TestDispatcher_reset_failed_error_is_logged_and_retried_without_blocking_cleanup(t *testing.T) {
	h := newDispHarness(t)
	h.cancelUntilStop()
	h.system.Set("", unitStateOpts{Active: "failed", Result: "timeout"})
	h.system.ResetFails = 1
	h.tick(7)
	h.assertScrubbed()
	if !strings.Contains(h.logs.String(), "systemctl reset-failed failed or timed out") ||
		!slices.Equal(h.forge.Paths("DELETE"), []string{testRunnersPath + "/100"}) {
		t.Fatal("expected scrub and DELETE despite reset-failed error")
	}
	h.tick(7)
	if len(h.system.Mutations("reset-failed")) != 2 || !strings.Contains(h.logs.String(), "reset "+testVMUnit+" after its cancellation stop timed out") {
		t.Fatal("expected retry of reset-failed")
	}
	h.tick(7)
	if len(h.system.Mutations("reset-failed")) != 2 {
		t.Fatal("expected no third reset-failed")
	}
}

func TestDispatcher_failures_other_than_our_stop_timing_out_are_left_failed(t *testing.T) {
	cases := []struct {
		result    string
		cancelled bool
	}{
		{"exit-code", false},
		{"timeout", false},
		{"signal", true},
		{"exit-code", true},
	}
	for _, tc := range cases {
		t.Run(fmt.Sprintf("%s_cancelled_%v", tc.result, tc.cancelled), func(t *testing.T) {
			h := newDispHarness(t)
			if tc.cancelled {
				h.cancelUntilStop()
			} else {
				h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
				h.tick(0)
				h.forge.Jobs = []map[string]any{makeJob(0, "", map[string]any{"status": "running", "task_id": int64(71)})}
				h.leaveImages()
			}
			h.system.Set("", unitStateOpts{Active: "failed", Result: tc.result})
			for range 3 {
				h.tick(7)
			}
			h.assertScrubbed()
			if len(h.system.Mutations("reset-failed")) != 0 {
				t.Fatal("unexpected reset-failed")
			}
			wantLog := fmt.Sprintf("slot ended %s; left failed for inspection", tc.result)
			if strings.Count(h.logs.String(), wantLog) != 1 {
				t.Fatalf("logs = %s", h.logs.String())
			}
			if !slices.Equal(h.forge.Paths("DELETE"), []string{testRunnersPath + "/100"}) {
				t.Fatal("expected DELETE")
			}
		})
	}
}

func TestDispatcher_timeout_after_a_dispatcher_restart_is_left_failed(t *testing.T) {
	h := newDispHarness(t)
	h.cancelUntilStop()
	h.restart()
	h.system.Set("", unitStateOpts{Active: "failed", Result: "timeout"})
	h.tick(7)
	if len(h.system.Mutations("reset-failed")) != 0 || !strings.Contains(h.logs.String(), "slot ended timeout; left failed for inspection") {
		t.Fatal("expected left failed after restart")
	}
}

func TestDispatcher_clean_exit_is_not_reset(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	h.system.Set("", unitStateOpts{Active: "active"})
	h.tick(7)
	h.system.SetDefault()
	h.tick(7)
	h.tick(7)
	if len(h.system.Mutations("reset-failed")) != 0 || !slices.Equal(h.forge.Paths("DELETE"), []string{testRunnersPath + "/100"}) {
		t.Fatal("unexpected reset-failed on clean exit")
	}
}

func TestDispatcher_running_exact_handle_resets_absence_streak(t *testing.T) {
	h := newDispHarness(t)
	first := makeJob(0, "", nil)
	h.forge.Jobs = []map[string]any{first}
	h.tick(0)
	h.system.Set("", unitStateOpts{Active: "active"})
	similar := makeJob(0, first["handle"].(string)+"0", nil)
	h.forge.Jobs = []map[string]any{similar}
	h.tick(7)
	h.forge.Jobs = []map[string]any{mergeMap(first, map[string]any{"status": "running", "task_id": int64(71)})}
	h.tick(busyPollFast)
	h.forge.Jobs = []map[string]any{similar}
	h.tick(busyPollFast)
	if len(h.system.Mutations("stop")) != 0 {
		t.Fatal("absence streak should have reset")
	}
	h.tick(busyPollFast)
	if len(h.system.Mutations("stop")) != 1 {
		t.Fatal("expected stop after 2 consecutive misses")
	}
}

func countPath(paths []string, target string) int {
	n := 0
	for _, p := range paths {
		if p == target {
			n++
		}
	}
	return n
}

func TestDispatcher_busy_poll_cadence_uses_queued_start_even_across_restart(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	h.system.Set("", unitStateOpts{Active: "active"})
	delay := h.tick(7)
	count := countPath(h.forge.Paths("GET"), testJobsPath)
	if delay != 7 {
		t.Fatalf("delay = %v", delay)
	}
	delay = h.tick(delay)
	if delay != 7 {
		t.Fatalf("delay = %v", delay)
	}
	delay = h.tick(delay)
	if delay != 1 || countPath(h.forge.Paths("GET"), testJobsPath) != count {
		t.Fatalf("delay = %v", delay)
	}
	h.tick(delay)
	if countPath(h.forge.Paths("GET"), testJobsPath) != count+1 {
		t.Fatal("expected busy poll")
	}

	h.restart()
	h.tick(280 - h.clock.Now)
	count = countPath(h.forge.Paths("GET"), testJobsPath)
	h.tick(14)
	if countPath(h.forge.Paths("GET"), testJobsPath) != count {
		t.Fatal("polled too early")
	}
	h.tick(1)
	if countPath(h.forge.Paths("GET"), testJobsPath) != count+1 {
		t.Fatal("expected fast busy poll")
	}

	h.restart()
	h.tick(5)
	count = countPath(h.forge.Paths("GET"), testJobsPath)
	if got := h.tick(58); got != 2 {
		t.Fatalf("delay = %v, want 2", got)
	}
	if countPath(h.forge.Paths("GET"), testJobsPath) != count {
		t.Fatal("polled too early in slow window")
	}
	h.tick(2)
	if countPath(h.forge.Paths("GET"), testJobsPath) != count+1 {
		t.Fatal("expected slow busy poll")
	}
}

func TestDispatcher_unavailable_or_malformed_jobs_are_not_cancellation_evidence(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	h.system.Set("", unitStateOpts{Active: "active"})
	h.forge.Jobs = nil
	h.tick(7)
	faults := []struct {
		endpoint string
		status   int
		body     any
	}{
		{testJobsPath, 503, nil},
		{testJobsPath, 200, []byte("{")},
		{testJobsPath, 200, []map[string]any{makeJob(0, "", map[string]any{"repo_id": nil})}},
		{testUserPath, 401, nil},
	}
	for _, f := range faults {
		h.forge.ReplyOnce("GET", f.endpoint, f.status, f.body, nil)
		h.tick(busyPollFast)
		h.tick(busyPollFast)
		if len(h.system.Mutations("stop")) != 0 {
			t.Fatalf("unexpected stop on fault %+v", f)
		}
	}
	h.system.SetDefault()
	h.tick(0)
	if !slices.Equal(h.forge.Paths("DELETE"), []string{testRunnersPath + "/100"}) {
		t.Fatal("expected cleanup DELETE")
	}
	h.assertScrubbed()
}

func TestDispatcher_uncertain_start_and_pending_jobs_block_cleanup_and_second_start(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil), makeJob(2, "other", nil)}
	h.system.StartMode = "uncertain"
	h.tick(0)
	if h.system.WatchdogTimerCount() != 1 {
		t.Fatal("expected watchdog armed")
	}
	queuedAt := *h.state().Active.QueuedAt
	h.restart()
	h.tick(7)
	h.system.Set("", unitStateOpts{Active: "activating", Pending: "71"})
	h.tick(7)
	h.system.Set("", unitStateOpts{Active: "active"})
	h.tick(7)
	if *h.state().Active.QueuedAt != queuedAt || len(h.system.Mutations("start")) != 1 ||
		!slices.Equal(h.forge.Paths("POST"), []string{testRunnersPath}) ||
		len(h.forge.Paths("DELETE")) != 0 || !fileExists(h.credentialDir) {
		t.Fatal("uncertain start adoption failed")
	}
}

func TestDispatcher_crash_after_queuing_start_is_adopted_without_another_start(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.system.StartMode = "crash"
	panicked := false
	func() {
		defer func() {
			if r := recover(); r != nil {
				if _, ok := r.(errSimulatedCrash); ok {
					panicked = true
					return
				}
				panic(r)
			}
		}()
		h.tick(0)
	}()
	if !panicked {
		t.Fatal("expected simulated crash")
	}
	h.restart()
	h.tick(7)
	if len(h.system.Mutations("start")) != 1 || len(h.forge.Paths("DELETE")) != 0 || !fileExists(h.credentialDir) {
		t.Fatal("adopted crash after start mismatch")
	}
}

func TestDispatcher_lost_pickup_backs_off_durably_up_to_the_cap_and_never_retires(t *testing.T) {
	h := newDispHarness(t)
	waiting := makeJob(0, "", nil)
	handle := waiting["handle"].(string)
	h.forge.Jobs = []map[string]any{waiting}
	h.tick(0)

	var lastDelay int64
	for attempt := int64(1); attempt <= 7; attempt++ {
		if attempt == 1 {
			h.system.Set("", unitStateOpts{Active: "active"})
			h.tick(poll)
			h.leaveImages()
			h.system.SetDefault()
			h.forge.ReplyOnce("GET", testJobsPath, 503, nil, nil)
			h.tick(poll)
			if !fileExists(h.claimFile(handle)) || h.forge.RunnerCount() != 0 {
				t.Fatal("attempt 1 intermediate cleanup mismatch")
			}
			h.restart()
			h.tick(poll)
		} else {
			h.missPickup()
		}
		h.assertScrubbed()
		if fileExists(h.claimFile(handle)) || h.forge.RunnerCount() != 0 || h.state().Active != nil {
			t.Fatalf("attempt %d not cleaned", attempt)
		}
		delay := unpickedDelay(attempt)
		lastDelay = delay
		if !strings.Contains(h.logs.String(), fmt.Sprintf("VM ended without pickup (%d); job still waiting", attempt)) ||
			!strings.Contains(h.logs.String(), fmt.Sprintf("retry in %ds", delay)) {
			t.Fatalf("attempt %d missing log: %s", attempt, h.logs.String())
		}
		if len(h.state().Retired) != 0 {
			t.Fatal("must not retire")
		}
		gotUnpicked := h.state().Unpicked[handle]
		if gotUnpicked.Count != attempt || gotUnpicked.RetryAt != h.clock.Wall()+float64(delay) {
			t.Fatalf("attempt %d unpicked = %+v", attempt, gotUnpicked)
		}
		if int64(len(h.system.Mutations("start"))) != attempt {
			t.Fatalf("attempt %d starts = %d", attempt, len(h.system.Mutations("start")))
		}
		h.tick(float64(delay - 1))
		if attempt == 2 {
			h.restart()
			h.tick(0)
		}
		if int64(len(h.system.Mutations("start"))) != attempt {
			t.Fatalf("attempt %d booted early", attempt)
		}
		h.tick(1)
		if int64(len(h.system.Mutations("start"))) != attempt+1 {
			t.Fatalf("attempt %d failed to retry", attempt)
		}
	}
	if lastDelay != unpickedMaxBackoff || strings.Contains(h.logs.String(), "retiring") {
		t.Fatal("cap or retire check failed")
	}
	capLine := fmt.Sprintf("job %s held 6 boots over at least 31m; retrying every 30m", handleDigest(handle))
	if strings.Count(h.logs.String(), capLine) != 1 || strings.Count(h.logs.String(), " boots over at least ") != 1 {
		t.Fatalf("cap log count mismatch: %s", h.logs.String())
	}
}
