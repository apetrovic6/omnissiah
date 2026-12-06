package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

func resetPilotSlot(t *testing.T) {
	t.Helper()
	t.Cleanup(func() {
		if err := configure(defaultSlot, defaultMachine); err != nil {
			t.Fatal(err)
		}
	})
	if err := configure(defaultSlot, defaultMachine); err != nil {
		t.Fatal(err)
	}
}

func makeCLIArgs(overrides map[string]*string) []string {
	strPtr := func(s string) *string { return &s }
	values := map[string]*string{
		"slot":            strPtr("terra-eph-1"),
		"machine":         strPtr("terra"),
		"slotctl":         strPtr("/nix/store/x-forgejo-slotctl"),
		"pools":           strPtr("/pools.json"),
		"state-dir":       strPtr("/state"),
		"vm-deadline":     strPtr(strconv.Itoa(largeDeadline)),
		"untrusted-limit": strPtr(strconv.Itoa(testUntrustedLimit)),
		"claim-states":    strPtr("/claim-states.json"),
	}
	order := []string{"slot", "machine", "slotctl", "pools", "state-dir", "vm-deadline", "untrusted-limit", "claim-states"}
	for k, v := range overrides {
		if !slices.Contains(order, k) {
			order = append(order, k)
		}
		values[k] = v
	}
	var argv []string
	for _, k := range order {
		if v := values[k]; v != nil {
			argv = append(argv, "--"+k, *v)
		}
	}
	return argv
}

func assertPilotConfigured(t *testing.T) {
	t.Helper()
	if currentSlot.Slot != "ryza-eph-1" || currentSlot.Machine != "ryza" {
		t.Fatalf("currentSlot = %+v", currentSlot)
	}
	if currentSlot.VM != testVMUnit {
		t.Fatalf("VM = %q", currentSlot.VM)
	}
	wantSupport := []string{
		"microvm-tap-interfaces@ryza-eph-1.service",
		"microvm-macvtap-interfaces@ryza-eph-1.service",
		"microvm-pci-devices@ryza-eph-1.service",
		"microvm-virtiofsd@ryza-eph-1.service",
		"microvm-set-booted@ryza-eph-1.service",
	}
	if !slices.Equal(currentSlot.Support, wantSupport) {
		t.Fatalf("Support = %v", currentSlot.Support)
	}
	if !matches(currentSlot.NameRe, "eph-"+strings.Repeat("0", 12)+"-ryza-"+strings.Repeat("f", 32)) {
		t.Fatal("pilot NameRe failed")
	}
}

func TestSlotConfiguration_arguments_configure_one_slot(t *testing.T) {
	resetPilotSlot(t)
	args, err := parseArguments(makeCLIArgs(nil))
	if err != nil {
		t.Fatal(err)
	}
	if args.Slotctl != "/nix/store/x-forgejo-slotctl" || args.TrustedEgress || args.TrustedJobs || args.VMDeadline != largeDeadline {
		t.Fatalf("unexpected args: %+v", args)
	}
	argsEg, err := parseArguments(append(makeCLIArgs(nil), "--trusted-egress"))
	if err != nil || !argsEg.TrustedEgress {
		t.Fatal("expected TrustedEgress true")
	}
	if currentSlot.Slot != "terra-eph-1" || currentSlot.Machine != "terra" || currentSlot.VM != "microvm@terra-eph-1.service" {
		t.Fatalf("currentSlot = %+v", currentSlot)
	}
	if !slices.Contains(currentSlot.Support, "microvm-virtiofsd@terra-eph-1.service") {
		t.Fatal("missing terra support unit")
	}
	for _, u := range currentSlot.Support {
		if strings.Contains(u, "ryza") {
			t.Fatalf("unexpected ryza in %q", u)
		}
	}
	name := "eph-" + strings.Repeat("a", 12) + "-terra-eph-1-" + strings.Repeat("b", 32)
	if !matches(currentSlot.NameRe, name) || matches(currentSlot.NameRe, strings.ReplaceAll(name, "eph-1", "eph-2")) {
		t.Fatal("terra NameRe mismatch")
	}
	st, err := loadStore(t.TempDir(), "state.json", "")
	if err != nil || st.Data.Slot != "terra-eph-1" {
		t.Fatalf("store slot = %q, err = %v", st.Data.Slot, err)
	}
}

func TestSlotConfiguration_dispatch_names_units_and_runner_after_the_slot(t *testing.T) {
	resetPilotSlot(t)
	logs := &bytes.Buffer{}
	prevWriter := logWriter
	logWriter = logs
	defer func() { logWriter = prevWriter }()

	if err := configure("terra-eph-1", "terra"); err != nil {
		t.Fatal(err)
	}
	forge := newFakeForge(t, fakeForgeOpts{})
	forge.Jobs = []map[string]any{makeJob(14, "", nil)}

	var calls [][]string
	inactive := []byte("LoadState=loaded\nActiveState=inactive\nJob=\nResult=success\n")
	sysRun := func(argv []string, _ []int) (systemdCallResult, error) {
		calls = append(calls, slices.Clone(argv))
		if slices.Contains(argv, "show") {
			return systemdCallResult{ReturnCode: 0, Stdout: inactive}, nil
		}
		return systemdCallResult{ReturnCode: 0}, nil
	}

	root := t.TempDir()
	for _, d := range []string{"state", "vm", "credentials"} {
		_ = os.MkdirAll(filepath.Join(root, d), 0o700)
	}
	pat := filepath.Join(root, "forgejo-pat")
	_ = os.WriteFile(pat, []byte(testPAT+"\n"), 0o600)
	cfg := writeSlotctlConfig(t, filepath.Join(root, "slotctl.json"), "terra-eph-1", filepath.Join(root, "vm"), filepath.Join(root, "credentials", "terra-eph-1"), slotctlConfigOptions{})
	slot, sc := makeCommandSlot(t, currentSlot, cfg, sysRun, nil)
	clock := &FakeClock{}
	q := makeTestQueue(t, mustPool(t, "ugalabugala", pilotPoolMap(nil)), forge, slot, map[string]string{currentSlot.Slot: filepath.Join(root, "state")}, root, clock, pat, nil, stdDeadline, false)
	d, err := newDispatcher([]*Queue{q}, DispatcherOptions{Monotonic: clock.Monotonic, Pause: filepath.Join(root, "pause")})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := d.Tick(); err != nil {
		t.Fatal(err)
	}
	st, err := loadStore(filepath.Join(root, "state"), "state.json", "terra-eph-1")
	if err != nil {
		t.Fatal(err)
	}
	if st.Data.Slot != "terra-eph-1" {
		t.Fatalf("slot = %q", st.Data.Slot)
	}
	matched, _ := regexp.MatchString(`^eph-[0-9a-f]{12}-terra-eph-1-[0-9a-f]{32}$`, st.Data.Active.Name)
	if !matched {
		t.Fatalf("name = %q", st.Data.Active.Name)
	}
	var started [][]string
	shown := make(map[string]bool)
	for _, argv := range calls {
		if slices.Contains(argv, "start") {
			started = append(started, argv)
		}
		if slices.Contains(argv, "show") {
			shown[argv[len(argv)-1]] = true
		}
	}
	wantStart := []string{systemctlPath, "--system", "--no-pager", "--no-block", "--job-mode=fail", "start", "microvm@terra-eph-1.service"}
	if len(started) != 1 || !slices.Equal(started[0], wantStart) {
		t.Fatalf("started = %v", started)
	}
	if !shown["microvm@terra-eph-1.service"] {
		t.Fatal("missing VM show")
	}
	for _, sup := range currentSlot.Support {
		if !shown[sup] {
			t.Fatalf("missing support show %s", sup)
		}
	}
	if !strings.Contains(logs.String(), "terra-eph-1: [ugalabugala] queued VM start") {
		t.Fatalf("logs = %s", logs.String())
	}
	for _, argv := range sc.Calls {
		idx := slices.Index(argv, "--slot")
		if idx < 0 || argv[idx+1] != "terra-eph-1" {
			t.Fatalf("slotctl argv = %v", argv)
		}
	}
	if readText(t, filepath.Join(root, "credentials", "terra-eph-1", "runner-token")) != testToken {
		t.Fatal("runner-token mismatch")
	}
}

func TestSlotConfiguration_rejects_separators_and_missing_settings(t *testing.T) {
	resetPilotSlot(t)
	sp := func(s string) *string { return &s }
	cases := []map[string]*string{
		{"slot": sp("ryza/eph-1")},
		{"slot": sp("Ryza-eph-1")},
		{"slot": sp("eph@1")},
		{"machine": sp("ry za")},
		{"pools": sp("relative/pools.json")},
		{"pools": nil},
		{"slotctl": sp("relative/slotctl")},
		{"slot": nil},
		{"machine": nil},
		{"slotctl": nil},
		{"vm-dir": sp("/vm")},
		{"vm-deadline": nil},
		{"vm-deadline": sp("0")},
		{"vm-deadline": sp("370min")},
		{"untrusted-limit": nil},
		{"untrusted-limit": sp("-1")},
	}
	for i, ch := range cases {
		if _, err := parseArguments(makeCLIArgs(ch)); err == nil {
			t.Fatalf("case %d accepted invalid CLI args", i)
		}
		assertPilotConfigured(t)
	}
}

func TestSlotConfiguration_rejects_duplicate_queues_and_cross_owner_trust_repos(t *testing.T) {
	trusted := pilotPoolMap(nil)["trust"].(map[string]any)["repos"].(map[string]any)[strconv.FormatInt(testRepoID, 10)].(map[string]any)
	dir := t.TempDir()
	path := filepath.Join(dir, "pools.json")

	invalids := []map[string]any{
		{
			"first":  pilotPoolMap(nil),
			"second": pilotPoolMap(map[string]any{"scope": map[string]any{"user": "Manjo"}}),
		},
		{
			"org": orgPoolMap(map[string]any{"trust": pilotPoolMap(nil)["trust"]}),
		},
		{
			"pilot": pilotPoolMap(map[string]any{"dispatch": []any{testRepoID + 1}}),
		},
		{
			"pilot": pilotPoolMap(map[string]any{"dispatch": []any{}}),
		},
		{
			"pilot": pilotPoolMap(map[string]any{
				"trust": mergeMap(pilotPoolMap(nil)["trust"].(map[string]any), map[string]any{"users": []any{}}),
			}),
		},
		{
			"pilot": pilotPoolMap(map[string]any{
				"trust": map[string]any{
					"repos": map[string]any{strconv.FormatInt(testRepoID, 10): mergeMap(trusted, map[string]any{"schedules": 1})},
					"users": []any{"manjo"},
				},
			}),
		},
		{
			"pilot": pilotPoolMap(map[string]any{
				"trust": map[string]any{
					"repos": map[string]any{strconv.FormatInt(testRepoID, 10): map[string]any{"owner": "manjo", "name": testRepoName}},
					"users": []any{"manjo"},
				},
			}),
		},
	}
	for i, entries := range invalids {
		raw, _ := json.Marshal(entries)
		_ = os.WriteFile(path, raw, 0o600)
		if _, err := loadPools(path); err == nil || !strings.Contains(err.Error(), "invalid dispatcher pool") {
			t.Fatalf("case %d: got %v", i, err)
		}
	}
}

type fakeSlotCall struct {
	Argv    []string
	Input   []byte
	PassFDs []int
	Timeout time.Duration
}

func makeFakeCommandSlot(code int, stdout, stderr []byte, runErr error) (*CommandSlot, *[]fakeSlotCall) {
	var calls []fakeSlotCall
	lockFD := 9
	id := mustConfigure(defaultSlot, defaultMachine)
	slot := &CommandSlot{
		Command:   []string{"/nix/store/x-slotctl"},
		Identity:  &id,
		LockFD:    &lockFD,
		HoldFDArg: 9,
		Run: func(argv []string, input []byte, passFDs []int, timeout time.Duration) (SlotRunResult, error) {
			calls = append(calls, fakeSlotCall{
				Argv:    slices.Clone(argv),
				Input:   slices.Clone(input),
				PassFDs: slices.Clone(passFDs),
				Timeout: timeout,
			})
			if runErr != nil {
				return SlotRunResult{}, runErr
			}
			return SlotRunResult{ReturnCode: code, Stdout: stdout, Stderr: stderr}, nil
		},
	}
	return slot, &calls
}

func snapshotBytes(overrides map[string]any) []byte {
	id := mustConfigure(defaultSlot, defaultMachine)
	var sup [][]any
	for _, u := range id.Support {
		sup = append(sup, []any{u, true})
	}
	base := map[string]any{
		"vm":      []any{true, "success"},
		"support": sup,
		"again":   []any{false, "timeout"},
		"run":     testSlotRun,
	}
	raw, _ := json.Marshal(mergeMap(base, overrides))
	return raw
}

func TestCommandSlot_observe_and_its_argv(t *testing.T) {
	slot, calls := makeFakeCommandSlot(0, snapshotBytes(nil), nil, nil)
	snap, err := slot.Observe()
	if err != nil {
		t.Fatal(err)
	}
	if !snap.VMIdle || snap.VMResult != "success" || snap.AgainIdle || snap.AgainResult != "timeout" ||
		len(snap.Residual()) != 0 || snap.Run == nil || *snap.Run != testSlotRun {
		t.Fatalf("snapshot = %+v", snap)
	}
	c := (*calls)[0]
	wantArgv := []string{"/nix/store/x-slotctl", "--slot", defaultSlot, "--hold-fd", "9", "observe"}
	if !slices.Equal(c.Argv, wantArgv) || !slices.Equal(c.PassFDs, []int{9}) || len(c.Input) != 0 {
		t.Fatalf("call = %+v", c)
	}
}

func TestCommandSlot_unexpected_observe_answers_refuse_slot_reuse(t *testing.T) {
	id := mustConfigure(defaultSlot, defaultMachine)
	var sup [][]any
	for _, u := range id.Support {
		sup = append(sup, []any{u, true})
	}
	revSup := slices.Clone(sup)
	slices.Reverse(revSup)
	var intSup, threeSup [][]any
	for _, u := range id.Support {
		intSup = append(intSup, []any{u, 1})
		threeSup = append(threeSup, []any{u, true, 0})
	}

	invalids := [][]byte{
		{},
		[]byte("[]"),
		[]byte("{"),
		bytes.Repeat([]byte("x"), maxResponse+1),
		snapshotBytes(map[string]any{"extra": 1}),
		snapshotBytes(map[string]any{"vm": []any{true}}),
		snapshotBytes(map[string]any{"vm": []any{"yes", "success"}}),
		snapshotBytes(map[string]any{"again": []any{true, "rebooted"}}),
		snapshotBytes(map[string]any{"run": "eph-not-a-run"}),
		snapshotBytes(map[string]any{"support": revSup}),
		snapshotBytes(map[string]any{"support": sup[:len(sup)-1]}),
		snapshotBytes(map[string]any{"support": intSup}),
		snapshotBytes(map[string]any{"support": threeSup}),
	}
	for i, stdout := range invalids {
		slot, _ := makeFakeCommandSlot(0, stdout, nil, nil)
		if _, err := slot.Observe(); err == nil || !strings.Contains(err.Error(), "answered unexpectedly") {
			t.Fatalf("case %d: got %v", i, err)
		}
	}
}

func TestCommandSlot_refusal_codes_are_logged_in_the_dispatchers_own_words(t *testing.T) {
	sup := "microvm-virtiofsd@ryza-eph-1.service"
	cases := []struct {
		act     func(s *CommandSlot) error
		code    string
		message string
	}{
		{func(s *CommandSlot) error { return s.Scrub(nil) }, "vm-not-stopped", "VM state changed during reconciliation; waiting before slot cleanup"},
		{func(s *CommandSlot) error { return s.Start(testSlotRun) }, "systemctl-failed", "systemctl start failed or timed out for ryza-eph-1; reconciling unit state"},
		{func(s *CommandSlot) error { _, err := s.Observe(); return err }, "systemctl-failed", "systemctl show failed or timed out for ryza-eph-1; reconciling unit state"},
		{func(s *CommandSlot) error { return s.StopSupport([]string{sup}) }, "systemctl-failed", "systemctl stop failed or timed out for ryza-eph-1; reconciling unit state"},
		{func(s *CommandSlot) error { _, err := s.Observe(); return err }, "unknown-state-vm", "unknown systemd state for microvm@ryza-eph-1.service; refusing slot reuse"},
		{func(s *CommandSlot) error { _, err := s.Observe(); return err }, "unknown-state-virtiofsd", "unknown systemd state for " + sup + "; refusing slot reuse"},
		{func(s *CommandSlot) error {
			return s.Deliver(testSlotRun, map[string][]byte{"ci-signing-key": testSigningKey, "ncps-netrc": testNetrc})
		}, "trust-dir-unsafe", "trust directory has unexpected ownership or mode; refusing to deliver"},
	}
	for _, tc := range cases {
		slot, _ := makeFakeCommandSlot(1, nil, []byte(tc.code+"\n"), nil)
		err := tc.act(slot)
		if err == nil || err.Error() != tc.message {
			t.Fatalf("code %s: got %v, want %q", tc.code, err, tc.message)
		}
	}
}

func TestCommandSlot_anything_else_is_generic(t *testing.T) {
	refused := "slotctl scrub refused for ryza-eph-1; reconciling unit state"
	cases := []struct {
		code   int
		stderr []byte
	}{
		{1, []byte{}},
		{1, []byte("vm-on-fire\n")},
		{1, []byte("unknown-state-bogus\n")},
		{1, []byte("trusted: run #12 (push); delivered CI upload credentials\n")},
		{1, []byte("vm-not-stopped\nextra\n")},
		{1, []byte("vm-not-stopped" + strings.Repeat(" ", 64))},
		{1, []byte("vm-not-stoppéd")},
		{1, []byte(testToken)},
		{2, []byte("vm-not-stopped\n")},
		{3, []byte("unexpected-failure\n")},
		{-9, []byte{}},
	}
	for _, tc := range cases {
		slot, _ := makeFakeCommandSlot(tc.code, nil, tc.stderr, nil)
		err := slot.Scrub(nil)
		want := refused
		if tc.code != 1 {
			want = fmt.Sprintf("slotctl scrub failed (exit %d) for ryza-eph-1; reconciling unit state", tc.code)
		}
		if err == nil || err.Error() != want {
			t.Fatalf("code %d: got %v, want %q", tc.code, err, want)
		}
	}

	for _, runErr := range []error{errSSHTimeout, errors.New("exec failed")} {
		slot, _ := makeFakeCommandSlot(0, nil, nil, runErr)
		err := slot.Start(testSlotRun)
		if err == nil || !strings.Contains(err.Error(), "slotctl start failed or timed out") {
			t.Fatalf("got %v", err)
		}
	}
}

func TestCommandSlot_ssh_exit_255_is_a_slot_error_without_stderr_or_local_fd(t *testing.T) {
	var gotArgv []string
	var gotFDs []int
	lockFD := 9
	id := mustConfigure(defaultSlot, defaultMachine)
	slot := &CommandSlot{
		Command:  []string{"/nix/store/x-ssh-slotctl"},
		Identity: &id,
		LockFD:   &lockFD,
		Remote:   true,
		Run: func(argv []string, _ []byte, passFDs []int, _ time.Duration) (SlotRunResult, error) {
			gotArgv = slices.Clone(argv)
			gotFDs = slices.Clone(passFDs)
			return SlotRunResult{ReturnCode: 255, Stderr: []byte(testToken)}, nil
		},
	}
	err := slot.Start(testSlotRun)
	if err == nil || !strings.HasPrefix(err.Error(), "SSH transport failed") || strings.Contains(err.Error(), testToken) {
		t.Fatalf("got %v", err)
	}
	wantArgv := []string{"/nix/store/x-ssh-slotctl", fmt.Sprintf("--slot %s start %s", defaultSlot, testSlotRun)}
	if !slices.Equal(gotArgv, wantArgv) || len(gotFDs) != 0 {
		t.Fatalf("argv=%v, fds=%v", gotArgv, gotFDs)
	}
}

func TestCommandSlot_ssh_caps_both_output_streams_before_logging_anything(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	for _, mode := range []string{"overflow-stdout", "overflow-stderr"} {
		t.Run(mode, func(t *testing.T) {
			t.Setenv("DISPATCHER_SSH_HELPER", mode)
			id := mustConfigure(defaultSlot, defaultMachine)
			slot := &CommandSlot{
				Command:  []string{exe},
				Identity: &id,
				Remote:   true,
			}
			_, err := slot.Observe()
			if err == nil || !strings.Contains(err.Error(), "output exceeded its limit") || strings.Contains(err.Error(), testToken) {
				t.Fatalf("got %v", err)
			}
		})
	}
}

func TestCommandSlot_ssh_pipe_pump_handles_payload_and_opposite_stream_without_deadlock(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("DISPATCHER_SSH_HELPER", "pump")
	input := append(bytes.Repeat([]byte("x"), 32768), []byte("done")...)
	res, err := runSSH([]string{exe}, input, nil, 10*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if res.ReturnCode != 0 || string(res.Stdout) != "done" || string(res.Stderr) != "warning" {
		t.Fatalf("res = %+v", res)
	}
}

func TestCommandSlot_ssh_pipe_pump_deadline_includes_a_client_that_never_exits(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("DISPATCHER_SSH_HELPER", "hang")
	_, err = runSSH([]string{exe}, bytes.Repeat([]byte("x"), 32768), nil, 200*time.Millisecond)
	if !errors.Is(err, errSSHTimeout) {
		t.Fatalf("expected errSSHTimeout, got %v", err)
	}
}

func TestCommandSlot_secrets_go_on_stdin_only(t *testing.T) {
	slot, calls := makeFakeCommandSlot(0, nil, nil, nil)
	if err := slot.Stage(testSlotRun, uuidFor(100), testToken, "opaque/attempt-1", pilotURL, testLabel); err != nil {
		t.Fatal(err)
	}
	if err := slot.Deliver(testSlotRun, map[string][]byte{"ci-signing-key": testSigningKey, "ncps-netrc": testNetrc}); err != nil {
		t.Fatal(err)
	}
	stageCall := (*calls)[0]
	deliverCall := (*calls)[1]
	if !slices.Equal(stageCall.Argv[len(stageCall.Argv)-2:], []string{"stage", testSlotRun}) ||
		!slices.Equal(deliverCall.Argv[len(deliverCall.Argv)-2:], []string{"deliver", testSlotRun}) {
		t.Fatal("unexpected stage/deliver argv")
	}
	if strings.Contains(fmt.Sprintf("%v%v", stageCall.Argv, deliverCall.Argv), testToken) {
		t.Fatal("token leaked in argv")
	}
	var stagePayload map[string]string
	_ = json.Unmarshal(stageCall.Input, &stagePayload)
	if stagePayload["token"] != testToken || stagePayload["uuid"] != uuidFor(100) || stagePayload["url"] != pilotURL || stagePayload["label"] != testLabel {
		t.Fatalf("stagePayload = %v", stagePayload)
	}
	var deliverPayload map[string]string
	_ = json.Unmarshal(deliverCall.Input, &deliverPayload)
	decodedNetrc, err := base64.StdEncoding.DecodeString(deliverPayload["ncps-netrc"])
	if err != nil || !bytes.Equal(decodedNetrc, testNetrc) {
		t.Fatal("deliver netrc mismatch")
	}

	slot2, calls2 := makeFakeCommandSlot(0, nil, nil, nil)
	if err := slot2.Stage(testSlotRun, uuidFor(100), "bad token", "opaque/attempt-1", pilotURL, testLabel); err == nil || !strings.Contains(err.Error(), "invalid runner token") {
		t.Fatalf("expected invalid runner token, got %v", err)
	}
	if len(*calls2) != 0 {
		t.Fatal("bad token must fail before invoking slotctl")
	}
}

func TestCommandSlot_egress_argv_and_its_refusals(t *testing.T) {
	slot, calls := makeFakeCommandSlot(0, nil, nil, nil)
	if err := slot.EgressTrusted(testSlotRun); err != nil {
		t.Fatal(err)
	}
	wantArgv := []string{"/nix/store/x-slotctl", "--slot", defaultSlot, "--hold-fd", "9", "egress", "trusted", testSlotRun}
	if !slices.Equal((*calls)[0].Argv, wantArgv) || len((*calls)[0].Input) != 0 {
		t.Fatalf("call = %+v", (*calls)[0])
	}

	for _, tc := range []struct {
		code string
		msg  string
	}{
		{"egress-address-conflict", "another host answers ARP for the trusted egress address; the slot host won't take it"},
		{"egress-address-missing", "the trusted egress address is not on the slot host's uplink (dropped on a conflict?)"},
	} {
		s, _ := makeFakeCommandSlot(1, nil, []byte(tc.code+"\n"), nil)
		err := s.EgressTrusted(testSlotRun)
		var egRef *EgressRefusedError
		if !errors.As(err, &egRef) || err.Error() != tc.msg {
			t.Fatalf("code %s: got %T %v", tc.code, err, err)
		}
	}

	for _, code := range []string{"egress-failed", "egress-not-delivered", "vm-not-running", "systemctl-failed", "no-trusted-egress"} {
		s, _ := makeFakeCommandSlot(1, nil, []byte(code+"\n"), nil)
		err := s.EgressTrusted(testSlotRun)
		var egRef *EgressRefusedError
		var slErr *SlotError
		if err == nil || errors.As(err, &egRef) || !errors.As(err, &slErr) {
			t.Fatalf("code %s: got %T %v", code, err, err)
		}
	}

	var remoteCalls [][]string
	lockFD := 9
	id := mustConfigure(defaultSlot, defaultMachine)
	remSlot := &CommandSlot{
		Command:  []string{"/nix/store/x-ssh-slotctl"},
		Identity: &id,
		LockFD:   &lockFD,
		Remote:   true,
		Run: func(argv []string, _ []byte, _ []int, _ time.Duration) (SlotRunResult, error) {
			remoteCalls = append(remoteCalls, slices.Clone(argv))
			return SlotRunResult{ReturnCode: 0}, nil
		},
	}
	if err := remSlot.EgressTrusted(testSlotRun); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(remoteCalls[0], []string{"/nix/store/x-ssh-slotctl", fmt.Sprintf("--slot %s egress trusted %s", defaultSlot, testSlotRun)}) {
		t.Fatalf("remoteCalls = %v", remoteCalls)
	}
}

func setupSlotctlProcessTest(t *testing.T) (*CommandSlot, *SlotctlProcess, *FakeSystemctl, string, string, int) {
	t.Helper()
	root := t.TempDir()
	id := mustConfigure(defaultSlot, defaultMachine)
	sys := newFakeSystemctl(id)
	vmDir := filepath.Join(root, "vm")
	credParent := filepath.Join(root, "credentials")
	credDir := filepath.Join(credParent, id.Slot)
	for _, d := range []string{vmDir, credParent} {
		_ = os.MkdirAll(d, 0o700)
	}
	cfg := writeSlotctlConfig(t, filepath.Join(root, "slotctl.json"), id.Slot, vmDir, credDir, slotctlConfigOptions{})
	lockFD, err := syscall.Open(filepath.Join(root, "lock"), syscall.O_CREAT|syscall.O_RDWR|syscall.O_CLOEXEC, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = syscall.Close(lockFD) })
	slot, sc := makeCommandSlot(t, id, cfg, sys.Run, &lockFD)
	return slot, sc, sys, vmDir, credDir, lockFD
}

func TestSlotctlProcess_round_trip(t *testing.T) {
	slot, _, sys, vmDir, credDir, _ := setupSlotctlProcessTest(t)
	snap, err := slot.Observe()
	if err != nil || !snap.VMIdle || !snap.AgainIdle || len(snap.Residual()) != 0 {
		t.Fatalf("snap = %+v, err = %v", snap, err)
	}
	if err := slot.Stage(testSlotRun, uuidFor(100), testToken, "opaque/attempt-1", noosphereURL, "nix-machines"); err != nil {
		t.Fatal(err)
	}
	obs2, err := slot.Observe()
	if err != nil || obs2.Run == nil || *obs2.Run != testSlotRun {
		t.Fatalf("obs2 = %+v, err = %v", obs2, err)
	}
	if err := slot.Start(testSlotRun); err != nil {
		t.Fatal(err)
	}
	if err := slot.Withdraw(&testSlotRun); err != nil {
		t.Fatal(err)
	}
	if readText(t, filepath.Join(credDir, "runner-token")) != testToken ||
		readText(t, filepath.Join(credDir, "forgejo-url")) != noosphereURL ||
		readText(t, filepath.Join(credDir, "runner-label")) != "nix-machines" {
		t.Fatal("staged credential files mismatch")
	}
	sys.SetDefault()
	_ = os.WriteFile(filepath.Join(vmDir, "var.img"), nil, 0o600)
	if err := slot.Scrub(&testSlotRun); err != nil {
		t.Fatal(err)
	}
	if fileExists(credDir) || fileExists(filepath.Join(vmDir, "var.img")) {
		t.Fatal("expected scrubbed")
	}
	obs3, err := slot.Observe()
	if err != nil || obs3.Run != nil {
		t.Fatal("expected run marker cleared")
	}
}

func TestSlotctlProcess_a_refusal_and_a_forged_command_line(t *testing.T) {
	slot, sc, _, _, _, _ := setupSlotctlProcessTest(t)
	if err := slot.Stage(testSlotRun, uuidFor(100), testToken, "opaque/attempt-1", pilotURL, testLabel); err != nil {
		t.Fatal(err)
	}
	err := slot.Deliver(testSlotRun, map[string][]byte{"ci-signing-key": testSigningKey, "ncps-netrc": testNetrc})
	if err == nil || !strings.HasPrefix(err.Error(), "this slot does not deliver CI credentials") {
		t.Fatalf("got %v", err)
	}

	cmd := exec.Command(slotctlBinary, "--config", sc.Config, "--slot", defaultSlot, "observe")
	cmd.Env = sc.Env
	var outBuf, errBuf bytes.Buffer
	cmd.Stdout = &outBuf
	cmd.Stderr = &errBuf
	runErr := cmd.Run()
	code, ok := exitStatusFromError(runErr)
	if !ok || code != 2 || outBuf.Len() != 0 || errBuf.String() != "invalid-request\n" {
		t.Fatalf("forged: code=%d out=%q err=%q", code, outBuf.String(), errBuf.String())
	}
}

func TestSlotctlProcess_an_unconfigured_slotctl_never_runs(t *testing.T) {
	_, sc, _, _, _, _ := setupSlotctlProcessTest(t)
	var stripped []string
	for _, kv := range sc.Env {
		if !strings.HasPrefix(kv, "SLOTCTL_CONFIG=") && !strings.HasPrefix(kv, "SLOTCTL_SELF=") {
			stripped = append(stripped, kv)
		}
	}
	id := mustConfigure(defaultSlot, defaultMachine)
	unconfigured := &CommandSlot{
		Command:  []string{slotctlBinary},
		Identity: &id,
		Run: func(argv []string, input []byte, passFDs []int, timeout time.Duration) (SlotRunResult, error) {
			return sc.RunWithEnv(argv, input, passFDs, timeout, stripped)
		},
	}
	_, err := unconfigured.Observe()
	if err == nil || !strings.HasPrefix(err.Error(), "slotctl observe failed (exit 2)") {
		t.Fatalf("got %v", err)
	}
}

// TestExportSlotctlConstants exports the Go dispatcher's constants for Go slotctl's
// TestSharedConstantsAndCodes contract test (and validates the dispatcher side directly).
func TestExportSlotctlConstants(t *testing.T) {
	id := mustConfigure(defaultSlot, defaultMachine)
	slot := &CommandSlot{Command: []string{"slotctl"}, Identity: &id}

	codeSet := make(map[string]bool)
	for code := range slotctlRefusals {
		codeSet[code] = true
	}
	codeSet["systemctl-failed"] = true
	codeSet["unknown-state-vm"] = true
	for _, kind := range supportUnits {
		codeSet["unknown-state-"+kind] = true
	}
	codes := make([]string, 0, len(codeSet))
	for code := range codeSet {
		codes = append(codes, code)
	}
	slices.Sort(codes)
	for _, code := range codes {
		if slot.refusal("scrub", []byte(code+"\n")) == "" {
			t.Fatalf("unmapped slotctl refusal: %s", code)
		}
	}

	stripAnchors := func(re *regexp.Regexp) string {
		s := re.String()
		if !strings.HasPrefix(s, `\A`) || !strings.HasSuffix(s, `\z`) {
			t.Fatalf("regex %q missing \\A...\\z anchors", s)
		}
		s = strings.TrimPrefix(strings.TrimSuffix(s, `\z`), `\A`)
		return strings.ReplaceAll(s, printable1To4096, `[!-~]{1,4096}`)
	}

	var forgeURLs []string
	for _, host := range forges {
		forgeURLs = append(forgeURLs, "https://"+host)
	}
	slices.Sort(forgeURLs)

	var actions []string
	for verb := range slotctlActions {
		actions = append(actions, verb)
	}
	slices.Sort(actions)

	shapes := make(map[string]string, len(trustShapes))
	for name, re := range trustShapes {
		shapes[name] = stripAnchors(re)
	}

	rawHandleInputs := []string{
		`"opaque/attempt-1"`,
		`""`,
		`"` + strings.Repeat("x", 1024) + `"`,
		`"` + strings.Repeat("x", 1025) + `"`,
		`"line\nbreak"`,
		`"\ud800"`,
		`7`,
		`null`,
	}
	type handleCase struct {
		Value json.RawMessage `json:"value"`
		OK    bool            `json:"ok"`
	}
	handleCases := make([]handleCase, len(rawHandleInputs))
	for i, raw := range rawHandleInputs {
		val, err := decodeStrictJSON([]byte(raw))
		str, isStr := val.(string)
		handleCases[i] = handleCase{
			Value: json.RawMessage(raw),
			OK:    err == nil && isStr && handleOK(str),
		}
	}

	payload := map[string]any{
		"regexes": map[string]string{
			"TOKEN":      stripAnchors(tokenRe),
			"UUID":       stripAnchors(uuidRe),
			"SLOT_NAME":  stripAnchors(slotNameRe),
			"LABEL_NAME": stripAnchors(labelNameRe),
			"RUN_PILOT":  stripAnchors(runnerPattern("ryza-eph-1")),
			"RUN_PEER":   stripAnchors(runnerPattern("terra-eph-1")),
		},
		"codes":         codes,
		"support_units": supportUnits,
		"forge_urls":    forgeURLs,
		"trust_shapes":  shapes,
		"results":       results,
		"trust_files":   trustFiles,
		"actions":       actions,
		"handle_cases":  handleCases,
	}

	encoded, err := json.Marshal(payload)
	if err != nil {
		t.Fatal(err)
	}
	encoded = append(encoded, '\n')

	if outPath := os.Getenv("SLOTCTL_CONSTANTS_JSON"); outPath != "" {
		if err := os.WriteFile(outPath, encoded, 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

// --- Additional Task 3 Tests: Bidirectional State Compatibility, CLI Exit Codes, Pause Files, Untrusted Limit After Restart, --hold-fd ---

func TestStateCompatibility_BidirectionalWithPythonFormat(t *testing.T) {
	// Representative Python-generated JSON files (json.dump(..., separators=(",", ":"))).
	pilotRun := "eph-0123456789ab-ryza-0123456789abcdef0123456789abcdef"
	terraRun := "eph-fedcba987654-terra-eph-1-abcdef0123456789abcdef0123456789"
	runnerUUID := uuidFor(105)

	fixtures := []struct {
		name      string
		slot      string
		stateFile string
		rawJSON   string
		check     func(t *testing.T, st *Store)
	}{
		{
			name:      "idle_with_legacy_int_unpicked_and_float_refusal",
			slot:      "ryza-eph-1",
			stateFile: "state.json",
			rawJSON:   `{"version":2,"slot":"ryza-eph-1","owner_id":42,"active":null,"ambiguous":{},"retired":["job/done-1"],"refusals":{"job/ref-1":{"count":2,"first_at":1800000123.456789}},"trust_ids":{"manjo":42},"unpicked":{"job/held-1":3}}`,
			check: func(t *testing.T, st *Store) {
				if st.Data.Unpicked["job/held-1"] != (UnpickedEntry{Count: 3, RetryAt: 0}) {
					t.Fatalf("legacy unpicked migration failed: %+v", st.Data.Unpicked)
				}
				if st.Data.Refusals["job/ref-1"].FirstAt != 1800000123.456789 {
					t.Fatalf("float timestamp precision lost: %v", st.Data.Refusals["job/ref-1"].FirstAt)
				}
			},
		},
		{
			name:      "active_intent_phase",
			slot:      "ryza-eph-1",
			stateFile: "state.json",
			rawJSON:   fmt.Sprintf(`{"version":2,"slot":"ryza-eph-1","owner_id":42,"active":{"handle":"h/1","name":%q,"runner":null,"phase":"intent","queued_at":null},"ambiguous":{},"retired":[],"refusals":{}}`, pilotRun),
			check: func(t *testing.T, st *Store) {
				if st.Data.Active == nil || st.Data.Active.Phase != "intent" || st.Data.Active.Runner != nil || st.Data.Active.QueuedAt != nil {
					t.Fatalf("active intent mismatch: %+v", st.Data.Active)
				}
			},
		},
		{
			name:      "active_start_trusted_revalidating_org_pool",
			slot:      "terra-eph-1",
			stateFile: "pool-forge.noosphere.uk:org:monolith-softworks.json",
			rawJSON: fmt.Sprintf(
				`{"version":2,"slot":"terra-eph-1","owner_id":64,"active":{"handle":"h/2","name":%q,"runner":{"id":105,"uuid":%q},"phase":"start","queued_at":1800000010.25,"picked_up_at":1800000017.5,"trusted":{"task_id":71,"run_id":507},"revalidate_by":1800000617.5},"ambiguous":{"h/amb1":{"name":%q,"runners":null,"absent_since":1800000000},"h/amb2":{"name":%q,"runners":[{"id":106,"uuid":%q}]}},"retired":[],"refusals":{},"trust_ids":{"manjo":42},"unpicked":{"h/u1":{"count":2,"retry_at":1800000120.75}}}`,
				terraRun, runnerUUID, terraRun, terraRun, uuidFor(106),
			),
			check: func(t *testing.T, st *Store) {
				a := st.Data.Active
				if a == nil || a.Trusted == nil || a.Trusted.TaskID != 71 || a.Trusted.RunID != 507 || *a.RevalidateBy != 1800000617.5 {
					t.Fatalf("trusted active mismatch: %+v", a)
				}
				if *st.Data.Ambiguous["h/amb1"].AbsentSince != 1800000000 || len(*st.Data.Ambiguous["h/amb2"].Runners) != 1 {
					t.Fatalf("ambiguous mismatch: %+v", st.Data.Ambiguous)
				}
			},
		},
		{
			name:      "active_cleanup_and_release_phases",
			slot:      "ryza-eph-1",
			stateFile: "state.json",
			rawJSON:   fmt.Sprintf(`{"version":2,"slot":"ryza-eph-1","owner_id":42,"active":{"handle":"h/3","name":%q,"runner":{"id":105,"uuid":%q},"phase":"release","queued_at":null},"ambiguous":{},"retired":[],"refusals":{}}`, pilotRun, runnerUUID),
			check: func(t *testing.T, st *Store) {
				if st.Data.Active == nil || st.Data.Active.Phase != "release" {
					t.Fatalf("release mismatch: %+v", st.Data.Active)
				}
			},
		},
	}

	for _, fx := range fixtures {
		t.Run(fx.name, func(t *testing.T) {
			dir := t.TempDir()
			fullPath := filepath.Join(dir, fx.stateFile)
			if err := os.WriteFile(fullPath, []byte(fx.rawJSON), 0o600); err != nil {
				t.Fatal(err)
			}
			st, err := loadStore(dir, fx.stateFile, fx.slot)
			if err != nil {
				t.Fatalf("loadStore(%s): %v", fx.name, err)
			}
			fx.check(t, st)

			// Round-trip save and re-verify strict JSON invariants that Python's Store._valid requires:
			// compact JSON (no spaces), integer tokens for all IDs/counts/absent_since/migrated 0,
			// and valid reload.
			if err := st.Save(StorePatch{}); err != nil {
				t.Fatalf("Save: %v", err)
			}
			savedBytes, err := os.ReadFile(fullPath)
			if err != nil {
				t.Fatal(err)
			}
			if bytes.ContainsAny(savedBytes, " \n\t") {
				t.Fatalf("expected compact JSON separators without whitespace, got: %s", savedBytes)
			}
			reloaded, err := loadStore(dir, fx.stateFile, fx.slot)
			if err != nil {
				t.Fatalf("reload failed: %v", err)
			}
			fx.check(t, reloaded)

			// Also verify Claim recovery creates exact 12-hex-char 0600 files matching Python's Claims.recover.
			pool := mustPool(t, "ugalabugala", pilotPoolMap(nil))
			pool.StateFile = fx.stateFile
			claimRoot := filepath.Join(dir, "claims")
			if err := os.Mkdir(claimRoot, 0o700); err != nil {
				t.Fatal(err)
			}
			claims := newClaims(claimRoot, map[string]string{fx.slot: dir}, pool, fx.slot)
			if err := claims.Recover(reloaded); err != nil {
				t.Fatalf("claims.Recover: %v", err)
			}
			if reloaded.Data.Active != nil {
				cf := filepath.Join(claims.Directory, handleDigest(reloaded.Data.Active.Handle))
				info, err := os.Lstat(cf)
				if err != nil || info.Mode().Perm() != 0o600 || info.Size() != 0 {
					t.Fatalf("claim marker %s invalid: info=%v err=%v", cf, info, err)
				}
			}
		})
	}
}

func runDispatcherCLI(t *testing.T, argv []string, extraEnv ...string) (int, string, string) {
	t.Helper()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe, argv...)
	cmd.Env = append(os.Environ(), "DISPATCHER_CLI_SUBPROCESS=1")
	cmd.Env = append(cmd.Env, extraEnv...)
	var outBuf, errBuf bytes.Buffer
	cmd.Stdout = &outBuf
	cmd.Stderr = &errBuf
	err = cmd.Run()
	code := 0
	if err != nil {
		var ok bool
		code, ok = exitStatusFromError(err)
		if !ok {
			t.Fatalf("unexpected exec error: %v", err)
		}
	}
	return code, outBuf.String(), errBuf.String()
}

func TestCLIExitCodes(t *testing.T) {
	// 1. Exit 0 on -h / --help.
	for _, flag := range []string{"-h", "--help"} {
		code, stdout, stderr := runDispatcherCLI(t, []string{flag})
		if code != 0 || !strings.HasPrefix(stdout, "usage:") || stderr != "" {
			t.Fatalf("%s: code=%d stdout=%q stderr=%q", flag, code, stdout, stderr)
		}
	}

	// 2. Exit 2 on usage / argument validation errors.
	badArgvs := [][]string{
		{},
		{"--unknown-flag"},
		append(makeCLIArgs(nil), "--ssh-command", "/nix/store/x-ssh"),
		makeCLIArgs(map[string]*string{"slotctl": nil}),
		makeCLIArgs(map[string]*string{"vm-deadline": strPtr("-5")}),
		makeCLIArgs(map[string]*string{"untrusted-limit": strPtr("0")}),
		makeCLIArgs(map[string]*string{"state-dir": strPtr("relative/state")}),
		makeCLIArgs(map[string]*string{"slot": strPtr("BAD_SLOT")}),
	}
	for i, argv := range badArgvs {
		code, stdout, stderr := runDispatcherCLI(t, argv)
		if code != 2 || stdout != "" || !strings.Contains(stderr, "error:") {
			t.Fatalf("bad argv %d: code=%d stdout=%q stderr=%q", i, code, stdout, stderr)
		}
	}

	// 3. Exit 1 on runtime/state errors via runMain (with ExpectedUID matching current user for non-root test runs,
	// plus explicit UID mismatch test via real subprocess when non-root!).
	if os.Geteuid() != 0 {
		root := t.TempDir()
		stateDir := filepath.Join(root, "state")
		_ = os.MkdirAll(stateDir, 0o700)
		code, _, stderr := runDispatcherCLI(t, makeCLIArgs(map[string]*string{"state-dir": strPtr(stateDir)}))
		if code != 1 || !strings.Contains(stderr, "state directory must be root-owned with mode 0700") {
			t.Fatalf("non-root state-dir check: code=%d stderr=%q", code, stderr)
		}
	}

	myUID := uint32(os.Geteuid())
	runWithUID := func(argv []string, opts MainOptions) (int, string) {
		var outBuf, errBuf bytes.Buffer
		opts.ExpectedUID = &myUID
		code := runMain(argv, &outBuf, &errBuf, opts)
		return code, errBuf.String()
	}

	// Bad mode 0755 on state-dir -> exit 1.
	{
		root := t.TempDir()
		stateDir := filepath.Join(root, "state")
		_ = os.MkdirAll(stateDir, 0o755)
		_ = os.Chmod(stateDir, 0o755)
		code, stderr := runWithUID(makeCLIArgs(map[string]*string{"state-dir": strPtr(stateDir)}), MainOptions{})
		if code != 1 || !strings.Contains(stderr, "state directory must be root-owned with mode 0700") {
			t.Fatalf("mode 0755: code=%d stderr=%q", code, stderr)
		}
	}

	// Symlink state-dir -> exit 1.
	{
		root := t.TempDir()
		realDir := filepath.Join(root, "real")
		_ = os.MkdirAll(realDir, 0o700)
		linkDir := filepath.Join(root, "link")
		_ = os.Symlink(realDir, linkDir)
		code, stderr := runWithUID(makeCLIArgs(map[string]*string{"state-dir": strPtr(linkDir)}), MainOptions{})
		if code != 1 || !strings.Contains(stderr, "state directory must be root-owned with mode 0700") {
			t.Fatalf("symlink state-dir: code=%d stderr=%q", code, stderr)
		}
	}

	// Held state.lock -> exit 1.
	{
		root := t.TempDir()
		stateDir := filepath.Join(root, "state")
		_ = os.MkdirAll(stateDir, 0o700)
		lockFD, err := syscall.Open(filepath.Join(stateDir, "state.lock"), syscall.O_CREAT|syscall.O_RDWR|syscall.O_CLOEXEC, 0o600)
		if err != nil {
			t.Fatal(err)
		}
		defer syscall.Close(lockFD)
		if err := syscall.Flock(lockFD, syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
			t.Fatal(err)
		}
		code, stderr := runWithUID(makeCLIArgs(map[string]*string{"state-dir": strPtr(stateDir)}), MainOptions{})
		if code != 1 || !strings.Contains(stderr, "another dispatcher holds the state lock") {
			t.Fatalf("busy state.lock: code=%d stderr=%q", code, stderr)
		}
	}

	// Invalid pools.json, removed pool with active registration, invalid claim-states.json, startup withdraw failure -> exit 1.
	{
		root := t.TempDir()
		stateDir := filepath.Join(root, "state")
		_ = os.MkdirAll(stateDir, 0o700)
		poolsPath := filepath.Join(root, "pools.json")
		claimsMapPath := filepath.Join(root, "claim-states.json")

		_ = os.WriteFile(poolsPath, []byte(`{"bad": 1}`), 0o600)
		code, stderr := runWithUID(makeCLIArgs(map[string]*string{
			"state-dir":    strPtr(stateDir),
			"pools":        strPtr(poolsPath),
			"claim-states": strPtr(claimsMapPath),
		}), MainOptions{})
		if code != 1 || !strings.Contains(stderr, "invalid dispatcher pool configuration") {
			t.Fatalf("bad pools.json: code=%d stderr=%q", code, stderr)
		}

		validPoolsBytes, _ := json.Marshal(map[string]any{"ugalabugala": pilotPoolMap(nil)})
		_ = os.WriteFile(poolsPath, validPoolsBytes, 0o600)
		_ = os.WriteFile(claimsMapPath, []byte(`{"other-slot": "/other"}`), 0o600)
		code, stderr = runWithUID(makeCLIArgs(map[string]*string{
			"state-dir":    strPtr(stateDir),
			"pools":        strPtr(poolsPath),
			"claim-states": strPtr(claimsMapPath),
		}), MainOptions{})
		if code != 1 || !strings.Contains(stderr, "invalid dispatcher claim state map") {
			t.Fatalf("bad claim-states.json: code=%d stderr=%q", code, stderr)
		}

		validClaimsBytes, _ := json.Marshal(map[string]string{"terra-eph-1": stateDir})
		_ = os.WriteFile(claimsMapPath, validClaimsBytes, 0o600)
		// Missing claimRoot parent directory must fail closed (L2: single-level mkdir, never MkdirAll).
		claimRoot := filepath.Join(root, "claims")
		code, stderr = runWithUID(makeCLIArgs(map[string]*string{
			"state-dir":    strPtr(stateDir),
			"pools":        strPtr(poolsPath),
			"claim-states": strPtr(claimsMapPath),
			"slotctl":      strPtr("/nonexistent/slotctl"),
		}), MainOptions{ClaimRoot: claimRoot})
		if code != 1 || !strings.Contains(stderr, "cannot update the dispatcher claim directory; refusing dispatch") {
			t.Fatalf("missing claimRoot: code=%d stderr=%q", code, stderr)
		}

		// Missing slotctl binary causes startup withdraw() to fail with SlotError -> exit 1.
		if err := os.Mkdir(claimRoot, 0o700); err != nil {
			t.Fatal(err)
		}
		code, stderr = runWithUID(makeCLIArgs(map[string]*string{
			"state-dir":    strPtr(stateDir),
			"pools":        strPtr(poolsPath),
			"claim-states": strPtr(claimsMapPath),
			"slotctl":      strPtr("/nonexistent/slotctl"),
		}), MainOptions{ClaimRoot: claimRoot})
		if code != 1 || !strings.Contains(stderr, "slotctl observe failed or timed out for terra-eph-1") {
			t.Fatalf("startup withdraw failure: code=%d stderr=%q", code, stderr)
		}

		// Symlink state.lock -> O_NOFOLLOW open error -> generic catch-all log without traceback -> exit 1.
		_ = os.Remove(filepath.Join(stateDir, "state.lock"))
		_ = os.Symlink(filepath.Join(root, "target"), filepath.Join(stateDir, "state.lock"))
		code, stderr = runWithUID(makeCLIArgs(map[string]*string{
			"state-dir":    strPtr(stateDir),
			"pools":        strPtr(poolsPath),
			"claim-states": strPtr(claimsMapPath),
		}), MainOptions{})
		if code != 1 || !strings.Contains(stderr, "dispatcher stopped unexpectedly; check local slot configuration and durable state") {
			t.Fatalf("unexpected error catch-all: code=%d stderr=%q", code, stderr)
		}
	}
}

func strPtr(s string) *string { return &s }

func TestPauseFiles_EdgeCases(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}

	// 1. Broken symlink at pause path still pauses dispatch (checked via lstat, not stat).
	if err := os.Symlink("/nonexistent/target", h.pause); err != nil {
		t.Fatal(err)
	}
	h.tick(0)
	if len(h.forge.Paths("POST")) != 0 || h.state().Active != nil {
		t.Fatal("broken symlink pause file must block dispatch")
	}
	_ = os.Remove(h.pause)

	// 2. Non-ENOENT lstat error (pause file path under a regular file -> ENOTDIR) logs SlotError and refuses dispatch.
	blockerFile := filepath.Join(h.root, "not-a-dir")
	_ = os.WriteFile(blockerFile, []byte("x"), 0o600)
	h.dispatcher.Pause = filepath.Join(blockerFile, "pause")
	h.tick(0)
	if !strings.Contains(h.logs.String(), "cannot check the dispatch pause flag; refusing new dispatch") ||
		len(h.forge.Paths("POST")) != 0 {
		t.Fatalf("expected pause check SlotError, logs=%s", h.logs.String())
	}

	// 3. Clearing the bad pause path allows dispatch to proceed.
	h.dispatcher.Pause = h.pause
	h.tick(poll)
	if len(h.forge.Paths("POST")) != 1 || h.state().Active == nil {
		t.Fatal("expected dispatch once pause flag is clear")
	}
}

func TestUntrustedLimit_AfterRestart(t *testing.T) {
	h := newDispHarness(t)
	h.forge.Jobs = []map[string]any{makeJob(0, "", nil)}
	h.tick(0)
	h.system.Set("", unitStateOpts{Active: "active"})
	h.tick(120)
	// Pick up at t=120s.
	h.forge.Jobs = []map[string]any{makeJob(0, "", map[string]any{"status": "running", "task_id": int64(71)})}
	h.tick(busyPollFast)
	pickupWall := *h.state().Active.PickedUpAt

	// Advance 40 minutes, then restart the dispatcher with a custom 45-min (2700s) untrusted limit.
	h.tick(40 * 60)
	if len(h.system.Mutations("stop")) != 0 {
		t.Fatal("stopped before limit")
	}

	slot, sc := makeCommandSlot(t, h.id, h.config, h.system.Run, nil)
	h.slotctls = append(h.slotctls, sc)
	st, err := loadStore(h.stateDir, h.pool.StateFile, h.id.Slot)
	if err != nil {
		t.Fatal(err)
	}
	if *st.Data.Active.PickedUpAt != pickupWall {
		t.Fatal("picked_up_at not persisted across restart")
	}
	q, err := newQueue(
		&Forgejo{Pool: h.pool, PatFile: h.patFile, SlotName: h.id.Slot, BaseURL: h.forge.URL()},
		slot,
		st,
		newClaims(h.claimRoot, h.stateDirs, h.pool, h.id.Slot),
		QueueOptions{
			Monotonic:      h.clock.Monotonic,
			Wall:           h.clock.Wall,
			VMDeadline:     stdDeadline,
			UntrustedLimit: 45 * 60,
		},
	)
	if err != nil {
		t.Fatal(err)
	}
	d, err := newDispatcher([]*Queue{q}, DispatcherOptions{Monotonic: h.clock.Monotonic, Pause: h.pause, HostPause: h.hostPause})
	if err != nil {
		t.Fatal(err)
	}
	h.dispatcher = d

	// Remaining from pickupWall + 45m: 5m - 1s should not stop, +1s must stop!
	elapsedSincePickup := h.clock.Wall() - pickupWall
	remToLimit := 45*60 - elapsedSincePickup
	h.tick(remToLimit - 1)
	if len(h.system.Mutations("stop")) != 0 {
		t.Fatal("stopped 1s early after restart")
	}
	h.tick(1)
	if len(h.system.Mutations("stop")) != 1 || !strings.Contains(h.logs.String(), "untrusted job reached its 45 min limit") {
		t.Fatalf("expected 45 min limit stop after restart, logs=%s", h.logs.String())
	}
}

func TestHoldFD_LockInheritedBySystemctlAndNoStrayFDs(t *testing.T) {
	requireSlotctlTestEnv(t)
	if err := markCloseOnExec(); err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	id := mustConfigure(defaultSlot, defaultMachine)
	sys := newFakeSystemctl(id)
	vmDir := filepath.Join(root, "vm")
	credParent := filepath.Join(root, "credentials")
	credDir := filepath.Join(credParent, id.Slot)
	for _, d := range []string{vmDir, credParent} {
		_ = os.MkdirAll(d, 0o700)
	}
	cfg := writeSlotctlConfig(t, filepath.Join(root, "slotctl.json"), id.Slot, vmDir, credDir, slotctlConfigOptions{})

	// Open and flock state.lock just like main.go does, plus open a stray descriptor to ensure it does NOT leak.
	holdPath := filepath.Join(root, "state.lock")
	holdFD, err := syscall.Open(holdPath, syscall.O_CREAT|syscall.O_RDWR|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	defer syscall.Close(holdFD)
	if err := syscall.Flock(holdFD, syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		t.Fatal(err)
	}

	strayFD, err := syscall.Open(filepath.Join(root, "stray"), syscall.O_CREAT|syscall.O_RDWR|syscall.O_CLOEXEC, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	defer syscall.Close(strayFD)

	var holdStat syscall.Stat_t
	if err := syscall.Fstat(holdFD, &holdStat); err != nil {
		t.Fatal(err)
	}
	sys.CheckHoldLockPath = holdPath
	t.Setenv("SLOTCTL_RECORD_FDS", "1")
	slot, proc := makeCommandSlot(t, id, cfg, sys.Run, &holdFD)
	if _, err := slot.Observe(); err != nil {
		t.Fatalf("Observe with --hold-fd failed: %v", err)
	}
	if !sys.LastHoldFlockBusy {
		t.Fatal("expected state.lock flock to be held while systemctl ran")
	}
	// slotctl passes only [holdFD, slotLockFD] as ExtraFiles -> FDs 3 and 4 in systemctl; strayFD never leaks,
	// and FD 3 in systemctl must have the exact (dev, ino) of state.lock.
	if len(sys.OpenFDs) == 0 || !slices.Equal(sys.OpenFDs[0], []int{3, 4}) {
		t.Fatalf("expected systemctl open FDs [3 4], got %v", sys.OpenFDs)
	}
	if proc.LastFD3Dev != uint64(holdStat.Dev) || proc.LastFD3Ino != holdStat.Ino {
		t.Fatalf("systemctl FD 3 (dev=%d, ino=%d) != state.lock (dev=%d, ino=%d)", proc.LastFD3Dev, proc.LastFD3Ino, holdStat.Dev, holdStat.Ino)
	}

	// Also verify runSSH passes zero extra FDs to SSH children.
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("DISPATCHER_SSH_HELPER", "leak-check")
	res, err := runSSH([]string{exe}, nil, []int{holdFD, strayFD}, 5*time.Second)
	if err != nil || res.ReturnCode != 0 {
		t.Fatalf("runSSH leak-check failed: res=%+v err=%v", res, err)
	}
	var leaked []int
	if err := json.Unmarshal(res.Stdout, &leaked); err != nil {
		t.Fatal(err)
	}
	if len(leaked) != 0 {
		t.Fatalf("SSH child inherited unexpected FDs: %v", leaked)
	}
}
