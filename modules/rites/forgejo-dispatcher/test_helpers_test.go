package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

const (
	testUserPath    = "/api/v1/user"
	testRunnersPath = testUserPath + "/actions/runners"
	testJobsPath    = testRunnersPath + "/jobs?labels=nix-eph"
	testVMUnit      = "microvm@ryza-eph-1.service"

	stdDeadline          = 11820
	largeDeadline        = 22620
	testUntrustedLimit   = 90 * 60
	unreachableFreeSpace = ^uint64(0)
	testRepoID           = int64(17)
	testOwnerID          = int64(42)
	testPAT              = "synthetic-dispatcher-pat-not-a-secret"
	testToken            = "synthetic-ephemeral-runner-token-not-a-secret"
	testRepoName         = "rust-app-template"
	testRepositoryPath   = "/api/v1/repos/manjo/" + testRepoName
	testProtectionsPath  = testRepositoryPath + "/branch_protections"
	testHermesID         = int64(77)

	// Synthetic, shaped like the real files (nix-store --generate-binary-cache-key; reliquary-ncps netrc).
	testSigningSecret = "c3ludGhldGljLXNpZ25pbmcta2V5LW5vdC1hLXNlY3JldC1ub3QtYS1zZWNyZXQtcGFkZGluZy1wYWRkaW5nLXg=" // gitleaks:allow (synthetic; differs from the real key)
	testNetrcPassword = "0123456789abcdef-synthetic-netrc-password-not-a-secret"                                   // gitleaks:allow (synthetic)

	pilotURL     = "https://forge.ugalabugala.org"
	noosphereURL = "https://forge.noosphere.uk"
	testLabel    = "nix-eph"
	testOrg      = "monolith-softworks"
	testOrgID    = int64(64)
)

var (
	testSlotRun        = "eph-" + strings.Repeat("0", 12) + "-ryza-" + strings.Repeat("a", 32)
	testSigningKey     = []byte("ci.noosphere.uk-2:" + testSigningSecret)
	testNetrc          = []byte("machine ncps.noosphere.uk\nlogin forgejo-runner\npassword " + testNetrcPassword + "\n")
	testSccacheKey     = strings.Repeat("0123456789abcdef", 4) // gitleaks:allow (synthetic)
	testSccacheCreds   = []byte("[default]\naws_access_key_id = GK" + strings.Repeat("22", 12) + "\naws_secret_access_key = " + testSccacheKey + "\n")
	testSccacheROKey   = strings.Repeat("fedcba9876543210", 4) // gitleaks:allow (synthetic)
	testSccacheROCreds = []byte("[default]\naws_access_key_id = GK" + strings.Repeat("11", 12) + "\naws_secret_access_key = " + testSccacheROKey + "\n")
	guestCredentials   = []string{"forgejo-url", "job-handle", "runner-label", "runner-token", "runner-uuid"}

	slotctlBinary   string
	slotLockRoot    string
	systemctlPath   string
	systemdRunPath  string
	slotctlInitOnce sync.Once
	slotctlInitErr  error

	egressUnit  = "forgejo-ephemeral-trusted-egress@ryza-eph-1.service"
	cleanupUnit = "forgejo-ephemeral-trusted-egress-cleanup@ryza-eph-1.service"
)

func listPath(page int) string {
	return fmt.Sprintf("%s?visible=false&page=%d&limit=50", testRunnersPath, page)
}

func tasksPath(page int) string {
	return fmt.Sprintf("%s/actions/tasks?status=running&page=%d&limit=50", testRepositoryPath, page)
}

func keysPath(page int) string {
	return fmt.Sprintf("%s/keys?page=%d&limit=50", testRepositoryPath, page)
}

func collaboratorsPath(page int) string {
	return fmt.Sprintf("%s/collaborators?page=%d&limit=50", testRepositoryPath, page)
}

func runPath(runNumber int) string {
	return fmt.Sprintf("%s/actions/runs?run_number=%d&limit=50", testRepositoryPath, runNumber)
}

func uuidFor(n int64) string {
	return fmt.Sprintf("00000000-0000-4000-a000-%012x", n)
}

type relayRequest struct {
	Argv    []string `json:"argv"`
	OpenFDs []int    `json:"open_fds"`
	FD3Dev  uint64   `json:"fd3_dev"`
	FD3Ino  uint64   `json:"fd3_ino"`
}

type relayReply struct {
	Code   int    `json:"code"`
	Stdout []byte `json:"stdout"`
	Stderr []byte `json:"stderr"`
}

func inheritedNonCloexecFDs() []int {
	var openFDs []int
	entries, err := os.ReadDir("/proc/self/fd")
	if err != nil {
		return nil
	}
	for _, e := range entries {
		fd, err := strconv.Atoi(e.Name())
		if err != nil || fd <= 2 {
			continue
		}
		flags, _, errno := syscall.Syscall(syscall.SYS_FCNTL, uintptr(fd), syscall.F_GETFD, 0)
		if errno == 0 && flags&syscall.FD_CLOEXEC == 0 {
			openFDs = append(openFDs, fd)
		}
	}
	slices.Sort(openFDs)
	return openFDs
}

func runSystemdRelayClient() int {
	var openFDs []int
	var fd3Dev, fd3Ino uint64
	if os.Getenv("SLOTCTL_RECORD_FDS") == "1" {
		openFDs = inheritedNonCloexecFDs()
		var st syscall.Stat_t
		if syscall.Fstat(3, &st) == nil {
			fd3Dev = uint64(st.Dev)
			fd3Ino = st.Ino
		}
	}
	sockName := os.Getenv("SLOTCTL_TEST_SOCKET")
	conn, err := net.Dial("unix", "@"+sockName)
	if err != nil {
		_, _ = fmt.Fprintln(os.Stderr, err)
		return 1
	}
	defer conn.Close()

	reqBytes, err := json.Marshal(relayRequest{Argv: os.Args, OpenFDs: openFDs, FD3Dev: fd3Dev, FD3Ino: fd3Ino})
	if err != nil {
		return 1
	}
	reqBytes = append(reqBytes, '\n')
	if _, err := conn.Write(reqBytes); err != nil {
		return 1
	}
	replyBytes, err := io.ReadAll(conn)
	if err != nil {
		return 1
	}
	var rep relayReply
	if err := json.Unmarshal(replyBytes, &rep); err != nil {
		return 1
	}
	if len(rep.Stdout) > 0 {
		_, _ = os.Stdout.Write(rep.Stdout)
	}
	if len(rep.Stderr) > 0 {
		_, _ = os.Stderr.Write(rep.Stderr)
	}
	return rep.Code
}

func TestMain(m *testing.M) {
	base := filepath.Base(os.Args[0])
	if (base == "systemctl" || base == "systemd-run") && os.Getenv("SLOTCTL_TEST_SOCKET") != "" {
		os.Exit(runSystemdRelayClient())
	}
	switch base {
	case "hang-slotctl":
		runSSHTestHelper("hang")
		return
	case "grandchild-slotctl":
		runSSHTestHelper("grandchild-hold-300ms")
		return
	}
	if os.Getenv("DISPATCHER_CLI_SUBPROCESS") == "1" {
		os.Exit(processMain())
	}
	if os.Getenv("DISPATCHER_PROCESS_MAIN_TEST") == "1" {
		uid := uint32(os.Getuid())
		maxTicks := 1
		if raw := os.Getenv("DISPATCHER_TEST_MAX_TICKS"); raw != "" {
			if n, err := strconv.Atoi(raw); err == nil {
				maxTicks = n
			}
		}
		os.Exit(processMainWith(MainOptions{
			CredentialDir: os.Getenv("CREDENTIALS_DIRECTORY"),
			ExpectedUID:   &uid,
			ClaimRoot:     os.Getenv("DISPATCHER_TEST_CLAIM_ROOT"),
			MaxTicks:      maxTicks,
		}))
	}
	if os.Getenv("DISPATCHER_SSH_HELPER") != "" {
		runSSHTestHelper(os.Getenv("DISPATCHER_SSH_HELPER"))
		return
	}
	os.Exit(m.Run())
}

func runSSHTestHelper(mode string) {
	switch mode {
	case "overflow-stdout":
		chunk := bytes.Repeat([]byte(testToken), 256*1024)
		_, _ = os.Stdout.Write(chunk)
		os.Exit(0)
	case "overflow-stderr":
		chunk := bytes.Repeat([]byte(testToken), 256*1024)
		_, _ = os.Stderr.Write(chunk)
		os.Exit(0)
	case "pump":
		_, _ = os.Stderr.Write([]byte("warning"))
		in, _ := io.ReadAll(os.Stdin)
		if len(in) >= 4 {
			_, _ = os.Stdout.Write(in[len(in)-4:])
		}
		os.Exit(0)
	case "hang":
		time.Sleep(60 * time.Second)
		os.Exit(0)
	case "leak-check":
		b, _ := json.Marshal(inheritedNonCloexecFDs())
		_, _ = os.Stdout.Write(b)
		os.Exit(0)
	case "sleep-300ms":
		time.Sleep(300 * time.Millisecond)
		os.Exit(0)
	case "grandchild-hold-300ms":
		// Spawn a grandchild holding stdout open for 300ms after this slotctl child exits 0.
		exe, _ := os.Executable()
		gc := exec.Command(exe)
		gc.Env = append(os.Environ(), "DISPATCHER_SSH_HELPER=sleep-300ms")
		gc.Stdout = os.Stdout
		_ = gc.Start()
		obs := `{"vm":[true,"success"],"support":[["microvm-tap-interfaces@ryza-eph-1.service",true],["microvm-macvtap-interfaces@ryza-eph-1.service",true],["microvm-pci-devices@ryza-eph-1.service",true],["microvm-virtiofsd@ryza-eph-1.service",true],["microvm-set-booted@ryza-eph-1.service",true]],"again":[true,"success"],"run":null}`
		_, _ = os.Stdout.Write([]byte(obs))
		os.Exit(0)
	}
}

func requireSlotctlTestEnv(t *testing.T) {
	t.Helper()
	slotctlInitOnce.Do(func() {
		slotctlBinary = os.Getenv("SLOTCTL_TEST_BINARY")
		root := os.Getenv("SLOTCTL_TEST_ROOT")
		if slotctlBinary == "" || root == "" {
			slotctlInitErr = errors.New("SLOTCTL_TEST_BINARY and SLOTCTL_TEST_ROOT must be set (never skip slotctl integration tests)")
			return
		}
		if err := os.MkdirAll(root, 0o700); err != nil {
			slotctlInitErr = err
			return
		}
		if err := os.Chmod(root, 0o700); err != nil {
			slotctlInitErr = err
			return
		}
		slotLockRoot = filepath.Join(root, "locks")
		if err := os.MkdirAll(slotLockRoot, 0o700); err != nil {
			slotctlInitErr = err
			return
		}
		if err := os.Chmod(slotLockRoot, 0o700); err != nil {
			slotctlInitErr = err
			return
		}
		exe, err := os.Executable()
		if err != nil {
			slotctlInitErr = err
			return
		}
		systemctlPath = filepath.Join(root, "systemctl")
		systemdRunPath = filepath.Join(root, "systemd-run")
		for _, linkPath := range []string{systemctlPath, systemdRunPath} {
			_ = os.Remove(linkPath)
			if err := os.Symlink(exe, linkPath); err != nil {
				slotctlInitErr = err
				return
			}
		}
	})
	if slotctlInitErr != nil {
		t.Fatal(slotctlInitErr)
	}
}

func currentUserAndGroup(t *testing.T) (string, string) {
	t.Helper()
	u, err := user.Current()
	if err != nil {
		t.Fatal(err)
	}
	g, err := user.LookupGroupId(u.Gid)
	if err != nil {
		t.Fatal(err)
	}
	return u.Username, g.Name
}

type slotctlConfigOptions struct {
	TrustDir      string
	Deliver       bool
	MinFreeBytes  uint64
	TrustedEgress bool
	SccacheRO     bool
	PauseFile     string
}

func writeSlotctlConfig(t *testing.T, path, slot, vmDir, credentialDir string, opts slotctlConfigOptions) string {
	t.Helper()
	uName, gName := currentUserAndGroup(t)
	trustDir := opts.TrustDir
	if trustDir == "" {
		trustDir = filepath.Join(filepath.Dir(credentialDir), slot+"-trust")
	}
	minFree := opts.MinFreeBytes
	if minFree == 0 {
		minFree = 1
	}
	entry := map[string]any{
		"vm_dir":         vmDir,
		"credential_dir": credentialDir,
		"trust_dir":      trustDir,
		"deliver":        opts.Deliver,
		"fixed_pilot":    false,
		"user":           uName,
		"group":          gName,
		"min_free_bytes": minFree,
		"expiry_minutes": 75,
	}
	if opts.TrustedEgress {
		entry["trusted_egress"] = true
	}
	if opts.SccacheRO {
		entry["sccache_ro"] = true
	}
	if opts.PauseFile != "" {
		entry["pause_file"] = opts.PauseFile
	}
	raw, err := json.Marshal(map[string]any{
		"slots": map[string]any{slot: entry},
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, raw, 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

type errSimulatedCrash struct{}

func (errSimulatedCrash) Error() string { return "simulated crash" }

type systemdCallResult struct {
	ReturnCode int
	Stdout     []byte
	Stderr     []byte
}

type SlotctlProcess struct {
	Config       string
	Env          []string
	SystemctlRun func(argv []string, openFDs []int) (systemdCallResult, error)
	mu           sync.Mutex
	Calls        [][]string
	LastFD3Dev   uint64
	LastFD3Ino   uint64
}

func newSlotctlProcess(t *testing.T, slot, config string, systemctlRun func(argv []string, openFDs []int) (systemdCallResult, error)) *SlotctlProcess {
	t.Helper()
	requireSlotctlTestEnv(t)
	lockFile := filepath.Join(slotLockRoot, slot+".lock")
	fd, err := syscall.Open(lockFile, syscall.O_CREAT|syscall.O_RDWR|syscall.O_CLOEXEC, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	_ = syscall.Fchmod(fd, 0o600)
	_ = syscall.Close(fd)

	var baseEnv []string
	for _, kv := range os.Environ() {
		if strings.HasPrefix(kv, "SLOTCTL_FORCED_LAUNCHERS=") ||
			strings.HasPrefix(kv, "SLOTCTL_CONFIG=") ||
			strings.HasPrefix(kv, "SLOTCTL_SELF=") ||
			strings.HasPrefix(kv, "SLOTCTL_TEST_SOCKET=") {
			continue
		}
		baseEnv = append(baseEnv, kv)
	}
	baseEnv = append(baseEnv, "SLOTCTL_CONFIG="+config, "SLOTCTL_SELF="+slotctlBinary)

	return &SlotctlProcess{
		Config:       config,
		Env:          baseEnv,
		SystemctlRun: systemctlRun,
	}
}

func (p *SlotctlProcess) Run(argv []string, input []byte, passFDs []int, timeout time.Duration) (SlotRunResult, error) {
	return p.RunWithEnv(argv, input, passFDs, timeout, p.Env)
}

func (p *SlotctlProcess) RunWithEnv(argv []string, input []byte, passFDs []int, timeout time.Duration, baseEnv []string) (SlotRunResult, error) {
	p.mu.Lock()
	p.Calls = append(p.Calls, slices.Clone(argv))
	p.mu.Unlock()

	var randBuf [16]byte
	_, _ = rand.Read(randBuf[:])
	sockName := "forgejo-slotctl-" + hex.EncodeToString(randBuf[:])

	ln, err := net.Listen("unix", "@"+sockName)
	if err != nil {
		return SlotRunResult{}, err
	}
	defer ln.Close()

	var (
		failureMu sync.Mutex
		failures  []any
		workerWG  sync.WaitGroup
	)
	workerWG.Add(1)
	go func() {
		defer workerWG.Done()
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			stop := func() bool {
				defer conn.Close()
				reader := bufio.NewReader(conn)
				line, err := reader.ReadBytes('\n')
				if len(line) == 0 && err != nil {
					return true // Wakeup connection after slotctl exits.
				}
				var req relayRequest
				if err := json.Unmarshal(line, &req); err != nil {
					return false
				}
				p.mu.Lock()
				p.LastFD3Dev = req.FD3Dev
				p.LastFD3Ino = req.FD3Ino
				p.mu.Unlock()
				var rep relayReply
				func() {
					defer func() {
						if r := recover(); r != nil {
							failureMu.Lock()
							failures = append(failures, r)
							failureMu.Unlock()
							rep = relayReply{Code: 1}
						}
					}()
					res, callErr := p.SystemctlRun(req.Argv, req.OpenFDs)
					if callErr != nil {
						failureMu.Lock()
						failures = append(failures, callErr)
						failureMu.Unlock()
						rep = relayReply{Code: 1}
						return
					}
					rep = relayReply{
						Code:   res.ReturnCode,
						Stdout: res.Stdout,
						Stderr: res.Stderr,
					}
				}()
				encoded, _ := json.Marshal(rep)
				_, _ = conn.Write(encoded)
				return false
			}()
			if stop {
				return
			}
		}
	}()

	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	extraFiles := make([]*os.File, 0, len(passFDs))
	for _, fd := range passFDs {
		dupFD, _, errno := syscall.Syscall(syscall.SYS_FCNTL, uintptr(fd), syscall.F_DUPFD_CLOEXEC, 0)
		if errno != 0 {
			for _, f := range extraFiles {
				_ = f.Close()
			}
			return SlotRunResult{}, errno
		}
		extraFiles = append(extraFiles, os.NewFile(dupFD, "hold-lock"))
	}

	cmd := exec.CommandContext(ctx, argv[0], argv[1:]...)
	cmd.Env = append(slices.Clone(baseEnv), "SLOTCTL_TEST_SOCKET="+sockName)
	cmd.Stdin = bytes.NewReader(input)
	cmd.ExtraFiles = extraFiles
	var outBuf, errBuf bytes.Buffer
	cmd.Stdout = &outBuf
	cmd.Stderr = &errBuf

	runErr := cmd.Run()
	for _, f := range extraFiles {
		_ = f.Close()
	}

	if wake, werr := net.Dial("unix", "@"+sockName); werr == nil {
		_ = wake.Close()
	}
	workerWG.Wait()

	failureMu.Lock()
	var firstFailure any
	if len(failures) > 0 {
		firstFailure = failures[0]
	}
	failureMu.Unlock()
	if firstFailure != nil {
		if e, ok := firstFailure.(error); ok && errors.Is(e, errSimulatedCrash{}) {
			panic(errSimulatedCrash{})
		}
		panic(firstFailure)
	}

	if ctx.Err() != nil {
		return SlotRunResult{}, ctx.Err()
	}
	code := 0
	if runErr != nil {
		if c, ok := exitStatusFromError(runErr); ok {
			code = c
		} else {
			return SlotRunResult{}, runErr
		}
	}
	return SlotRunResult{
		ReturnCode: code,
		Stdout:     outBuf.Bytes(),
		Stderr:     errBuf.Bytes(),
	}, nil
}

func makeCommandSlot(t *testing.T, id SlotIdentity, config string, systemctlRun func(argv []string, openFDs []int) (systemdCallResult, error), lockFD *int) (*CommandSlot, *SlotctlProcess) {
	t.Helper()
	proc := newSlotctlProcess(t, id.Slot, config, systemctlRun)
	idCopy := id
	return &CommandSlot{
		Command:  []string{slotctlBinary},
		Identity: &idCopy,
		Run:      proc.Run,
		LockFD:   lockFD,
	}, proc
}

type FakeClock struct {
	Now float64
}

func (c *FakeClock) Monotonic() float64 {
	return c.Now
}

func (c *FakeClock) Wall() float64 {
	return 1_800_000_000 + c.Now
}

type FakeSystemctl struct {
	mu                 sync.Mutex
	States             map[string][]byte
	VM                 string
	Support            []string
	Calls              [][]string
	OpenFDs            [][]int
	LastHoldFlockBusy  bool
	CheckHoldLockPath  string
	StartMode          string
	OnShow             func(unit string)
	OnStart            func()
	OnReset            func()
	ResetFails         int
	Watchdogs          map[string]bool
	EgressExit         string
	EgressActive       bool
	EgressExited       int
	EgressResult       string
	EgressStatus       string
	EgressCleanupFails bool
	EgressUnit         string
	CleanupUnit        string
}

func newFakeSystemctl(id SlotIdentity) *FakeSystemctl {
	return &FakeSystemctl{
		States:       make(map[string][]byte),
		VM:           id.VM,
		Support:      slices.Clone(id.Support),
		StartMode:    "queued",
		Watchdogs:    make(map[string]bool),
		EgressExit:   "0",
		EgressResult: "success",
		EgressStatus: "0",
		EgressUnit:   fmt.Sprintf("forgejo-ephemeral-trusted-egress@%s.service", id.Slot),
		CleanupUnit:  fmt.Sprintf("forgejo-ephemeral-trusted-egress-cleanup@%s.service", id.Slot),
	}
}

type unitStateOpts struct {
	Active  string
	Pending string
	Result  string
	Loaded  string
}

func (s *FakeSystemctl) Set(unit string, opts unitStateOpts) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.setLocked(unit, opts)
}

func (s *FakeSystemctl) setLocked(unit string, opts unitStateOpts) {
	if unit == "" {
		unit = s.VM
	}
	active := opts.Active
	if active == "" {
		active = "inactive"
	}
	res := opts.Result
	if res == "" {
		res = "success"
	}
	loaded := opts.Loaded
	if loaded == "" {
		loaded = "loaded"
	}
	s.States[unit] = []byte(fmt.Sprintf("LoadState=%s\nActiveState=%s\nJob=%s\nResult=%s\n", loaded, active, opts.Pending, res))
}

func (s *FakeSystemctl) SetDefault() {
	s.Set("", unitStateOpts{})
}

func (s *FakeSystemctl) Run(argv []string, openFDs []int) (systemdCallResult, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	s.Calls = append(s.Calls, slices.Clone(argv))
	s.OpenFDs = append(s.OpenFDs, slices.Clone(openFDs))

	if s.CheckHoldLockPath != "" {
		fd, err := syscall.Open(s.CheckHoldLockPath, syscall.O_RDONLY|syscall.O_CLOEXEC, 0)
		if err == nil {
			flockErr := syscall.Flock(fd, syscall.LOCK_EX|syscall.LOCK_NB)
			s.LastHoldFlockBusy = errors.Is(flockErr, syscall.EWOULDBLOCK) || errors.Is(flockErr, syscall.EAGAIN)
			_ = syscall.Close(fd)
		}
	}

	if argv[0] == systemdRunPath {
		var stem string
		for _, arg := range argv {
			if after, ok := strings.CutPrefix(arg, "--unit="); ok {
				stem = after
				break
			}
		}
		s.Watchdogs[stem+".timer"] = true
		s.Watchdogs[stem+".service"] = true
		return systemdCallResult{ReturnCode: 0}, nil
	}

	if len(argv) < 3 || argv[0] != systemctlPath || argv[1] != "--system" || argv[2] != "--no-pager" {
		return systemdCallResult{}, fmt.Errorf("unexpected systemctl prefix: %v", argv)
	}
	last := argv[len(argv)-1]
	if last == s.EgressUnit || last == s.CleanupUnit {
		return s.runEgressLocked(argv)
	}
	if slices.Contains(argv, "show") {
		if !slices.Contains(argv, "--all") || !slices.Contains(argv, "--property=LoadState,ActiveState,Job,Result") {
			return systemdCallResult{}, fmt.Errorf("unexpected show args: %v", argv)
		}
		unit := last
		if s.OnShow != nil {
			onShow := s.OnShow
			s.mu.Unlock()
			onShow(unit)
			s.mu.Lock()
		}
		data, ok := s.States[unit]
		if !ok {
			data = []byte("LoadState=loaded\nActiveState=inactive\nJob=\nResult=success\n")
		}
		return systemdCallResult{ReturnCode: 0, Stdout: data}, nil
	}
	if slices.Contains(argv, "reset-failed") {
		want := []string{systemctlPath, "--system", "--no-pager", "reset-failed", s.VM}
		if !slices.Equal(argv, want) {
			return systemdCallResult{}, fmt.Errorf("unexpected reset-failed args: %v", argv)
		}
		if s.OnReset != nil {
			onReset := s.OnReset
			s.mu.Unlock()
			onReset()
			s.mu.Lock()
		}
		if s.ResetFails > 0 {
			s.ResetFails--
			return systemdCallResult{ReturnCode: 1}, nil
		}
		s.setLocked("", unitStateOpts{})
		return systemdCallResult{ReturnCode: 0}, nil
	}
	if strings.HasPrefix(last, "forgejo-slot-expiry-") {
		if argv[len(argv)-2] != "stop" || slices.Contains(argv, "--no-block") {
			return systemdCallResult{}, fmt.Errorf("unexpected expiry stop args: %v", argv)
		}
		if !s.Watchdogs[last] {
			return systemdCallResult{ReturnCode: 5}, nil
		}
		delete(s.Watchdogs, last)
		return systemdCallResult{ReturnCode: 0}, nil
	}
	if !slices.Contains(argv, "--no-block") {
		return systemdCallResult{}, fmt.Errorf("expected --no-block: %v", argv)
	}
	if slices.Contains(argv, "start") {
		if argv[len(argv)-2] != "start" || last != s.VM || !slices.Contains(argv, "--job-mode=fail") {
			return systemdCallResult{}, fmt.Errorf("unexpected start args: %v", argv)
		}
		if s.OnStart != nil {
			onStart := s.OnStart
			s.mu.Unlock()
			onStart()
			s.mu.Lock()
		}
		s.setLocked("", unitStateOpts{Pending: "71"})
		if s.StartMode == "uncertain" {
			return systemdCallResult{ReturnCode: 1, Stderr: []byte(testToken)}, nil
		}
		if s.StartMode == "crash" {
			return systemdCallResult{}, errSimulatedCrash{}
		}
		return systemdCallResult{ReturnCode: 0}, nil
	}
	stopIdx := slices.Index(argv, "stop")
	if stopIdx < 0 {
		return systemdCallResult{}, fmt.Errorf("unexpected systemctl verb: %v", argv)
	}
	units := argv[stopIdx+1:]
	for _, u := range units {
		if u != s.VM && !slices.Contains(s.Support, u) {
			return systemdCallResult{}, fmt.Errorf("unexpected stop unit %s in %v", u, argv)
		}
		s.setLocked(u, unitStateOpts{Active: "deactivating", Pending: "72"})
	}
	return systemdCallResult{ReturnCode: 0}, nil
}

func (s *FakeSystemctl) runEgressLocked(argv []string) (systemdCallResult, error) {
	tail := argv[3:]
	if slices.Equal(tail, []string{"--property=Result,ExecMainStatus,ExecMainExitTimestampMonotonic", "show", s.EgressUnit}) {
		text := fmt.Sprintf("Result=%s\nExecMainStatus=%s\nExecMainExitTimestampMonotonic=%d\n", s.EgressResult, s.EgressStatus, s.EgressExited)
		return systemdCallResult{ReturnCode: 0, Stdout: []byte(text)}, nil
	}
	if slices.Equal(tail, []string{"--job-mode=fail", "start", s.CleanupUnit}) {
		s.EgressActive = false
		if s.EgressCleanupFails {
			return systemdCallResult{ReturnCode: 1}, nil
		}
		s.EgressResult = "success"
		return systemdCallResult{ReturnCode: 0}, nil
	}
	if !slices.Equal(tail, []string{"--job-mode=fail", "start", s.EgressUnit}) {
		return systemdCallResult{}, fmt.Errorf("unexpected egress args: %v", argv)
	}
	if s.EgressExit != "0" {
		s.EgressExited++
		s.EgressResult = "exit-code"
		s.EgressStatus = s.EgressExit
		return systemdCallResult{ReturnCode: 1}, nil
	}
	s.EgressActive = true
	return systemdCallResult{ReturnCode: 0}, nil
}

func (s *FakeSystemctl) Mutations(verb string) [][]string {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out [][]string
	for _, args := range s.Calls {
		if args[0] != systemctlPath || strings.HasPrefix(args[len(args)-1], "forgejo-slot-expiry-") {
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

func (s *FakeSystemctl) EgressCalls(verb string) [][]string {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out [][]string
	for _, args := range s.Calls {
		if args[len(args)-1] == s.EgressUnit && slices.Contains(args, verb) {
			out = append(out, args)
		}
	}
	return out
}

func (s *FakeSystemctl) Cleanups() [][]string {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out [][]string
	for _, args := range s.Calls {
		if args[len(args)-1] == s.CleanupUnit {
			out = append(out, args)
		}
	}
	return out
}

func (s *FakeSystemctl) WatchdogTimerCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := 0
	for u := range s.Watchdogs {
		if strings.HasSuffix(u, ".timer") {
			n++
		}
	}
	return n
}

type scriptedReply struct {
	Status  int
	Body    any // []byte, chan struct{} (hang), or JSON-marshalable value
	Headers map[string]string
}

type RecordedCall struct {
	Method  string
	Path    string
	Headers http.Header
	Payload any
}

type FakeForge struct {
	mu             sync.Mutex
	OwnerID        int64
	RunnersPath    string
	JobsPath       string
	ListPathFmt    string
	Org            map[string]any
	RepositoryPath string
	Calls          []RecordedCall
	Faults         map[string][]scriptedReply

	Identity      map[string]any
	Jobs          any // nil, []map[string]any, or arbitrary JSON value
	Runners       map[int64]map[string]any
	RunnerOrder   []int64
	NextID        int64
	PageSize      int
	NextLink      string
	ObservePost   func()
	Repository    map[string]any
	Protections   any // []map[string]any or nil
	Collaborators []map[string]any
	Permissions   map[string]string
	Teams         []map[string]any
	Members       map[int64][]map[string]any
	Users         map[string]map[string]any
	Tasks         []map[string]any
	Runs          []map[string]any
	PullRequests  map[int64]map[string]any // PR index -> live GET /pulls/{n} response
	Keys          []map[string]any
	RunnerStatus  string

	server   *http.Server
	listener net.Listener
}

type fakeForgeOpts struct {
	Scope    string
	Labels   string
	RepoName string
}

func newFakeForge(t *testing.T, opts fakeForgeOpts) *FakeForge {
	t.Helper()
	labels := opts.Labels
	if labels == "" {
		labels = testLabel
	}
	repoName := opts.RepoName
	if repoName == "" {
		repoName = testRepoName
	}
	ownerID := testOwnerID
	runnersPath := testRunnersPath
	var orgObj map[string]any
	ownerName := "manjo"
	if opts.Scope != "" {
		ownerID = testOrgID
		runnersPath = fmt.Sprintf("/api/v1/orgs/%s/actions/runners", opts.Scope)
		orgObj = map[string]any{"name": opts.Scope, "id": ownerID}
		ownerName = opts.Scope
	}
	teams := []map[string]any{}
	if opts.Scope != "" {
		teams = []map[string]any{{"id": int64(123)}}
	}

	ff := &FakeForge{
		OwnerID:        ownerID,
		RunnersPath:    runnersPath,
		JobsPath:       fmt.Sprintf("%s/jobs?labels=%s", runnersPath, labels),
		ListPathFmt:    runnersPath + "?visible=false&page=%d&limit=50",
		Org:            orgObj,
		RepositoryPath: fmt.Sprintf("/api/v1/repos/%s/%s", ownerName, repoName),
		Faults:         make(map[string][]scriptedReply),
		Identity:       map[string]any{"login": "manjo", "id": testOwnerID},
		Jobs:           nil,
		Runners:        make(map[int64]map[string]any),
		NextID:         100,
		PageSize:       50,
		Repository: map[string]any{
			"id":     testRepoID,
			"name":   repoName,
			"owner":  map[string]any{"id": ownerID, "login": ownerName},
			"mirror": false,
		},
		Protections:   []map[string]any{makeProtection("master", nil)},
		Collaborators: []map[string]any{},
		Permissions:   make(map[string]string),
		Teams:         teams,
		Members:       map[int64][]map[string]any{123: {{"id": testOwnerID, "login": "manjo"}}},
		Users:         make(map[string]map[string]any),
		Tasks:         []map[string]any{},
		Runs:          []map[string]any{},
		PullRequests:  make(map[int64]map[string]any),
		Keys:          []map[string]any{{"id": int64(3), "title": "read-only mirror", "read_only": true}},
		RunnerStatus:  "active",
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ff.listener = ln
	ff.server = &http.Server{
		Handler: http.HandlerFunc(ff.serveHTTP),
	}
	go func() {
		_ = ff.server.Serve(ln)
	}()
	t.Cleanup(func() {
		_ = ff.server.Close()
		_ = ln.Close()
	})
	return ff
}

func (ff *FakeForge) URL() string {
	return "http://" + ff.listener.Addr().String()
}

func (ff *FakeForge) ReplyOnce(method, path string, status int, body any, headers map[string]string) {
	ff.mu.Lock()
	defer ff.mu.Unlock()
	key := method + " " + path
	ff.Faults[key] = append(ff.Faults[key], scriptedReply{
		Status:  status,
		Body:    body,
		Headers: headers,
	})
}

func (ff *FakeForge) ClearFaults() {
	ff.mu.Lock()
	defer ff.mu.Unlock()
	ff.Faults = make(map[string][]scriptedReply)
}

func (ff *FakeForge) AddRunner(name string, extra map[string]any) int64 {
	ff.mu.Lock()
	defer ff.mu.Unlock()
	return ff.addRunnerLocked(name, extra)
}

func (ff *FakeForge) addRunnerLocked(name string, extra map[string]any) int64 {
	id := ff.NextID
	ff.NextID++
	row := map[string]any{
		"id":        id,
		"uuid":      uuidFor(id),
		"name":      name,
		"owner_id":  ff.OwnerID,
		"repo_id":   int64(0),
		"ephemeral": true,
	}
	for k, v := range extra {
		row[k] = v
	}
	ff.Runners[id] = row
	ff.RunnerOrder = append(ff.RunnerOrder, id)
	return id
}

func (ff *FakeForge) DeleteRunner(id int64) {
	ff.mu.Lock()
	defer ff.mu.Unlock()
	ff.deleteRunnerLocked(id)
}

func (ff *FakeForge) deleteRunnerLocked(id int64) bool {
	if _, ok := ff.Runners[id]; !ok {
		return false
	}
	delete(ff.Runners, id)
	ff.RunnerOrder = slices.DeleteFunc(ff.RunnerOrder, func(x int64) bool { return x == id })
	return true
}

func (ff *FakeForge) RunnerCount() int {
	ff.mu.Lock()
	defer ff.mu.Unlock()
	return len(ff.Runners)
}

func (ff *FakeForge) HasRunner(id int64) bool {
	ff.mu.Lock()
	defer ff.mu.Unlock()
	_, ok := ff.Runners[id]
	return ok
}

func (ff *FakeForge) Paths(method string) []string {
	ff.mu.Lock()
	defer ff.mu.Unlock()
	var out []string
	for _, c := range ff.Calls {
		if method == "" || c.Method == method {
			out = append(out, c.Path)
		}
	}
	return out
}

func (ff *FakeForge) RecordedCalls() []RecordedCall {
	ff.mu.Lock()
	defer ff.mu.Unlock()
	return slices.Clone(ff.Calls)
}

func (ff *FakeForge) serveHTTP(w http.ResponseWriter, r *http.Request) {
	bodyBytes, _ := io.ReadAll(r.Body)
	var payload any
	if len(bodyBytes) > 0 {
		_ = json.Unmarshal(bodyBytes, &payload)
	}
	fullPath := r.URL.RequestURI()

	ff.mu.Lock()
	ff.Calls = append(ff.Calls, RecordedCall{
		Method:  r.Method,
		Path:    fullPath,
		Headers: r.Header.Clone(),
		Payload: payload,
	})
	status, respBody, headers, hangCh := ff.routeLocked(r.Method, fullPath, payload)
	ff.mu.Unlock()

	if hangCh != nil {
		select {
		case <-hangCh:
		case <-time.After(5 * time.Second):
		}
		if hj, ok := w.(http.Hijacker); ok {
			if conn, _, err := hj.Hijack(); err == nil {
				_ = conn.Close()
				return
			}
		}
		return
	}

	var data []byte
	if status != 204 {
		if raw, ok := respBody.([]byte); ok {
			data = raw
		} else {
			data, _ = json.Marshal(respBody)
		}
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Content-Length", strconv.Itoa(len(data)))
	for k, v := range headers {
		w.Header().Set(k, v)
	}
	w.WriteHeader(status)
	if len(data) > 0 {
		_, _ = w.Write(data)
	}
}

var teamMembersPathRe = regexp.MustCompile(`^/api/v1/teams/(\d+)/members$`)

func (ff *FakeForge) routeLocked(method, fullPath string, payload any) (int, any, map[string]string, chan struct{}) {
	key := method + " " + fullPath
	if q := ff.Faults[key]; len(q) > 0 {
		rep := q[0]
		ff.Faults[key] = q[1:]
		if ch, ok := rep.Body.(chan struct{}); ok {
			return rep.Status, nil, rep.Headers, ch
		}
		return rep.Status, rep.Body, rep.Headers, nil
	}

	if method == "GET" && fullPath == testUserPath {
		return 200, ff.Identity, nil, nil
	}
	if ff.Org != nil && method == "GET" && fullPath == fmt.Sprintf("/api/v1/orgs/%s", ff.Org["name"]) {
		return 200, ff.Org, nil, nil
	}
	if method == "GET" && fullPath == ff.JobsPath {
		return 200, ff.Jobs, nil, nil
	}
	if method == "GET" && strings.HasPrefix(fullPath, ff.RunnersPath+"?") {
		u, _ := url.Parse(fullPath)
		q := u.Query()
		if q.Get("visible") != "false" || q.Get("limit") != "50" {
			return 400, map[string]any{"error": "unexpected runner inventory query"}, nil, nil
		}
		page, _ := strconv.Atoi(q.Get("page"))
		start := (page - 1) * ff.PageSize
		end := page * ff.PageSize
		headers := map[string]string{"X-Total-Count": strconv.Itoa(len(ff.RunnerOrder))}
		if end < len(ff.RunnerOrder) {
			link := ff.NextLink
			if link == "" {
				link = ff.URL() + fmt.Sprintf(ff.ListPathFmt, page+1)
			}
			headers["Link"] = fmt.Sprintf(`<%s>; rel="next"`, link)
		}
		var batch []map[string]any
		if start < len(ff.RunnerOrder) {
			sliceEnd := min(end, len(ff.RunnerOrder))
			batch = make([]map[string]any, 0, sliceEnd-start)
			for _, id := range ff.RunnerOrder[start:sliceEnd] {
				batch = append(batch, ff.Runners[id])
			}
		} else {
			batch = []map[string]any{}
		}
		return 200, batch, headers, nil
	}
	if method == "POST" && fullPath == ff.RunnersPath {
		if ff.ObservePost != nil {
			cb := ff.ObservePost
			ff.mu.Unlock()
			cb()
			ff.mu.Lock()
		}
		pMap, ok := payload.(map[string]any)
		if !ok || len(pMap) != 2 {
			return 400, map[string]any{"error": "unexpected registration payload"}, nil, nil
		}
		eph, okEph := pMap["ephemeral"].(bool)
		name, okName := pMap["name"].(string)
		if !okEph || !eph || !okName {
			return 400, map[string]any{"error": "unexpected registration payload"}, nil, nil
		}
		runnerID := ff.addRunnerLocked(name, nil)
		return 201, map[string]any{"id": runnerID, "uuid": uuidFor(runnerID), "token": testToken}, nil, nil
	}
	if method == "GET" && strings.HasPrefix(fullPath, ff.RunnersPath+"/") {
		tail := strings.TrimPrefix(fullPath, ff.RunnersPath+"/")
		if id, err := strconv.ParseInt(tail, 10, 64); err == nil && !strings.Contains(tail, "/") {
			row, ok := ff.Runners[id]
			if !ok {
				return 404, map[string]any{"error": "runner not found"}, nil, nil
			}
			merged := map[string]any{"status": ff.RunnerStatus}
			for k, v := range row {
				merged[k] = v
			}
			return 200, merged, nil, nil
		}
	}
	if method == "DELETE" && strings.HasPrefix(fullPath, ff.RunnersPath+"/") {
		tail := strings.TrimPrefix(fullPath, ff.RunnersPath+"/")
		id, _ := strconv.ParseInt(tail, 10, 64)
		if ff.deleteRunnerLocked(id) {
			return 204, nil, nil, nil
		}
		return 404, nil, nil, nil
	}
	if method == "GET" && fullPath == ff.RepositoryPath {
		return 200, ff.Repository, nil, nil
	}
	if method == "GET" && strings.HasPrefix(fullPath, ff.RepositoryPath+"/actions/tasks?") {
		u, _ := url.Parse(fullPath)
		q := u.Query()
		if q.Get("limit") != "50" || q.Get("status") != "running" {
			return 400, map[string]any{"error": "unexpected task query"}, nil, nil
		}
		page, _ := strconv.Atoi(q.Get("page"))
		var running []map[string]any
		for _, row := range ff.Tasks {
			if row["status"] == "running" {
				running = append(running, row)
			}
		}
		slices.SortFunc(running, func(a, b map[string]any) int {
			idA := toInt64(a["id"])
			idB := toInt64(b["id"])
			if idA > idB {
				return -1
			}
			if idA < idB {
				return 1
			}
			return 0
		})
		start := (page - 1) * 50
		end := min(page*50, len(running))
		var slice []map[string]any
		if start < len(running) {
			slice = running[start:end]
		} else {
			slice = []map[string]any{}
		}
		return 200, map[string]any{"total_count": len(running), "workflow_runs": slice}, nil, nil
	}
	if method == "GET" && strings.HasPrefix(fullPath, ff.RepositoryPath+"/keys?") {
		u, _ := url.Parse(fullPath)
		q := u.Query()
		if q.Get("limit") != "50" {
			return 400, map[string]any{"error": "unexpected key query"}, nil, nil
		}
		page, _ := strconv.Atoi(q.Get("page"))
		start := (page - 1) * 50
		end := min(page*50, len(ff.Keys))
		var slice []map[string]any
		if start < len(ff.Keys) {
			slice = ff.Keys[start:end]
		} else {
			slice = []map[string]any{}
		}
		return 200, slice, map[string]string{"X-Total-Count": strconv.Itoa(len(ff.Keys))}, nil
	}
	if method == "GET" && fullPath == ff.RepositoryPath+"/branch_protections" {
		return 200, ff.Protections, nil, nil
	}
	if method == "GET" && fullPath == ff.RepositoryPath+"/teams" {
		return 200, ff.Teams, nil, nil
	}
	if method == "GET" {
		u, _ := url.Parse(fullPath)
		var rows []map[string]any
		hasRows := false
		if u.Path == ff.RepositoryPath+"/collaborators" {
			rows = ff.Collaborators
			hasRows = true
		} else if m := teamMembersPathRe.FindStringSubmatch(u.Path); m != nil {
			tid, _ := strconv.ParseInt(m[1], 10, 64)
			rows = ff.Members[tid]
			hasRows = true
		} else if strings.HasPrefix(u.Path, ff.RepositoryPath+"/collaborators/") && strings.HasSuffix(u.Path, "/permission") {
			parts := strings.Split(u.Path, "/")
			login := parts[len(parts)-2]
			for _, col := range ff.Collaborators {
				if strings.ToLower(col["login"].(string)) == login {
					return 200, map[string]any{"permission": ff.Permissions[login], "user": col}, nil, nil
				}
			}
		}
		if hasRows {
			page, _ := strconv.Atoi(u.Query().Get("page"))
			start := (page - 1) * ff.PageSize
			end := min(page*ff.PageSize, len(rows))
			var slice []map[string]any
			if start < len(rows) {
				slice = rows[start:end]
			} else {
				slice = []map[string]any{}
			}
			return 200, slice, map[string]string{"X-Total-Count": strconv.Itoa(len(rows))}, nil
		}
	}
	if method == "GET" && strings.HasPrefix(fullPath, "/api/v1/users/") {
		uName := strings.TrimPrefix(fullPath, "/api/v1/users/")
		if uObj, ok := ff.Users[uName]; ok {
			return 200, uObj, nil, nil
		}
	}
	if method == "GET" && strings.HasPrefix(fullPath, ff.RepositoryPath+"/actions/runs/") {
		// Single run by database id (GetActionRun); the run listing above answers run_number queries.
		idPart := strings.TrimPrefix(fullPath, ff.RepositoryPath+"/actions/runs/")
		wantID, err := strconv.ParseInt(idPart, 10, 64)
		if err != nil || wantID <= 0 {
			return 400, map[string]any{"error": "unexpected run id"}, nil, nil
		}
		for _, row := range ff.Runs {
			if toInt64(row["id"]) == wantID {
				return 200, row, nil, nil
			}
		}
		return 404, map[string]any{"error": "not found"}, nil, nil
	}
	if method == "GET" && strings.HasPrefix(fullPath, ff.RepositoryPath+"/actions/runs?") {
		u, _ := url.Parse(fullPath)
		q := u.Query()
		if q.Get("limit") != "50" || q.Has("status") {
			return 400, map[string]any{"error": "unexpected run query"}, nil, nil
		}
		wantNum, _ := strconv.ParseInt(q.Get("run_number"), 10, 64)
		var matched []map[string]any
		for _, row := range ff.Runs {
			if toInt64(row["index_in_repo"]) == wantNum {
				matched = append(matched, row)
			}
		}
		if matched == nil {
			matched = []map[string]any{}
		}
		return 200, map[string]any{"total_count": len(matched), "workflow_runs": matched}, nil, nil
	}

	if method == "GET" && strings.HasPrefix(fullPath, ff.RepositoryPath+"/pulls/") {
		idxPart := strings.TrimPrefix(fullPath, ff.RepositoryPath+"/pulls/")
		wantIdx, err := strconv.ParseInt(idxPart, 10, 64)
		if err != nil || wantIdx <= 0 {
			return 400, map[string]any{"error": "unexpected pull request index"}, nil, nil
		}
		if pr, ok := ff.PullRequests[wantIdx]; ok {
			return 200, pr, nil, nil
		}
		return 404, map[string]any{"error": "not found"}, nil, nil
	}

	return 404, map[string]any{"error": "unexpected request"}, nil, nil
}

func toInt64(v any) int64 {
	switch x := v.(type) {
	case int64:
		return x
	case int:
		return int64(x)
	case float64:
		return int64(x)
	default:
		return 0
	}
}

func mergeMap(base map[string]any, overrides map[string]any) map[string]any {
	out := make(map[string]any, len(base)+len(overrides))
	for k, v := range base {
		out[k] = v
	}
	for k, v := range overrides {
		out[k] = v
	}
	return out
}

func pilotPoolMap(overrides map[string]any) map[string]any {
	base := map[string]any{
		"forge":    "ugalabugala",
		"host":     "forge.ugalabugala.org",
		"login":    "manjo",
		"scope":    map[string]any{"user": "manjo"},
		"labels":   []any{testLabel},
		"dispatch": []any{testRepoID},
		"maxSlots": int64(2),
		"trust": map[string]any{
			"repos": map[string]any{
				strconv.FormatInt(testRepoID, 10): map[string]any{
					"owner":        "manjo",
					"name":         testRepoName,
					"schedules":    false,
					"pullRequests": false,
				},
			},
			"users": []any{"manjo"},
		},
	}
	return mergeMap(base, overrides)
}

func schedulePoolMap(overrides map[string]any) map[string]any {
	base := pilotPoolMap(map[string]any{
		"trust": map[string]any{
			"repos": map[string]any{
				strconv.FormatInt(testRepoID, 10): map[string]any{
					"owner":        "manjo",
					"name":         testRepoName,
					"schedules":    true,
					"pullRequests": false,
				},
			},
			"users": []any{"manjo"},
		},
	})
	return mergeMap(base, overrides)
}

func orgPoolMap(overrides map[string]any) map[string]any {
	base := pilotPoolMap(map[string]any{
		"forge":    "noosphere",
		"host":     "forge.noosphere.uk",
		"scope":    map[string]any{"org": testOrg},
		"dispatch": "owner",
		"trust": map[string]any{
			"repos": map[string]any{
				strconv.FormatInt(testRepoID, 10): map[string]any{
					"owner":        testOrg,
					"name":         "inanna",
					"schedules":    false,
					"pullRequests": false,
				},
			},
			"users": []any{"manjo"},
		},
	})
	return mergeMap(base, overrides)
}

// prPoolMap is the pilot pool with the owner-PR trust opt-in enabled (pullRequests=true).
func prPoolMap(overrides map[string]any) map[string]any {
	base := pilotPoolMap(map[string]any{
		"trust": map[string]any{
			"repos": map[string]any{
				strconv.FormatInt(testRepoID, 10): map[string]any{
					"owner":        "manjo",
					"name":         testRepoName,
					"schedules":    false,
					"pullRequests": true,
				},
			},
			"users": []any{"manjo"},
		},
	})
	return mergeMap(base, overrides)
}

func mustPool(t *testing.T, name string, m map[string]any) *Pool {
	t.Helper()
	raw, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	decoded, err := decodeStrictJSON(raw)
	if err != nil {
		t.Fatal(err)
	}
	p, err := newPoolFromMap(name, decoded.(map[string]any))
	if err != nil {
		t.Fatalf("newPoolFromMap(%s): %v", name, err)
	}
	return p
}

func makeProtection(branch string, overrides map[string]any) map[string]any {
	base := map[string]any{
		"branch_name":                branch,
		"rule_name":                  branch,
		"enable_push":                true,
		"enable_push_whitelist":      true,
		"push_whitelist_usernames":   []string{"manjo"},
		"push_whitelist_teams":       []string{},
		"push_whitelist_deploy_keys": false,
		"enable_merge_whitelist":     true,
		"merge_whitelist_usernames":  []string{"manjo"},
		"merge_whitelist_teams":      []string{},
		"protected_file_patterns":    "",
		"unprotected_file_patterns":  "",
		"apply_to_admins":            false,
	}
	return mergeMap(base, overrides)
}

func makeJob(jobID int64, handle string, overrides map[string]any) map[string]any {
	if jobID == 0 {
		jobID = 1
	}
	if handle == "" {
		handle = "opaque/attempt-1"
	}
	base := map[string]any{
		"id":       jobID,
		"handle":   handle,
		"owner_id": testOwnerID,
		"repo_id":  testRepoID,
		"status":   "waiting",
		"runs_on":  []string{"nix-eph"},
		"attempt":  int64(1),
		"task_id":  int64(0),
	}
	return mergeMap(base, overrides)
}

func makeTask(taskID, runNumber int64, overrides map[string]any) map[string]any {
	if taskID == 0 {
		taskID = 71
	}
	if runNumber == 0 {
		runNumber = 7
	}
	base := map[string]any{
		"id":          taskID,
		"run_number":  runNumber,
		"head_sha":    "c0ffee",
		"workflow_id": "ci.yml",
		"status":      "running",
	}
	return mergeMap(base, overrides)
}

func makeRun(index int64, overrides map[string]any) map[string]any {
	if index == 0 {
		index = 7
	}
	base := map[string]any{
		"id":            500 + index,
		"index_in_repo": index,
		"title":         testToken, // Job-controlled text must never reach the logs.
		"repository": map[string]any{
			"id":             testRepoID,
			"name":           testRepoName,
			"default_branch": "master",
			"owner":          map[string]any{"id": testOwnerID, "login": "manjo"},
		},
		"trigger_user":         map[string]any{"id": testOwnerID, "login": "manjo"},
		"is_fork_pull_request": false,
		"need_approval":        false,
		"approved_by":          int64(0),
		"event":                "push",
		"trigger_event":        "push",
		"ScheduleID":           int64(0),
		"prettyref":            "master",
		"commit_sha":           "c0ffee",
		"workflow_id":          "ci.yml",
		"status":               "running",
	}
	run := mergeMap(base, overrides)
	if _, set := overrides["event_payload"]; !set {
		// Forgejo's push and dispatch payloads carry the full ref; prettyref is its short name.
		ref, _ := run["prettyref"].(string)
		payload, _ := json.Marshal(map[string]any{"ref": "refs/heads/" + ref})
		run["event_payload"] = string(payload)
	}
	return run
}

// prSpec shapes a pull_request run's server-set fields and event_payload for the owner-PR tests.
// Zero values fall back to a manjo AGit PR (flow 1) on the default branch whose head matches the run.
type prSpec struct {
	number       int64
	flow         int64
	action       string
	posterID     int64
	posterLogin  string
	triggerID    int64
	triggerLogin string
	senderID     int64
	senderLogin  string // "" => triggerLogin (sender is the doer)
	headRepoID   int64
	baseRepoID   int64
	baseRef      string
	headSHA      string
	headRef      string // "" => derive from flow
	headLabel    string // "" => derive (flow 1 empty, flow 0 = headRef)
	isFork       *bool  // nil => derive flow==1
	needApproval bool
	approvedBy   int64
}

func defaultPRSpec() prSpec {
	return prSpec{
		number: 5, flow: 1, action: "opened",
		posterID: testOwnerID, posterLogin: "manjo",
		triggerID: testOwnerID, triggerLogin: "manjo", senderID: testOwnerID,
		headRepoID: testRepoID, baseRepoID: testRepoID, baseRef: "master", headSHA: "c0ffee",
	}
}

func (s prSpec) withDefaults() prSpec {
	if s.number == 0 {
		s.number = 5
	}
	if s.action == "" {
		s.action = "opened"
	}
	if s.posterLogin == "" {
		s.posterLogin = "manjo"
	}
	if s.triggerLogin == "" {
		s.triggerLogin = "manjo"
	}
	if s.posterID == 0 {
		s.posterID = testOwnerID
	}
	if s.triggerID == 0 {
		s.triggerID = testOwnerID
	}
	if s.senderID == 0 {
		s.senderID = testOwnerID
	}
	if s.senderLogin == "" {
		s.senderLogin = s.triggerLogin
	}
	if s.baseRef == "" {
		s.baseRef = "master"
	}
	if s.headSHA == "" {
		s.headSHA = "c0ffee"
	}
	if s.headRepoID == 0 {
		s.headRepoID = testRepoID
	}
	if s.baseRepoID == 0 {
		s.baseRepoID = testRepoID
	}
	if s.headRef == "" {
		if s.flow == 1 {
			s.headRef = fmt.Sprintf("refs/pull/%d/head", s.number)
		} else {
			s.headRef = "manjo/topic"
		}
	}
	if s.headLabel == "" && s.flow == 0 {
		s.headLabel = s.headRef
	}
	if s.isFork == nil {
		fork := s.flow == 1
		s.isFork = &fork
	}
	return s
}

func (s prSpec) payload() map[string]any {
	s = s.withDefaults()
	return map[string]any{
		"action": s.action,
		"number": s.number,
		"pull_request": map[string]any{
			"number": s.number,
			"user":   map[string]any{"id": s.posterID, "login": s.posterLogin},
			"flow":   s.flow,
			"head": map[string]any{
				"repo_id": s.headRepoID, "repo": map[string]any{"id": s.headRepoID},
				"ref": s.headRef, "label": s.headLabel, "sha": s.headSHA,
			},
			"base": map[string]any{
				"repo_id": s.baseRepoID, "repo": map[string]any{"id": s.baseRepoID},
				"ref": s.baseRef, "sha": "base000",
			},
		},
		"repository": map[string]any{"id": testRepoID},
		"sender":     map[string]any{"id": s.senderID, "login": s.senderLogin},
	}
}

// makePRRun builds a pull_request run (default: manjo AGit PR) with a server-shaped event_payload.
// runOverrides may replace any run field, including event_payload for malformed-payload cases.
func makePRRun(spec prSpec, runOverrides map[string]any) map[string]any {
	s := spec.withDefaults()
	payload, _ := json.Marshal(s.payload())
	base := map[string]any{
		"event":                "pull_request",
		"trigger_event":        "pull_request",
		"is_fork_pull_request": *s.isFork,
		"need_approval":        s.needApproval,
		"approved_by":          s.approvedBy,
		"prettyref":            fmt.Sprintf("#%d", s.number),
		"commit_sha":           s.headSHA,
		"trigger_user":         map[string]any{"id": s.triggerID, "login": s.triggerLogin},
		"event_payload":        string(payload),
	}
	return makeRun(0, mergeMap(base, runOverrides))
}

// makePRLive builds the live GET /pulls/{n} response matching a spec (state default "open").
func makePRLive(spec prSpec, state string) map[string]any {
	s := spec.withDefaults()
	if state == "" {
		state = "open"
	}
	return map[string]any{
		"number": s.number,
		"state":  state,
		"user":   map[string]any{"id": s.posterID, "login": s.posterLogin},
		"flow":   s.flow,
		"head":   map[string]any{"repo_id": s.headRepoID, "sha": s.headSHA, "ref": s.headRef},
		"base":   map[string]any{"repo_id": s.baseRepoID, "ref": s.baseRef},
	}
}

func makeTestQueue(t *testing.T, pool *Pool, forge *FakeForge, slot *CommandSlot, stateDirs map[string]string, claimRoot string, clock *FakeClock, patFile string, trust *Trust, vmDeadline int64, trustedEgress bool) *Queue {
	t.Helper()
	if vmDeadline == 0 {
		vmDeadline = stdDeadline
	}
	id := slot.identity()
	st, err := loadStore(stateDirs[id.Slot], pool.StateFile, id.Slot)
	if err != nil {
		t.Fatalf("loadStore: %v", err)
	}
	q, err := newQueue(
		&Forgejo{
			Pool:     pool,
			PatFile:  patFile,
			SlotName: id.Slot,
			BaseURL:  forge.URL(),
		},
		slot,
		st,
		newClaims(claimRoot, stateDirs, pool, id.Slot),
		QueueOptions{
			Monotonic:      clock.Monotonic,
			Wall:           clock.Wall,
			VMDeadline:     vmDeadline,
			UntrustedLimit: testUntrustedLimit,
			Trust:          trust,
			TrustedEgress:  trustedEgress,
		},
	)
	if err != nil {
		t.Fatalf("newQueue: %v", err)
	}
	return q
}

func fileExists(path string) bool {
	_, err := os.Lstat(path)
	return err == nil
}

func isRegularFile(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.Mode().IsRegular()
}

func isSymlink(path string) bool {
	info, err := os.Lstat(path)
	return err == nil && (info.Mode()&os.ModeSymlink) != 0
}

func readText(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("ReadFile(%s): %v", path, err)
	}
	return string(b)
}

func checkNoLeakedSecrets(t *testing.T, logs string, system *FakeSystemctl, slotctls []*SlotctlProcess, stateDir string, secrets []string) {
	t.Helper()
	var sb strings.Builder
	sb.WriteString(logs)
	if system != nil {
		system.mu.Lock()
		sb.WriteString(fmt.Sprintf("%v", system.Calls))
		system.mu.Unlock()
	}
	for _, sc := range slotctls {
		if sc != nil {
			sc.mu.Lock()
			sb.WriteString(fmt.Sprintf("%v", sc.Calls))
			sc.mu.Unlock()
		}
	}
	if entries, err := os.ReadDir(stateDir); err == nil {
		for _, e := range entries {
			if strings.HasPrefix(e.Name(), "state.json") || strings.HasPrefix(e.Name(), "pool-") {
				if data, rerr := os.ReadFile(filepath.Join(stateDir, e.Name())); rerr == nil {
					sb.Write(data)
				}
			}
		}
	}
	surface := sb.String()
	for _, secret := range secrets {
		if strings.Contains(surface, secret) {
			t.Errorf("secret leaked into logs, argv or state surface")
		}
	}
}

func assertFiniteNumberNotNaN(v float64) bool {
	return !math.IsNaN(v) && !math.IsInf(v, 0)
}
