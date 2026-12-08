package main

import (
	"fmt"
	"path/filepath"
	"strings"
	"testing"
)

// Push-first claim ordering: within a pool, jobs whose run is a push to the default branch are
// claimed before other jobs; each group keeps the oldest-first order. Only the order changes:
// trust, claims, the space check, pauses, backoff and the untrusted limit are untouched.

func prRun(index int64) map[string]any {
	return makeRun(index, map[string]any{"event": "pull_request", "trigger_event": "pull_request"})
}

func probePaths(ff *FakeForge) []string {
	var out []string
	for _, p := range ff.Paths("GET") {
		if strings.HasPrefix(p, testRepositoryPath+"/actions/runs/") {
			out = append(out, p)
		}
	}
	return out
}

func claimedHandle(t *testing.T, stateDir string, slot SlotIdentity) string {
	t.Helper()
	st, err := loadStore(stateDir, "state.json", slot.Slot)
	if err != nil {
		t.Fatalf("loadStore: %v", err)
	}
	if st.Data.Active == nil {
		t.Fatal("no active job claimed")
	}
	return st.Data.Active.Handle
}

// A push job created after PR jobs is claimed first; its run is probed once per job.
func TestPushOrder_pushCreatedAfterPRJobsIsClaimedFirst(t *testing.T) {
	h := newDispHarness(t)
	pr := makeJob(14, "pr-job", map[string]any{"run_id": int64(501)})
	push := makeJob(31, "push-job", map[string]any{"run_id": int64(503)})
	h.forge.Jobs = []map[string]any{pr, push}
	h.forge.Runs = []map[string]any{prRun(1), makeRun(3, nil)} // 501 PR, 503 push to master

	h.tick(0)
	if got := claimedHandle(t, h.stateDir, h.id); got != "push-job" {
		t.Fatalf("claimed %q, want the later push job", got)
	}
	if got := readText(t, filepath.Join(h.credentialDir, "job-handle")); got != "push-job" {
		t.Fatalf("job-handle credential = %q", got)
	}
	if n := len(probePaths(h.forge)); n != 2 {
		t.Fatalf("probed %d runs, want 2: %v", n, probePaths(h.forge))
	}
}

// Within each group the order stays oldest-first: pushes first (oldest push), then PRs (oldest PR).
func TestPushOrder_groupsKeepOldestFirst(t *testing.T) {
	h := newDispHarness(t)
	jobs := []map[string]any{
		makeJob(5, "pr-5", map[string]any{"run_id": int64(501)}),
		makeJob(9, "pr-9", map[string]any{"run_id": int64(502)}),
		makeJob(14, "push-14", map[string]any{"run_id": int64(503)}),
		makeJob(31, "push-31", map[string]any{"run_id": int64(504)}),
	}
	h.forge.Jobs = jobs
	h.forge.Runs = []map[string]any{prRun(1), prRun(2), makeRun(3, nil), makeRun(4, nil)}

	h.tick(0)
	if got := claimedHandle(t, h.stateDir, h.id); got != "push-14" {
		t.Fatalf("claimed %q, want the oldest push job", got)
	}
	// Run the claim/release cycle for the remaining order: push-31, pr-5, pr-9.
	release := func(current map[string]any, remaining []map[string]any, want string) {
		t.Helper()
		h.leaveImages()
		h.system.Set("", unitStateOpts{Active: "active"})
		h.forge.Jobs = append([]map[string]any{mergeMap(current, map[string]any{"status": "running", "task_id": int64(71)})}, remaining...)
		h.tick(7)
		h.system.SetDefault()
		h.forge.Jobs = remaining
		h.tick(7)
		if got := claimedHandle(t, h.stateDir, h.id); got != want {
			t.Fatalf("claimed %q, want %q", got, want)
		}
	}
	release(jobs[2], []map[string]any{jobs[0], jobs[1], jobs[3]}, "push-31")
	release(jobs[3], []map[string]any{jobs[0], jobs[1]}, "pr-5")
	release(jobs[0], []map[string]any{jobs[1]}, "pr-9")
	// Every job's run was probed once on the first tick and cached since.
	if n := len(probePaths(h.forge)); n != 4 {
		t.Fatalf("probed %d runs, want 4: %v", n, probePaths(h.forge))
	}
}

// A failed run lookup degrades that job to oldest-first; the poll never errors and the pool
// API cooldown is not engaged by probe failures.
func TestPushOrder_failedLookupDegradesToOldestFirst(t *testing.T) {
	h := newDispHarness(t)
	pr := makeJob(14, "pr-job", map[string]any{"run_id": int64(501)})
	push := makeJob(31, "push-job", map[string]any{"run_id": int64(503)})
	h.forge.Jobs = []map[string]any{pr, push}
	h.forge.Runs = []map[string]any{prRun(1), makeRun(3, nil)}
	h.forge.ReplyOnce("GET", testRepositoryPath+"/actions/runs/503", 500, nil, nil)

	h.tick(0)
	if got := claimedHandle(t, h.stateDir, h.id); got != "pr-job" {
		t.Fatalf("claimed %q, want oldest-first after the failed probe", got)
	}
	if !strings.Contains(h.logs.String(), "push ordering: run lookup failed") {
		t.Fatalf("missing probe failure log: %s", h.logs.String())
	}
	// The failure ends the pass: the first job probed cleanly, the failing one ended it.
	paths := probePaths(h.forge)
	if len(paths) != 2 || !strings.HasSuffix(paths[1], "/503") {
		t.Fatalf("probed %v, want 501 then the failing 503 (fail fast)", paths)
	}
}

// Fork PRs, non-default-branch pushes, a tag named like the default branch and dispatches are
// not prioritised.
func TestPushOrder_nonPushVariantsAreNotPrioritised(t *testing.T) {
	variants := []struct {
		name string
		run  map[string]any
	}{
		{"fork pull request", makeRun(2, map[string]any{"event": "pull_request", "trigger_event": "pull_request", "is_fork_pull_request": true})},
		{"push to another branch", makeRun(2, map[string]any{"prettyref": "feature"})},
		{"tag named like the default branch", makeRun(2, map[string]any{"event_payload": payload("refs/tags/master")})},
		{"dispatch on the default branch", makeRun(2, map[string]any{"event": "", "trigger_event": "workflow_dispatch"})},
	}
	for _, v := range variants {
		t.Run(v.name, func(t *testing.T) {
			h := newDispHarness(t)
			pr := makeJob(5, "pr-job", map[string]any{"run_id": int64(501)})
			other := makeJob(31, "other-job", map[string]any{"run_id": int64(502)})
			h.forge.Jobs = []map[string]any{pr, other}
			h.forge.Runs = []map[string]any{prRun(1), v.run}

			h.tick(0)
			if got := claimedHandle(t, h.stateDir, h.id); got != "pr-job" {
				t.Fatalf("claimed %q, want the older PR job", got)
			}
		})
	}
}

// A v15-shaped jobs response (no run_id) behaves exactly as today: oldest-first and zero extra calls.
func TestPushOrder_v15ShapedResponseBehavesAsToday(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{
		makeJob(9, "second", nil),
		makeJob(5, "first", nil),
	}
	h.tick(0)
	if got := claimedHandle(t, h.stateDir, h.id); got != "first" {
		t.Fatalf("claimed %q, want oldest-first", got)
	}
	if paths := probePaths(h.forge); len(paths) != 0 {
		t.Fatalf("expected zero run probes without run_id, got %v", paths)
	}
}

// At most pushProbeMax runs are probed per tick; jobs past the cap stay unclassified (oldest-first).
func TestPushOrder_probeCapPerTick(t *testing.T) {
	h := newDispHarness(t)
	var jobs []map[string]any
	var runs []map[string]any
	for i := int64(1); i <= 18; i++ {
		jobs = append(jobs, makeJob(i, fmt.Sprintf("job-%d", i), map[string]any{"run_id": 500 + i}))
		if i == 18 {
			runs = append(runs, makeRun(i, nil)) // the push job sits past the cap
		} else {
			runs = append(runs, prRun(i))
		}
	}
	h.forge.Jobs = jobs
	h.forge.Runs = runs

	h.tick(0)
	if got := claimedHandle(t, h.stateDir, h.id); got != "job-1" {
		t.Fatalf("claimed %q, want oldest-first (the push job was not probed)", got)
	}
	if n := len(probePaths(h.forge)); n != pushProbeMax {
		t.Fatalf("probed %d runs, want the cap %d", n, pushProbeMax)
	}
}

// Classifications are cached per job id, and a probe error ends the pass without failing it.
func TestPushOrder_cacheAndFailFast(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Runs = []map[string]any{prRun(1), prRun(2)}
	jobs := []JobRow{
		{ID: 1, Handle: "a", RepoID: testRepoID, RunID: 501},
		{ID: 2, Handle: "b", RepoID: testRepoID, RunID: 502},
	}

	h.queue.classifyPushJobs(jobs)
	h.queue.classifyPushJobs(jobs)
	if n := len(probePaths(h.forge)); n != 2 {
		t.Fatalf("probed %d runs across two passes, want 2 (cached): %v", n, probePaths(h.forge))
	}

	h2 := newDispHarness(t)
	h2.forge.Runs = []map[string]any{prRun(1), prRun(2)}
	h2.forge.ReplyOnce("GET", testRepositoryPath+"/actions/runs/501", 503, nil, nil)
	h2.queue.classifyPushJobs(jobs)
	if paths := probePaths(h2.forge); len(paths) != 1 || !strings.HasSuffix(paths[0], "/501") {
		t.Fatalf("expected only the failing job probed, got %v", paths)
	}
	h2.forge.ReplyOnce("GET", testRepositoryPath+"/actions/runs/501", 503, nil, nil)
	h2.queue.classifyPushJobs(jobs)
	if paths := probePaths(h2.forge); len(paths) != 2 || strings.Contains(strings.Join(paths, ","), "/502") {
		t.Fatalf("expected a retry of 501 and still no probe of 502, got %v", paths)
	}
}

// Ordering may differ from the trust verdict: an ordered-first push that turns out untrusted
// still goes through the normal trust path and gets no credentials.
func TestPushOrder_orderedFirstUntrustedJobGetsNoCredentials(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	hermes := map[string]any{"id": testHermesID, "login": "hermes"}
	th.forge.Runs = []map[string]any{
		prRun(1), // 501: the older PR job's run
		makeRun(3, map[string]any{"trigger_user": hermes}), // 503: hermes push to master (probe)
		makeRun(7, map[string]any{"trigger_user": hermes}), // 507: hermes push (task 71 -> run 7, trust)
	}
	pr := makeJob(14, "pr-job", map[string]any{"run_id": int64(501)})
	push := makeJob(31, "push-job", map[string]any{"run_id": int64(503)})
	th.forge.Jobs = []map[string]any{pr, push}

	th.tick(0)
	if got := claimedHandle(t, th.stateDir, th.id); got != "push-job" {
		t.Fatalf("claimed %q, want the push job ordered first", got)
	}
	th.system.Set("", unitStateOpts{Active: "active"})
	th.forge.Jobs = []map[string]any{mergeMap(push, map[string]any{"status": "running", "task_id": int64(71)})}
	th.tick(poll)

	assertDeliveredEmpty(t, th)
	if !strings.Contains(th.logs.String(), "untrusted: run #7 (push user not in the trust allowlist)") {
		t.Fatalf("missing untrusted verdict: %s", th.logs.String())
	}
}

// The positive companion: an ordered-first trusted push still delivers its credentials.
func TestPushOrder_orderedFirstTrustedPushGetsCredentials(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.forge.Runs = []map[string]any{
		prRun(1),        // 501: the older PR job's run
		makeRun(3, nil), // 503: manjo push to master (probe and trust)
		makeRun(7, nil), // 507: task 71 -> run 7
	}
	pr := makeJob(14, "pr-job", map[string]any{"run_id": int64(501)})
	push := makeJob(31, "push-job", map[string]any{"run_id": int64(503)})
	th.forge.Jobs = []map[string]any{pr, push}

	th.tick(0)
	if got := claimedHandle(t, th.stateDir, th.id); got != "push-job" {
		t.Fatalf("claimed %q, want the push job ordered first", got)
	}
	th.system.Set("", unitStateOpts{Active: "active"})
	th.forge.Jobs = []map[string]any{mergeMap(push, map[string]any{"status": "running", "task_id": int64(71)})}
	th.tick(poll)

	assertDeliveredStandard(t, th)
	if !strings.Contains(th.logs.String(), "trusted: run #7 (push)") {
		t.Fatalf("missing trusted verdict: %s", th.logs.String())
	}
}
