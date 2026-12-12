package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
)

func TestTrustedJob_deploy_key_list_changing_during_pagination_is_not_trusted_yet(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	var sixty []map[string]any
	for n := int64(1); n <= 60; n++ {
		sixty = append(sixty, map[string]any{"id": n, "read_only": true})
	}
	th.forge.Keys = sixty
	th.boot()
	th.forge.ReplyOnce("GET", keysPath(2), 200, []map[string]any{{"id": int64(60), "read_only": true}}, map[string]string{"X-Total-Count": "61"})
	th.pickUp(71, poll)
	assertDeliveredEmpty(t, th)
	if !strings.Contains(th.logs.String(), "list changed during pagination") {
		t.Fatal("expected list changed error")
	}
}

func TestTrustedJob_only_running_tasks_are_searched(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	var tasks []map[string]any
	for n := int64(0); n < 80; n++ {
		tasks = append(tasks, makeTask(1000+n, 900+n, map[string]any{"status": "success"}))
	}
	tasks = append(tasks, makeTask(0, 0, nil))
	th.forge.Tasks = tasks
	th.boot()
	th.pickUp(71, poll)
	assertDeliveredStandard(t, th)
	if slices.Contains(th.lookups(), tasksPath(2)) {
		t.Fatal("should not page completed tasks")
	}
}

func TestTrustedJob_delivery_errors_give_up_at_the_deadline(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.boot()
	_ = os.Chmod(th.trustDir, 0o755)
	th.pickUp(71, poll)
	if !strings.Contains(th.logs.String(), "delivery pending: trust directory has unexpected ownership or mode") {
		t.Fatal("expected delivery pending")
	}
	th.tick(trustDeadline)
	if !strings.Contains(th.logs.String(), "untrusted: trust lookup gave up after 10 min") {
		t.Fatal("expected gave up")
	}
	lu := len(th.lookups())
	th.tick(poll)
	th.tick(busyPoll)
	if len(th.lookups()) != lu {
		t.Fatal("unexpected lookups after deadline")
	}
	assertDeliveredEmpty(t, th)
}

func TestTrustedJob_gate_off_stops_65_minutes_after_pickup_even_after_restart_and_api_failure(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{HasTrusted: true, Trusted: false})
	if !strings.Contains(th.logs.String(), "trust allowlist configured but trusted jobs are off") {
		t.Fatal("expected warning log")
	}
	th.boot()
	th.tick(3*60 - busyPollFast)
	th.pickUp(71, busyPollFast)
	th.restart()
	_ = os.WriteFile(th.pause, nil, 0o600)
	th.forge.ReplyOnce("GET", testUserPath, 503, nil, nil)
	th.tick(testUntrustedLimit - 1)
	if len(th.system.Mutations("stop")) != 0 {
		t.Fatal("stopped 1s early")
	}
	th.tick(1)
	if len(th.system.Mutations("stop")) != 1 || !strings.Contains(th.logs.String(), "untrusted job reached its 90 min limit") ||
		len(th.lookups()) != 0 || fileExists(th.trustDir) {
		t.Fatal("untrusted limit with gate off failed")
	}
}

func TestTrustedJob_late_pickup_observation_does_not_restart_the_untrusted_budget(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{HasTrusted: true, Trusted: false})
	th.boot()
	th.forge.ReplyOnce("GET", testJobsPath, 503, nil, nil)
	th.tick(poll)
	th.pickUp(71, testUntrustedLimit-poll-1)
	if len(th.system.Mutations("stop")) != 0 {
		t.Fatal("stopped 1s early")
	}
	th.tick(1)
	if len(th.system.Mutations("stop")) != 1 {
		t.Fatal("expected stop based on lastWaitingAt")
	}
}

func TestTrustedJob_pending_trust_becomes_untrusted_then_stops_at_pickup_limit(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.boot()
	th.forge.ReplyOnce("GET", collaboratorsPath(1), 403, nil, nil)
	th.pickUp(71, poll)
	if !strings.Contains(th.logs.String(), "trust lookup pending: Forgejo collaborators: HTTP 403") {
		t.Fatal("expected collaborators 403")
	}
	assertDeliveredEmpty(t, th)
	th.tick(trustDeadline)
	if !strings.Contains(th.logs.String(), "untrusted: trust lookup gave up after 10 min") {
		t.Fatal("expected gave up")
	}
	th.tick(testUntrustedLimit - trustDeadline - 1)
	if len(th.system.Mutations("stop")) != 0 {
		t.Fatal("stopped early")
	}
	assertDeliveredEmpty(t, th)
	th.tick(1)
	th.tick(poll)
	if len(th.system.Mutations("stop")) != 1 {
		t.Fatal("expected stop at pickup limit")
	}
}

func TestTrustedJob_trusted_slot_uses_its_class_deadline_estimate_not_the_untrusted_cap(t *testing.T) {
	for _, estimate := range []int64{stdDeadline, largeDeadline} {
		t.Run(fmt.Sprintf("%d", estimate), func(t *testing.T) {
			th := newTrustHarness(t, trustBuildOpts{})
			th.vmDeadline = estimate
			th.restart()
			th.boot()
			th.pickUp(71, poll)
			th.tick(float64(estimate - poll - 1))
			if strings.Contains(th.logs.String(), "past its recorded deadline") || len(th.system.Mutations("stop")) != 0 {
				t.Fatal("logged deadline early")
			}
			assertDeliveredStandard(t, th)
			th.tick(1)
			if !strings.Contains(th.logs.String(), "past its recorded deadline") || len(th.system.Mutations("stop")) != 0 {
				t.Fatal("expected diagnostic deadline log without stop")
			}
		})
	}
}

func runOrgRound(t *testing.T, runFields map[string]any, schedules bool, users []any, login string, identity map[string]any, protections []map[string]any) *trustHarness {
	t.Helper()
	if users == nil {
		users = []any{"manjo"}
	}
	if login == "" {
		login = "manjo"
	}
	trust := map[string]any{
		"repos": map[string]any{
			strconv.FormatInt(testRepoID, 10): map[string]any{"owner": testOrg, "name": "inanna", "schedules": schedules, "pullRequests": false},
		},
		"users": users,
	}
	p := mustPool(t, "monolith-softworks", orgPoolMap(map[string]any{"login": login, "trust": trust}))
	th := newTrustHarness(t, trustBuildOpts{Pool: p, ForgeOpts: fakeForgeOpts{Scope: testOrg, RepoName: "inanna"}})
	if identity != nil {
		th.forge.Identity = identity
	}
	if protections != nil {
		th.forge.Protections = protections
	}
	repoObj := map[string]any{"id": testRepoID, "name": "inanna", "default_branch": "master", "owner": map[string]any{"id": testOrgID, "login": testOrg}}
	th.forge.Runs = []map[string]any{makeRun(0, mergeMap(map[string]any{"repository": repoObj}, runFields))}
	waiting := makeJob(0, "", map[string]any{"owner_id": testOrgID})
	th.forge.Jobs = []map[string]any{waiting}
	th.tick(0)
	th.system.Set("", unitStateOpts{Active: "active"})
	th.forge.Jobs = []map[string]any{mergeMap(waiting, map[string]any{"status": "running", "task_id": int64(71)})}
	th.tick(poll)
	return th
}

func TestTrustedJob_schedules_are_untrusted_unless_the_repository_opts_in(t *testing.T) {
	// Review probe F1: allowlisted repo without trust.users is a configuration error.
	badOrg := orgPoolMap(map[string]any{
		"trust": mergeMap(orgPoolMap(nil)["trust"].(map[string]any), map[string]any{"users": []any{}}),
	})
	rawBad1, _ := json.Marshal(badOrg)
	decBad1, _ := decodeStrictJSON(rawBad1)
	if _, err := newPoolFromMap("monolith-softworks", decBad1.(map[string]any)); err == nil {
		t.Fatal("expected error on repos without users")
	}

	_ = mustPool(t, "ugalabugala", pilotPoolMap(map[string]any{"sccache": true}))
	badSccache := pilotPoolMap(map[string]any{
		"sccache": true,
		"trust":   map[string]any{"repos": map[string]any{}, "users": []any{}},
	})
	rawBad2, _ := json.Marshal(badSccache)
	decBad2, _ := decodeStrictJSON(rawBad2)
	if _, err := newPoolFromMap("ugalabugala", decBad2.(map[string]any)); err == nil {
		t.Fatal("expected error on sccache without trust repos")
	}

	th1 := runOrgRound(t, map[string]any{"trigger_user": map[string]any{"id": int64(555), "login": "org-member"}}, false, nil, "", nil, nil)
	assertDeliveredEmpty(t, th1)
	if !strings.Contains(th1.logs.String(), "push user not in the trust allowlist") {
		t.Fatal("expected push user refusal")
	}

	schedFields := map[string]any{"trigger_event": "schedule", "ScheduleID": int64(9), "trigger_user": map[string]any{"id": int64(-2), "login": "forgejo-actions"}}
	th2 := runOrgRound(t, schedFields, false, nil, "", nil, nil)
	assertDeliveredEmpty(t, th2)
	if !strings.Contains(th2.logs.String(), "untrusted: run #7 (schedule trust not enabled for this repository)") {
		t.Fatal("expected schedule trust disabled")
	}
	for _, p := range th2.lookups() {
		if strings.HasSuffix(p, "/branch_protections") {
			t.Fatal("unexpected branch_protections lookup")
		}
	}

	outsider := makeProtection("master", map[string]any{"push_whitelist_usernames": []string{"manjo", "org-member"}})
	th3 := runOrgRound(t, schedFields, true, nil, "", nil, []map[string]any{outsider})
	assertDeliveredEmpty(t, th3)
	if !strings.Contains(th3.logs.String(), "default branch protection allows a user outside trust.users") {
		t.Fatal("expected branch protection refusal")
	}

	th4 := runOrgRound(t, schedFields, true, nil, "", nil, nil)
	assertDeliveredStandard(t, th4)
	if !strings.Contains(th4.logs.String(), "trusted: run #7 (schedule)") {
		t.Fatal("expected trusted schedule")
	}
}

func TestTrustedJob_default_branch_protection_must_confine_writers_to_trust_users(t *testing.T) {
	badCases := []struct {
		reason string
		rules  []map[string]any
	}{
		{"default branch has no single branch protection rule of its own", []map[string]any{}},
		{"default branch has no single branch protection rule of its own", []map[string]any{makeProtection("feature", nil)}},
		{"default branch has no single branch protection rule of its own", []map[string]any{makeProtection("master", map[string]any{"rule_name": "mast*", "branch_name": ""})}},
		{"default branch has no single branch protection rule of its own", []map[string]any{makeProtection("master", map[string]any{"rule_name": "*", "branch_name": ""})}},
		{"default branch has no single branch protection rule of its own", []map[string]any{makeProtection("master", nil), makeProtection("Master", nil)}},
		{"default branch protection lets every writer push", []map[string]any{makeProtection("master", map[string]any{"enable_push_whitelist": false})}},
		{"default branch protection lets every writer merge", []map[string]any{makeProtection("master", map[string]any{"enable_merge_whitelist": false})}},
		{"default branch protection has unprotected file patterns", []map[string]any{makeProtection("master", map[string]any{"unprotected_file_patterns": ".forgejo/**"})}},
		{"default branch protection allows a team", []map[string]any{makeProtection("master", map[string]any{"push_whitelist_teams": []string{"writers"}})}},
		{"default branch protection allows a team", []map[string]any{makeProtection("master", map[string]any{"merge_whitelist_teams": []string{"Owners"}})}},
		{"default branch protection allows a user outside trust.users", []map[string]any{makeProtection("master", map[string]any{"merge_whitelist_usernames": []string{"hermes"}})}},
	}
	for i, tc := range badCases {
		t.Run(fmt.Sprintf("bad_%d", i), func(t *testing.T) {
			th := newTrustHarness(t, trustBuildOpts{})
			th.forge.Protections = tc.rules
			th.boot()
			th.pickUp(71, poll)
			assertDeliveredEmpty(t, th)
			if !strings.Contains(th.logs.String(), fmt.Sprintf("untrusted: run #7 (%s)", tc.reason)) {
				t.Fatalf("missing %q in %s", tc.reason, th.logs.String())
			}
		})
	}

	goodCases := [][]map[string]any{
		{makeProtection("Master", nil)},
		{makeProtection("master", map[string]any{"enable_push": false, "push_whitelist_usernames": []string{"hermes"}})},
		{makeProtection("master", map[string]any{"push_whitelist_usernames": []string{}, "merge_whitelist_usernames": []string{"Manjo"}})},
		{makeProtection("master", map[string]any{"rule_name": "*", "branch_name": "", "enable_push_whitelist": false}), makeProtection("master", nil)},
	}
	for i, rules := range goodCases {
		t.Run(fmt.Sprintf("good_%d", i), func(t *testing.T) {
			th := newTrustHarness(t, trustBuildOpts{})
			th.forge.Protections = rules
			th.boot()
			th.pickUp(71, poll)
			assertDeliveredStandard(t, th)
		})
	}

	// Review M1 cases: non-ASCII case folding must never make Go looser than Python.
	// 1. Allowlist username with U+0130 ("hermİs") when "hermis" is in trust.users.
	t.Run("m1_allowlist_u0130", func(t *testing.T) {
		poolMap := pilotPoolMap(nil)
		trustCfg := poolMap["trust"].(map[string]any)
		trustCfg["users"] = []any{"manjo", "hermis"}
		p := mustPool(t, "ugalabugala", poolMap)
		th := newTrustHarness(t, trustBuildOpts{Pool: p})
		th.forge.Users["hermis"] = map[string]any{"id": int64(88), "login": "hermis"}
		th.forge.Protections = []map[string]any{
			makeProtection("master", map[string]any{"merge_whitelist_usernames": []string{"herm\u0130s"}}),
		}
		th.boot()
		th.pickUp(71, poll)
		assertDeliveredEmpty(t, th)
		if !strings.Contains(th.logs.String(), "untrusted: run #7 (default branch protection allows a user outside trust.users)") {
			t.Fatalf("expected allowlist refusal on U+0130, got %s", th.logs.String())
		}
	})

	// 2. Run repository owner login with U+0130 ("MONOLİTH") when pool owner is "monolith" and owner ID matches.
	t.Run("m1_repo_owner_u0130", func(t *testing.T) {
		orgTrust := map[string]any{
			"repos": map[string]any{
				strconv.FormatInt(testRepoID, 10): map[string]any{"owner": "monolith", "name": "inanna", "schedules": false, "pullRequests": false},
			},
			"users": []any{"manjo"},
		}
		p := mustPool(t, "monolith", orgPoolMap(map[string]any{
			"scope": map[string]any{"org": "monolith"},
			"trust": orgTrust,
		}))
		th := newTrustHarness(t, trustBuildOpts{Pool: p, ForgeOpts: fakeForgeOpts{Scope: "monolith", RepoName: "inanna"}})
		repoObj := map[string]any{
			"id":             testRepoID,
			"name":           "inanna",
			"default_branch": "master",
			"owner":          map[string]any{"id": testOrgID, "login": "MONOL\u0130TH"},
		}
		th.forge.Runs = []map[string]any{makeRun(0, map[string]any{"repository": repoObj})}
		waiting := makeJob(0, "", map[string]any{"owner_id": testOrgID})
		th.forge.Jobs = []map[string]any{waiting}
		th.tick(0)
		th.system.Set("", unitStateOpts{Active: "active"})
		th.forge.Jobs = []map[string]any{mergeMap(waiting, map[string]any{"status": "running", "task_id": int64(71)})}
		th.tick(poll)
		assertDeliveredEmpty(t, th)
		if !strings.Contains(th.logs.String(), "untrusted: run #7 (repository mismatch)") {
			t.Fatalf("expected repository mismatch on U+0130 owner login, got %s", th.logs.String())
		}
	})

	// 3 & 4. Branch protection rules with strasse / straße (U+00DF) and non-ASCII default branch.
	branchUnicodeCases := []struct {
		name          string
		defaultBranch string
		rules         []map[string]any
	}{
		{
			name:          "m1_strasse_plus_strasse_eszet",
			defaultBranch: "strasse",
			rules: []map[string]any{
				makeProtection("strasse", nil),
				makeProtection("stra\u00dfe", map[string]any{"enable_push_whitelist": false}),
			},
		},
		{
			name:          "m1_non_ascii_default_branch_eszet",
			defaultBranch: "stra\u00dfe",
			rules:         []map[string]any{makeProtection("stra\u00dfe", nil)},
		},
		{
			name:          "m1_ascii_branch_only_eszet_rule",
			defaultBranch: "strasse",
			rules:         []map[string]any{makeProtection("stra\u00dfe", nil)},
		},
	}
	for _, tc := range branchUnicodeCases {
		t.Run(tc.name, func(t *testing.T) {
			th := newTrustHarness(t, trustBuildOpts{})
			repoObj := map[string]any{
				"id":             testRepoID,
				"name":           testRepoName,
				"default_branch": tc.defaultBranch,
				"owner":          map[string]any{"id": testOwnerID, "login": "manjo"},
			}
			th.forge.Runs = []map[string]any{makeRun(0, map[string]any{
				"repository": repoObj,
				"prettyref":  tc.defaultBranch,
			})}
			th.forge.Protections = tc.rules
			th.boot()
			th.pickUp(71, poll)
			assertDeliveredEmpty(t, th)
			if !strings.Contains(th.logs.String(), "untrusted: run #7 (default branch has no single branch protection rule of its own)") {
				t.Fatalf("expected single-rule refusal for %s, got %s", tc.name, th.logs.String())
			}
		})
	}
}

func TestTrustedJob_unreadable_branch_protection_fails_closed_after_the_deadline(t *testing.T) {
	replies := []struct {
		status int
		body   any
	}{
		{403, map[string]any{"message": "forbidden"}},
		{200, map[string]any{"rules": []any{}}},
		{200, []any{makeProtection("master", map[string]any{"enable_push": "yes"})}},
		{200, []any{map[string]any{"branch_name": "master"}}},
	}
	for i, rep := range replies {
		t.Run(fmt.Sprintf("case_%d", i), func(t *testing.T) {
			th := newTrustHarness(t, trustBuildOpts{})
			th.boot()
			for range 2 {
				th.forge.ReplyOnce("GET", testProtectionsPath, rep.status, rep.body, nil)
			}
			th.pickUp(71, poll)
			if !strings.Contains(th.logs.String(), "trust lookup pending: Forgejo branch protections") {
				t.Fatal("expected pending protections error")
			}
			assertDeliveredEmpty(t, th)
			if rep.status == 403 {
				th.forge.Protections = nil
			}
			th.tick(trustDeadline)
			if !strings.Contains(th.logs.String(), "untrusted: trust lookup gave up after 10 min") {
				t.Fatal("expected gave up")
			}
			assertDeliveredEmpty(t, th)
		})
	}
}

func TestTrustedJob_pull_mirrors_are_never_trusted(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{})
	th.forge.Repository["mirror"] = true
	th.boot()
	th.pickUp(71, poll)
	assertDeliveredEmpty(t, th)
	if !strings.Contains(th.logs.String(), "untrusted: run #7 (repository is a pull mirror)") {
		t.Fatal("expected pull mirror refusal")
	}

	th2 := newTrustHarness(t, trustBuildOpts{})
	th2.forge.Repository["mirror"] = nil
	th2.boot()
	th2.pickUp(71, poll)
	if !strings.Contains(th2.logs.String(), "trust lookup pending: Forgejo repository: unexpected repository metadata") {
		t.Fatal("expected unexpected repository metadata")
	}
}

func TestTrustedJob_only_pinned_collaborators_may_have_write_or_admin(t *testing.T) {
	for _, perm := range []string{"read", "write", "admin"} {
		t.Run(perm, func(t *testing.T) {
			th := newTrustHarness(t, trustBuildOpts{})
			th.forge.PageSize = 1
			th.forge.Collaborators = []map[string]any{
				{"id": testOwnerID, "login": "manjo"},
				{"id": testHermesID, "login": "Hermes"},
			}
			th.forge.Permissions = map[string]string{"manjo": "write", "hermes": perm}
			th.boot()
			th.pickUp(71, poll)
			if perm == "read" {
				assertDeliveredStandard(t, th)
			} else {
				assertDeliveredEmpty(t, th)
				if !strings.Contains(th.logs.String(), "repository has a write or admin collaborator outside trust.users") {
					t.Fatal("expected collaborator gap")
				}
			}
		})
	}
}

func TestTrustedJob_org_team_members_must_match_pins_even_when_protection_lists_no_team(t *testing.T) {
	for i, member := range []map[string]any{
		{"id": testHermesID, "login": "hermes"},
		{"id": testHermesID, "login": "manjo"},
	} {
		t.Run(fmt.Sprintf("case_%d", i), func(t *testing.T) {
			p := mustPool(t, "monolith-softworks", orgPoolMap(nil))
			th := newTrustHarness(t, trustBuildOpts{Pool: p, ForgeOpts: fakeForgeOpts{Scope: testOrg, RepoName: "inanna"}})
			th.forge.Teams = append(th.forge.Teams, map[string]any{"id": int64(124), "permission": "read"})
			th.forge.Members[124] = []map[string]any{member}
			th.forge.Runs = []map[string]any{makeRun(0, map[string]any{
				"repository": mergeMap(th.forge.Repository, map[string]any{"default_branch": "master"}),
			})}
			waiting := makeJob(0, "", map[string]any{"owner_id": testOrgID})
			th.forge.Jobs = []map[string]any{waiting}
			th.tick(0)
			th.system.Set("", unitStateOpts{Active: "active"})
			th.forge.Jobs = []map[string]any{mergeMap(waiting, map[string]any{"status": "running", "task_id": int64(71)})}
			th.tick(poll)
			assertDeliveredEmpty(t, th)
			if !strings.Contains(th.logs.String(), "repository team has a member outside trust.users") {
				t.Fatal("expected team member refusal")
			}
		})
	}
}

func TestTrustedJob_org_team_member_api_error_fails_closed(t *testing.T) {
	p := mustPool(t, "monolith-softworks", orgPoolMap(nil))
	th := newTrustHarness(t, trustBuildOpts{Pool: p, ForgeOpts: fakeForgeOpts{Scope: testOrg, RepoName: "inanna"}})
	th.forge.ReplyOnce("GET", "/api/v1/teams/123/members?page=1&limit=50", 403, nil, nil)
	th.forge.Runs = []map[string]any{makeRun(0, map[string]any{
		"repository": mergeMap(th.forge.Repository, map[string]any{"default_branch": "master"}),
	})}
	waiting := makeJob(0, "", map[string]any{"owner_id": testOrgID})
	th.forge.Jobs = []map[string]any{waiting}
	th.tick(0)
	th.system.Set("", unitStateOpts{Active: "active"})
	th.forge.Jobs = []map[string]any{mergeMap(waiting, map[string]any{"status": "running", "task_id": int64(71)})}
	th.tick(poll)
	if !strings.Contains(th.logs.String(), "trust lookup pending: Forgejo team members: HTTP 403") {
		t.Fatal("expected team members 403")
	}
	th.tick(trustDeadline)
	if !strings.Contains(th.logs.String(), "untrusted: trust lookup gave up after 10 min") {
		t.Fatal("expected gave up")
	}
	assertDeliveredEmpty(t, th)
}

func TestTrustedJob_idle_startup_pins_every_login_and_restart_prunes_removed_users(t *testing.T) {
	baseTrust := pilotPoolMap(nil)["trust"].(map[string]any)
	p := mustPool(t, "ugalabugala", pilotPoolMap(map[string]any{
		"trust": mergeMap(baseTrust, map[string]any{"users": []any{"manjo", "Hermes"}}),
	}))
	th := newTrustHarness(t, trustBuildOpts{Pool: p})
	th.forge.Users["hermes"] = map[string]any{"id": testHermesID, "login": "Hermes"}
	_ = os.WriteFile(th.pause, nil, 0o600)
	th.tick(0)
	st, err := loadStore(th.stateDir, p.StateFile, th.id.Slot)
	if err != nil {
		t.Fatal(err)
	}
	if st.Data.TrustIDs["manjo"] != testOwnerID || st.Data.TrustIDs["hermes"] != testHermesID || len(st.Data.TrustIDs) != 2 {
		t.Fatalf("trust_ids = %v", st.Data.TrustIDs)
	}
	if !slices.Contains(th.forge.Paths("GET"), "/api/v1/users/hermes") || len(th.forge.Paths("POST")) != 0 {
		t.Fatal("expected hermes user GET and 0 POSTs")
	}
	th.pool = mustPool(t, "ugalabugala", pilotPoolMap(nil))
	th.restart()
	st2, err := loadStore(th.stateDir, p.StateFile, th.id.Slot)
	if err != nil {
		t.Fatal(err)
	}
	if len(st2.Data.TrustIDs) != 1 || st2.Data.TrustIDs["manjo"] != testOwnerID {
		t.Fatalf("pruned trust_ids = %v", st2.Data.TrustIDs)
	}
}

func TestTrustedJob_trust_users_are_pinned_by_account_id(t *testing.T) {
	p := mustPool(t, "monolith-softworks", orgPoolMap(map[string]any{"login": "noosphere-ci"}))
	th := newTrustHarness(t, trustBuildOpts{Pool: p, ForgeOpts: fakeForgeOpts{Scope: testOrg, RepoName: "inanna"}})
	th.forge.Identity = map[string]any{"login": "noosphere-ci", "id": int64(4242)}
	th.forge.Users["manjo"] = map[string]any{"id": testOwnerID, "login": "Manjo"}
	repoObj := map[string]any{"id": testRepoID, "name": "inanna", "default_branch": "master", "owner": map[string]any{"id": testOrgID, "login": testOrg}}
	th.forge.Runs = []map[string]any{makeRun(0, map[string]any{"repository": repoObj})}
	waiting := makeJob(0, "", map[string]any{"owner_id": testOrgID})
	th.forge.Jobs = []map[string]any{waiting}
	th.tick(0)
	th.system.Set("", unitStateOpts{Active: "active"})
	th.forge.Jobs = []map[string]any{mergeMap(waiting, map[string]any{"status": "running", "task_id": int64(71)})}
	th.tick(poll)
	assertDeliveredStandard(t, th)
	if !strings.Contains(th.logs.String(), fmt.Sprintf("pinned trust user manjo to account %d", testOwnerID)) {
		t.Fatal("missing pin log")
	}
	if countPath(th.forge.Paths("GET"), "/api/v1/users/manjo") != 1 {
		t.Fatal("expected single lookup")
	}

	for _, c := range []string{"renamed", "restart"} {
		th.forge.Users["manjo"] = map[string]any{"id": int64(999999), "login": "manjo"}
		if c == "restart" {
			th.restart()
		}
		th.system.SetDefault()
		th.forge.Jobs = []map[string]any{}
		th.tick(poll)
		th.forge.Runs = []map[string]any{makeRun(0, map[string]any{
			"repository":   repoObj,
			"trigger_user": map[string]any{"id": int64(999999), "login": "manjo"},
		})}
		nextJob := mergeMap(waiting, map[string]any{"handle": "next-" + c})
		th.forge.Jobs = []map[string]any{nextJob}
		th.tick(poll)
		th.system.Set("", unitStateOpts{Active: "active"})
		th.forge.Jobs = []map[string]any{mergeMap(nextJob, map[string]any{"status": "running", "task_id": int64(71)})}
		th.tick(poll)
		assertDeliveredEmpty(t, th)
		if !strings.Contains(th.logs.String(), "(push user ID differs from the pinned trust user; reconcile the account") ||
			countPath(th.forge.Paths("GET"), "/api/v1/users/manjo") != 1 {
			t.Fatalf("case %s failed", c)
		}
	}
}

func TestTrustedJob_trust_user_pins_are_shared_with_peer_slots(t *testing.T) {
	p := mustPool(t, "monolith-softworks", orgPoolMap(map[string]any{"login": "noosphere-ci"}))
	repoObj := map[string]any{"id": testRepoID, "name": "inanna", "default_branch": "master", "owner": map[string]any{"id": testOrgID, "login": testOrg}}
	for i, tc := range []struct {
		peers   map[string]int64
		deliver bool
	}{
		{map[string]int64{"ryza-eph-2": testOwnerID}, true},
		{map[string]int64{"ryza-eph-2": testOwnerID, "ryza-eph-3": 999999}, false},
	} {
		t.Run(fmt.Sprintf("case_%d", i), func(t *testing.T) {
			th := newTrustHarness(t, trustBuildOpts{Pool: p, ForgeOpts: fakeForgeOpts{Scope: testOrg, RepoName: "inanna"}})
			th.forge.Identity = map[string]any{"login": "noosphere-ci", "id": int64(4242)}
			th.forge.Users["manjo"] = map[string]any{"id": int64(999999), "login": "manjo"}
			states := map[string]string{th.id.Slot: th.stateDir}
			for slotName, acc := range tc.peers {
				dir := filepath.Join(th.root, slotName)
				_ = os.MkdirAll(dir, 0o700)
				peerJSON, _ := json.Marshal(map[string]any{
					"version":   2,
					"slot":      slotName,
					"owner_id":  testOrgID,
					"active":    nil,
					"ambiguous": map[string]any{},
					"retired":   []any{},
					"refusals":  map[string]any{},
					"trust_ids": map[string]int64{"manjo": acc},
				})
				_ = os.WriteFile(filepath.Join(dir, p.StateFile), peerJSON, 0o600)
				states[slotName] = dir
			}
			slot, sc := makeCommandSlot(t, th.id, th.config, th.system.Run, nil)
			th.slotctls = append(th.slotctls, sc)
			q := makeTestQueue(t, p, th.forge, slot, states, th.root, th.clock, th.patFile, &Trust{Sources: th.sources}, stdDeadline, false)
			d, err := newDispatcher([]*Queue{q}, DispatcherOptions{Monotonic: th.clock.Monotonic, Pause: th.pause})
			if err != nil {
				t.Fatal(err)
			}
			th.dispatcher = d
			th.forge.Runs = []map[string]any{makeRun(0, map[string]any{"repository": repoObj})}
			waiting := makeJob(0, "", map[string]any{"owner_id": testOrgID})
			th.forge.Jobs = []map[string]any{waiting}
			th.tick(0)
			th.system.Set("", unitStateOpts{Active: "active"})
			th.forge.Jobs = []map[string]any{mergeMap(waiting, map[string]any{"status": "running", "task_id": int64(71)})}
			th.tick(poll)
			if tc.deliver {
				assertDeliveredStandard(t, th)
			} else {
				assertDeliveredEmpty(t, th)
				if !strings.Contains(th.logs.String(), "slots pinned trust user manjo to different accounts") {
					t.Fatal("expected peer pin conflict error")
				}
			}
			if slices.Contains(th.forge.Paths("GET"), "/api/v1/users/manjo") {
				t.Fatal("unexpected user lookup")
			}
		})
	}
}

func TestTrustedJob_pat_account_is_checked_by_id_and_unresolvable_users_fail_closed(t *testing.T) {
	th1 := runOrgRound(t, map[string]any{"trigger_user": map[string]any{"id": int64(999999), "login": "manjo"}}, false, nil, "", nil, nil)
	assertDeliveredEmpty(t, th1)
	if !strings.Contains(th1.logs.String(), "push user ID differs from the pinned trust user") ||
		slices.Contains(th1.lookups(), "/api/v1/users/manjo") {
		t.Fatal("expected PAT ID mismatch refused")
	}

	th2 := runOrgRound(t, nil, false, nil, "noosphere-ci", map[string]any{"login": "noosphere-ci", "id": int64(4242)}, nil)
	assertDeliveredEmpty(t, th2)
	if !strings.Contains(th2.logs.String(), "trust lookup pending: Forgejo trust user: HTTP 404") {
		t.Fatal("expected 404 on unresolvable user")
	}
	th2.forge.Users["manjo"] = map[string]any{"id": testOwnerID, "login": "manjo"}
	th2.tick(poll)
	assertDeliveredEmpty(t, th2)
	th2.tick(trustDeadline)
	if !strings.Contains(th2.logs.String(), "untrusted: trust lookup gave up after 10 min") {
		t.Fatal("expected gave up")
	}
	assertDeliveredEmpty(t, th2)
	rawBytes, _ := os.ReadFile(filepath.Join(th2.stateDir, th2.pool.StateFile))
	var stateMap map[string]any
	_ = json.Unmarshal(rawBytes, &stateMap)
	if _, hasPins := stateMap["trust_ids"]; hasPins || countPath(th2.forge.Paths("GET"), "/api/v1/users/manjo") != 1 {
		t.Fatal("mid-job visibility must not pin trust_ids")
	}
}

func TestTrustedJob_trusted_egress_starts_only_after_a_successful_delivery(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{Egress: true})
	th.boot()
	th.tick(poll)
	_ = os.Chmod(th.trustDir, 0o755)
	th.pickUp(71, poll)
	if !strings.Contains(th.logs.String(), "delivery pending: trust directory has unexpected ownership or mode") {
		t.Fatal("expected pending delivery")
	}
	assertDeliveredEmpty(t, th)
	if slices.Contains(th.verbs(), "egress") || len(th.system.EgressCalls("start")) != 0 {
		t.Fatal("egress started before delivery")
	}
	_ = os.Chmod(th.trustDir, 0o700)
	th.tick(poll)
	assertDeliveredStandard(t, th)
	var de []string
	for _, v := range th.verbs() {
		if v == "deliver" || v == "egress" {
			de = append(de, v)
		}
	}
	if len(de) < 2 || !slices.Equal(de[len(de)-2:], []string{"deliver", "egress"}) ||
		countPath(th.verbs(), "egress") != 1 || !th.system.EgressActive ||
		!strings.Contains(th.logs.String(), "trusted egress: the run now leaves from the slot host's trusted source") {
		t.Fatal("egress start mismatch")
	}
	th.tick(poll)
	th.tick(busyPoll)
	if countPath(th.verbs(), "egress") != 1 || len(th.system.EgressCalls("start")) != 1 {
		t.Fatal("egress started more than once")
	}
	th.system.SetDefault()
	th.system.EgressActive = false
	cleanups := len(th.system.Cleanups())
	th.tick(poll)
	if fileExists(th.trustDir) || len(th.system.Cleanups()) != cleanups+1 || th.dispatcher.LocalQueue.egress != nil {
		t.Fatal("scrub cleanup mismatch")
	}
}

func TestTrustedJob_a_failed_egress_cleanup_keeps_the_slot_from_booting_again(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{Egress: true})
	th.boot()
	th.pickUp(71, poll)
	if !th.system.EgressActive {
		t.Fatal("expected egress active")
	}
	th.system.EgressCleanupFails = true
	th.system.SetDefault()
	th.tick(poll)
	if !strings.Contains(th.logs.String(), "trusted egress left a NAT rule or flow the cleanup could not remove; refusing slot reuse") {
		t.Fatal("missing egress cleanup failure log")
	}
	th.forge.Jobs = []map[string]any{makeJob(2, "opaque/attempt-2", nil)}
	for range 3 {
		th.tick(poll)
	}
	var vmStarts int
	for _, argv := range th.system.Mutations("start") {
		if argv[len(argv)-1] == testVMUnit {
			vmStarts++
		}
	}
	if vmStarts != 1 || countPath(th.verbs(), "stage") != 1 || len(th.system.Cleanups()) < 2 {
		t.Fatal("slot booted despite failed egress cleanup")
	}
	markerPath := filepath.Join(filepath.Dir(th.credentialDir), "ryza-eph-1.run")
	firstMarker := readText(t, markerPath)
	th.system.EgressCleanupFails = false
	th.tick(poll)
	if countPath(th.verbs(), "stage") != 2 || readText(t, markerPath) == firstMarker {
		t.Fatal("expected recovery once cleanup succeeds")
	}
}

func TestTrustedJob_trusted_egress_is_never_used_with_trusted_jobs_off(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{HasTrusted: true, Trusted: false, Egress: true})
	th.boot()
	th.pickUp(71, poll)
	th.tick(poll)
	th.tick(testUntrustedLimit)
	if !strings.Contains(th.logs.String(), "untrusted job reached its 90 min limit") {
		t.Fatal("expected untrusted limit")
	}
	th.system.SetDefault()
	th.tick(poll)
	th.restart()
	if err := th.dispatcher.Withdraw(); err != nil {
		t.Fatal(err)
	}
	if slices.Contains(th.verbs(), "egress") || len(th.system.EgressCalls("start")) != 0 || th.system.EgressActive {
		t.Fatal("egress used with trusted jobs off")
	}
	if !slices.Contains(th.verbs(), "withdraw") || len(th.system.Cleanups()) == 0 {
		t.Fatal("expected withdraw and cleanup")
	}
}

func TestTrustedJob_untrusted_runs_never_get_trusted_egress(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{Egress: true})
	th.forge.Runs = []map[string]any{makeRun(0, map[string]any{"is_fork_pull_request": true})}
	th.boot()
	th.pickUp(71, poll)
	th.tick(poll)
	if !strings.Contains(th.logs.String(), "untrusted: run #7 (fork or AGit pull request)") ||
		slices.Contains(th.verbs(), "egress") || len(th.system.EgressCalls("start")) != 0 {
		t.Fatal("untrusted run got egress")
	}
	assertDeliveredEmpty(t, th)
}

func TestTrustedJob_withdraw_and_dispatcher_startup_stop_trusted_egress(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{Egress: true})
	th.boot()
	th.pickUp(71, poll)
	if !th.system.EgressActive {
		t.Fatal("expected egress active")
	}
	if err := th.dispatcher.Withdraw(); err != nil {
		t.Fatal(err)
	}
	if th.system.EgressActive {
		t.Fatal("withdraw did not stop egress")
	}
	assertDeliveredEmpty(t, th)
	th.restart()
	th.tick(poll)
	assertDeliveredStandard(t, th)
	if !th.system.EgressActive || len(th.system.EgressCalls("start")) != 2 {
		t.Fatal("expected egress restarted after revalidation")
	}
	verbs := th.verbs()
	firstEg := slices.Index(verbs, "egress")
	withdrawn := slices.Index(verbs[firstEg:], "withdraw") + firstEg
	var after []string
	for _, v := range verbs[withdrawn:] {
		if v == "deliver" || v == "egress" {
			after = append(after, v)
		}
	}
	if !slices.Equal(after, []string{"deliver", "egress"}) {
		t.Fatalf("verbs after withdraw = %v", after)
	}
}

func TestTrustedJob_an_address_conflict_is_refused_for_the_whole_run(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{Egress: true})
	th.system.EgressExit = "10"
	th.boot()
	th.pickUp(71, poll)
	assertDeliveredStandard(t, th)
	if th.system.EgressActive ||
		!strings.Contains(th.logs.String(), "trusted egress refused for this run: another host answers ARP for the trusted egress address; the slot host won't take it; it stays on the untrusted source") {
		t.Fatal("expected address conflict refusal")
	}
	th.system.EgressExit = "0"
	th.tick(poll)
	th.tick(busyPoll)
	if countPath(th.verbs(), "egress") != 1 || th.system.EgressActive {
		t.Fatal("retried egress after conflict")
	}
	for _, argv := range th.system.Mutations("stop") {
		if argv[len(argv)-1] == testVMUnit {
			t.Fatal("unexpected VM stop")
		}
	}
}

func TestTrustedJob_other_egress_failures_are_retried_and_logged_once(t *testing.T) {
	th := newTrustHarness(t, trustBuildOpts{Egress: true})
	th.system.EgressExit = "1"
	th.boot()
	th.pickUp(71, poll)
	th.tick(poll)
	th.tick(busyPoll)
	msg := "trusted egress pending: cannot start trusted egress; check the slot host's egress unit"
	if strings.Count(th.logs.String(), msg) != 1 || countPath(th.verbs(), "egress") < 3 {
		t.Fatal("expected pending logged once and retried")
	}
	th.system.EgressExit = "0"
	th.tick(busyPoll)
	if !th.system.EgressActive || !strings.Contains(th.logs.String(), "trusted egress: the run now leaves") {
		t.Fatal("expected egress recovered")
	}
}
