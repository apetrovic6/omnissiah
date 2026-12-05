package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestDispatcher_missed_pickup_count_escalates_across_slots(t *testing.T) {
	h := newDispHarness(t)
	held := makeJob(1, "held", nil)
	h.forge.Jobs = []map[string]any{held}
	h.tick(0)
	h.missPickup()

	peer, sys2 := h.secondSlot()
	h.clock.Now += unpickedBackoff
	if _, err := peer.Tick(); err != nil {
		t.Fatal(err)
	}
	if peer.Queues[0].Store.Data.Active.Handle != "held" {
		t.Fatal("expected peer to claim held")
	}
	sys2.Set("", unitStateOpts{Active: "active"})
	h.clock.Now += poll
	if _, err := peer.Tick(); err != nil {
		t.Fatal(err)
	}
	sys2.SetDefault()
	h.clock.Now += poll
	if _, err := peer.Tick(); err != nil {
		t.Fatal(err)
	}
	data := peer.Queues[0].Store.Data
	if data.Active != nil {
		t.Fatal("expected peer active nil")
	}
	delay := int64(2 * unpickedBackoff)
	if data.Unpicked["held"].Count != 2 || data.Unpicked["held"].RetryAt != h.clock.Wall()+float64(delay) {
		t.Fatalf("peer unpicked = %+v", data.Unpicked["held"])
	}
	if !strings.Contains(h.logs.String(), "VM ended without pickup (2)") {
		t.Fatal("missing peer log")
	}
	h.tick(float64(delay - 1))
	if len(h.system.Mutations("start")) != 1 {
		t.Fatal("slot 1 booted early")
	}
	h.tick(1)
	if len(h.system.Mutations("start")) != 2 {
		t.Fatal("slot 1 did not boot after shared delay")
	}
	h.missPickup()
	if h.state().Unpicked["held"].Count != 3 || !strings.Contains(h.logs.String(), fmt.Sprintf("retry in %ds", 4*unpickedBackoff)) {
		t.Fatal("expected count 3")
	}
}

func TestDispatcher_retry_time_beyond_the_cap_is_a_clock_step_and_does_not_hold_the_job(t *testing.T) {
	h := newDispHarness(t)
	waiting := makeJob(0, "", nil)
	handle := waiting["handle"].(string)
	h.forge.Jobs = []map[string]any{waiting}
	h.tick(0)
	h.missPickup()

	raw := h.rawStateMap()
	raw["unpicked"] = map[string]any{
		handle: map[string]any{
			"count":    1,
			"retry_at": h.clock.Wall() + 30*24*60*60,
		},
	}
	encoded, _ := json.Marshal(raw)
	if err := os.WriteFile(filepath.Join(h.stateDir, "state.json"), encoded, 0o600); err != nil {
		t.Fatal(err)
	}
	h.restart()
	h.tick(0)
	if len(h.system.Mutations("start")) != 2 || h.state().Active.Handle != handle {
		t.Fatal("clock-stepped retry_at should not hold job")
	}
}

func TestDispatcher_held_job_is_deferred_for_every_slot_while_other_jobs_run(t *testing.T) {
	h := newDispHarness(t)
	held := makeJob(1, "held", nil)
	other := makeJob(2, "other", nil)
	h.forge.Jobs = []map[string]any{held}
	h.tick(0)
	h.missPickup()
	if _, ok := h.state().Unpicked["held"]; !ok {
		t.Fatal("expected held in unpicked")
	}
	h.forge.Jobs = []map[string]any{held, other}
	peer, sys2 := h.secondSlot()
	if _, err := peer.Tick(); err != nil {
		t.Fatal(err)
	}
	if peer.Queues[0].Store.Data.Active.Handle != "other" || len(sys2.Mutations("start")) != 1 {
		t.Fatal("peer should skip held and run other")
	}
	h.tick(0)
	if h.state().Active != nil || len(h.system.Mutations("start")) != 1 || len(h.forge.Paths("POST")) != 2 {
		t.Fatal("slot 1 should stay idle")
	}
	h.tick(unpickedBackoff - 1)
	if len(h.system.Mutations("start")) != 1 {
		t.Fatal("booted early")
	}
	h.tick(1)
	if h.state().Active.Handle != "held" || len(h.system.Mutations("start")) != 2 {
		t.Fatal("expected slot 1 to claim held after backoff")
	}
}

func TestDispatcher_unblocked_job_is_claimed_by_any_slot_and_runs(t *testing.T) {
	h := newDispHarness(t)
	held := makeJob(1, "held", nil)
	h.forge.Jobs = []map[string]any{held}
	h.tick(0)
	h.missPickup()

	peer, sys2 := h.secondSlot()
	h.clock.Now += unpickedBackoff - 1
	if _, err := peer.Tick(); err != nil {
		t.Fatal(err)
	}
	if peer.Queues[0].Store.Data.Active != nil || len(sys2.Mutations("start")) != 0 {
		t.Fatal("peer booted early")
	}
	h.clock.Now += 1
	if _, err := peer.Tick(); err != nil {
		t.Fatal(err)
	}
	if peer.Queues[0].Store.Data.Active.Handle != "held" || len(sys2.Mutations("start")) != 1 {
		t.Fatal("peer should claim held")
	}

	polls := countPath(h.forge.Paths("GET"), testJobsPath)
	posts := len(h.forge.Paths("POST"))
	h.tick(poll)
	if countPath(h.forge.Paths("GET"), testJobsPath) != polls+1 || len(h.forge.Paths("POST")) != posts ||
		h.state().Active != nil || len(h.system.Mutations("start")) != 1 ||
		strings.Contains(h.logs.String(), "slotctl observe failed") {
		t.Fatal("slot 1 should respect peer claim")
	}
	if _, ok := h.state().Unpicked["held"]; !ok {
		t.Fatal("slot 1 keeps unpicked while queued")
	}

	h.forge.Jobs = []map[string]any{makeJob(1, "held", map[string]any{"status": "running", "task_id": int64(71)})}
	peer2, sys2Again := h.secondSlot()
	sys2Again.Set("", unitStateOpts{Active: "active"})
	// Preservestaged run marker already on disk for ryza-eph-2.
	h.clock.Now += poll
	if _, err := peer2.Tick(); err != nil {
		t.Fatal(err)
	}
	h.forge.Jobs = []map[string]any{}
	sys2Again.SetDefault()
	h.clock.Now += poll
	if _, err := peer2.Tick(); err != nil {
		t.Fatal(err)
	}
	if peer2.Queues[0].Store.Data.Active != nil || len(sys2Again.Mutations("start")) != 0 {
		t.Fatal("peer2 should finish resumed run without starting again")
	}
	if strings.Count(h.logs.String(), "VM ended without pickup") != 1 {
		t.Fatal("unexpected extra missed pickup")
	}
	h.tick(poll)
	if _, hasUnpicked := h.rawStateMap()["unpicked"]; hasUnpicked {
		t.Fatal("expected unpicked omitted once job leaves")
	}
}

func TestDispatcher_missed_pickup_count_from_older_dispatcher_carries_over(t *testing.T) {
	h := newDispHarness(t)
	waiting := makeJob(0, "", nil)
	handle := waiting["handle"].(string)
	h.forge.Jobs = []map[string]any{waiting}
	h.tick(0)
	h.missPickup()

	raw := h.rawStateMap()
	raw["unpicked"] = map[string]any{handle: 2}
	encoded, _ := json.Marshal(raw)
	_ = os.WriteFile(filepath.Join(h.stateDir, "state.json"), encoded, 0o600)

	h.restart()
	h.tick(0)
	if len(h.system.Mutations("start")) != 2 {
		t.Fatal("migrated count 2 should be due immediately")
	}
	h.missPickup()
	delay := int64(unpickedBackoff * 4)
	if !strings.Contains(h.logs.String(), "VM ended without pickup (3); job still waiting") ||
		h.state().Unpicked[handle].Count != 3 ||
		h.state().Unpicked[handle].RetryAt != h.clock.Wall()+float64(delay) {
		t.Fatalf("legacy unpicked carryover failed: %+v", h.state().Unpicked)
	}
}

func TestDispatcher_leftover_support_units_stopped_before_scrub_and_delete(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	h.leaveImages()
	h.system.Set("", unitStateOpts{Pending: "72"})
	for _, u := range h.id.Support {
		h.system.Set(u, unitStateOpts{Active: "active"})
	}
	h.restart()
	h.tick(7)
	if len(h.system.Mutations("stop")) != 0 {
		t.Fatal("must not stop support while VM pending")
	}
	h.system.SetDefault()
	h.tick(7)
	stops := h.system.Mutations("stop")
	if len(stops) != 1 {
		t.Fatalf("stops = %v", stops)
	}
	for _, req := range []string{
		"microvm-tap-interfaces@ryza-eph-1.service",
		"microvm-virtiofsd@ryza-eph-1.service",
		"microvm-set-booted@ryza-eph-1.service",
	} {
		if !slices.Contains(stops[0], req) {
			t.Fatalf("missing %s in %v", req, stops[0])
		}
	}
	if len(h.forge.Paths("DELETE")) != 0 || !fileExists(h.credentialDir) {
		t.Fatal("must wait for support units to stop before scrub/DELETE")
	}
	for _, u := range h.id.Support {
		h.system.Set(u, unitStateOpts{})
	}
	h.tick(7)
	h.assertScrubbed()
	if !slices.Equal(h.forge.Paths("DELETE"), []string{testRunnersPath + "/100"}) {
		t.Fatal("expected DELETE after support units stopped")
	}
}

func TestDispatcher_recheck_vm_after_support_status_prevents_a_racy_stop_and_scrub(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	h.system.SetDefault()
	h.system.Set(h.id.Support[0], unitStateOpts{Active: "active"})
	lastSup := h.id.Support[len(h.id.Support)-1]
	h.system.OnShow = func(unit string) {
		if unit == lastSup {
			h.system.Set("", unitStateOpts{Pending: "73"})
		}
	}
	h.tick(7)
	if len(h.system.Mutations("stop")) != 0 || len(h.forge.Paths("DELETE")) != 0 || !fileExists(h.credentialDir) {
		t.Fatal("racy VM activation must prevent support stop and scrub")
	}
}

func TestDispatcher_scrubs_exact_files_and_crashed_staging_but_refuses_unexpected_files(t *testing.T) {
	h := newDispHarness(t)
	h.leaveImages()
	declared := filepath.Join(h.vmDir, "current")
	_ = os.Symlink("declaration", declared)
	_ = os.MkdirAll(h.credentialDir, 0o700)
	unexpected := filepath.Join(h.credentialDir, "do-not-delete")
	_ = os.WriteFile(unexpected, nil, 0o600)
	_ = os.WriteFile(filepath.Join(h.credentialDir, "runner-token"), []byte(testToken), 0o600)
	_ = os.MkdirAll(h.staging, 0o700)
	_ = os.WriteFile(filepath.Join(h.staging, "runner-token"), []byte(testToken), 0o600)
	sibling := filepath.Join(filepath.Dir(h.credentialDir), "other-vm")
	_ = os.MkdirAll(sibling, 0o700)

	h.tick(0)
	if !isSymlink(declared) || !isRegularFile(unexpected) || !fileExists(sibling) {
		t.Fatal("unexpected deletion of preserved entries")
	}
	if fileExists(filepath.Join(h.credentialDir, "runner-token")) ||
		fileExists(h.staging) ||
		fileExists(filepath.Join(h.vmDir, "var.img")) ||
		len(h.forge.RecordedCalls()) != 0 {
		t.Fatal("scrub with unexpected file did not behave as expected")
	}
}

func TestDispatcher_missing_host_pat_does_not_prevent_local_cleanup(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	h.leaveImages()
	h.system.SetDefault()
	_ = os.Remove(h.patFile)
	h.restart()
	h.tick(0)
	h.assertScrubbed()
	if h.state().Active.Phase != "cleanup" ||
		!strings.Contains(h.logs.String(), "forgejo-pat-ugalabugala credential is unavailable") ||
		len(h.forge.Paths("DELETE")) != 0 {
		t.Fatal("expected local scrub into cleanup phase")
	}
	_ = os.WriteFile(h.patFile, []byte(testPAT), 0o600)
	h.tick(7)
	if h.state().Active != nil {
		t.Fatal("expected remote cleanup once PAT restored")
	}
}

func TestDispatcher_malformed_registration_token_keeps_known_runner_for_cleanup(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	runnerID := h.forge.AddRunner("fake-known-runner", nil)
	h.forge.ReplyOnce("POST", testRunnersPath, 201, map[string]any{"uuid": uuidFor(runnerID), "id": runnerID}, nil)
	h.tick(0)
	if h.state().Active.Phase != "registered" || len(h.system.Mutations("")) != 0 {
		t.Fatal("expected registered phase with no systemd mutations")
	}
	h.assertScrubbed()
	h.tick(7)
	if !slices.Equal(h.forge.Paths("DELETE"), []string{fmt.Sprintf("%s/%d", testRunnersPath, runnerID)}) ||
		!slices.Equal(h.forge.Paths("POST"), []string{testRunnersPath}) {
		t.Fatal("expected unused runner deleted")
	}
}

func TestDispatcher_crash_after_stage_before_start_intent_scrubs_without_booting(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.queue.Store.SaveHook = func(patch StorePatch) error {
		if patch.SetActive && patch.Active != nil && patch.Active.Phase == "start" {
			return errSimulatedCrash{}
		}
		return nil
	}
	if _, err := h.dispatcher.Tick(); err == nil {
		t.Fatal("expected simulated crash")
	}
	if !fileExists(h.credentialDir) || h.state().Active.Phase != "registered" {
		t.Fatal("expected staged and registered")
	}
	h.restart()
	h.tick(7)
	h.assertScrubbed()
	if len(h.system.Mutations("")) != 0 || !slices.Equal(h.forge.Paths("DELETE"), []string{testRunnersPath + "/100"}) {
		t.Fatal("expected scrub and DELETE without boot")
	}
}

func TestDispatcher_crash_after_post_discovers_and_deletes_exact_owned_runner(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.queue.Store.SaveHook = func(patch StorePatch) error {
		if patch.SetActive && patch.Active != nil && patch.Active.Phase == "registered" {
			return errSimulatedCrash{}
		}
		return nil
	}
	if _, err := h.dispatcher.Tick(); err == nil {
		t.Fatal("expected simulated crash")
	}
	orig := h.state().Active
	if orig.Phase != "intent" {
		t.Fatalf("phase = %q", orig.Phase)
	}
	h.restart()
	h.tick(0)
	if !slices.Equal(h.forge.Paths("DELETE"), []string{testRunnersPath + "/100"}) ||
		!slices.Equal(h.forge.Paths("POST"), []string{testRunnersPath}) ||
		len(h.system.Mutations("")) != 0 || len(h.state().Ambiguous) != 0 {
		t.Fatal("expected exact owned runner discovered and deleted")
	}
}

func TestDispatcher_late_ambiguous_post_rescans_pages_and_deletes_only_exact_matches(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.forge.ReplyOnce("POST", testRunnersPath, 502, map[string]any{"secret_echo": testToken}, nil)
	h.tick(0)
	orig := h.state().Active
	h.tick(inventoryPoll)
	if amb, ok := h.state().Ambiguous[orig.Handle]; !ok || amb.Name != orig.Name || amb.Runners != nil {
		t.Fatalf("ambiguous = %+v", h.state().Ambiguous)
	}
	if !slices.Equal(h.forge.Paths("POST"), []string{testRunnersPath}) || len(h.forge.Paths("DELETE")) != 0 {
		t.Fatal("unexpected POST/DELETE")
	}

	sink := newFakeForge(t, fakeForgeOpts{})
	h.forge.PageSize = 2
	h.forge.NextLink = sink.URL() + "/must-not-forward-authorization"
	name := orig.Name
	h.forge.AddRunner(name+"-not-exact", nil)
	match1 := h.forge.AddRunner(name, nil)
	h.forge.AddRunner(name, map[string]any{"owner_id": testOwnerID + 1})
	h.forge.AddRunner(name, map[string]any{"ephemeral": false})
	h.forge.AddRunner(name, map[string]any{"repo_id": testRepoID})
	match2 := h.forge.AddRunner(name, nil)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil), makeJob(2, "different-job", nil)}

	h.tick(inventoryPoll)
	if len(sink.RecordedCalls()) != 0 {
		t.Fatal("followed Link URL!")
	}
	if !slices.Contains(h.forge.Paths("GET"), listPath(2)) || !slices.Contains(h.forge.Paths("GET"), listPath(3)) {
		t.Fatal("expected pagination GETs")
	}
	wantDel := []string{fmt.Sprintf("%s/%d", testRunnersPath, match1), fmt.Sprintf("%s/%d", testRunnersPath, match2)}
	if !slices.Equal(h.forge.Paths("DELETE"), wantDel) {
		t.Fatalf("DELETE = %v, want %v", h.forge.Paths("DELETE"), wantDel)
	}
	if len(h.state().Ambiguous) != 0 || h.state().Active.Handle != "different-job" || h.forge.RunnerCount() != 5 {
		t.Fatal("post-recovery state mismatch")
	}
}

type interceptPostCrash struct {
	base http.RoundTripper
}

func (rt interceptPostCrash) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.Method == "POST" {
		panic(errSimulatedCrash{})
	}
	return rt.base.RoundTrip(req)
}

type interceptDeleteCrash struct {
	base http.RoundTripper
}

func (rt interceptDeleteCrash) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.Method == "DELETE" {
		panic(errSimulatedCrash{})
	}
	return rt.base.RoundTrip(req)
}

func TestDispatcher_unresolved_empty_inventory_allows_other_handle_not_original(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil), makeJob(2, "other", nil)}
	h.queue.API.Client = newDirectHTTPClient()
	h.queue.API.Client.Transport = interceptPostCrash{base: newDirectHTTPClient().Transport}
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
		t.Fatal("expected crash before POST")
	}
	oldName := h.state().Active.Name
	if len(h.forge.Paths("POST")) != 0 {
		t.Fatal("expected 0 POSTs")
	}
	h.restart()
	h.tick(7)
	if !slices.Equal(h.forge.Paths("POST"), []string{testRunnersPath}) ||
		h.state().Active.Handle != "other" ||
		h.state().Ambiguous["opaque/attempt-1"].Name != oldName {
		t.Fatal("expected other handle dispatched while original stays ambiguous")
	}
}

func TestDispatcher_recovered_ids_are_durable_before_delete_and_replayed_on_404(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.forge.ReplyOnce("POST", testRunnersPath, 403, nil, nil)
	h.tick(0)
	h.forge.ReplyOnce("POST", testRunnersPath, 201, []byte("{broken JSON "+testToken), nil)
	h.tick(7)
	entry := h.state().Active
	if _, ok := h.state().Refusals[entry.Handle]; !ok {
		t.Fatal("expected refusal entry")
	}
	runnerID := h.forge.AddRunner(entry.Name, nil)
	h.queue.API.Client = newDirectHTTPClient()
	h.queue.API.Client.Transport = interceptDeleteCrash{base: newDirectHTTPClient().Transport}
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
		h.tick(inventoryPoll)
	}()
	if !panicked {
		t.Fatal("expected crash on DELETE")
	}
	recovered := h.state().Ambiguous[entry.Handle].Runners
	if recovered == nil || !slices.Equal(*recovered, []RunnerID{{ID: runnerID, UUID: uuidFor(runnerID)}}) || len(h.state().Refusals) != 0 {
		t.Fatalf("durable recovered state mismatch: %+v", h.state())
	}
	h.forge.DeleteRunner(runnerID)
	h.restart()
	h.tick(0)
	if !slices.Equal(h.forge.Paths("DELETE"), []string{fmt.Sprintf("%s/%d", testRunnersPath, runnerID)}) ||
		!strings.Contains(h.logs.String(), "HTTP 404") ||
		len(h.state().Ambiguous) != 0 ||
		len(h.forge.Paths("POST")) != 2 {
		t.Fatal("replay on 404 failed")
	}
}

func TestDispatcher_delete_errors_back_off_after_local_teardown_and_keep_slot_reserved(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil), makeJob(2, "other", nil)}
	h.tick(0)
	h.leaveImages()
	h.system.SetDefault()
	endpoint := testRunnersPath + "/100"
	for _, status := range []int{401, 403, 429, 503} {
		h.forge.ReplyOnce("DELETE", endpoint, status, map[string]any{"error": testToken}, nil)
	}
	steps := []struct {
		advance float64
		status  int
	}{
		{0, 401}, {7, 403}, {14, 429}, {28, 503},
	}
	for i, step := range steps {
		h.tick(step.advance)
		if len(h.forge.Paths("DELETE")) != i+1 || h.state().Active.Phase != "cleanup" || len(h.forge.Paths("POST")) != 1 {
			t.Fatalf("step %d mismatch", i)
		}
		if !strings.Contains(h.logs.String(), fmt.Sprintf("HTTP %d", step.status)) {
			t.Fatalf("step %d missing HTTP %d log", i, step.status)
		}
		h.assertScrubbed()
		h.tick(0)
		if len(h.forge.Paths("DELETE")) != i+1 {
			t.Fatalf("step %d did not back off", i)
		}
	}
	h.forge.DeleteRunner(100)
	h.tick(56)
	if len(h.forge.Paths("DELETE")) != 5 || len(h.forge.Paths("POST")) != 2 ||
		h.state().Active.Handle != "other" || !strings.Contains(h.logs.String(), "HTTP 404") {
		t.Fatal("final cleanup and next job dispatch failed")
	}
}

func TestDispatcher_account_change_blocks_old_id_cleanup_and_new_dispatch(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil), makeJob(2, "other", nil)}
	h.tick(0)
	h.system.SetDefault()
	h.forge.Identity = map[string]any{"login": "manjo", "id": testOwnerID + 1}
	h.tick(0)
	h.assertScrubbed()
	if h.state().Active.Phase != "cleanup" || len(h.forge.Paths("DELETE")) != 0 ||
		len(h.forge.Paths("POST")) != 1 || !strings.Contains(h.logs.String(), "account ID changed") {
		t.Fatal("account ID change check failed")
	}
	h.forge.Identity = map[string]any{"login": "wrong-account", "id": testOwnerID}
	h.tick(7)
	if len(h.forge.Paths("DELETE")) != 0 || !strings.Contains(h.logs.String(), "not the expected manjo account") {
		t.Fatal("wrong account login check failed")
	}
}

func TestDispatcher_timeout_is_ambiguous_and_does_not_repost(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	release := make(chan struct{})
	h.forge.ReplyOnce("POST", testRunnersPath, 201, release, nil)
	h.queue.API.RequestTimeout = 0.2
	h.tick(0)
	close(release)
	h.queue.API.RequestTimeout = 0
	if !strings.Contains(h.logs.String(), "connection failed or timed out") ||
		h.state().Active.Phase != "intent" || len(h.state().Refusals) != 0 {
		t.Fatalf("timeout state mismatch: %+v", h.state())
	}
	h.tick(7)
	if !slices.Equal(h.forge.Paths("POST"), []string{testRunnersPath}) ||
		len(h.system.Mutations("")) != 0 {
		t.Fatal("reposted after timeout")
	}
	if _, ok := h.state().Ambiguous["opaque/attempt-1"]; !ok {
		t.Fatal("expected ambiguous")
	}
}

func TestDispatcher_api_redirect_is_not_followed(t *testing.T) {
	h := newDispHarness(t)
	sink := newFakeForge(t, fakeForgeOpts{})
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.forge.ReplyOnce("POST", testRunnersPath, 307, map[string]any{"message": testPAT}, map[string]string{"Location": sink.URL() + "/outside"})
	h.tick(0)
	if len(sink.RecordedCalls()) != 0 || !strings.Contains(h.logs.String(), "HTTP 307") ||
		len(h.system.Mutations("")) != 0 || h.state().Active != nil ||
		len(h.state().Retired) != 0 || len(h.state().Ambiguous) != 0 ||
		h.state().Refusals["opaque/attempt-1"].Count != 1 {
		t.Fatal("redirect handling mismatch")
	}
}

func TestDispatcher_scope_recovery_resends_same_handle_after_restart(t *testing.T) {
	h := newDispHarness(t)
	queued := makeJob(0, "", nil)
	h.forge.Jobs = []map[string]any{queued}
	h.forge.ReplyOnce("POST", testRunnersPath, 403, map[string]any{"error": testToken}, nil)
	h.tick(0)
	if !strings.Contains(h.logs.String(), "register runner: HTTP 403") ||
		h.state().Active != nil || len(h.state().Ambiguous) != 0 ||
		len(h.state().Retired) != 0 || h.state().Refusals["opaque/attempt-1"].Count != 1 {
		t.Fatal("403 refusal state mismatch")
	}
	h.restart()
	h.tick(0)
	if len(h.forge.Paths("POST")) != 2 || h.state().Active.Handle != "opaque/attempt-1" ||
		len(h.state().Refusals) != 0 || countPath(h.forge.Paths("GET"), listPath(1)) != 1 {
		t.Fatal("scope recovery mismatch")
	}
}

func TestDispatcher_rate_limit_and_http_408_retry_with_global_backoff(t *testing.T) {
	h := newDispHarness(t)
	queued := makeJob(0, "", nil)
	h.forge.Jobs = []map[string]any{queued, makeJob(2, "other", nil)}
	h.forge.ReplyOnce("POST", testRunnersPath, 429, nil, nil)
	h.forge.ReplyOnce("POST", testRunnersPath, 408, nil, nil)
	for _, step := range []struct {
		count   int64
		advance float64
		delay   float64
	}{{1, 0, 7}, {2, 1, 14}} {
		h.tick(step.advance)
		if h.state().Active != nil || len(h.state().Ambiguous) != 0 || len(h.state().Retired) != 0 ||
			h.state().Refusals["opaque/attempt-1"].Count != step.count {
			t.Fatalf("step %+v mismatch", step)
		}
		paths := h.forge.Paths("")
		h.tick(step.delay - 1)
		if !slices.Equal(h.forge.Paths(""), paths) {
			t.Fatal("did not respect API backoff")
		}
	}
	h.tick(1)
	if len(h.forge.Paths("POST")) != 3 || h.state().Active.Handle != "opaque/attempt-1" ||
		len(h.state().Refusals) != 0 || countPath(h.forge.Paths("GET"), listPath(1)) != 1 {
		t.Fatal("third attempt mismatch")
	}
}

func TestDispatcher_refusal_budget_requires_three_refusals_even_after_an_hour(t *testing.T) {
	h := newDispHarness(t)
	handle := "opaque/attempt-1"
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	for range 3 {
		h.forge.ReplyOnce("POST", testRunnersPath, 403, nil, nil)
	}
	h.tick(0)
	h.restart()
	h.tick(3600)
	if len(h.state().Retired) != 0 || h.state().Refusals[handle].Count != 2 {
		t.Fatal("retired after only 2 refusals")
	}
	h.restart()
	h.tick(7)
	if !slices.Equal(h.state().Retired, []string{handle}) || len(h.state().Refusals) != 0 {
		t.Fatal("expected retired on 3rd refusal after 1h")
	}
}

func TestDispatcher_three_early_refusals_do_not_retire_handle_until_full_hour(t *testing.T) {
	h := newDispHarness(t)
	handle := "opaque/attempt-1"
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	for range 4 {
		h.forge.ReplyOnce("POST", testRunnersPath, 429, nil, nil)
	}
	h.tick(0)
	firstAt := h.clock.Wall()
	h.tick(7)
	h.restart()
	h.tick(3592)
	if len(h.state().Retired) != 0 || h.state().Refusals[handle] != (RefusalBudget{Count: 3, FirstAt: firstAt}) {
		t.Fatal("retired before full hour")
	}
	h.restart()
	h.tick(1)
	if !slices.Equal(h.state().Retired, []string{handle}) || h.state().Active != nil || len(h.state().Refusals) != 0 {
		t.Fatal("expected retired at 3600s")
	}
	h.restart()
	h.tick(0)
	if len(h.forge.Paths("POST")) != 4 || countPath(h.forge.Paths("GET"), listPath(1)) != 1 {
		t.Fatal("retired handle should stay retired")
	}
}

func TestDispatcher_refusal_budget_is_per_handle_and_cleared_only_by_valid_absence(t *testing.T) {
	h := newDispHarness(t)
	first := makeJob(0, "", nil)
	second := makeJob(2, "other", nil)
	h.forge.Jobs = []map[string]any{first, second}
	h.forge.ReplyOnce("POST", testRunnersPath, 403, nil, nil)
	h.tick(0)
	h.forge.Jobs = []map[string]any{mergeMap(first, map[string]any{"status": "running", "task_id": int64(71)}), second}
	h.forge.ReplyOnce("POST", testRunnersPath, 429, nil, nil)
	h.tick(7)
	budget := h.state().Refusals
	if len(budget) != 2 || budget["opaque/attempt-1"].Count != 1 || budget["other"].Count != 1 {
		t.Fatalf("budget = %+v", budget)
	}

	_ = os.WriteFile(h.pause, nil, 0o600)
	h.forge.Jobs = []map[string]any{second}
	h.forge.ReplyOnce("GET", testJobsPath, 200, map[string]any{"invalid": true}, nil)
	h.tick(14)
	if len(h.state().Refusals) != 2 {
		t.Fatal("malformed jobs cleared refusal budget")
	}
	h.tick(28)
	if len(h.state().Refusals) != 1 || h.state().Refusals["other"] != budget["other"] || len(h.forge.Paths("POST")) != 2 {
		t.Fatal("expected first cleared on valid absence")
	}

	h.restart()
	_ = os.Remove(h.pause)
	h.forge.Jobs = []map[string]any{first, second}
	h.forge.ReplyOnce("POST", testRunnersPath, 403, nil, nil)
	h.tick(3600)
	if h.state().Refusals["opaque/attempt-1"] != (RefusalBudget{Count: 1, FirstAt: h.clock.Wall()}) ||
		h.state().Refusals["other"] != budget["other"] || len(h.state().Retired) != 0 {
		t.Fatal("reappeared first handle should start fresh refusal budget")
	}
}

func TestDispatcher_inventory_is_throttled_and_never_runs_while_busy(t *testing.T) {
	h := newDispHarness(t)
	orig := makeJob(0, "", nil)
	h.forge.Jobs = []map[string]any{orig, makeJob(2, "other", nil)}
	h.forge.ReplyOnce("POST", testRunnersPath, 502, nil, nil)
	h.tick(0)
	h.tick(7)
	if h.state().Active.Handle != "other" {
		t.Fatal("expected other active")
	}
	intent := h.state().Ambiguous["opaque/attempt-1"]
	later := h.forge.AddRunner(intent.Name, nil)
	h.system.Set("", unitStateOpts{Active: "active"})
	h.tick(inventoryPoll)
	h.tick(busyPoll)
	if countPath(h.forge.Paths("GET"), listPath(1)) != 1 || len(h.forge.Paths("DELETE")) != 0 {
		t.Fatal("inventory ran while busy")
	}
	_ = os.WriteFile(h.pause, nil, 0o600)
	h.system.SetDefault()
	h.tick(7)
	wantDel := []string{testRunnersPath + "/100", fmt.Sprintf("%s/%d", testRunnersPath, later)}
	if !slices.Equal(h.forge.Paths("DELETE"), wantDel) ||
		countPath(h.forge.Paths("GET"), listPath(1)) != 2 ||
		len(h.state().Ambiguous) != 0 || h.state().Active != nil {
		t.Fatal("idle inventory recovery mismatch")
	}
	h.assertScrubbed()
}

func TestDispatcher_absent_handle_expiry_is_durable_and_reappearance_resets_it(t *testing.T) {
	h := newDispHarness(t)
	handle := "opaque/attempt-1"
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.forge.ReplyOnce("POST", testRunnersPath, 502, nil, nil)
	h.tick(0)
	h.forge.Jobs = nil
	h.tick(inventoryPoll)
	started := *h.state().Ambiguous[handle].AbsentSince
	if started != int64(h.clock.Wall()) {
		t.Fatalf("started = %d", started)
	}
	h.restart()
	h.tick(intentExpiry / 2)
	if *h.state().Ambiguous[handle].AbsentSince != started {
		t.Fatal("absent_since changed")
	}
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(poll)
	if h.state().Ambiguous[handle].AbsentSince != nil {
		t.Fatal("expected absent_since cleared on reappearance")
	}
	h.forge.Jobs = nil
	h.tick(poll)
	if h.state().Ambiguous[handle].AbsentSince != nil {
		t.Fatal("absent_since set without fresh inventory")
	}
	h.tick(inventoryPoll - 2*poll)
	if *h.state().Ambiguous[handle].AbsentSince != int64(h.clock.Wall()) {
		t.Fatal("expected new absent_since")
	}
	h.restart()
	h.tick(intentExpiry - 1)
	if _, ok := h.state().Ambiguous[handle]; !ok {
		t.Fatal("expired 1s early")
	}
	h.restart()
	h.tick(1)
	if len(h.state().Ambiguous) != 0 || len(h.forge.Paths("POST")) != 1 || !strings.Contains(h.logs.String(), "expired registration intent") {
		t.Fatal("expected intent expired at 24h")
	}
}

func TestDispatcher_expiry_requires_complete_successful_inventories_and_jobs(t *testing.T) {
	h := newDispHarness(t)
	handle := "opaque/attempt-1"
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.forge.ReplyOnce("POST", testRunnersPath, 502, nil, nil)
	h.tick(0)
	h.forge.Jobs = nil
	h.forge.ReplyOnce("GET", listPath(1), 502, nil, nil)
	h.tick(inventoryPoll)
	if h.state().Ambiguous[handle].AbsentSince != nil {
		t.Fatal("absent_since set on failed inventory")
	}
	for range 5 {
		h.tick(poll)
	}
	if countPath(h.forge.Paths("GET"), listPath(1)) != 2 || strings.Contains(h.logs.String(), "unresolved registration(s)") {
		t.Fatal("inventory cooldown violated")
	}
	h.tick(inventoryPoll - 5*poll)
	if *h.state().Ambiguous[handle].AbsentSince != int64(h.clock.Wall()) {
		t.Fatal("expected absent_since after successful inventory")
	}
	h.forge.ReplyOnce("GET", listPath(1), 200, []any{}, map[string]string{
		"X-Total-Count": "1",
		"Link":          `<ignored>; rel="next"`,
	})
	h.tick(intentExpiry)
	if _, ok := h.state().Ambiguous[handle]; !ok {
		t.Fatal("expired despite inconsistent pagination")
	}
	h.forge.ReplyOnce("GET", testJobsPath, 503, nil, nil)
	h.tick(inventoryPoll)
	if _, ok := h.state().Ambiguous[handle]; !ok {
		t.Fatal("expired despite failed jobs")
	}
	h.tick(poll)
	if _, ok := h.state().Ambiguous[handle]; !ok {
		t.Fatal("expired without inventory_ok")
	}
	h.tick(inventoryPoll - poll)
	if len(h.state().Ambiguous) != 0 {
		t.Fatal("expected expired once both inventory and jobs succeed")
	}
}

func TestDispatcher_pause_persists_across_restart_and_does_not_block_known_cleanup(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil), makeJob(2, "other", nil)}
	_ = os.WriteFile(h.pause, nil, 0o600)
	h.tick(0)
	h.tick(7)
	idMsg := "Forgejo PAT identity verified as manjo"
	if strings.Count(h.logs.String(), idMsg) != 1 || len(h.forge.Paths("POST")) != 0 {
		t.Fatal("expected verified once and paused")
	}
	_ = os.Remove(h.pause)
	h.tick(7)
	if !slices.Equal(h.forge.Paths("POST"), []string{testRunnersPath}) {
		t.Fatal("expected POST after unpause")
	}
	h.leaveImages()
	_ = os.WriteFile(h.pause, nil, 0o600)
	h.system.Set("", unitStateOpts{Active: "active"})
	h.forge.Jobs = []map[string]any{makeJob(0, "", map[string]any{"status": "running", "task_id": int64(71)}), makeJob(2, "other", nil)}
	h.tick(7)
	if len(h.forge.Paths("POST")) != 1 {
		t.Fatal("expected still 1 POST")
	}
	h.system.SetDefault()
	h.restart()
	h.tick(7)
	if strings.Count(h.logs.String(), idMsg) != 2 ||
		!slices.Equal(h.forge.Paths("DELETE"), []string{testRunnersPath + "/100"}) ||
		len(h.forge.Paths("POST")) != 1 || h.state().Active != nil {
		t.Fatal("cleanup while paused failed")
	}
	h.assertScrubbed()
	_ = os.Remove(h.pause)
	h.tick(7)
	if len(h.forge.Paths("POST")) != 2 || h.state().Active.Handle != "other" {
		t.Fatal("expected other dispatched after unpause")
	}
}

func TestDispatcher_unknown_systemd_states_and_unowned_vm_fail_closed(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.leaveImages()
	for _, opts := range []unitStateOpts{
		{Loaded: "not-found"},
		{Pending: "unknown"},
		{Active: "maintenance"},
		{Active: "active"},
	} {
		h.system.Set("", opts)
		h.tick(7)
		if len(h.forge.RecordedCalls()) != 0 || len(h.system.Mutations("")) != 0 || !fileExists(filepath.Join(h.vmDir, "var.img")) {
			t.Fatalf("did not fail closed for %+v", opts)
		}
	}
}

func TestDispatcher_lost_state_with_named_runner_and_invalid_state_fail_closed(t *testing.T) {
	h := newDispHarness(t)
	runnerID := h.forge.AddRunner("eph-0123456789ab-ryza-0123456789abcdef0123456789abcdef", nil)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	if !h.forge.HasRunner(runnerID) || !strings.Contains(h.logs.String(), "state.json absent") ||
		len(h.forge.Paths("POST")) != 0 || len(h.forge.Paths("DELETE")) != 0 {
		t.Fatal("lost state with existing runner did not fail closed")
	}
	_ = os.WriteFile(filepath.Join(h.stateDir, "state.json"), []byte(`{"version":999}`), 0o600)
	if err := h.restartErr(); err == nil {
		t.Fatal("expected StateError on version 999")
	}
}

func TestDispatcher_invalid_current_state_fields_fail_closed(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	base := h.rawStateMap()
	baseActive := base["active"].(map[string]any)
	handle := "opaque/attempt-1"

	makeInvalid := func(fn func(m map[string]any)) string {
		raw, _ := json.Marshal(base)
		var cp map[string]any
		_ = json.Unmarshal(raw, &cp)
		fn(cp)
		out, _ := json.Marshal(cp)
		return string(out)
	}

	invalids := []string{
		makeInvalid(func(m map[string]any) { m["active"].(map[string]any)["assigned"] = true }),
		makeInvalid(func(m map[string]any) { m["active"].(map[string]any)["queued_at"] = nil }),
		makeInvalid(func(m map[string]any) {
			m["refusals"] = map[string]any{handle: map[string]any{"count": true, "first_at": h.clock.Wall()}}
		}),
		strings.Replace(makeInvalid(func(m map[string]any) {
			m["refusals"] = map[string]any{handle: map[string]any{"count": 1, "first_at": 999999}}
		}), "999999", "NaN", 1),
		makeInvalid(func(m map[string]any) { m["trust_ids"] = []any{} }),
		makeInvalid(func(m map[string]any) { m["trust_ids"] = map[string]any{"Manjo": testOwnerID} }),
		makeInvalid(func(m map[string]any) { m["trust_ids"] = map[string]any{"manjo": 0} }),
		makeInvalid(func(m map[string]any) { m["trust_ids"] = map[string]any{"bad/login": testOwnerID} }),
		makeInvalid(func(m map[string]any) { m["trust_ids"] = map[string]any{"manjo": true} }),
		makeInvalid(func(m map[string]any) { m["unpicked"] = map[string]any{handle: true} }),
		makeInvalid(func(m map[string]any) { m["unpicked"] = map[string]any{handle: map[string]any{"count": 1}} }),
		makeInvalid(func(m map[string]any) {
			m["unpicked"] = map[string]any{handle: map[string]any{"count": 0, "retry_at": h.clock.Wall()}}
		}),
		makeInvalid(func(m map[string]any) {
			m["unpicked"] = map[string]any{handle: map[string]any{"count": 1, "retry_at": false}}
		}),
		makeInvalid(func(m map[string]any) {
			m["unpicked"] = map[string]any{handle: map[string]any{"count": 1, "retry_at": -1}}
		}),
	}
	_ = baseActive
	for i, inv := range invalids {
		_ = os.WriteFile(filepath.Join(h.stateDir, "state.json"), []byte(inv), 0o600)
		if err := h.restartErr(); err == nil {
			t.Fatalf("invalid case %d did not fail closed: %s", i, inv)
		}
	}

	validWithPins := makeInvalid(func(m map[string]any) {
		m["trust_ids"] = map[string]any{"manjo": testOwnerID, "hermes": testHermesID}
	})
	_ = os.WriteFile(filepath.Join(h.stateDir, "state.json"), []byte(validWithPins), 0o600)
	h.restart()
}
