package main

import (
	"encoding/json"
	"strings"
	"testing"
)

// Only refs/heads/<default> is trusted. prettyref is the short name, so a tag named like the default branch
// looks the same, and Forgejo's ExpandRef resolves a dispatch on "master" to the tag first when both exist.
// The server-set event_payload carries the full ref for pushes and dispatches.

func payload(ref string) string {
	raw, _ := json.Marshal(map[string]any{"ref": ref})
	return string(raw)
}

func TestTrustedJob_push_and_dispatch_need_the_default_branch_ref(t *testing.T) {
	dispatch := map[string]any{"event": "", "trigger_event": "workflow_dispatch"}
	cases := []struct {
		name    string
		fields  map[string]any
		reason  string
		trusted bool
	}{
		{"push to the default branch", map[string]any{"event_payload": payload("refs/heads/master")}, "", true},
		{"dispatch on the default branch", mergeMap(dispatch, map[string]any{"event_payload": payload("refs/heads/master")}), "", true},
		{"dispatch with the API's empty event", mergeMap(dispatch, map[string]any{"event": "", "event_payload": payload("refs/heads/master")}), "", true},
		{"push of a tag named like the default branch", map[string]any{"event_payload": payload("refs/tags/master")}, "push ref is not the default branch", false},
		{"dispatch resolved to that tag", mergeMap(dispatch, map[string]any{"event_payload": payload("refs/tags/master")}), "dispatch ref is not the default branch", false},
		{"short ref", map[string]any{"event_payload": payload("master")}, "push ref is not the default branch", false},
		{"suffix only", map[string]any{"event_payload": payload("refs/heads/x/master")}, "push ref is not the default branch", false},
		{"other case", map[string]any{"event_payload": payload("refs/heads/Master")}, "push ref is not the default branch", false},
		{"empty payload", map[string]any{"event_payload": "{}"}, "push ref is not the default branch", false},
		{"payload not JSON", map[string]any{"event_payload": "ref=refs/heads/master"}, "push ref is not the default branch", false},
		{"payload not a string", map[string]any{"event_payload": map[string]any{"ref": "refs/heads/master"}}, "push ref is not the default branch", false},
		{"payload missing", map[string]any{"event_payload": nil}, "push ref is not the default branch", false},
		{"ref not a string", mergeMap(dispatch, map[string]any{"event_payload": `{"ref":["refs/heads/master"]}`}), "dispatch ref is not the default branch", false},
		// Checked after the trigger user: a tag push by anyone else is refused for who pushed it.
		{"tag push by another user", map[string]any{"trigger_user": map[string]any{"id": testHermesID, "login": "hermes"}, "event_payload": payload("refs/tags/master")}, "push user not in the trust allowlist", false},
		{"tag dispatch by another user", mergeMap(dispatch, map[string]any{"trigger_user": map[string]any{"id": testHermesID, "login": "hermes"}, "event_payload": payload("refs/tags/master")}), "dispatch user not in the trust allowlist", false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			th := newTrustHarness(t, trustBuildOpts{})
			th.forge.Runs = []map[string]any{makeRun(0, tc.fields)}
			th.boot()
			th.pickUp(71, poll)
			if tc.trusted {
				assertDeliveredStandard(t, th)
				return
			}
			assertDeliveredEmpty(t, th)
			if !strings.Contains(th.logs.String(), "untrusted: run #7 ("+tc.reason+")") {
				t.Fatalf("expected %q, got %s", tc.reason, th.logs.String())
			}
		})
	}
}

// Schedules carry a schedule payload without a ref; they only come from default-branch pushes and are unaffected.
func TestTrustedJob_schedules_do_not_need_a_payload_ref(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{Pool: mustPool(t, "ugalabugala", schedulePoolMap(nil))})
	th.forge.Runs = []map[string]any{makeRun(0, map[string]any{
		"trigger_event": "schedule", "ScheduleID": int64(3), "trigger_user": map[string]any{"id": int64(actionsUser)},
		"event_payload": `{"action":"created"}`,
	})}
	th.boot()
	th.pickUp(71, poll)
	assertDeliveredStandard(t, th)
}
