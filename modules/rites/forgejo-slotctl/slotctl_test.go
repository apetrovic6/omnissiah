package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

const (
	testSlot          = "ryza-eph-1"
	testVM            = "microvm@ryza-eph-1.service"
	testSystemctl     = "/test/systemctl"
	testSystemdRun    = "/test/systemd-run"
	testSelfPath      = "/test/forgejo-slotctl"
	testEgress        = "forgejo-ephemeral-trusted-egress@ryza-eph-1.service"
	testCleanup       = "forgejo-ephemeral-trusted-egress-cleanup@ryza-eph-1.service"
	testToken         = "synthetic-ephemeral-runner-token-not-a-secret"
	testSigningSecret = "c3ludGhldGljLXNpZ25pbmcta2V5LW5vdC1hLXNlY3JldC1ub3QtYS1zZWNyZXQtcGFkZGluZy1wYWRkaW5nLXg=" // gitleaks:allow
	testNetrcPassword = "0123456789abcdef-synthetic-netrc-password-not-a-secret"
	testPilotURL      = "https://forge.ugalabugala.org"
	testNoosphereURL  = "https://forge.noosphere.uk"
	testLabel         = "nix-eph"
)

const (
	processTestMarker = "SLOTCTL_GO_TEST_PROCESS"
	processTestRoot   = "SLOTCTL_GO_TEST_ROOT"
	processTestExe    = "SLOTCTL_GO_TEST_EXECUTABLE"
)

func TestMain(m *testing.M) {
	if os.Getenv(processTestMarker) == "1" {
		root := os.Getenv(processTestRoot)
		os.Exit(processMain(Options{
			SystemctlPath:  filepath.Join(root, "bin", "systemctl"),
			SystemdRunPath: filepath.Join(root, "bin", "systemd-run"),
			LockRoot:       filepath.Join(root, "slot-locks"),
		}))
	}
	os.Exit(m.Run())
}

var (
	testSlotRun    = "eph-" + strings.Repeat("0", 12) + "-ryza-" + strings.Repeat("a", 32)
	testWatchdog   = "forgejo-slot-expiry-" + testSlot + "-" + testSlotRun
	testSupport    = slotSupportUnits(testSlot)
	testSigningKey = []byte("ci.noosphere.uk-2:" + testSigningSecret)
	testNetrc      = []byte("machine ncps.noosphere.uk\nlogin forgejo-runner\npassword " + testNetrcPassword + "\n")
	testSccacheSec = strings.Repeat("0123456789abcdef", 4) // gitleaks:allow
	testSccache    = []byte("[default]\naws_access_key_id = GK" + strings.Repeat("ab", 12) + "\naws_secret_access_key = " + testSccacheSec + "\n")
)

func uuidFor(n int) string {
	return fmt.Sprintf("00000000-0000-4000-a000-%012x", n)
}

func defaultStagePayload() map[string]any {
	return map[string]any{
		"uuid":   uuidFor(100),
		"token":  testToken,
		"handle": "opaque/attempt-1",
		"url":    testPilotURL,
		"label":  testLabel,
	}
}

func defaultDeliverPayload() map[string]any {
	return map[string]any{
		"ci-signing-key": base64.StdEncoding.EncodeToString(testSigningKey),
		"ncps-netrc":     base64.StdEncoding.EncodeToString(testNetrc),
	}
}

func createSlotLock(t *testing.T, root, slot string) {
	t.Helper()
	if err := os.MkdirAll(root, 0o700); err != nil {
		t.Fatalf("mkdir lock root: %v", err)
	}
	if err := os.Chmod(root, 0o700); err != nil {
		t.Fatalf("chmod lock root: %v", err)
	}
	lockFile := filepath.Join(root, slot+".lock")
	f, err := os.OpenFile(lockFile, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		t.Fatalf("create lock file: %v", err)
	}
	_ = f.Close()
	if err := os.Chmod(lockFile, 0o600); err != nil {
		t.Fatalf("chmod lock file: %v", err)
	}
}

type configOpts struct {
	trustDir      string
	deliver       bool
	fixedPilot    bool
	minFreeBytes  uint64
	expiryMinutes int64
	trustedEgress bool
	sccacheRO     bool
	pauseFile     string
}

func currentUserAndGroup(t *testing.T) (string, string) {
	t.Helper()
	u, err := user.LookupId(strconv.Itoa(os.Getuid()))
	if err != nil {
		t.Fatalf("lookup current uid: %v", err)
	}
	g, err := user.LookupGroupId(strconv.Itoa(os.Getgid()))
	if err != nil {
		t.Fatalf("lookup current gid: %v", err)
	}
	return u.Username, g.Name
}

func writeSlotctlConfig(t *testing.T, path, slot, vmDir, credDir string, opts configOpts) string {
	t.Helper()
	trustDir := opts.trustDir
	if trustDir == "" {
		trustDir = filepath.Join(filepath.Dir(credDir), slot+"-trust")
	}
	minFree := opts.minFreeBytes
	if minFree == 0 {
		minFree = 1
	}
	expiry := opts.expiryMinutes
	if expiry == 0 {
		expiry = 75
	}
	uName, gName := currentUserAndGroup(t)
	entry := map[string]any{
		"vm_dir":         vmDir,
		"credential_dir": credDir,
		"trust_dir":      trustDir,
		"deliver":        opts.deliver,
		"fixed_pilot":    opts.fixedPilot,
		"user":           uName,
		"group":          gName,
		"min_free_bytes": minFree,
		"expiry_minutes": expiry,
	}
	if opts.trustedEgress {
		entry["trusted_egress"] = true
	}
	if opts.sccacheRO {
		entry["sccache_ro"] = true
	}
	if opts.pauseFile != "" {
		entry["pause_file"] = opts.pauseFile
	}
	raw, err := json.Marshal(map[string]any{
		"slots": map[string]any{
			slot: entry,
		},
	})
	if err != nil {
		t.Fatalf("marshal config: %v", err)
	}
	if err := os.WriteFile(path, raw, 0o600); err != nil {
		t.Fatalf("write config: %v", err)
	}
	return path
}

type fakeSystemctl struct {
	t                   *testing.T
	vm                  string
	states              map[string][]byte
	calls               [][]string
	passFDsSeen         [][]int
	watchdogs           map[string]bool
	watchdogArmFails    bool
	watchdogCancelFails bool
	onWatchdogCancel    func()
	resetFails          int
	startFails          bool
	stopFails           bool
	expireFails         bool
	egressExit          string
	egressActive        bool
	egressRuns          bool
	egressExited        int
	egressResult        string
	egressStatus        string
	egressShowFails     bool
	egressCleanupFails  bool
	cleanupTimeouts     []time.Duration
}

func newFakeSystemctl(t *testing.T) *fakeSystemctl {
	return &fakeSystemctl{
		t:            t,
		vm:           testVM,
		states:       make(map[string][]byte),
		watchdogs:    make(map[string]bool),
		egressExit:   "0",
		egressRuns:   true,
		egressResult: "success",
		egressStatus: "0",
	}
}

type stateSpec struct {
	unit    string
	active  string
	pending string
	result  string
	loaded  string
}

func (f *fakeSystemctl) set(spec stateSpec) {
	unit := spec.unit
	if unit == "" {
		unit = f.vm
	}
	active := spec.active
	if active == "" {
		active = "inactive"
	}
	result := spec.result
	if result == "" {
		result = "success"
	}
	loaded := spec.loaded
	if loaded == "" {
		loaded = "loaded"
	}
	f.states[unit] = []byte(fmt.Sprintf(
		"LoadState=%s\nActiveState=%s\nJob=%s\nResult=%s\n",
		loaded, active, spec.pending, result,
	))
}

func (f *fakeSystemctl) run(argv []string, passFDs []int, timeout time.Duration) ([]byte, int, error) {
	f.calls = append(f.calls, slices.Clone(argv))
	f.passFDsSeen = append(f.passFDsSeen, slices.Clone(passFDs))
	if timeout <= 0 {
		f.t.Fatalf("expected positive timeout, got %v", timeout)
	}

	if argv[0] == testSystemdRun {
		if f.watchdogArmFails {
			return nil, 1, errors.New("systemd-run failed")
		}
		var stem string
		for _, arg := range argv {
			if after, ok := strings.CutPrefix(arg, "--unit="); ok {
				stem = after
				break
			}
		}
		f.watchdogs[stem+".timer"] = true
		f.watchdogs[stem+".service"] = true
		return nil, 0, nil
	}

	if len(argv) < 3 || argv[0] != testSystemctl || argv[1] != "--system" || argv[2] != "--no-pager" {
		f.t.Fatalf("unexpected systemctl prefix: %v", argv)
	}

	last := argv[len(argv)-1]
	if last == testEgress || last == testCleanup {
		return f.handleEgress(argv, timeout)
	}

	if slices.Contains(argv, "show") {
		if !slices.Contains(argv, "--all") || !slices.Contains(argv, "--property=LoadState,ActiveState,Job,Result") {
			f.t.Fatalf("unexpected show argv: %v", argv)
		}
		data, ok := f.states[last]
		if !ok {
			data = []byte("LoadState=loaded\nActiveState=inactive\nJob=\nResult=success\n")
		}
		return data, 0, nil
	}

	if slices.Contains(argv, "reset-failed") {
		want := []string{testSystemctl, "--system", "--no-pager", "reset-failed", f.vm}
		if !slices.Equal(argv, want) {
			f.t.Fatalf("unexpected reset-failed argv: %v", argv)
		}
		if f.resetFails > 0 {
			f.resetFails--
			return nil, 1, errors.New("reset-failed error")
		}
		f.set(stateSpec{})
		return nil, 0, nil
	}

	if strings.HasPrefix(last, "forgejo-slot-expiry-") {
		if argv[len(argv)-2] != "stop" || slices.Contains(argv, "--no-block") {
			f.t.Fatalf("unexpected watchdog stop argv: %v", argv)
		}
		if f.onWatchdogCancel != nil {
			f.onWatchdogCancel()
		}
		if f.watchdogCancelFails {
			return nil, 1, errors.New("watchdog cancel failed")
		}
		if !f.watchdogs[last] {
			return nil, 5, errors.New("unit not loaded")
		}
		delete(f.watchdogs, last)
		return nil, 0, nil
	}

	if slices.Equal(argv, []string{testSystemctl, "--system", "--no-pager", "stop", f.vm}) {
		if f.expireFails {
			return nil, 1, errors.New("expire stop failed")
		}
		f.set(stateSpec{})
		return nil, 0, nil
	}

	if !slices.Contains(argv, "--no-block") {
		f.t.Fatalf("expected --no-block in %v", argv)
	}
	if slices.Contains(argv, "start") {
		if argv[len(argv)-2] != "start" || last != f.vm || !slices.Contains(argv, "--job-mode=fail") {
			f.t.Fatalf("unexpected start argv: %v", argv)
		}
		if f.startFails {
			return nil, 1, errors.New(testToken)
		}
		f.set(stateSpec{pending: "71"})
		return nil, 0, nil
	}

	stopIdx := slices.Index(argv, "stop")
	if stopIdx < 0 {
		f.t.Fatalf("unexpected systemctl argv: %v", argv)
	}
	if f.stopFails {
		return nil, 1, errors.New("stop failed")
	}
	units := argv[stopIdx+1:]
	for _, u := range units {
		f.set(stateSpec{unit: u, active: "deactivating", pending: "72"})
	}
	return nil, 0, nil
}

func (f *fakeSystemctl) handleEgress(argv []string, timeout time.Duration) ([]byte, int, error) {
	tail := argv[3:]
	if slices.Equal(tail, []string{"--property=Result,ExecMainStatus,ExecMainExitTimestampMonotonic", "show", testEgress}) {
		if f.egressShowFails {
			return nil, 1, errors.New("egress show failed")
		}
		text := fmt.Sprintf(
			"Result=%s\nExecMainStatus=%s\nExecMainExitTimestampMonotonic=%d\n",
			f.egressResult, f.egressStatus, f.egressExited,
		)
		return []byte(text), 0, nil
	}
	if slices.Equal(tail, []string{"--job-mode=fail", "start", testCleanup}) {
		f.cleanupTimeouts = append(f.cleanupTimeouts, timeout)
		f.egressActive = false
		if f.egressCleanupFails {
			return nil, 1, errors.New("cleanup failed")
		}
		f.egressResult = "success"
		return nil, 0, nil
	}
	if !slices.Equal(tail, []string{"--job-mode=fail", "start", testEgress}) {
		f.t.Fatalf("unexpected egress argv: %v", argv)
	}
	if f.egressExit != "0" {
		if f.egressRuns {
			f.egressExited++
			f.egressResult = "exit-code"
			f.egressStatus = f.egressExit
		}
		return nil, 1, errors.New("egress start failed")
	}
	f.egressActive = true
	return nil, 0, nil
}

func (f *fakeSystemctl) mutations(verb string) [][]string {
	var out [][]string
	for _, args := range f.calls {
		if args[0] != testSystemctl || strings.HasPrefix(args[len(args)-1], "forgejo-slot-expiry-") {
			continue
		}
		if verb != "" {
			if slices.Contains(args, verb) {
				out = append(out, args)
			}
		} else if !slices.Contains(args, "show") {
			out = append(out, args)
		}
	}
	return out
}

func (f *fakeSystemctl) egressCalls(verb string) [][]string {
	var out [][]string
	for _, args := range f.calls {
		if args[len(args)-1] == testEgress && slices.Contains(args, verb) {
			out = append(out, args)
		}
	}
	return out
}

func (f *fakeSystemctl) cleanups() [][]string {
	var out [][]string
	for _, args := range f.calls {
		if args[len(args)-1] == testCleanup {
			out = append(out, args)
		}
	}
	return out
}

type slotctlHarness struct {
	t         *testing.T
	root      string
	lockRoot  string
	vmDir     string
	credDir   string
	trustDir  string
	config    string
	off       string
	egress    string
	egressOff string
	system    *fakeSystemctl
	run       CommandRunner
	stderrs   []string
	lockWait  time.Duration
	fstatvfs  FstatvfsFunc
	lookupIDs LookupIDsFunc
	renameat  RenameatFunc
}

type callOpts struct {
	payload any
	raw     []byte
	hasRaw  bool
	config  string
}

type callResult struct {
	code   int
	stdout []byte
	stderr string
}

var invalidRequestResult = callResult{code: 2, stdout: nil, stderr: "invalid-request\n"}

func newHarness(t *testing.T) *slotctlHarness {
	t.Helper()
	root := t.TempDir()
	lockRoot := filepath.Join(root, "slot-locks")
	createSlotLock(t, lockRoot, testSlot)
	vmDir := filepath.Join(root, "vm")
	credParent := filepath.Join(root, "credentials")
	credDir := filepath.Join(credParent, testSlot)
	trustDir := filepath.Join(credParent, testSlot+"-trust")
	for _, dir := range []string{vmDir, credParent} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatalf("mkdir %s: %v", dir, err)
		}
		if err := os.Chmod(dir, 0o700); err != nil {
			t.Fatalf("chmod %s: %v", dir, err)
		}
	}

	h := &slotctlHarness{
		t:        t,
		root:     root,
		lockRoot: lockRoot,
		vmDir:    vmDir,
		credDir:  credDir,
		trustDir: trustDir,
		config: writeSlotctlConfig(t, filepath.Join(root, "slotctl.json"), testSlot, vmDir, credDir, configOpts{
			trustDir: trustDir,
			deliver:  true,
		}),
		off: writeSlotctlConfig(t, filepath.Join(root, "off.json"), testSlot, vmDir, credDir, configOpts{
			trustDir: trustDir,
			deliver:  false,
		}),
		egress: writeSlotctlConfig(t, filepath.Join(root, "egress.json"), testSlot, vmDir, credDir, configOpts{
			trustDir:      trustDir,
			deliver:       true,
			trustedEgress: true,
		}),
		egressOff: writeSlotctlConfig(t, filepath.Join(root, "egress-off.json"), testSlot, vmDir, credDir, configOpts{
			trustDir:      trustDir,
			deliver:       false,
			trustedEgress: true,
		}),
		system: newFakeSystemctl(t),
	}

	t.Cleanup(func() {
		surface := strings.Join(h.stderrs, "") + fmt.Sprintf("%v", h.system.calls)
		for _, secret := range []string{testToken, testSigningSecret, testNetrcPassword, testSccacheSec} {
			if strings.Contains(surface, secret) {
				t.Errorf("secret leaked into stderr or systemctl argv")
			}
		}
	})
	return h
}

func (h *slotctlHarness) callWith(opts callOpts, argv ...string) callResult {
	h.t.Helper()
	var data []byte
	if opts.hasRaw {
		data = opts.raw
	} else if opts.payload != nil {
		var err error
		data, err = json.Marshal(opts.payload)
		if err != nil {
			h.t.Fatalf("marshal payload: %v", err)
		}
	}
	cfg := opts.config
	if cfg == "" {
		cfg = h.config
	}
	var outBuf bytes.Buffer
	var errBuf bytes.Buffer
	runFn := h.run
	if runFn == nil {
		runFn = h.system.run
	}
	code := runMain(
		argv,
		bytes.NewReader(data),
		&outBuf,
		&errBuf,
		Options{
			ConfigPath:     cfg,
			SystemctlPath:  testSystemctl,
			SystemdRunPath: testSystemdRun,
			SelfPath:       testSelfPath,
			LockRoot:       h.lockRoot,
			LockWait:       h.lockWait,
			Run:            runFn,
			Fstatvfs:       h.fstatvfs,
			LookupIDs:      h.lookupIDs,
			Renameat:       h.renameat,
		},
	)
	h.stderrs = append(h.stderrs, errBuf.String())
	var outBytes []byte
	if outBuf.Len() > 0 {
		outBytes = slices.Clone(outBuf.Bytes())
	}
	return callResult{
		code:   code,
		stdout: outBytes,
		stderr: errBuf.String(),
	}
}

func (h *slotctlHarness) call(argv ...string) callResult {
	return h.callWith(callOpts{}, argv...)
}

func assertResult(t *testing.T, want callResult, got callResult) {
	t.Helper()
	if got.code != want.code || !bytes.Equal(got.stdout, want.stdout) || got.stderr != want.stderr {
		t.Fatalf("got (code=%d, stdout=%q, stderr=%q), want (code=%d, stdout=%q, stderr=%q)",
			got.code, got.stdout, got.stderr, want.code, want.stdout, want.stderr)
	}
}

func TestObserveReadsVMThenSupportThenVMAgain(t *testing.T) {
	h := newHarness(t)
	h.system.set(stateSpec{unit: testSupport[1], active: "active"})
	res := h.call("--slot", testSlot, "observe")
	if res.code != 0 {
		t.Fatalf("expected 0, got %+v", res)
	}
	if bytes.HasSuffix(res.stdout, []byte("\n")) {
		t.Fatalf("observe stdout must not have trailing newline: %q", res.stdout)
	}
	var shown []string
	for _, argv := range h.system.calls {
		shown = append(shown, argv[len(argv)-1])
	}
	wantShown := append(append([]string{testVM}, testSupport...), testVM)
	if !slices.Equal(shown, wantShown) {
		t.Fatalf("shown units = %v, want %v", shown, wantShown)
	}
	var answer map[string]any
	if err := json.Unmarshal(res.stdout, &answer); err != nil {
		t.Fatalf("unmarshal observe: %v", err)
	}
	if !reflect.DeepEqual(answer["vm"], []any{true, "success"}) {
		t.Fatalf("vm = %v", answer["vm"])
	}
	if !reflect.DeepEqual(answer["again"], []any{true, "success"}) {
		t.Fatalf("again = %v", answer["again"])
	}
	if answer["run"] != nil {
		t.Fatalf("run = %v, want nil", answer["run"])
	}
	var wantSupport []any
	for _, u := range testSupport {
		wantSupport = append(wantSupport, []any{u, u != testSupport[1]})
	}
	if !reflect.DeepEqual(answer["support"], wantSupport) {
		t.Fatalf("support = %v, want %v", answer["support"], wantSupport)
	}
}

func TestRefusesBadCommandLinesAndConfigs(t *testing.T) {
	h := newHarness(t)
	garbage := filepath.Join(h.root, "garbage.json")
	_ = os.WriteFile(garbage, []byte("{not json"), 0o600)
	invalidUTF8 := filepath.Join(h.root, "utf8.json")
	_ = os.WriteFile(invalidUTF8, []byte("{\"slots\": \"\xff\"}"), 0o600)
	trailing := filepath.Join(h.root, "trailing.json")
	rawCfg, _ := os.ReadFile(h.config)
	_ = os.WriteFile(trailing, append(slices.Clone(rawCfg), []byte(" {}")...), 0o600)

	var parsed map[string]map[string]map[string]any
	_ = json.Unmarshal(rawCfg, &parsed)
	baseEntry := parsed["slots"][testSlot]

	makeShape := func(name string, modify func(m map[string]any)) string {
		cp := maps.Clone(baseEntry)
		modify(cp)
		p := filepath.Join(h.root, name+".json")
		b, _ := json.Marshal(map[string]any{"slots": map[string]any{testSlot: cp}})
		_ = os.WriteFile(p, b, 0o600)
		return p
	}

	floatSpace := filepath.Join(h.root, "float-space.json")
	_ = os.WriteFile(floatSpace, bytes.Replace(rawCfg, []byte(`"min_free_bytes":1`), []byte(`"min_free_bytes":1.0`), 1), 0o600)

	shapes := []string{
		makeShape("relative", func(m map[string]any) { m["vm_dir"] = "vm" }),
		makeShape("no-trust", func(m map[string]any) { delete(m, "trust_dir") }),
		makeShape("no-deliver", func(m map[string]any) { delete(m, "deliver") }),
		makeShape("string-deliver", func(m map[string]any) { m["deliver"] = "true" }),
		makeShape("extra", func(m map[string]any) { m["extra"] = 1 }),
		makeShape("bad-space", func(m map[string]any) { m["min_free_bytes"] = 0 }),
		makeShape("bad-expiry", func(m map[string]any) { m["expiry_minutes"] = true }),
		makeShape("false-egress", func(m map[string]any) { m["trusted_egress"] = false }),
		makeShape("string-egress", func(m map[string]any) { m["trusted_egress"] = "true" }),
		floatSpace,
		garbage,
		invalidUTF8,
		trailing,
		filepath.Join(h.root, "missing.json"),
		"@config@",
	}

	fdFile, err := os.OpenFile(filepath.Join(h.root, "fd"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	closedFD := int(fdFile.Fd())
	_ = fdFile.Close()

	badArgvs := [][]string{
		{"--slot", "terra-eph-1", "observe"},
		{"--slot", "Ryza", "observe"},
		{"--slot", testSlot, "reboot"},
		{"--slot", testSlot, "start", testSupport[0]},
		{"--slot", testSlot, "--hold-fd", "1", "observe"},
		{"--slo", testSlot, "observe"},
		{"--slot", testSlot, "--slot", testSlot, "observe"},
		{"--slot", testSlot, "--hold-fd", "3", "--hold-fd", "4", "observe"},
		{"--config", "/one", "--slot", testSlot, "observe"},
		{"--slot", testSlot, "--hold-fd", strconv.Itoa(closedFD), "observe"},
		{"--slot", testSlot, "--hold-fd", "x", "observe"},
		{"--slot", testSlot, "--", "observe"},
		{"--slot", testSlot, "observe", "--"},
		{"observe", "--slot=" + testSlot},
		{"egress", "trusted", "--slot", testSlot, testSlotRun},
		{"observe"},
	}

	for _, argv := range badArgvs {
		assertResult(t, invalidRequestResult, h.call(argv...))
	}
	for _, cfg := range shapes {
		assertResult(t, invalidRequestResult, h.callWith(callOpts{config: cfg}, "--slot", testSlot, "observe"))
	}
	if len(h.system.calls) != 0 {
		t.Fatalf("expected no systemctl calls, got %v", h.system.calls)
	}
}

func TestCallerCannotChooseConfig(t *testing.T) {
	h := newHarness(t)
	victim := filepath.Join(h.root, "victim")
	_ = os.MkdirAll(victim, 0o700)
	_ = os.WriteFile(filepath.Join(victim, "var.img"), []byte("precious"), 0o600)
	evil := writeSlotctlConfig(t, filepath.Join(h.root, "evil.json"), testSlot, victim, filepath.Join(h.root, "victim-cred", "x"), configOpts{})

	for _, argv := range [][]string{
		{"--slot", testSlot, "--config", evil, "scrub", "none"},
		{"--slot", testSlot, "--config=" + evil, "scrub", "none"},
		{"--slot", testSlot, "--conf", evil, "scrub", "none"},
		{"--slot", testSlot, "--c=" + evil, "scrub", "none"},
		{"--config", evil, "--slot", testSlot, "scrub", "none"},
	} {
		assertResult(t, invalidRequestResult, h.call(argv...))
		if _, err := os.Stat(filepath.Join(victim, "var.img")); err != nil {
			t.Fatalf("victim var.img vanished for %v", argv)
		}
	}
	if len(h.system.calls) != 0 {
		t.Fatalf("expected no systemctl calls, got %v", h.system.calls)
	}
}

func inheritableDup(t *testing.T, f *os.File) int {
	t.Helper()
	fd, err := syscall.Dup(int(f.Fd()))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = syscall.Close(fd) })
	return fd
}

func TestEachOptionOnceAndSpelledOut(t *testing.T) {
	h := newHarness(t)
	lockFile, err := os.OpenFile(filepath.Join(h.root, "lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	defer lockFile.Close()
	fd := strconv.Itoa(inheritableDup(t, lockFile))

	for _, argv := range [][]string{
		{"--slot", testSlot, "--slot", "terra-eph-1", "observe"},
		{"--slot=" + testSlot, "--slot", testSlot, "observe"},
		{"--slot", testSlot, "--slot=" + testSlot, "observe"},
		{"--slot", testSlot, "--hold-fd", fd, "--hold-fd", fd, "observe"},
		{"--slot", testSlot, "--hold-fd=" + fd, "--hold-fd", fd, "observe"},
		{"--sl", testSlot, "observe"},
		{"-slot", testSlot, "observe"},
		{"--slot", testSlot, "--hold", fd, "observe"},
		{"--slot", testSlot, "-hold-fd", fd, "observe"},
		{"--slot", testSlot, "-h"},
		{"--slot", testSlot, "--help", "observe"},
	} {
		assertResult(t, invalidRequestResult, h.call(argv...))
	}
	if len(h.system.calls) != 0 {
		t.Fatalf("expected no systemctl calls, got %v", h.system.calls)
	}
	if res := h.call("--slot="+testSlot, "--hold-fd="+fd, "observe"); res.code != 0 {
		t.Fatalf("expected = form to succeed, got %+v", res)
	}
}

func TestStagedTokenCannotBecomeConfig(t *testing.T) {
	h := newHarness(t)
	other := filepath.Join(h.root, "other-vm")
	_ = os.MkdirAll(other, 0o700)
	_ = os.WriteFile(filepath.Join(other, "var.img"), []byte("another VM's persistent disk"), 0o600)
	evilPath := writeSlotctlConfig(t, filepath.Join(h.root, "e.json"), "stygies", other, filepath.Join(h.root, "anywhere", "new"), configOpts{})
	evilBytes, _ := os.ReadFile(evilPath)
	var compact bytes.Buffer
	_ = json.Compact(&compact, evilBytes)
	token := compact.String()
	if !matches(tokenRe, token) {
		t.Fatalf("expected compact config JSON to match tokenRe")
	}

	stagePayload := defaultStagePayload()
	stagePayload["token"] = token
	if res := h.callWith(callOpts{payload: stagePayload}, "--slot", testSlot, "stage", testSlotRun); res.code != 0 {
		t.Fatalf("stage failed: %+v", res)
	}
	staged := filepath.Join(h.credDir, "runner-token")
	gotToken, _ := os.ReadFile(staged)
	if string(gotToken) != token {
		t.Fatalf("staged token mismatch")
	}
	otherRun := strings.Replace(testSlotRun, "-ryza-", "-stygies-", 1)
	for _, argv := range [][]string{
		{"--slot", "stygies", "--config", staged, "stop", otherRun},
		{"--slot", "stygies", "--config=" + staged, "scrub", "none"},
		{"--slot", "stygies", "stop", otherRun},
		{"--slot", "stygies", "scrub", "none"},
	} {
		assertResult(t, invalidRequestResult, h.call(argv...))
	}
	if len(h.system.mutations("")) != 0 {
		t.Fatalf("unexpected mutations: %v", h.system.mutations(""))
	}
	if _, err := os.Stat(filepath.Join(other, "var.img")); err != nil {
		t.Fatalf("other var.img removed")
	}
}

func TestHoldFDReachesEverySystemctlCall(t *testing.T) {
	h := newHarness(t)
	lockFile, err := os.OpenFile(filepath.Join(h.root, "lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	defer lockFile.Close()
	assertResult(t, invalidRequestResult, h.call("--slot", testSlot, "--hold-fd", strconv.Itoa(int(lockFile.Fd())), "observe"))
	fd := inheritableDup(t, lockFile)

	if res := h.call("--slot", testSlot, "--hold-fd", strconv.Itoa(fd), "observe"); res.code != 0 {
		t.Fatalf("observe failed: %+v", res)
	}
	if len(h.system.passFDsSeen) != 7 {
		t.Fatalf("expected 7 systemctl calls, got %d", len(h.system.passFDsSeen))
	}
	first := h.system.passFDsSeen[0]
	if len(first) != 2 || first[0] != fd {
		t.Fatalf("unexpected passFDs: %v", first)
	}
	for i, seen := range h.system.passFDsSeen {
		if !slices.Equal(seen, first) {
			t.Fatalf("call %d passFDs = %v, want %v", i, seen, first)
		}
	}
}

func TestEveryVerbRefusesWhileChildHoldsSlotLock(t *testing.T) {
	h := newHarness(t)
	heldFD := -1
	h.run = func(argv []string, passFDs []int, timeout time.Duration) ([]byte, int, error) {
		if heldFD < 0 {
			dup, err := syscall.Dup(passFDs[len(passFDs)-1])
			if err != nil {
				t.Fatalf("dup lock fd: %v", err)
			}
			heldFD = dup
		}
		return h.system.run(argv, passFDs, timeout)
	}

	if res := h.call("--slot", testSlot, "observe"); res.code != 0 {
		t.Fatalf("initial observe failed: %+v", res)
	}
	defer func() {
		if heldFD >= 0 {
			_ = syscall.Close(heldFD)
		}
	}()

	beforeCalls := len(h.system.calls)
	h.lockWait = 10 * time.Millisecond

	verbCalls := [][]string{
		{"observe"},
		{"check-space"},
		{"reset-failed"},
		{"stop-support", testSupport[0]},
		{"stage", testSlotRun},
		{"start", testSlotRun},
		{"stop", testSlotRun},
		{"scrub", testSlotRun},
		{"deliver", testSlotRun},
		{"withdraw", testSlotRun},
		{"expire", testSlotRun},
		{"egress", "trusted", testSlotRun},
	}
	for _, args := range verbCalls {
		argv := append([]string{"--slot", testSlot}, args...)
		assertResult(t, callResult{code: 1, stderr: "slot-busy\n"}, h.call(argv...))
	}
	if len(h.system.calls) != beforeCalls {
		t.Fatalf("expected no systemctl calls while locked")
	}
	if _, err := os.Stat(h.credDir); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("credDir should not exist")
	}

	_ = syscall.Close(heldFD)
	heldFD = -1
	h.run = nil
	h.lockWait = 0
	if res := h.call("--slot", testSlot, "observe"); res.code != 0 {
		t.Fatalf("observe after lock release failed: %+v", res)
	}
}

func TestForcedCommandUsesSameGrammarWithoutLocalFlags(t *testing.T) {
	type execCall struct {
		exe  string
		argv []string
	}
	var commands []execCall
	launcher := "/nix/store/test-slotctl-launcher"

	forced := func(cmd string) (int, string) {
		var stderr bytes.Buffer
		code := forcedMain(
			map[string]string{testSlot: launcher},
			cmd,
			&stderr,
			func(exe string, argv []string) error {
				commands = append(commands, execCall{exe: exe, argv: slices.Clone(argv)})
				return nil
			},
		)
		return code, stderr.String()
	}

	bad := []string{
		"",
		fmt.Sprintf("--slo %s observe", testSlot),
		fmt.Sprintf("--slot %s --slot %s observe", testSlot, testSlot),
		fmt.Sprintf("--slot %s --hold-fd 9 observe", testSlot),
		fmt.Sprintf("--config /one --slot %s observe", testSlot),
		"--slot unknown observe",
		fmt.Sprintf("--slot %s start none", testSlot),
		fmt.Sprintf("--slot %s deliver", testSlot),
		fmt.Sprintf("--slot %s stop-support microvm-virtiofsd@other.service", testSlot),
		fmt.Sprintf("--slot '%s observe", testSlot),
		fmt.Sprintf("--slot %s check-space %s", testSlot, testSlotRun),
		fmt.Sprintf("--slot %s observe %s", testSlot, testToken),
		strings.Repeat("x", 2048),
		fmt.Sprintf("--slot %s expire %s", testSlot, testSlotRun),
		fmt.Sprintf("--slot %s egress %s", testSlot, testSlotRun),
		fmt.Sprintf("--slot %s egress untrusted %s", testSlot, testSlotRun),
		fmt.Sprintf("--slot %s egress trusted", testSlot),
		fmt.Sprintf("--slot %s egress trusted none", testSlot),
		fmt.Sprintf("--slot %s -- observe", testSlot),
		fmt.Sprintf("--slot %s observe --", testSlot),
		fmt.Sprintf("observe --slot=%s", testSlot),
		fmt.Sprintf("egress trusted --slot %s %s", testSlot, testSlotRun),
	}
	for _, cmd := range bad {
		code, errStr := forced(cmd)
		if code != 2 || errStr != "invalid-request\n" {
			t.Fatalf("cmd %q -> (%d, %q), want (2, invalid-request)", cmd, code, errStr)
		}
	}
	if len(commands) != 0 {
		t.Fatalf("expected no execv calls, got %v", commands)
	}

	code, errStr := forced(fmt.Sprintf("--slot '%s' stage '%s'", testSlot, testSlotRun))
	if code != 0 || errStr != "" {
		t.Fatalf("stage forced failed: %d %q", code, errStr)
	}
	want := execCall{exe: launcher, argv: []string{launcher, "--slot", testSlot, "stage", testSlotRun}}
	if !reflect.DeepEqual(commands[len(commands)-1], want) {
		t.Fatalf("got %+v, want %+v", commands[len(commands)-1], want)
	}

	code, errStr = forced(fmt.Sprintf("--slot %s check-space", testSlot))
	if code != 0 || errStr != "" {
		t.Fatalf("check-space forced failed: %d %q", code, errStr)
	}
	want = execCall{exe: launcher, argv: []string{launcher, "--slot", testSlot, "check-space"}}
	if !reflect.DeepEqual(commands[len(commands)-1], want) {
		t.Fatalf("got %+v, want %+v", commands[len(commands)-1], want)
	}

	code, errStr = forced(fmt.Sprintf("--slot %s egress trusted %s", testSlot, testSlotRun))
	if code != 0 || errStr != "" {
		t.Fatalf("egress forced failed: %d %q", code, errStr)
	}
	want = execCall{exe: launcher, argv: []string{launcher, "--slot", testSlot, "egress", "trusted", testSlotRun}}
	if !reflect.DeepEqual(commands[len(commands)-1], want) {
		t.Fatalf("got %+v, want %+v", commands[len(commands)-1], want)
	}
}

func TestForcedCommandArgumentParsing(t *testing.T) {
	launcher := "/nix/store/test-slotctl-launcher"
	terraSlot := "terra-eph-1"
	terraRun := "eph-" + strings.Repeat("1", 12) + "-" + terraSlot + "-" + strings.Repeat("b", 32)
	terraLauncher := "/nix/store/test-terra-launcher"
	launchers := map[string]string{
		testSlot:  launcher,
		terraSlot: terraLauncher,
	}

	var gotArgv []string
	execOK := func(exe string, argv []string) error {
		gotArgv = slices.Clone(argv)
		return nil
	}

	// Whitespace-only, non-ASCII, NUL, unclosed double quote, trailing backslash, >maxCommand.
	for _, bad := range []string{
		"   \t\r\n  ",
		"--slot ryza-eph-1 observe\x00",
		"--slot ryza-eph-1 observé",
		`--slot "ryza-eph-1 observe`,
		`--slot ryza-eph-1 observe\`,
		"--slot " + testSlot + " observe " + strings.Repeat("a", maxCommand),
	} {
		var errBuf bytes.Buffer
		if code := forcedMain(launchers, bad, &errBuf, execOK); code != 2 || errBuf.String() != "invalid-request\n" {
			t.Fatalf("expected invalid-request for %q, got %d %q", bad, code, errBuf.String())
		}
	}

	// Exact maxCommand (1024 bytes) padded with spaces succeeds.
	base := "--slot " + testSlot + " observe"
	exact1024 := base + strings.Repeat(" ", maxCommand-len(base))
	var errBuf bytes.Buffer
	if code := forcedMain(launchers, exact1024, &errBuf, execOK); code != 0 {
		t.Fatalf("expected exact 1024 command to succeed, got %d %q", code, errBuf.String())
	}

	// POSIX shlex quoting/escaping: concatenated single & double quotes, escaped quote/backslash.
	shlexCmd := `--slot 'ryza'-"eph-\"1" observe`
	errBuf.Reset()
	if code := forcedMain(launchers, shlexCmd, &errBuf, execOK); code != 2 {
		t.Fatalf("expected slot with literal quote to fail slotNameRe, got %d", code)
	}

	concatCmd := `--slot 'ryza'-"eph"-1 stop-support microvm-virtiofsd@ryza-eph-1.service microvm-tap-interfaces@ryza-eph-1.service`
	errBuf.Reset()
	if code := forcedMain(launchers, concatCmd, &errBuf, execOK); code != 0 {
		t.Fatalf("expected concatenated quotes to succeed, got %d %q", code, errBuf.String())
	}
	wantConcat := []string{
		launcher, "--slot", testSlot, "stop-support",
		"microvm-virtiofsd@ryza-eph-1.service",
		"microvm-tap-interfaces@ryza-eph-1.service",
	}
	if !slices.Equal(gotArgv, wantConcat) {
		t.Fatalf("got %v, want %v", gotArgv, wantConcat)
	}

	// Non-ryza slot namespace (terra-eph-1 uses full slot name in run pattern) and scrub/withdraw none.
	for _, tc := range []struct {
		cmd  string
		want []string
	}{
		{
			cmd:  fmt.Sprintf("--slot %s start %s", terraSlot, terraRun),
			want: []string{terraLauncher, "--slot", terraSlot, "start", terraRun},
		},
		{
			cmd:  fmt.Sprintf("--slot %s scrub none", terraSlot),
			want: []string{terraLauncher, "--slot", terraSlot, "scrub", "none"},
		},
		{
			cmd:  fmt.Sprintf("--slot %s withdraw none", testSlot),
			want: []string{launcher, "--slot", testSlot, "withdraw", "none"},
		},
		{
			cmd:  fmt.Sprintf("--slot %s reset-failed", testSlot),
			want: []string{launcher, "--slot", testSlot, "reset-failed"},
		},
	} {
		errBuf.Reset()
		if code := forcedMain(launchers, tc.cmd, &errBuf, execOK); code != 0 {
			t.Fatalf("cmd %q failed: %d %q", tc.cmd, code, errBuf.String())
		}
		if !slices.Equal(gotArgv, tc.want) {
			t.Fatalf("cmd %q -> %v, want %v", tc.cmd, gotArgv, tc.want)
		}
	}

	// Relative or NUL launcher in map -> exit 2 invalid-request.
	for _, badLauncher := range []string{"relative/launcher", "/abs\x00path", ""} {
		errBuf.Reset()
		code := forcedMain(map[string]string{testSlot: badLauncher}, base, &errBuf, execOK)
		if code != 2 || errBuf.String() != "invalid-request\n" {
			t.Fatalf("bad launcher %q -> %d %q", badLauncher, code, errBuf.String())
		}
	}

	// execv failure -> exit 1 remote-launch.
	errBuf.Reset()
	code := forcedMain(launchers, base, &errBuf, func(string, []string) error {
		return syscall.ENOENT
	})
	if code != 1 || errBuf.String() != "remote-launch\n" {
		t.Fatalf("execv failure -> (%d, %q), want (1, remote-launch)", code, errBuf.String())
	}
	if code := forcedMain(launchers, base, failingWriter{}, func(string, []string) error { return syscall.ENOENT }); code != 3 {
		t.Fatalf("remote-launch with unwritable stderr exited %d, want 3", code)
	}

	// parseForcedLaunchers strictness.
	for _, badJSON := range []string{"", "[]", `{"ryza-eph-1": 123}`, `{"ryza-eph-1": "/bin/x"} extra`} {
		if _, err := parseForcedLaunchers(badJSON); err == nil {
			t.Fatalf("expected parseForcedLaunchers(%q) to fail", badJSON)
		}
	}
}

func TestNamedVerbsRefuseDelayedCommandsFromPreviousRun(t *testing.T) {
	h := newHarness(t)
	nextRun := testSlotRun[:len(testSlotRun)-1] + "b"
	marker := filepath.Join(filepath.Dir(h.credDir), testSlot+".run")

	if res := h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun); res.code != 0 {
		t.Fatalf("stage failed: %+v", res)
	}
	gotMarker, err := os.ReadFile(marker)
	if err != nil || string(gotMarker) != testSlotRun {
		t.Fatalf("marker = %q, err = %v", gotMarker, err)
	}
	st, _ := os.Stat(marker)
	if st.Mode().Perm() != 0o600 {
		t.Fatalf("marker mode = %o, want 0600", st.Mode().Perm())
	}
	obs := h.call("--slot", testSlot, "observe")
	var obsMap map[string]any
	_ = json.Unmarshal(obs.stdout, &obsMap)
	if obsMap["run"] != testSlotRun {
		t.Fatalf("observe run = %v, want %s", obsMap["run"], testSlotRun)
	}

	assertResult(t, callResult{code: 1, stderr: "run-exists\n"},
		h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", nextRun))

	if res := h.call("--slot", testSlot, "scrub", testSlotRun); res.code != 0 {
		t.Fatalf("scrub failed: %+v", res)
	}
	if _, err := os.Stat(marker); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("marker should be removed after scrub")
	}
	obs = h.call("--slot", testSlot, "observe")
	_ = json.Unmarshal(obs.stdout, &obsMap)
	if obsMap["run"] != nil {
		t.Fatalf("observe run = %v, want nil", obsMap["run"])
	}

	if res := h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", nextRun); res.code != 0 {
		t.Fatalf("stage nextRun failed: %+v", res)
	}
	beforeCalls := len(h.system.calls)
	for _, verb := range []string{"start", "stop", "deliver", "withdraw", "scrub"} {
		assertResult(t, callResult{code: 1, stderr: "run-mismatch\n"},
			h.callWith(callOpts{payload: defaultDeliverPayload()}, "--slot", testSlot, verb, testSlotRun))
	}
	assertResult(t, callResult{code: 1, stderr: "run-mismatch\n"},
		h.call("--slot", testSlot, "scrub", "none"))
	assertResult(t, callResult{code: 1, stderr: "run-mismatch\n"},
		h.callWith(callOpts{config: h.egress}, "--slot", testSlot, "egress", "trusted", testSlotRun))

	if len(h.system.calls) != beforeCalls {
		t.Fatalf("expected no systemctl calls on run-mismatch")
	}
	gotMarker, _ = os.ReadFile(marker)
	if string(gotMarker) != nextRun {
		t.Fatalf("marker = %q, want %q", gotMarker, nextRun)
	}
	if _, err := os.Stat(filepath.Join(h.credDir, "runner-token")); err != nil {
		t.Fatalf("runner-token missing")
	}
	entries, _ := os.ReadDir(h.trustDir)
	if len(entries) != 0 {
		t.Fatalf("expected empty trustDir, got %v", entries)
	}
}

func TestCheckSpaceRequiresNoRunAndDoesNotQuerySystemd(t *testing.T) {
	h := newHarness(t)
	h.fstatvfs = func(int) (StatfsResult, error) {
		return StatfsResult{Bavail: 0, Frsize: 4096}, nil
	}
	assertResult(t, callResult{code: 1, stderr: "disk-space-low\n"}, h.call("--slot", testSlot, "check-space"))

	h.fstatvfs = nil
	assertResult(t, callResult{code: 0}, h.call("--slot", testSlot, "check-space"))
	assertResult(t, invalidRequestResult, h.call("--slot", testSlot, "check-space", testSlotRun))
	if len(h.system.calls) != 0 {
		t.Fatalf("expected no systemctl calls, got %v", h.system.calls)
	}
}

func TestStartChecksAvailableSpaceOnImageFilesystem(t *testing.T) {
	h := newHarness(t)
	const gib = uint64(1024 * 1024 * 1024)
	cfg := writeSlotctlConfig(t, h.config, testSlot, h.vmDir, h.credDir, configOpts{
		trustDir:     h.trustDir,
		deliver:      false,
		minFreeBytes: 80 * gib,
	})
	if res := h.callWith(callOpts{config: cfg, payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun); res.code != 0 {
		t.Fatalf("stage failed: %+v", res)
	}

	var fdInodes []uint64
	h.fstatvfs = func(fd int) (StatfsResult, error) {
		var st syscall.Stat_t
		if err := syscall.Fstat(fd, &st); err != nil {
			t.Fatal(err)
		}
		fdInodes = append(fdInodes, st.Ino)
		return StatfsResult{Bavail: 79, Frsize: gib}, nil
	}
	assertResult(t, callResult{code: 1, stderr: "disk-space-low\n"},
		h.callWith(callOpts{config: cfg}, "--slot", testSlot, "start", testSlotRun))

	var vmSt syscall.Stat_t
	_ = syscall.Stat(h.vmDir, &vmSt)
	if !slices.Equal(fdInodes, []uint64{vmSt.Ino}) {
		t.Fatalf("fdInodes = %v, want [%d]", fdInodes, vmSt.Ino)
	}
	if len(h.system.calls) != 0 {
		t.Fatalf("expected no systemctl calls")
	}

	h.fstatvfs = func(int) (StatfsResult, error) {
		return StatfsResult{}, syscall.EIO
	}
	assertResult(t, callResult{code: 1, stderr: "disk-space-check\n"},
		h.callWith(callOpts{config: cfg}, "--slot", testSlot, "start", testSlotRun))
	if len(h.system.calls) != 0 {
		t.Fatalf("expected no systemctl calls")
	}

	h.fstatvfs = func(int) (StatfsResult, error) {
		return StatfsResult{Bavail: 80, Frsize: gib}, nil
	}
	if res := h.callWith(callOpts{config: cfg}, "--slot", testSlot, "start", testSlotRun); res.code != 0 {
		t.Fatalf("start failed: %+v", res)
	}
	if len(h.system.mutations("start")) != 1 {
		t.Fatalf("expected 1 start mutation")
	}
}

func TestWatchdogArmsBeforeStartAndArmFailureCannotBoot(t *testing.T) {
	h := newHarness(t)
	cfg := writeSlotctlConfig(t, h.config, testSlot, h.vmDir, h.credDir, configOpts{
		trustDir:      h.trustDir,
		expiryMinutes: 77,
	})
	if res := h.callWith(callOpts{config: cfg, payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun); res.code != 0 {
		t.Fatalf("stage failed: %+v", res)
	}
	h.system.watchdogArmFails = true
	assertResult(t, callResult{code: 1, stderr: "watchdog-arm-failed\n"},
		h.callWith(callOpts{config: cfg}, "--slot", testSlot, "start", testSlotRun))
	if len(h.system.mutations("start")) != 0 {
		t.Fatalf("VM start must not be queued when watchdog arm fails")
	}

	h.system.watchdogArmFails = false
	if res := h.callWith(callOpts{config: cfg}, "--slot", testSlot, "start", testSlotRun); res.code != 0 {
		t.Fatalf("start failed: %+v", res)
	}
	startCall := h.system.mutations("start")[0]
	startIdx := slices.IndexFunc(h.system.calls, func(c []string) bool { return slices.Equal(c, startCall) })
	arm := h.system.calls[startIdx-1]
	if arm[0] != testSystemdRun || !slices.Contains(arm, "--unit="+testWatchdog) ||
		!slices.Contains(arm, "--on-active=77min") || !slices.Contains(arm, "--property=Restart=on-failure") {
		t.Fatalf("unexpected arm call: %v", arm)
	}
	wantTail := []string{"--", testSelfPath, "--slot", testSlot, "expire", testSlotRun}
	if !slices.Equal(arm[len(arm)-len(wantTail):], wantTail) {
		t.Fatalf("arm tail = %v, want %v", arm[len(arm)-len(wantTail):], wantTail)
	}
}

func TestOnlySuccessfulDeliveryDisarmsLiveWatchdogAndRedeliveryWorks(t *testing.T) {
	h := newHarness(t)
	if res := h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	if res := h.call("--slot", testSlot, "start", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	h.system.set(stateSpec{active: "active"})
	assertResult(t, invalidRequestResult,
		h.callWith(callOpts{payload: map[string]any{}}, "--slot", testSlot, "deliver", testSlotRun))
	if !h.system.watchdogs[testWatchdog+".timer"] {
		t.Fatalf("watchdog timer should remain armed")
	}

	h.system.watchdogCancelFails = true
	if res := h.callWith(callOpts{payload: defaultDeliverPayload()}, "--slot", testSlot, "deliver", testSlotRun); res.code == 0 {
		t.Fatalf("expected deliver to fail when watchdog cancel fails")
	}
	if !h.system.watchdogs[testWatchdog+".timer"] {
		t.Fatalf("watchdog timer should remain armed")
	}

	h.system.watchdogCancelFails = false
	h.system.onWatchdogCancel = func() {
		entries, err := os.ReadDir(h.trustDir)
		if err != nil {
			t.Fatal(err)
		}
		var names []string
		for _, e := range entries {
			names = append(names, e.Name())
		}
		slices.Sort(names)
		want := slices.Clone(trustFiles)
		slices.Sort(want)
		if !slices.Equal(names, want) {
			t.Fatalf("trust files during watchdog cancel = %v, want %v", names, want)
		}
	}
	if res := h.callWith(callOpts{payload: defaultDeliverPayload()}, "--slot", testSlot, "deliver", testSlotRun); res.code != 0 {
		t.Fatalf("deliver failed: %+v", res)
	}
	if len(h.system.watchdogs) != 0 {
		t.Fatalf("watchdogs not cleared: %v", h.system.watchdogs)
	}
	h.system.onWatchdogCancel = nil
	if res := h.call("--slot", testSlot, "withdraw", testSlotRun); res.code != 0 {
		t.Fatalf("withdraw failed: %+v", res)
	}
	if res := h.callWith(callOpts{payload: defaultDeliverPayload()}, "--slot", testSlot, "deliver", testSlotRun); res.code != 0 {
		t.Fatalf("redeliver failed: %+v", res)
	}
}

func TestExpiryStopsOnlyItsRunAndScrubCleansTimer(t *testing.T) {
	h := newHarness(t)
	if res := h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	if res := h.call("--slot", testSlot, "start", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	h.system.set(stateSpec{active: "active"})
	if res := h.call("--slot", testSlot, "expire", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	stops := h.system.mutations("stop")
	if len(stops) != 1 || !slices.Equal(stops[0], []string{testSystemctl, "--system", "--no-pager", "stop", testVM}) {
		t.Fatalf("unexpected stop mutations: %v", stops)
	}
	if res := h.call("--slot", testSlot, "scrub", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	if len(h.system.watchdogs) != 0 {
		t.Fatalf("watchdogs left: %v", h.system.watchdogs)
	}

	nextRun := testSlotRun[:len(testSlotRun)-1] + "b"
	if res := h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", nextRun); res.code != 0 {
		t.Fatal(res)
	}
	if res := h.call("--slot", testSlot, "start", nextRun); res.code != 0 {
		t.Fatal(res)
	}
	h.system.set(stateSpec{active: "active"})
	if res := h.call("--slot", testSlot, "expire", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	if len(h.system.mutations("stop")) != 1 {
		t.Fatalf("delayed expire for previous run must not stop current VM")
	}
	if res := h.call("--slot", testSlot, "stop", nextRun); res.code != 0 {
		t.Fatal(res)
	}
	h.system.set(stateSpec{})
	if res := h.call("--slot", testSlot, "scrub", nextRun); res.code != 0 {
		t.Fatal(res)
	}
	if len(h.system.watchdogs) != 0 {
		t.Fatalf("watchdogs left: %v", h.system.watchdogs)
	}
}

func TestStopSupportOnlyStopsThisSlotsSupportUnits(t *testing.T) {
	h := newHarness(t)
	for _, units := range [][]string{
		{},
		{testVM},
		{"microvm-virtiofsd@other.service"},
		{testSupport[0], testSupport[0]},
	} {
		argv := append([]string{"--slot", testSlot, "stop-support"}, units...)
		assertResult(t, invalidRequestResult, h.call(argv...))
	}
	if len(h.system.mutations("")) != 0 {
		t.Fatalf("unexpected mutations: %v", h.system.mutations(""))
	}
	if res := h.call("--slot", testSlot, "stop-support", testSupport[3], testSupport[0]); res.code != 0 {
		t.Fatal(res)
	}
	muts := h.system.mutations("")
	want := []string{testSystemctl, "--system", "--no-pager", "--no-block", "stop", testSupport[3], testSupport[0]}
	if len(muts) != 1 || !slices.Equal(muts[0], want) {
		t.Fatalf("mutations = %v, want [%v]", muts, want)
	}
	h.system.set(stateSpec{pending: "71"})
	assertResult(t, callResult{code: 1, stderr: "vm-not-stopped\n"},
		h.call("--slot", testSlot, "stop-support", testSupport[0]))
	if len(h.system.mutations("stop")) != 1 {
		t.Fatalf("expected no second stop")
	}
}

func TestStageChecksEveryFieldBeforeWriting(t *testing.T) {
	h := newHarness(t)
	withField := func(k string, v any) map[string]any {
		m := defaultStagePayload()
		m[k] = v
		return m
	}
	withoutField := func(k string) map[string]any {
		m := defaultStagePayload()
		delete(m, k)
		return m
	}

	rawCases := [][]byte{
		[]byte("{"),
		bytes.Repeat([]byte("x"), maxInput+1),
		[]byte(fmt.Sprintf(`{"uuid":%q,"token":%q,"handle":"\ud800","url":%q,"label":%q}`, uuidFor(100), testToken, testPilotURL, testLabel)),
	}
	for _, raw := range rawCases {
		assertResult(t, invalidRequestResult,
			h.callWith(callOpts{raw: raw, hasRaw: true}, "--slot", testSlot, "stage", testSlotRun))
	}

	payloadCases := []any{
		[]any{defaultStagePayload()},
		withoutField("handle"),
		withField("extra", 1),
		withField("uuid", "../../etc"),
		withField("token", testToken+" with space"),
		withField("token", ""),
		withField("handle", "line\nbreak"),
		withField("handle", 7),
		withField("url", "https://forge.noosphere.uk/other"),
		withField("url", "https://other.example"),
		withField("label", "nix-eph:docker"),
		withField("label", "--other"),
	}
	for _, p := range payloadCases {
		assertResult(t, invalidRequestResult,
			h.callWith(callOpts{payload: p}, "--slot", testSlot, "stage", testSlotRun))
		if _, err := os.Stat(h.credDir); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("credDir created on invalid stage")
		}
		if _, err := os.Stat(h.trustDir); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("trustDir created on invalid stage")
		}
	}

	assertResult(t, callResult{code: 0},
		h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun))
	gotTok, _ := os.ReadFile(filepath.Join(h.credDir, "runner-token"))
	if string(gotTok) != testToken {
		t.Fatalf("runner-token mismatch")
	}
	uuidSt, _ := os.Stat(filepath.Join(h.credDir, "runner-uuid"))
	if uuidSt.Mode().Perm() != 0o400 {
		t.Fatalf("runner-uuid mode = %o, want 0400", uuidSt.Mode().Perm())
	}
	trustSt, _ := os.Stat(h.trustDir)
	if trustSt.Mode().Perm() != 0o700 {
		t.Fatalf("trustDir mode = %o, want 0700", trustSt.Mode().Perm())
	}
	entries, _ := os.ReadDir(h.trustDir)
	if len(entries) != 0 {
		t.Fatalf("trustDir not empty: %v", entries)
	}
}

func TestFixedPilotStagesOnlyExistingCredentialsAndRefusesOtherRoutes(t *testing.T) {
	h := newHarness(t)
	cfg := writeSlotctlConfig(t, filepath.Join(h.root, "fixed.json"), testSlot, h.vmDir, h.credDir, configOpts{
		trustDir:   h.trustDir,
		fixedPilot: true,
	})
	for _, mod := range []map[string]string{
		{"url": testNoosphereURL},
		{"label": "nix-nightly"},
	} {
		p := defaultStagePayload()
		for k, v := range mod {
			p[k] = v
		}
		assertResult(t, invalidRequestResult,
			h.callWith(callOpts{config: cfg, payload: p}, "--slot", testSlot, "stage", testSlotRun))
		if _, err := os.Stat(h.credDir); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("credDir created on invalid fixed_pilot route")
		}
	}

	assertResult(t, callResult{code: 0},
		h.callWith(callOpts{config: cfg, payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun))
	entries, _ := os.ReadDir(h.credDir)
	var names []string
	for _, e := range entries {
		names = append(names, e.Name())
	}
	slices.Sort(names)
	want := []string{"job-handle", "runner-token", "runner-uuid"}
	if !slices.Equal(names, want) {
		t.Fatalf("staged files = %v, want %v", names, want)
	}
}

func TestScrubWaitsForVMAndRefusesSymlinkedSlotDir(t *testing.T) {
	h := newHarness(t)
	for _, name := range images {
		_ = os.WriteFile(filepath.Join(h.vmDir, name), nil, 0o600)
	}
	h.system.set(stateSpec{active: "active"})
	assertResult(t, callResult{code: 1, stderr: "vm-not-stopped\n"},
		h.call("--slot", testSlot, "scrub", "none"))
	if _, err := os.Stat(filepath.Join(h.vmDir, "var.img")); err != nil {
		t.Fatalf("var.img removed while VM active")
	}

	h.system.set(stateSpec{})
	if res := h.call("--slot", testSlot, "scrub", "none"); res.code != 0 {
		t.Fatalf("scrub failed: %+v", res)
	}
	if _, err := os.Stat(filepath.Join(h.vmDir, "var.img")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("var.img not scrubbed")
	}

	elsewhere := filepath.Join(h.root, "elsewhere")
	_ = os.MkdirAll(elsewhere, 0o700)
	_ = os.WriteFile(filepath.Join(elsewhere, "var.img"), nil, 0o600)
	linkedVM := filepath.Join(h.root, "linked-vm")
	_ = os.Symlink(elsewhere, linkedVM)
	linkedCfg := writeSlotctlConfig(t, filepath.Join(h.root, "linked.json"), testSlot, linkedVM, h.credDir, configOpts{})

	assertResult(t, callResult{code: 1, stderr: "scrub-failed\n"},
		h.callWith(callOpts{config: linkedCfg}, "--slot", testSlot, "scrub", "none"))
	if _, err := os.Stat(filepath.Join(elsewhere, "var.img")); err != nil {
		t.Fatalf("elsewhere/var.img must not be unlinked through symlink")
	}
}

func TestCleanupClearsTrustShareEvenWithDeliveryOff(t *testing.T) {
	h := newHarness(t)
	leftovers := []string{"ncps-netrc", "ci-signing-key", ".ncps-netrc.tmp", "sccache-credentials", ".sccache-credentials.tmp"}
	for _, verb := range []string{"withdraw", "scrub"} {
		_ = os.MkdirAll(h.trustDir, 0o700)
		_ = os.Chmod(h.trustDir, 0o700)
		for _, name := range leftovers {
			_ = os.WriteFile(filepath.Join(h.trustDir, name), []byte("left over from when trust was on"), 0o400)
		}
		if res := h.callWith(callOpts{config: h.off}, "--slot", testSlot, verb, "none"); res.code != 0 {
			t.Fatalf("%s failed: %+v", verb, res)
		}
		_, err := os.Stat(h.trustDir)
		if verb == "withdraw" {
			if err != nil {
				t.Fatalf("withdraw must keep trustDir: %v", err)
			}
			entries, _ := os.ReadDir(h.trustDir)
			if len(entries) != 0 {
				t.Fatalf("withdraw left files: %v", entries)
			}
		} else if !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("scrub must remove trustDir")
		}
	}

	if res := h.callWith(callOpts{config: h.off, payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	if _, err := os.Stat(h.trustDir); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("stage with deliver=false must not create trustDir")
	}
	h.system.set(stateSpec{active: "active"})
	assertResult(t, callResult{code: 1, stderr: "no-trust-share\n"},
		h.callWith(callOpts{config: h.off, payload: defaultDeliverPayload()}, "--slot", testSlot, "deliver", testSlotRun))
}

func TestDeliverChecksShapesShareAndSettledRunningVM(t *testing.T) {
	h := newHarness(t)
	if res := h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	deliverArgs := []string{"--slot", testSlot, "deliver", testSlotRun}

	badPayloads := []map[string]any{
		{"ci-signing-key": defaultDeliverPayload()["ci-signing-key"]},
		{"ci-signing-key": defaultDeliverPayload()["ci-signing-key"], "ncps-netrc": defaultDeliverPayload()["ncps-netrc"], "extra": "eA=="},
		{"ci-signing-key": "not base64!", "ncps-netrc": defaultDeliverPayload()["ncps-netrc"]},
		{"ci-signing-key": defaultDeliverPayload()["ci-signing-key"].(string) + "\n", "ncps-netrc": defaultDeliverPayload()["ncps-netrc"]},
		{"ci-signing-key": defaultDeliverPayload()["ci-signing-key"], "ncps-netrc": base64.StdEncoding.EncodeToString([]byte("machine evil.example\nlogin x\npassword y\n"))},
		{"ci-signing-key": base64.StdEncoding.EncodeToString([]byte("no-colon-here")), "ncps-netrc": defaultDeliverPayload()["ncps-netrc"]},
	}
	for _, p := range badPayloads {
		assertResult(t, invalidRequestResult, h.callWith(callOpts{payload: p}, deliverArgs...))
	}
	if entries, _ := os.ReadDir(h.trustDir); len(entries) != 0 {
		t.Fatalf("trustDir not empty")
	}

	notRunningStates := []stateSpec{
		{},
		{active: "failed"},
		{pending: "71"},
		{active: "activating", pending: "71"},
		{active: "activating"},
		{active: "deactivating", pending: "72"},
		{active: "active", pending: "73"},
		{active: "reloading"},
	}
	for _, st := range notRunningStates {
		h.system.set(st)
		assertResult(t, callResult{code: 1, stderr: "vm-not-running\n"},
			h.callWith(callOpts{payload: defaultDeliverPayload()}, deliverArgs...))
	}

	h.system.set(stateSpec{active: "active"})
	assertResult(t, callResult{code: 1, stderr: "no-trust-share\n"},
		h.callWith(callOpts{config: h.off, payload: defaultDeliverPayload()}, deliverArgs...))

	if res := h.callWith(callOpts{payload: defaultDeliverPayload()}, deliverArgs...); res.code != 0 {
		t.Fatalf("deliver failed: %+v", res)
	}
	gotKey, _ := os.ReadFile(filepath.Join(h.trustDir, "ci-signing-key"))
	if !bytes.Equal(gotKey, testSigningKey) {
		t.Fatalf("ci-signing-key mismatch")
	}
	netrcSt, _ := os.Stat(filepath.Join(h.trustDir, "ncps-netrc"))
	if netrcSt.Mode().Perm() != 0o400 {
		t.Fatalf("ncps-netrc mode = %o, want 0400", netrcSt.Mode().Perm())
	}

	if res := h.callWith(callOpts{config: h.off}, "--slot", testSlot, "withdraw", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	if entries, _ := os.ReadDir(h.trustDir); len(entries) != 0 {
		t.Fatalf("trustDir not empty after withdraw")
	}

	// Symlinked trust share is refused, target stays empty.
	target := filepath.Join(h.root, "target")
	_ = os.MkdirAll(target, 0o700)
	_ = os.Remove(h.trustDir)
	_ = os.Symlink(target, h.trustDir)
	assertResult(t, callResult{code: 1, stderr: "trust-dir-missing\n"},
		h.callWith(callOpts{payload: defaultDeliverPayload()}, deliverArgs...))
	if entries, _ := os.ReadDir(target); len(entries) != 0 {
		t.Fatalf("symlink target modified")
	}
}

func TestSccacheDeliveryShapeEgressGateAndCleanup(t *testing.T) {
	h := newHarness(t)
	if res := h.callWith(callOpts{config: h.egress, payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	h.system.set(stateSpec{active: "active"})
	deliverArgs := []string{"--slot", testSlot, "deliver", testSlotRun}

	withKey := defaultDeliverPayload()
	withKey[sccacheFile] = base64.StdEncoding.EncodeToString(testSccache)

	// Without trusted_egress, sccache-credentials is rejected.
	assertResult(t, invalidRequestResult, h.callWith(callOpts{payload: withKey}, deliverArgs...))

	for _, malformed := range [][]byte{
		[]byte("garbage"),
		append(slices.Clone(testSccache), []byte("another = line\n")...),
		bytes.Replace(testSccache, []byte("GKab"), []byte("XXXa"), 1),
		testSccache[:len(testSccache)-2],
	} {
		p := maps.Clone(withKey)
		p[sccacheFile] = base64.StdEncoding.EncodeToString(malformed)
		assertResult(t, invalidRequestResult, h.callWith(callOpts{config: h.egress, payload: p}, deliverArgs...))
	}
	if entries, _ := os.ReadDir(h.trustDir); len(entries) != 0 {
		t.Fatalf("trustDir not empty")
	}

	for _, verb := range []string{"withdraw", "scrub"} {
		if res := h.callWith(callOpts{config: h.egress, payload: withKey}, deliverArgs...); res.code != 0 {
			t.Fatalf("deliver with sccache failed: %+v", res)
		}
		deliveredPath := filepath.Join(h.trustDir, sccacheFile)
		got, _ := os.ReadFile(deliveredPath)
		if !bytes.Equal(got, testSccache) {
			t.Fatalf("sccache content mismatch")
		}
		st, _ := os.Stat(deliveredPath)
		if st.Mode().Perm() != 0o400 {
			t.Fatalf("sccache mode = %o", st.Mode().Perm())
		}
		tmpPath := filepath.Join(h.trustDir, "."+sccacheFile+".tmp")
		_ = os.WriteFile(tmpPath, nil, 0o400)
		if verb == "scrub" {
			h.system.set(stateSpec{})
		}
		if res := h.callWith(callOpts{config: h.egress}, "--slot", testSlot, verb, testSlotRun); res.code != 0 {
			t.Fatalf("%s failed: %+v", verb, res)
		}
		if _, err := os.Stat(deliveredPath); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("sccache file still exists after %s", verb)
		}
		if _, err := os.Stat(tmpPath); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("sccache tmp still exists after %s", verb)
		}
	}
}

func TestDeliverWritesUploadPairFirstInOrderThenSccache(t *testing.T) {
	h := newHarness(t)
	if res := h.callWith(callOpts{config: h.egress, payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	h.system.set(stateSpec{active: "active"})
	p := defaultDeliverPayload()
	p[sccacheFile] = base64.StdEncoding.EncodeToString(testSccache)

	var renamed []string
	h.renameat = func(olddirfd int, oldpath string, newdirfd int, newpath string) error {
		renamed = append(renamed, newpath)
		return syscall.Renameat(olddirfd, oldpath, newdirfd, newpath)
	}
	if res := h.callWith(callOpts{config: h.egress, payload: p}, "--slot", testSlot, "deliver", testSlotRun); res.code != 0 {
		t.Fatalf("deliver failed: %+v", res)
	}
	want := []string{"ncps-netrc", "ci-signing-key", "sccache-credentials"}
	if !slices.Equal(renamed, want) {
		t.Fatalf("rename order = %v, want %v", renamed, want)
	}
}

func TestStageSccacheROFiveSixFieldsValidationAndScrub(t *testing.T) {
	h := newHarness(t)
	roCfg := writeSlotctlConfig(t, filepath.Join(h.root, "sccache-ro.json"), testSlot, h.vmDir, h.credDir, configOpts{
		trustDir:      h.trustDir,
		deliver:       true,
		trustedEgress: true,
		sccacheRO:     true,
	})
	testSccacheRO := []byte("[default]\naws_access_key_id = GK" + strings.Repeat("11", 12) + "\naws_secret_access_key = " + strings.Repeat("ee", 32) + "\n")

	// Config rejects sccache_ro without trusted_egress or with fixed_pilot.
	badNoEgress := writeSlotctlConfig(t, filepath.Join(h.root, "bad-no-egress.json"), testSlot, h.vmDir, h.credDir, configOpts{
		trustDir:  h.trustDir,
		deliver:   true,
		sccacheRO: true,
	})
	badFixed := writeSlotctlConfig(t, filepath.Join(h.root, "bad-fixed.json"), testSlot, h.vmDir, h.credDir, configOpts{
		trustDir:      h.trustDir,
		deliver:       true,
		fixedPilot:    true,
		trustedEgress: true,
		sccacheRO:     true,
	})
	for _, cfg := range []string{badNoEgress, badFixed} {
		assertResult(t, invalidRequestResult, h.callWith(callOpts{config: cfg, payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun))
	}

	// 6-field stage is rejected when sccache_ro is off.
	sixField := defaultStagePayload()
	sixField[sccacheROFile] = string(testSccacheRO)
	assertResult(t, invalidRequestResult, h.callWith(callOpts{config: h.egress, payload: sixField}, "--slot", testSlot, "stage", testSlotRun))

	// Malformed 6th field (including "none\n" on the wire) is rejected when sccache_ro is on.
	for _, bad := range []any{
		"",
		sccacheRONone,
		"garbage",
		string(bytes.Replace(testSccacheRO, []byte("GK11"), []byte("XX11"), 1)),
		123,
	} {
		p := defaultStagePayload()
		p[sccacheROFile] = bad
		assertResult(t, invalidRequestResult, h.callWith(callOpts{config: roCfg, payload: p}, "--slot", testSlot, "stage", testSlotRun))
	}

	// 5-field stage on an sccache_ro slot writes "none\n" to sccache-ro-credentials.
	if res := h.callWith(callOpts{config: roCfg, payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun); res.code != 0 {
		t.Fatalf("5-field stage failed: %+v", res)
	}
	roPath := filepath.Join(h.credDir, sccacheROFile)
	got, err := os.ReadFile(roPath)
	if err != nil || string(got) != sccacheRONone {
		t.Fatalf("5-field sccache-ro-credentials = %q, err=%v; want %q", got, err, sccacheRONone)
	}
	if st, err := os.Stat(roPath); err != nil || st.Mode().Perm() != 0o400 {
		t.Fatalf("5-field sccache-ro-credentials mode = %v, err=%v", st, err)
	}
	// Scrub with sccache_ro OFF still removes sccache-ro-credentials cleanly.
	if res := h.callWith(callOpts{config: h.egress}, "--slot", testSlot, "scrub", testSlotRun); res.code != 0 {
		t.Fatalf("scrub with sccache_ro off failed: %+v", res)
	}
	if _, err := os.Stat(h.credDir); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("credDir still exists after scrub: %v", err)
	}

	// 6-field stage writes the validated RO credential and scrub removes it.
	if res := h.callWith(callOpts{config: roCfg, payload: sixField}, "--slot", testSlot, "stage", testSlotRun); res.code != 0 {
		t.Fatalf("6-field stage failed: %+v", res)
	}
	got, err = os.ReadFile(roPath)
	if err != nil || !bytes.Equal(got, testSccacheRO) {
		t.Fatalf("6-field sccache-ro-credentials mismatch: err=%v", err)
	}
	if st, err := os.Stat(roPath); err != nil || st.Mode().Perm() != 0o400 {
		t.Fatalf("6-field sccache-ro-credentials mode = %v, err=%v", st, err)
	}
	if res := h.callWith(callOpts{config: roCfg}, "--slot", testSlot, "scrub", testSlotRun); res.code != 0 {
		t.Fatalf("scrub failed: %+v", res)
	}
	if _, err := os.Stat(h.credDir); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("credDir still exists after 6-field scrub: %v", err)
	}
}

func TestEgressNeedsTrustedHostRunningVMAndDeliveredCredentials(t *testing.T) {
	h := newHarness(t)
	if res := h.callWith(callOpts{config: h.egress, payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	for _, argv := range [][]string{
		{"--slot", testSlot, "egress", testSlotRun},
		{"--slot", testSlot, "egress", "untrusted", testSlotRun},
		{"--slot", testSlot, "egress", "trusted"},
		{"--slot", testSlot, "egress", "trusted", testSlotRun, testSlotRun},
		{"--slot", testSlot, "egress", "trusted", "none"},
		{"--slot", testSlot, "egress"},
	} {
		assertResult(t, invalidRequestResult, h.callWith(callOpts{config: h.egress}, argv...))
	}

	egressArgs := []string{"--slot", testSlot, "egress", "trusted", testSlotRun}
	h.system.set(stateSpec{active: "active"})
	assertResult(t, callResult{code: 1, stderr: "no-trusted-egress\n"}, h.call(egressArgs...))
	assertResult(t, callResult{code: 1, stderr: "no-trust-share\n"}, h.callWith(callOpts{config: h.egressOff}, egressArgs...))

	for _, st := range []stateSpec{
		{},
		{active: "failed"},
		{active: "activating", pending: "71"},
		{active: "deactivating", pending: "72"},
		{active: "active", pending: "73"},
	} {
		h.system.set(st)
		assertResult(t, callResult{code: 1, stderr: "vm-not-running\n"},
			h.callWith(callOpts{config: h.egress}, egressArgs...))
	}

	h.system.set(stateSpec{active: "active"})
	assertResult(t, callResult{code: 1, stderr: "egress-not-delivered\n"},
		h.callWith(callOpts{config: h.egress}, egressArgs...))

	_ = os.Symlink(filepath.Join(h.root, "elsewhere"), filepath.Join(h.trustDir, "ci-signing-key"))
	_ = os.WriteFile(filepath.Join(h.trustDir, "ncps-netrc"), testNetrc, 0o400)
	assertResult(t, callResult{code: 1, stderr: "egress-not-delivered\n"},
		h.callWith(callOpts{config: h.egress}, egressArgs...))
	if len(h.system.egressCalls("start")) != 0 {
		t.Fatalf("unexpected egress start")
	}

	if res := h.callWith(callOpts{config: h.egress}, "--slot", testSlot, "withdraw", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	if res := h.callWith(callOpts{config: h.egress, payload: defaultDeliverPayload()}, "--slot", testSlot, "deliver", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}

	for _, tc := range []struct {
		code      string
		status    string
		showFails bool
	}{
		{"egress-address-conflict", "10", false},
		{"egress-address-missing", "11", false},
		{"egress-failed", "1", false},
		{"egress-failed", "10", true},
	} {
		h.system.egressExit = tc.status
		h.system.egressShowFails = tc.showFails
		assertResult(t, callResult{code: 1, stderr: tc.code + "\n"},
			h.callWith(callOpts{config: h.egress}, egressArgs...))
		if h.system.egressActive {
			t.Fatalf("egressActive should be false")
		}
	}

	// A start that never ran ExecStart leaves previous run's 10 in place -> egress-failed.
	h.system.egressExit = "10"
	h.system.egressShowFails = false
	assertResult(t, callResult{code: 1, stderr: "egress-address-conflict\n"},
		h.callWith(callOpts{config: h.egress}, egressArgs...))
	h.system.egressRuns = false
	assertResult(t, callResult{code: 1, stderr: "egress-failed\n"},
		h.callWith(callOpts{config: h.egress}, egressArgs...))

	h.system.egressRuns = true
	h.system.egressExit = "0"
	assertResult(t, callResult{code: 0}, h.callWith(callOpts{config: h.egress}, egressArgs...))
	if !h.system.egressActive {
		t.Fatalf("expected egressActive true")
	}
	starts := h.system.egressCalls("start")
	wantStart := []string{testSystemctl, "--system", "--no-pager", "--job-mode=fail", "start", testEgress}
	if !slices.Equal(starts[len(starts)-1], wantStart) {
		t.Fatalf("egress start = %v, want %v", starts[len(starts)-1], wantStart)
	}
}

func TestWithdrawAndScrubRunEgressCleanupAndRefuseWhileItFails(t *testing.T) {
	h := newHarness(t)
	marker := filepath.Join(filepath.Dir(h.credDir), testSlot+".run")
	if res := h.callWith(callOpts{config: h.egress, payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	h.system.set(stateSpec{active: "active"})
	if res := h.callWith(callOpts{config: h.egress, payload: defaultDeliverPayload()}, "--slot", testSlot, "deliver", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	if res := h.callWith(callOpts{config: h.egress}, "--slot", testSlot, "egress", "trusted", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}

	h.system.egressCleanupFails = true
	assertResult(t, callResult{code: 1, stderr: "egress-cleanup-failed\n"},
		h.callWith(callOpts{config: h.egress}, "--slot", testSlot, "withdraw", testSlotRun))
	if entries, _ := os.ReadDir(h.trustDir); len(entries) != 0 {
		t.Fatalf("credentials must be removed even when cleanup fails")
	}

	h.system.egressCleanupFails = false
	if res := h.callWith(callOpts{config: h.egress}, "--slot", testSlot, "withdraw", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	if h.system.egressActive {
		t.Fatalf("egressActive should be false")
	}
	cleanups := h.system.cleanups()
	wantCleanup := []string{testSystemctl, "--system", "--no-pager", "--job-mode=fail", "start", testCleanup}
	if !slices.Equal(cleanups[len(cleanups)-1], wantCleanup) {
		t.Fatalf("cleanup = %v, want %v", cleanups[len(cleanups)-1], wantCleanup)
	}
	for _, d := range h.system.cleanupTimeouts {
		if d != 70*time.Second {
			t.Fatalf("cleanup timeout = %v, want 70s", d)
		}
	}
	if !(60*time.Second < cleanupWait && cleanupWait < 95*time.Second) {
		t.Fatalf("cleanupWait %v out of bounds (60s, 95s)", cleanupWait)
	}

	h.system.set(stateSpec{})
	h.system.egressCleanupFails = true
	assertResult(t, callResult{code: 1, stderr: "egress-cleanup-failed\n"},
		h.callWith(callOpts{config: h.egress}, "--slot", testSlot, "scrub", testSlotRun))
	gotMarker, _ := os.ReadFile(marker)
	if string(gotMarker) != testSlotRun {
		t.Fatalf("marker must stay when egress cleanup fails")
	}
	if _, err := os.Stat(h.trustDir); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("files must be scrubbed even when egress cleanup fails")
	}

	h.system.egressCleanupFails = false
	if res := h.callWith(callOpts{config: h.egress}, "--slot", testSlot, "scrub", testSlotRun); res.code != 0 {
		t.Fatal(res)
	}
	if _, err := os.Stat(marker); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("marker should be cleared")
	}

	before := len(h.system.calls)
	if res := h.call("--slot", testSlot, "withdraw", "none"); res.code != 0 {
		t.Fatal(res)
	}
	if res := h.call("--slot", testSlot, "scrub", "none"); res.code != 0 {
		t.Fatal(res)
	}
	for _, argv := range h.system.calls[before:] {
		last := argv[len(argv)-1]
		if last == testEgress || last == testCleanup {
			t.Fatalf("gate-off host touched egress unit: %v", argv)
		}
	}
}

func TestSharedConstantsAndCodes(t *testing.T) {
	path := os.Getenv("SLOTCTL_CONSTANTS_JSON")
	if path == "" {
		t.Skip("dispatcher constants fixture not provided")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var dispatcher struct {
		Regexes      map[string]string `json:"regexes"`
		Codes        []string          `json:"codes"`
		SupportUnits []string          `json:"support_units"`
		ForgeURLs    []string          `json:"forge_urls"`
		TrustShapes  map[string]string `json:"trust_shapes"`
		Results      []string          `json:"results"`
		TrustFiles   []string          `json:"trust_files"`
		Actions      []string          `json:"actions"`
		HandleCases  []struct {
			Value json.RawMessage `json:"value"`
			OK    bool            `json:"ok"`
		} `json:"handle_cases"`
	}
	if err := json.Unmarshal(data, &dispatcher); err != nil {
		t.Fatal(err)
	}

	sorted := func(values []string) []string {
		return slices.Sorted(slices.Values(values))
	}
	actions := slices.DeleteFunc(slices.Clone(verbs), func(verb string) bool {
		// These verbs have no systemctl action in the dispatcher's refusal messages.
		return verb == "check-space" || verb == "stage" || verb == "withdraw"
	})
	slices.Sort(actions)
	for _, field := range []struct {
		name string
		got  []string
		want []string
	}{
		{"codes", sorted(codes), dispatcher.Codes},
		{"support_units", supportUnits, dispatcher.SupportUnits},
		{"forge_urls", sorted(forgeURLs), sorted(dispatcher.ForgeURLs)},
		{"results", append(slices.Clone(results), otherResult), dispatcher.Results},
		{"trust_files", trustFiles, dispatcher.TrustFiles},
		{"actions", actions, dispatcher.Actions},
	} {
		if !slices.Equal(field.got, field.want) {
			t.Errorf("%s = %v, dispatcher has %v", field.name, field.got, field.want)
		}
	}

	checkPatterns := func(field string, goPatterns, pythonPatterns map[string]string) {
		if len(goPatterns) != len(pythonPatterns) {
			t.Errorf("%s keys differ: Go has %d, dispatcher has %d", field, len(goPatterns), len(pythonPatterns))
		}
		// Normalize the RE2 repeat-count workaround independently of the production pattern.
		const splitRepeat = `[!-~]{1,1000}[!-~]{0,1000}[!-~]{0,1000}[!-~]{0,1000}[!-~]{0,96}`
		for name, pattern := range goPatterns {
			want := pythonPatterns[name]
			if name == "RUN_PEER" {
				// Python re.escape escapes the hyphens in the literal slot namespace.
				want = strings.ReplaceAll(want, `\-`, "-")
			}
			// Python uses fullmatch; Go's patterns express it with absolute anchors.
			want = `\A` + want + `\z`
			if strings.ReplaceAll(pattern, splitRepeat, `[!-~]{1,4096}`) != want {
				t.Errorf("%s %s = %q, dispatcher expects %q", field, name, pattern, want)
			}
		}
	}
	checkPatterns("regexes", map[string]string{
		"TOKEN":      tokenRe.String(),
		"UUID":       uuidRe.String(),
		"SLOT_NAME":  slotNameRe.String(),
		"LABEL_NAME": labelNameRe.String(),
		"RUN_PILOT":  runPattern("ryza-eph-1").String(),
		"RUN_PEER":   runPattern("terra-eph-1").String(),
	}, dispatcher.Regexes)
	shapes := make(map[string]string, len(trustShapes))
	for name, pattern := range trustShapes {
		shapes[name] = pattern.String()
	}
	checkPatterns("trust_shapes", shapes, dispatcher.TrustShapes)

	if len(dispatcher.HandleCases) == 0 {
		t.Fatal("dispatcher provided no handle cases")
	}
	for i, tc := range dispatcher.HandleCases {
		// encoding/json alone would turn a lone surrogate into printable U+FFFD.
		value, err := decodeStrictJSON(tc.Value)
		str, isString := value.(string)
		if got := err == nil && isString && handleOK(str); got != tc.OK {
			t.Errorf("handle case %d: Go accepts = %v, dispatcher accepts = %v", i, got, tc.OK)
		}
	}
}

func TestTokenAndNetrcPasswordRegexBoundaries(t *testing.T) {
	for _, tc := range []struct {
		n    int
		want bool
	}{
		{0, false},
		{1, true},
		{1000, true},
		{1001, true},
		{4096, true},
		{4097, false},
	} {
		tok := strings.Repeat("a", tc.n)
		if got := matches(tokenRe, tok); got != tc.want {
			t.Fatalf("tokenRe len %d = %v, want %v", tc.n, got, tc.want)
		}
		netrc := []byte("machine ncps.noosphere.uk\nlogin u\npassword " + tok + "\n")
		if got := trustShapes["ncps-netrc"].Match(netrc); got != tc.want {
			t.Fatalf("ncps-netrc password len %d = %v, want %v", tc.n, got, tc.want)
		}
	}
}

type failingReader struct{}

func (failingReader) Read([]byte) (int, error) { return 0, errors.New("boom read") }

type failingWriter struct{}

func (failingWriter) Write([]byte) (int, error) { return 0, errors.New("boom write") }

func TestEveryExitCodeAndEveryRefusalCode(t *testing.T) {
	seenCodes := make(map[string]bool)
	recordRefusal := func(t *testing.T, res callResult, wantCode string) {
		t.Helper()
		assertResult(t, callResult{code: 1, stderr: wantCode + "\n"}, res)
		seenCodes[wantCode] = true
	}

	// 1. systemctl-failed
	{
		h := newHarness(t)
		h.system.resetFails = 1
		recordRefusal(t, h.call("--slot", testSlot, "reset-failed"), "systemctl-failed")
	}
	// 2. watchdog-arm-failed
	{
		h := newHarness(t)
		_ = h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun)
		h.system.watchdogArmFails = true
		recordRefusal(t, h.call("--slot", testSlot, "start", testSlotRun), "watchdog-arm-failed")
	}
	// 3. vm-not-stopped
	{
		h := newHarness(t)
		h.system.set(stateSpec{active: "active"})
		recordRefusal(t, h.call("--slot", testSlot, "scrub", "none"), "vm-not-stopped")
	}
	// 4. vm-not-running
	{
		h := newHarness(t)
		_ = h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun)
		recordRefusal(t, h.callWith(callOpts{payload: defaultDeliverPayload()}, "--slot", testSlot, "deliver", testSlotRun), "vm-not-running")
	}
	// 5. no-trust-share
	{
		h := newHarness(t)
		_ = h.callWith(callOpts{config: h.off, payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun)
		h.system.set(stateSpec{active: "active"})
		recordRefusal(t, h.callWith(callOpts{config: h.off, payload: defaultDeliverPayload()}, "--slot", testSlot, "deliver", testSlotRun), "no-trust-share")
	}
	// 6. scrub-failed
	{
		h := newHarness(t)
		_ = os.Remove(h.vmDir)
		_ = os.Symlink(h.root, h.vmDir)
		recordRefusal(t, h.call("--slot", testSlot, "scrub", "none"), "scrub-failed")
	}
	// 7. withdraw-failed
	{
		h := newHarness(t)
		_ = os.Symlink(h.root, h.trustDir)
		recordRefusal(t, h.call("--slot", testSlot, "withdraw", "none"), "withdraw-failed")
	}
	// 8. trust-dir-missing
	{
		h := newHarness(t)
		_ = h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun)
		_ = os.Remove(h.trustDir)
		h.system.set(stateSpec{active: "active"})
		recordRefusal(t, h.callWith(callOpts{payload: defaultDeliverPayload()}, "--slot", testSlot, "deliver", testSlotRun), "trust-dir-missing")
	}
	// 9. trust-dir-unsafe
	{
		h := newHarness(t)
		_ = h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun)
		_ = os.Chmod(h.trustDir, 0o755)
		h.system.set(stateSpec{active: "active"})
		recordRefusal(t, h.callWith(callOpts{payload: defaultDeliverPayload()}, "--slot", testSlot, "deliver", testSlotRun), "trust-dir-unsafe")
	}
	// 10. deliver-failed
	{
		h := newHarness(t)
		_ = h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun)
		h.system.set(stateSpec{active: "active"})
		h.renameat = func(int, string, int, string) error { return syscall.EIO }
		recordRefusal(t, h.callWith(callOpts{payload: defaultDeliverPayload()}, "--slot", testSlot, "deliver", testSlotRun), "deliver-failed")
	}
	// 11. trust-dir-create-failed
	{
		h := newHarness(t)
		_ = os.MkdirAll(h.trustDir, 0o700)
		recordRefusal(t, h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun), "trust-dir-create-failed")
	}
	// 12. stage-failed
	{
		h := newHarness(t)
		stagingDir := filepath.Join(filepath.Dir(h.credDir), "."+filepath.Base(h.credDir)+".staging")
		_ = os.MkdirAll(stagingDir, 0o700)
		recordRefusal(t, h.callWith(callOpts{config: h.off, payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun), "stage-failed")
	}
	// 13. slot-user-missing
	{
		h := newHarness(t)
		h.lookupIDs = func(string, string) (int, int, error) {
			return 0, 0, newSlotError("slot-user-missing")
		}
		recordRefusal(t, h.call("--slot", testSlot, "check-space"), "slot-user-missing")
	}
	// 14..19. unknown-state-vm and unknown-state-<support>
	{
		h := newHarness(t)
		h.system.set(stateSpec{unit: testVM, loaded: "not-found"})
		recordRefusal(t, h.call("--slot", testSlot, "observe"), "unknown-state-vm")
		for i, kind := range supportUnits {
			h2 := newHarness(t)
			h2.system.set(stateSpec{unit: testSupport[i], active: "bogus"})
			recordRefusal(t, h2.call("--slot", testSlot, "observe"), "unknown-state-"+kind)
		}
	}
	// 20. slot-busy
	{
		h := newHarness(t)
		lockFD, err := syscall.Open(filepath.Join(h.lockRoot, testSlot+".lock"), syscall.O_RDONLY|syscall.O_CLOEXEC, 0)
		if err != nil {
			t.Fatal(err)
		}
		_ = syscall.Flock(lockFD, syscall.LOCK_EX|syscall.LOCK_NB)
		h.lockWait = 5 * time.Millisecond
		recordRefusal(t, h.call("--slot", testSlot, "check-space"), "slot-busy")
		_ = syscall.Close(lockFD)
	}
	// 21. slot-lock
	{
		h := newHarness(t)
		_ = os.Chmod(h.lockRoot, 0o777)
		recordRefusal(t, h.call("--slot", testSlot, "check-space"), "slot-lock")
		_ = os.Chmod(h.lockRoot, 0o700)
	}
	// 22 & 23. disk-space-check and disk-space-low
	{
		h := newHarness(t)
		h.fstatvfs = func(int) (StatfsResult, error) { return StatfsResult{}, syscall.EIO }
		recordRefusal(t, h.call("--slot", testSlot, "check-space"), "disk-space-check")
		h.fstatvfs = func(int) (StatfsResult, error) { return StatfsResult{Bavail: 0, Frsize: 4096}, nil }
		recordRefusal(t, h.call("--slot", testSlot, "check-space"), "disk-space-low")
	}
	// 24 & 25 & 26. run-exists, run-mismatch, run-marker
	{
		h := newHarness(t)
		_ = h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun)
		nextRun := testSlotRun[:len(testSlotRun)-1] + "b"
		recordRefusal(t, h.callWith(callOpts{payload: defaultStagePayload()}, "--slot", testSlot, "stage", nextRun), "run-exists")
		recordRefusal(t, h.call("--slot", testSlot, "stop", nextRun), "run-mismatch")
		marker := filepath.Join(filepath.Dir(h.credDir), testSlot+".run")
		_ = os.WriteFile(marker, []byte("corrupt"), 0o600)
		recordRefusal(t, h.call("--slot", testSlot, "observe"), "run-marker")
	}
	// 27. remote-launch
	{
		var errBuf bytes.Buffer
		code := forcedMain(map[string]string{testSlot: "/nonexistent/launcher"}, "--slot "+testSlot+" observe", &errBuf, func(string, []string) error {
			return syscall.ENOENT
		})
		assertResult(t, callResult{code: 1, stderr: "remote-launch\n"}, callResult{code: code, stderr: errBuf.String()})
		seenCodes["remote-launch"] = true
	}
	// 28..33. no-trusted-egress, egress-not-delivered, egress-address-conflict, egress-address-missing, egress-failed, egress-cleanup-failed
	{
		h := newHarness(t)
		_ = h.callWith(callOpts{config: h.egress, payload: defaultStagePayload()}, "--slot", testSlot, "stage", testSlotRun)
		h.system.set(stateSpec{active: "active"})
		egressArgs := []string{"--slot", testSlot, "egress", "trusted", testSlotRun}
		recordRefusal(t, h.call(egressArgs...), "no-trusted-egress")
		recordRefusal(t, h.callWith(callOpts{config: h.egress}, egressArgs...), "egress-not-delivered")
		_ = h.callWith(callOpts{config: h.egress, payload: defaultDeliverPayload()}, "--slot", testSlot, "deliver", testSlotRun)
		h.system.egressExit = "10"
		recordRefusal(t, h.callWith(callOpts{config: h.egress}, egressArgs...), "egress-address-conflict")
		h.system.egressExit = "11"
		recordRefusal(t, h.callWith(callOpts{config: h.egress}, egressArgs...), "egress-address-missing")
		h.system.egressExit = "1"
		recordRefusal(t, h.callWith(callOpts{config: h.egress}, egressArgs...), "egress-failed")
		h.system.egressCleanupFails = true
		recordRefusal(t, h.callWith(callOpts{config: h.egress}, "--slot", testSlot, "withdraw", testSlotRun), "egress-cleanup-failed")
	}

	for _, code := range codes {
		if !seenCodes[code] {
			t.Errorf("refusal code %q was not exercised", code)
		}
	}

	// Exit code 2: invalid-request.
	{
		h := newHarness(t)
		assertResult(t, invalidRequestResult, h.call("--slot", testSlot, "not-a-verb"))
	}

	// Exit code 3: unexpected-failure (stdin error, stdout error, unexpected lookup error, panic in runMain and forcedMain).
	{
		h := newHarness(t)
		var outBuf, errBuf bytes.Buffer
		code := runMain(
			[]string{"--slot", testSlot, "stage", testSlotRun},
			failingReader{},
			&outBuf,
			&errBuf,
			Options{
				ConfigPath:     h.config,
				SystemctlPath:  testSystemctl,
				SystemdRunPath: testSystemdRun,
				SelfPath:       testSelfPath,
				LockRoot:       h.lockRoot,
				Run:            h.system.run,
			},
		)
		assertResult(t, callResult{code: 3, stderr: "unexpected-failure\n"}, callResult{code: code, stderr: errBuf.String()})

		errBuf.Reset()
		code = runMain(
			[]string{"--slot", testSlot, "observe"},
			bytes.NewReader(nil),
			failingWriter{},
			&errBuf,
			Options{
				ConfigPath:     h.config,
				SystemctlPath:  testSystemctl,
				SystemdRunPath: testSystemdRun,
				SelfPath:       testSelfPath,
				LockRoot:       h.lockRoot,
				Run:            h.system.run,
			},
		)
		assertResult(t, callResult{code: 3, stderr: "unexpected-failure\n"}, callResult{code: code, stderr: errBuf.String()})

		errBuf.Reset()
		code = runMain(
			[]string{"--slot", testSlot, "check-space"},
			bytes.NewReader(nil),
			&outBuf,
			&errBuf,
			Options{
				ConfigPath:     h.config,
				SystemctlPath:  testSystemctl,
				SystemdRunPath: testSystemdRun,
				SelfPath:       testSelfPath,
				LockRoot:       h.lockRoot,
				Run:            h.system.run,
				LookupIDs: func(string, string) (int, int, error) {
					panic(testToken)
				},
			},
		)
		assertResult(t, callResult{code: 3, stderr: "unexpected-failure\n"}, callResult{code: code, stderr: errBuf.String()})

		errBuf.Reset()
		code = forcedMain(
			map[string]string{testSlot: "/bin/launcher"},
			"--slot "+testSlot+" observe",
			&errBuf,
			func(string, []string) error { panic(testToken) },
		)
		assertResult(t, callResult{code: 3, stderr: "unexpected-failure\n"}, callResult{code: code, stderr: errBuf.String()})
	}
}

func runProcessCommand(t *testing.T, cmd *exec.Cmd) callResult {
	t.Helper()
	var stdout, stderr bytes.Buffer
	if cmd.Stdout == nil {
		cmd.Stdout = &stdout
	}
	if cmd.Stderr == nil {
		cmd.Stderr = &stderr
	}
	code := 0
	if err := cmd.Run(); err != nil {
		var exitErr *exec.ExitError
		if !errors.As(err, &exitErr) {
			t.Fatalf("run fixture process: %v", err)
		}
		code = exitErr.ExitCode()
	}
	return callResult{code: code, stdout: stdout.Bytes(), stderr: stderr.String()}
}

func TestProcessRoundTripRefusalForgedCLIAndForcedWrapper(t *testing.T) {
	shPath, err := exec.LookPath("sh")
	if err != nil {
		t.Fatalf("LookPath sh: %v", err)
	}
	root := t.TempDir()
	binDir := filepath.Join(root, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}

	writeExecutable := func(name, script string) string {
		t.Helper()
		path := filepath.Join(binDir, name)
		if err := os.WriteFile(path, []byte("#!"+shPath+"\n"+script), 0o755); err != nil {
			t.Fatal(err)
		}
		return path
	}
	checkFDs := `
[ /proc/self/fd/3 -ef "$SLOTCTL_GO_TEST_ROOT/dispatcher.lock" ] &&
[ /proc/self/fd/4 -ef "$SLOTCTL_GO_TEST_ROOT/slot-locks/ryza-eph-1.lock" ] &&
! [ /proc/self/fd/5 -ef "$SLOTCTL_GO_TEST_ROOT/unrelated" ] &&
! [ /proc/self/fd/6 -ef "$SLOTCTL_GO_TEST_ROOT/dispatcher.lock" ] || exit 99
`
	writeExecutable("systemctl", checkFDs+`case "$*" in
  *show*) printf 'LoadState=loaded\nActiveState=inactive\nJob=\nResult=success\n' ;;
esac
`)
	writeExecutable("systemd-run", checkFDs)

	lockRoot := filepath.Join(root, "slot-locks")
	createSlotLock(t, lockRoot, testSlot)

	vmDir := filepath.Join(root, "vm")
	credParent := filepath.Join(root, "credentials")
	credDir := filepath.Join(credParent, testSlot)
	_ = os.MkdirAll(vmDir, 0o700)
	_ = os.MkdirAll(credParent, 0o700)
	cfgPath := writeSlotctlConfig(t, filepath.Join(root, "slotctl.json"), testSlot, vmDir, credDir, configOpts{deliver: false})

	testExe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	command := func(path string, args ...string) *exec.Cmd {
		cmd := exec.Command(path, args...)
		cmd.Env = []string{processTestMarker + "=1", processTestRoot + "=" + root, processTestExe + "=" + testExe}
		return cmd
	}

	// Unconfigured binary invoked directly (without wrapper env) must refuse with exit 2.
	assertResult(t, invalidRequestResult, runProcessCommand(t, command(testExe, "--slot", testSlot, "observe")))

	// Wrapper script matching forgejo-runner-ephemeral.nix.
	wrapper := writeExecutable("slotctl-wrapper", `unset SLOTCTL_FORCED_LAUNCHERS
SLOTCTL_CONFIG="$SLOTCTL_GO_TEST_ROOT/slotctl.json" SLOTCTL_SELF="$0" exec "$SLOTCTL_GO_TEST_EXECUTABLE" "$@"
`)

	holdFile, err := os.OpenFile(filepath.Join(root, "dispatcher.lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	defer holdFile.Close()
	unrelated, err := os.Create(filepath.Join(root, "unrelated"))
	if err != nil {
		t.Fatal(err)
	}
	defer unrelated.Close()

	// FD 3 must be explicitly passed, and a value that would truncate to 3 is never valid.
	assertResult(t, invalidRequestResult, runProcessCommand(t, command(wrapper, "--slot", testSlot, "--hold-fd", "3", "observe")))
	oversized := command(wrapper, "--slot", testSlot, "--hold-fd", "4294967299", "observe")
	oversized.ExtraFiles = []*os.File{holdFile}
	assertResult(t, invalidRequestResult, runProcessCommand(t, oversized))

	// Pass unrelated FD 5 and select FD 6, which each systemd child must
	// receive only once at FD 3, not at its original number.
	inherited := []*os.File{nil, nil, unrelated, holdFile}

	runWrapper := func(stdin []byte, extraEnv []string, args ...string) (int, []byte, string) {
		fullArgs := append([]string{"--slot", testSlot, "--hold-fd", "6"}, args...)
		cmd := command(wrapper, fullArgs...)
		cmd.Stdin = bytes.NewReader(stdin)
		cmd.ExtraFiles = inherited
		cmd.Env = append(cmd.Env, extraEnv...)
		res := runProcessCommand(t, cmd)
		return res.code, res.stdout, res.stderr
	}

	// Round-trip: observe -> stage -> observe -> start -> withdraw -> scrub -> observe.
	code, out, errStr := runWrapper(nil, nil, "observe")
	if code != 0 || errStr != "" {
		t.Fatalf("observe failed: %d %q", code, errStr)
	}
	var snap observeOutput
	if err := json.Unmarshal(out, &snap); err != nil || snap.Run != nil {
		t.Fatalf("unexpected initial observe: %q err=%v", out, err)
	}

	stagePayload := map[string]any{
		"uuid":   uuidFor(100),
		"token":  testToken,
		"handle": "opaque/attempt-1",
		"url":    testNoosphereURL,
		"label":  "nix-machines",
	}
	stageBytes, _ := json.Marshal(stagePayload)
	if code, _, errStr = runWrapper(stageBytes, nil, "stage", testSlotRun); code != 0 {
		t.Fatalf("stage failed: %d %q", code, errStr)
	}

	code, out, _ = runWrapper(nil, nil, "observe")
	_ = json.Unmarshal(out, &snap)
	if code != 0 || snap.Run == nil || *snap.Run != testSlotRun {
		t.Fatalf("observe after stage = %+v", snap)
	}

	if code, _, errStr = runWrapper(nil, nil, "start", testSlotRun); code != 0 {
		t.Fatalf("start failed: %d %q", code, errStr)
	}
	if code, _, errStr = runWrapper(nil, nil, "withdraw", testSlotRun); code != 0 {
		t.Fatalf("withdraw failed: %d %q", code, errStr)
	}

	gotURL, _ := os.ReadFile(filepath.Join(credDir, "forgejo-url"))
	gotLabel, _ := os.ReadFile(filepath.Join(credDir, "runner-label"))
	if string(gotURL) != testNoosphereURL || string(gotLabel) != "nix-machines" {
		t.Fatalf("staged route = (%q, %q)", gotURL, gotLabel)
	}

	// Refusal: deliver when deliver=false -> exit 1 no-trust-share.
	deliverBytes, _ := json.Marshal(defaultDeliverPayload())
	code, _, errStr = runWrapper(deliverBytes, nil, "deliver", testSlotRun)
	if code != 1 || errStr != "no-trust-share\n" {
		t.Fatalf("deliver refusal = (%d, %q), want (1, no-trust-share)", code, errStr)
	}

	_ = os.WriteFile(filepath.Join(vmDir, "var.img"), nil, 0o600)
	if code, _, errStr = runWrapper(nil, nil, "scrub", testSlotRun); code != 0 {
		t.Fatalf("scrub failed: %d %q", code, errStr)
	}
	if _, err := os.Stat(credDir); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("credDir still exists")
	}
	if _, err := os.Stat(filepath.Join(vmDir, "var.img")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("var.img still exists")
	}

	// Forged --config CLI argument -> exit 2 invalid-request.
	assertResult(t, invalidRequestResult, runProcessCommand(t, command(wrapper, "--config", cfgPath, "--slot", testSlot, "observe")))

	// Caller environment attempting to override SLOTCTL_CONFIG or SLOTCTL_FORCED_LAUNCHERS is ignored by wrapper.
	code, _, errStr = runWrapper(nil, []string{"SLOTCTL_CONFIG=/nonexistent", "SLOTCTL_FORCED_LAUNCHERS={}"}, "observe")
	if code != 0 || errStr != "" {
		t.Fatalf("wrapper failed to override caller env: %d %q", code, errStr)
	}

	// Forced-command wrapper end-to-end child test.
	launcherEcho := writeExecutable("launcher-echo", `
! [ /proc/self/fd/5 -ef "$SLOTCTL_GO_TEST_ROOT/unrelated" ] &&
! [ /proc/self/fd/6 -ef "$SLOTCTL_GO_TEST_ROOT/dispatcher.lock" ] || exit 99
printf '%s\n' "$@"
`)
	forcedWrapper := writeExecutable("forced-wrapper", `unset SLOTCTL_CONFIG SLOTCTL_SELF
SLOTCTL_FORCED_LAUNCHERS="$SLOTCTL_GO_TEST_LAUNCHERS" exec "$SLOTCTL_GO_TEST_EXECUTABLE"
`)
	launchersJSON, _ := json.Marshal(map[string]string{testSlot: launcherEcho})
	forcedCommand := func(sshCommand string) *exec.Cmd {
		cmd := command(forcedWrapper)
		cmd.Env = append(cmd.Env, "SLOTCTL_GO_TEST_LAUNCHERS="+string(launchersJSON), "SSH_ORIGINAL_COMMAND="+sshCommand)
		cmd.ExtraFiles = inherited
		return cmd
	}
	wantForcedOut := fmt.Sprintf("--slot\n%s\negress\ntrusted\n%s\n", testSlot, testSlotRun)
	assertResult(t, callResult{stdout: []byte(wantForcedOut)}, runProcessCommand(t, forcedCommand("--slot "+testSlot+" egress trusted "+testSlotRun)))

	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	_ = r.Close() // Make every write fail with EPIPE.
	defer w.Close()

	brokenOut := command(wrapper, "--slot", testSlot, "--hold-fd", "6", "observe")
	brokenOut.ExtraFiles = inherited
	brokenOut.Stdout = w
	assertResult(t, callResult{code: 3, stderr: "unexpected-failure\n"}, runProcessCommand(t, brokenOut))

	for _, brokenErr := range []*exec.Cmd{
		command(wrapper, "observe"),
		command(wrapper, "--slot", testSlot, "stop", testSlotRun), // Refusal: no current run marker.
		forcedCommand("observe"),
	} {
		brokenErr.Stderr = w
		assertResult(t, callResult{code: 3}, runProcessCommand(t, brokenErr))
	}
}

func TestDefaultCommandRunnerAndLookupIDs(t *testing.T) {
	shPath, err := exec.LookPath("sh")
	if err != nil {
		t.Fatal(err)
	}
	uName, gName := currentUserAndGroup(t)
	uid, gid, err := defaultLookupIDs(uName, gName)
	if err != nil || uid != os.Getuid() || gid != os.Getgid() {
		t.Fatalf("defaultLookupIDs(%s,%s) = (%d,%d,%v)", uName, gName, uid, gid, err)
	}
	for _, pair := range [][2]string{
		{"nonexistent-slot-user-xyz", gName},
		{uName, "nonexistent-slot-group-xyz"},
	} {
		_, _, err := defaultLookupIDs(pair[0], pair[1])
		var slotErr *SlotError
		if !errors.As(err, &slotErr) || slotErr.Code != "slot-user-missing" {
			t.Fatalf("expected slot-user-missing for %v, got %v", pair, err)
		}
	}

	root := t.TempDir()
	lockFile, err := os.OpenFile(filepath.Join(root, "lck"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	defer lockFile.Close()

	// Verify stdout capture and inherited lock FD (child sees FD 3 open).
	out, code, err := defaultCommandRunner(
		[]string{shPath, "-c", "test -e /proc/self/fd/3 && printf ok"},
		[]int{int(lockFile.Fd())},
		5*time.Second,
	)
	if err != nil || code != 0 || string(out) != "ok" {
		t.Fatalf("defaultCommandRunner ok -> out=%q code=%d err=%v", out, code, err)
	}

	// Exit status 5 (unitNotInstalled) preserved for missingOK.
	_, code, err = defaultCommandRunner([]string{shPath, "-c", "exit 5"}, nil, 5*time.Second)
	if err == nil || code != 5 {
		t.Fatalf("defaultCommandRunner exit 5 -> code=%d err=%v", code, err)
	}

	// Timeout returns error promptly even if child sleeps.
	_, _, err = defaultCommandRunner([]string{shPath, "-c", "sleep 10"}, nil, 50*time.Millisecond)
	if err == nil {
		t.Fatalf("expected timeout error")
	}
}

func TestPauseFileConfigValidation(t *testing.T) {
	h := newHarness(t)
	uName, gName := currentUserAndGroup(t)
	baseEntry := func(pf any) map[string]any {
		return map[string]any{
			"vm_dir":         h.vmDir,
			"credential_dir": h.credDir,
			"trust_dir":      h.trustDir,
			"deliver":        false,
			"fixed_pilot":    false,
			"user":           uName,
			"group":          gName,
			"min_free_bytes": 1,
			"expiry_minutes": 75,
			"pause_file":     pf,
		}
	}
	for i, bad := range []any{
		"",
		"relative/pause",
		"/",
		"/run/forgejo-ephemeral-pause/",
		"/run/pause\x00bad",
		true,
		123,
		nil,
	} {
		cfgPath := filepath.Join(h.root, fmt.Sprintf("bad-pause-%d.json", i))
		raw, err := json.Marshal(map[string]any{"slots": map[string]any{testSlot: baseEntry(bad)}})
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(cfgPath, raw, 0o600); err != nil {
			t.Fatal(err)
		}
		h.config = cfgPath
		assertResult(t, invalidRequestResult, h.call("--slot", testSlot, "observe"))
	}
}

func TestObservePauseFile(t *testing.T) {
	// 1. Without pause_file configured: observe returns exact 4-key JSON (no "paused" key).
	h := newHarness(t)
	res := h.call("--slot", testSlot, "observe")
	if res.code != 0 {
		t.Fatalf("observe without pause_file failed: %+v", res)
	}
	var obj map[string]any
	if err := json.Unmarshal([]byte(res.stdout), &obj); err != nil {
		t.Fatalf("unmarshal observe output: %v", err)
	}
	if len(obj) != 4 {
		t.Fatalf("expected 4 keys without pause_file, got %d: %s", len(obj), res.stdout)
	}
	if _, exists := obj["paused"]; exists {
		t.Fatalf("unexpected paused key without pause_file: %s", res.stdout)
	}

	// 2. With pause_file configured: false when absent, true when regular file or dangling symlink, false after removal.
	pauseDir := filepath.Join(h.root, "pause-dir")
	pausePath := filepath.Join(pauseDir, "paused")
	h.config = writeSlotctlConfig(t, filepath.Join(h.root, "pause.json"), testSlot, h.vmDir, h.credDir, configOpts{
		pauseFile: pausePath,
	})

	observePaused := func() bool {
		t.Helper()
		r := h.call("--slot", testSlot, "observe")
		if r.code != 0 {
			t.Fatalf("observe failed: %+v", r)
		}
		var m map[string]any
		if err := json.Unmarshal([]byte(r.stdout), &m); err != nil {
			t.Fatalf("unmarshal observe: %v", err)
		}
		if len(m) != 5 {
			t.Fatalf("expected 5 keys with pause_file, got %d: %s", len(m), r.stdout)
		}
		v, ok := m["paused"].(bool)
		if !ok {
			t.Fatalf("paused not bool in %s", r.stdout)
		}
		return v
	}

	// Missing parent dir -> fail closed (paused: true) while observe still succeeds.
	if !observePaused() {
		t.Fatal("expected paused=true (fail closed) when parent dir is missing")
	}
	if err := os.MkdirAll(pauseDir, 0o700); err != nil {
		t.Fatal(err)
	}
	// Existing parent dir, missing pause file -> paused: false.
	if observePaused() {
		t.Fatal("expected paused=false when pause file is absent")
	}
	// Regular pause file present -> paused: true.
	if err := os.WriteFile(pausePath, []byte{}, 0o600); err != nil {
		t.Fatal(err)
	}
	if !observePaused() {
		t.Fatal("expected paused=true when pause file exists")
	}
	if err := os.Remove(pausePath); err != nil {
		t.Fatal(err)
	}
	// Dangling symlink at pause file -> Lstat succeeds -> paused: true (fail closed).
	if err := os.Symlink("/nonexistent/target", pausePath); err != nil {
		t.Fatal(err)
	}
	if !observePaused() {
		t.Fatal("expected paused=true for dangling symlink at pause file")
	}
	if err := os.Remove(pausePath); err != nil {
		t.Fatal(err)
	}
	if observePaused() {
		t.Fatal("expected paused=false after removing pause file")
	}

	// Non-ENOENT error (ENOTDIR: parent path is a regular file) -> fail closed (paused: true) while observe still succeeds.
	if err := os.Remove(pauseDir); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(pauseDir, []byte("not-a-dir"), 0o600); err != nil {
		t.Fatal(err)
	}
	if !observePaused() {
		t.Fatal("expected paused=true (fail closed) on ENOTDIR")
	}
}
