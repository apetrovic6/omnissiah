package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	maxRefusalCodeLen = 64
	sshStdoutLimit    = 16 * 1024
	sshStderrLimit    = 4 * 1024
	localStdoutLimit  = maxResponse + 64
	localStderrLimit  = 64 * 1024
)

var (
	// observe: seven systemctl calls of at most 10 s each. scrub and withdraw may wait up to 70 s for the
	// trusted egress cleanup unit.
	slotctlTimeouts = map[string]int{
		"observe":  80,
		"scrub":    90,
		"withdraw": 90,
	}

	// The systemctl action behind each verb, for the "systemctl-failed" message.
	slotctlActions = map[string]string{
		"observe":      "show",
		"start":        "start",
		"stop":         "stop",
		"reset-failed": "reset-failed",
		"stop-support": "stop",
		"scrub":        "show",
		"deliver":      "show",
		"egress":       "start",
	}

	slotctlRefusals = map[string]string{
		"watchdog-arm-failed":     "could not arm the slot watchdog; no VM start was submitted",
		"vm-not-stopped":          "VM state changed during reconciliation; waiting before slot cleanup",
		"vm-not-running":          "slot is not running; not delivering CI credentials",
		"no-trust-share":          "this slot does not deliver CI credentials; its trust share is off on the slot host",
		"scrub-failed":            "cannot scrub exact slot images or credentials; check slot paths for unexpected files",
		"withdraw-failed":         "cannot remove delivered CI credentials; check the trust directory",
		"trust-dir-missing":       "trust directory is missing; refusing to deliver CI credentials",
		"trust-dir-unsafe":        "trust directory has unexpected ownership or mode; refusing to deliver",
		"deliver-failed":          "cannot deliver CI credentials; check the trust directory",
		"trust-dir-create-failed": "cannot create the empty trust directory; check the credential parent",
		"stage-failed":            "cannot stage runner credentials; check ownership and permissions of the credential parent",
		"slot-user-missing":       "slot user or group is missing; check the slot host configuration",
		"slot-busy":               "another slotctl verb holds the slot lock",
		"slot-lock":               "cannot safely lock the slot",
		"disk-space-check":        "cannot check free space for slot images; refusing to start",
		"disk-space-low":          "insufficient free space for slot images; refusing to start",
		"run-mismatch":            "slot run changed; refusing mutation",
		"run-exists":              "a slot run is already staged; refusing to replace it",
		"run-marker":              "cannot read or update the slot run marker",
		"remote-launch":           "cannot launch the sandboxed slotctl verb",
		"no-trusted-egress":       "this slot host has no trusted egress source; check egress.trusted on both ends",
		"egress-not-delivered":    "CI credentials are not in the trust share; not using the trusted egress source",
		"egress-address-conflict": "another host answers ARP for the trusted egress address; the slot host won't take it",
		"egress-address-missing":  "the trusted egress address is not on the slot host's uplink (dropped on a conflict?)",
		"egress-failed":           "cannot start trusted egress; check the slot host's egress unit",
		"egress-cleanup-failed":   "trusted egress left a NAT rule or flow the cleanup could not remove; refusing slot reuse",
	}

	// Refusals that hold for the rest of a run: retrying would only probe the address again.
	egressRefusalCodes = map[string]bool{
		"egress-address-conflict": true,
		"egress-address-missing":  true,
	}

	// These gates run before VM start submission. A generic systemctl
	// failure, by contrast, can mean the reply to a queued start was lost.
	startRefusalCodes = map[string]bool{
		"slot-busy":           true,
		"slot-lock":           true,
		"slot-user-missing":   true,
		"run-marker":          true,
		"run-mismatch":        true,
		"disk-space-check":    true,
		"disk-space-low":      true,
		"remote-launch":       true,
		"watchdog-arm-failed": true,
	}
)

type SupportStatus struct {
	Unit string
	Idle bool
}

// Snapshot holds what slotctl observe saw, in order: the VM, each support unit, then the VM again.
type Snapshot struct {
	VMIdle      bool
	VMResult    string
	Support     []SupportStatus
	AgainIdle   bool
	AgainResult string
	Run         *string
	Paused      bool
}

func (s Snapshot) Residual() []string {
	var out []string
	for _, entry := range s.Support {
		if !entry.Idle {
			out = append(out, entry.Unit)
		}
	}
	return out
}

type SlotRunResult struct {
	ReturnCode int
	Stdout     []byte
	Stderr     []byte
}

type SlotRunner func(argv []string, input []byte, passFDs []int, timeout time.Duration) (SlotRunResult, error)

func exitStatusFromError(err error) (int, bool) {
	var exitErr *exec.ExitError
	if !errors.As(err, &exitErr) {
		return 0, false
	}
	if ws, ok := exitErr.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		return -int(ws.Signal()), true
	}
	return exitErr.ExitCode(), true
}

func defaultLocalRun(argv []string, input []byte, passFDs []int, timeout time.Duration) (SlotRunResult, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	// Duplicate each passed FD with CLOEXEC so os.File's close/finalizer owns only
	// the temporary duplicate and never closes our state.lock descriptor.
	// Entry 0 in ExtraFiles becomes FD 3 in the child with FD_CLOEXEC cleared.
	extraFiles := make([]*os.File, 0, len(passFDs))
	defer func() {
		for _, f := range extraFiles {
			_ = f.Close()
		}
	}()
	for _, fd := range passFDs {
		dupFD, _, errno := syscall.Syscall(syscall.SYS_FCNTL, uintptr(fd), syscall.F_DUPFD_CLOEXEC, 0)
		if errno != 0 {
			return SlotRunResult{}, errno
		}
		extraFiles = append(extraFiles, os.NewFile(dupFD, "hold-lock"))
	}

	cmd := exec.CommandContext(ctx, argv[0], argv[1:]...)
	cmd.Stdin = bytes.NewReader(input)
	cmd.ExtraFiles = extraFiles
	// Give stdout/stderr copy goroutines 3s to finish after slotctl exits so brief host
	// scheduling stalls under CI memory pressure never trip ErrWaitDelay on a completed verb,
	// while still bounding cleanup if a killed grandchild kept a pipe open.
	cmd.WaitDelay = 3 * time.Second

	var outBuf, errBuf limitedBuffer
	outBuf.limit = localStdoutLimit
	errBuf.limit = localStderrLimit
	cmd.Stdout = &outBuf
	cmd.Stderr = &errBuf

	err := cmd.Run()
	if ctx.Err() != nil {
		return SlotRunResult{}, ctx.Err()
	}
	if err != nil {
		if code, ok := exitStatusFromError(err); ok {
			return SlotRunResult{
				ReturnCode: code,
				Stdout:     outBuf.Bytes(),
				Stderr:     errBuf.Bytes(),
			}, nil
		}
		return SlotRunResult{}, err
	}
	return SlotRunResult{
		ReturnCode: 0,
		Stdout:     outBuf.Bytes(),
		Stderr:     errBuf.Bytes(),
	}, nil
}

type limitedBuffer struct {
	buf   bytes.Buffer
	limit int
}

func (b *limitedBuffer) Write(p []byte) (int, error) {
	origLen := len(p)
	rem := b.limit - b.buf.Len()
	if rem > 0 {
		if len(p) > rem {
			p = p[:rem]
		}
		_, _ = b.buf.Write(p)
	}
	return origLen, nil
}

func (b *limitedBuffer) Bytes() []byte {
	return b.buf.Bytes()
}

var errSSHTimeout = errors.New("ssh command timed out")

// runSSH pumps all three pipes with one deadline and kills the SSH client on overflow or timeout.
func runSSH(argv []string, input []byte, _ []int, timeout time.Duration) (SlotRunResult, error) {
	deadline := time.Now().Add(timeout)
	cmd := exec.Command(argv[0], argv[1:]...)
	stdinPipe, err := cmd.StdinPipe()
	if err != nil {
		return SlotRunResult{}, err
	}
	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdinPipe.Close()
		return SlotRunResult{}, err
	}
	stderrPipe, err := cmd.StderrPipe()
	if err != nil {
		_ = stdinPipe.Close()
		_ = stdoutPipe.Close()
		return SlotRunResult{}, err
	}

	if err := cmd.Start(); err != nil {
		return SlotRunResult{}, err
	}

	var (
		outBytes []byte
		errBytes []byte
		overflow = make(chan struct{}, 2)
		readers  sync.WaitGroup
	)

	// Stdin pump: ignore broken pipe if the child exits early.
	go func() {
		if len(input) > 0 {
			_, _ = stdinPipe.Write(input)
		}
		_ = stdinPipe.Close()
	}()

	readers.Add(2)
	go func() {
		defer readers.Done()
		data, _ := io.ReadAll(io.LimitReader(stdoutPipe, sshStdoutLimit+1))
		outBytes = data
		if len(data) > sshStdoutLimit {
			select {
			case overflow <- struct{}{}:
			default:
			}
		}
	}()
	go func() {
		defer readers.Done()
		data, _ := io.ReadAll(io.LimitReader(stderrPipe, sshStderrLimit+1))
		errBytes = data
		if len(data) > sshStderrLimit {
			select {
			case overflow <- struct{}{}:
			default:
			}
		}
	}()

	readersDone := make(chan struct{})
	go func() {
		readers.Wait()
		close(readersDone)
	}()

	timer := time.NewTimer(time.Until(deadline))
	defer timer.Stop()

	abortChild := func() {
		_ = cmd.Process.Kill()
		_ = stdinPipe.Close()
		_ = stdoutPipe.Close()
		_ = stderrPipe.Close()
		<-readersDone
		_ = cmd.Wait()
	}

	select {
	case <-overflow:
		abortChild()
		return SlotRunResult{}, newSlotError("SSH slotctl output exceeded its limit; refusing slot reuse")
	case <-timer.C:
		abortChild()
		return SlotRunResult{}, errSSHTimeout
	case <-readersDone:
	}

	if len(outBytes) > sshStdoutLimit || len(errBytes) > sshStderrLimit {
		abortChild()
		return SlotRunResult{}, newSlotError("SSH slotctl output exceeded its limit; refusing slot reuse")
	}

	waitCh := make(chan error, 1)
	go func() {
		waitCh <- cmd.Wait()
	}()

	rem := time.Until(deadline)
	if rem <= 0 {
		_ = cmd.Process.Kill()
		<-waitCh
		return SlotRunResult{}, errSSHTimeout
	}
	waitTimer := time.NewTimer(rem)
	defer waitTimer.Stop()

	select {
	case waitErr := <-waitCh:
		if waitErr != nil {
			if code, ok := exitStatusFromError(waitErr); ok {
				return SlotRunResult{
					ReturnCode: code,
					Stdout:     outBytes,
					Stderr:     errBytes,
				}, nil
			}
			return SlotRunResult{}, waitErr
		}
		return SlotRunResult{
			ReturnCode: 0,
			Stdout:     outBytes,
			Stderr:     errBytes,
		}, nil
	case <-waitTimer.C:
		_ = cmd.Process.Kill()
		<-waitCh
		return SlotRunResult{}, errSSHTimeout
	}
}

func isShlexSafeByte(c byte) bool {
	return ('a' <= c && c <= 'z') ||
		('A' <= c && c <= 'Z') ||
		('0' <= c && c <= '9') ||
		strings.IndexByte("_@%+=:,./-", c) >= 0
}

// shlexQuote matches Python's shlex.quote for command tokens sent over SSH.
func shlexQuote(s string) string {
	if s == "" {
		return "''"
	}
	safe := true
	for i := 0; i < len(s); i++ {
		if !isShlexSafeByte(s[i]) {
			safe = false
			break
		}
	}
	if safe {
		return s
	}
	return "'" + strings.ReplaceAll(s, "'", `'"'"'`) + "'"
}

func shlexJoin(tokens []string) string {
	quoted := make([]string, len(tokens))
	for i, tok := range tokens {
		quoted[i] = shlexQuote(tok)
	}
	return strings.Join(quoted, " ")
}

// CommandSlot wraps the slot host side. Every slot side effect goes through forgejo-slotctl, one verb per call.
//
// Secrets go to slotctl on stdin, never in argv. Unexpected answers refuse slot reuse. Only fixed refusal
// codes are mapped to log messages; slotctl's text is never logged. SSH pipes are bounded by runSSH.
type CommandSlot struct {
	Command  []string
	Identity *SlotIdentity
	Run      SlotRunner
	LockFD   *int
	Remote   bool
	// HoldFDArg overrides the child FD number written after --hold-fd in unit tests
	// that inspect argv with a fake runner; defaults to 3 (ExtraFiles[0]).
	HoldFDArg int
}

func (c *CommandSlot) identity() SlotIdentity {
	if c.Identity != nil {
		return *c.Identity
	}
	return currentSlot
}

func (c *CommandSlot) runner() SlotRunner {
	if c.Run != nil {
		return c.Run
	}
	if c.Remote {
		return runSSH
	}
	return defaultLocalRun
}

func (c *CommandSlot) call(verb string, args []string, payload any) ([]byte, error) {
	id := c.identity()
	var hold []string
	var passFDs []int
	if c.LockFD != nil && !c.Remote {
		childFD := 3
		if c.HoldFDArg > 0 {
			childFD = c.HoldFDArg
		}
		hold = []string{"--hold-fd", fmt.Sprintf("%d", childFD)}
		passFDs = []int{*c.LockFD}
	}

	command := make([]string, 0, 3+len(hold)+len(args))
	command = append(command, "--slot", id.Slot)
	command = append(command, hold...)
	command = append(command, verb)
	command = append(command, args...)

	var fullArgv []string
	if c.Remote {
		fullArgv = make([]string, 0, len(c.Command)+1)
		fullArgv = append(fullArgv, c.Command...)
		fullArgv = append(fullArgv, shlexJoin(command))
	} else {
		fullArgv = make([]string, 0, len(c.Command)+len(command))
		fullArgv = append(fullArgv, c.Command...)
		fullArgv = append(fullArgv, command...)
	}

	var input []byte
	if payload != nil {
		encoded, err := json.Marshal(payload)
		if err != nil {
			return nil, newSlotError(fmt.Sprintf("slotctl %s failed or timed out for %s; reconciling unit state", verb, id.Slot))
		}
		input = encoded
	} else {
		input = []byte{}
	}

	timeoutSec := 40
	if c.Remote {
		timeoutSec = 120
	} else if t, ok := slotctlTimeouts[verb]; ok {
		timeoutSec = t
	}

	result, err := c.runner()(fullArgv, input, passFDs, time.Duration(timeoutSec)*time.Second)
	if err != nil {
		var slotErr *SlotError
		if errors.As(err, &slotErr) {
			return nil, slotErr
		}
		if c.Remote && errors.Is(err, errSSHTimeout) {
			return nil, newTransportError(fmt.Sprintf("slotctl %s failed or timed out for %s; reconciling unit state", verb, id.Slot))
		}
		return nil, newSlotError(fmt.Sprintf("slotctl %s failed or timed out for %s; reconciling unit state", verb, id.Slot))
	}

	if result.ReturnCode == 0 {
		if verb != "observe" && len(result.Stdout) > 0 {
			return nil, newSlotError(fmt.Sprintf("slotctl %s answered unexpectedly for %s; refusing slot reuse", verb, id.Slot))
		}
		return result.Stdout, nil
	}

	// OpenSSH uses 255 for transport errors; its diagnostics are not slotctl protocol.
	if c.Remote && result.ReturnCode == 255 {
		return nil, newTransportError(fmt.Sprintf("SSH transport failed for %s; refusing slot reuse", id.Slot))
	}
	if result.ReturnCode == 1 {
		message := c.refusal(verb, result.Stderr)
		trimmed := string(bytes.TrimSuffix(result.Stderr, []byte("\n")))
		if message != "" && verb == "start" && startRefusalCodes[trimmed] {
			return nil, newStartRefusedError(message)
		}
		if message != "" && verb == "egress" && egressRefusalCodes[trimmed] {
			return nil, newEgressRefusedError(message)
		}
		if message != "" {
			return nil, newSlotError(message)
		}
		return nil, newSlotError(fmt.Sprintf("slotctl %s refused for %s; reconciling unit state", verb, id.Slot))
	}
	if verb == "start" && result.ReturnCode == 2 && bytes.Equal(result.Stderr, []byte("invalid-request\n")) {
		return nil, newStartRefusedError(fmt.Sprintf("slotctl start rejected the request for %s before submission", id.Slot))
	}
	return nil, newSlotError(fmt.Sprintf("slotctl %s failed (exit %d) for %s; reconciling unit state", verb, result.ReturnCode, id.Slot))
}

func (c *CommandSlot) refusal(verb string, stderr []byte) string {
	if len(stderr) > maxRefusalCodeLen {
		return ""
	}
	trimmed := bytes.TrimSuffix(stderr, []byte("\n"))
	for _, b := range trimmed {
		if b >= 0x80 {
			return ""
		}
	}
	code := string(trimmed)
	id := c.identity()
	if code == "systemctl-failed" {
		action := verb
		if mapped, ok := slotctlActions[verb]; ok {
			action = mapped
		}
		return fmt.Sprintf("systemctl %s failed or timed out for %s; reconciling unit state", action, id.Slot)
	}
	if strings.HasPrefix(code, "unknown-state-") {
		kind := strings.TrimPrefix(code, "unknown-state-")
		var unit string
		if kind == "vm" {
			unit = id.VM
		} else if slices.Contains(supportUnits, kind) {
			unit = fmt.Sprintf("microvm-%s@%s.service", kind, id.Slot)
		}
		if unit == "" {
			return ""
		}
		return fmt.Sprintf("unknown systemd state for %s; refusing slot reuse", unit)
	}
	return slotctlRefusals[code]
}

func parseObservedState(raw any) (bool, string, bool) {
	arr, ok := raw.([]any)
	if !ok || len(arr) != 2 {
		return false, "", false
	}
	idle, okIdle := arr[0].(bool)
	res, okRes := arr[1].(string)
	if !okIdle || !okRes || !slices.Contains(results, res) {
		return false, "", false
	}
	return idle, res, true
}

func (c *CommandSlot) Observe() (Snapshot, error) {
	output, err := c.call("observe", nil, nil)
	if err != nil {
		return Snapshot{}, err
	}
	id := c.identity()
	unexpected := func() (Snapshot, error) {
		return Snapshot{}, newSlotError(fmt.Sprintf("slotctl observe answered unexpectedly for %s; refusing slot reuse", id.Slot))
	}
	if len(output) > maxResponse {
		return unexpected()
	}
	decoded, err := decodeStrictJSON(output)
	if err != nil {
		return unexpected()
	}
	data, ok := decoded.(map[string]any)
	if !ok || (len(data) != 4 && len(data) != 5) {
		return unexpected()
	}
	vmRaw, ok1 := data["vm"]
	supportRaw, ok2 := data["support"]
	againRaw, ok3 := data["again"]
	runRaw, ok4 := data["run"]
	if !ok1 || !ok2 || !ok3 || !ok4 {
		return unexpected()
	}
	paused := false
	if len(data) == 5 {
		pausedRaw, ok5 := data["paused"]
		if !ok5 {
			return unexpected()
		}
		p, okBool := pausedRaw.(bool)
		if !okBool {
			return unexpected()
		}
		paused = p
	}

	var runPtr *string
	if runRaw != nil {
		runStr, ok := matchesAny(id.NameRe, runRaw)
		if !ok {
			return unexpected()
		}
		runPtr = &runStr
	}

	vmIdle, vmRes, okVM := parseObservedState(vmRaw)
	againIdle, againRes, okAgain := parseObservedState(againRaw)
	supportList, okSup := supportRaw.([]any)
	if !okVM || !okAgain || !okSup || len(supportList) != len(id.Support) {
		return unexpected()
	}

	support := make([]SupportStatus, len(id.Support))
	for i, item := range supportList {
		pair, ok := item.([]any)
		if !ok || len(pair) != 2 {
			return unexpected()
		}
		unit, okU := pair[0].(string)
		idle, okI := pair[1].(bool)
		if !okU || !okI || unit != id.Support[i] {
			return unexpected()
		}
		support[i] = SupportStatus{Unit: unit, Idle: idle}
	}

	return Snapshot{
		VMIdle:      vmIdle,
		VMResult:    vmRes,
		Support:     support,
		AgainIdle:   againIdle,
		AgainResult: againRes,
		Run:         runPtr,
		Paused:      paused,
	}, nil
}

func (c *CommandSlot) Start(run string) error {
	_, err := c.call("start", []string{run}, nil)
	return err
}

func (c *CommandSlot) Stop(run string) error {
	_, err := c.call("stop", []string{run}, nil)
	return err
}

func (c *CommandSlot) CheckSpace() error {
	_, err := c.call("check-space", nil, nil)
	return err
}

func (c *CommandSlot) ResetFailed() error {
	_, err := c.call("reset-failed", nil, nil)
	return err
}

func (c *CommandSlot) StopSupport(units []string) error {
	_, err := c.call("stop-support", units, nil)
	return err
}

func (c *CommandSlot) Stage(run, runnerUUID string, token any, handle, url, label string) error {
	return c.StageWithSccacheRO(run, runnerUUID, token, handle, url, label, "")
}

func (c *CommandSlot) StageWithSccacheRO(run, runnerUUID string, token any, handle, url, label, sccacheRO string) error {
	tokStr, ok := matchesAny(tokenRe, token)
	if !ok {
		return newAPIError("Forgejo register runner: missing or invalid runner token")
	}
	payload := map[string]string{
		"uuid":   runnerUUID,
		"token":  tokStr,
		"handle": handle,
		"url":    url,
		"label":  label,
	}
	if sccacheRO != "" {
		payload[sccacheROFile] = sccacheRO
	}
	_, err := c.call("stage", []string{run}, payload)
	return err
}

func (c *CommandSlot) Scrub(run *string) error {
	arg := noRun
	if run != nil {
		arg = *run
	}
	_, err := c.call("scrub", []string{arg}, nil)
	return err
}

func (c *CommandSlot) Deliver(run string, secrets map[string][]byte) error {
	payload := make(map[string]string, len(secrets))
	for name, val := range secrets {
		payload[name] = base64.StdEncoding.EncodeToString(val)
	}
	_, err := c.call("deliver", []string{run}, payload)
	return err
}

// Withdraw also stops the slot's trusted egress, if its host has one.
func (c *CommandSlot) Withdraw(run *string) error {
	arg := noRun
	if run != nil {
		arg = *run
	}
	_, err := c.call("withdraw", []string{arg}, nil)
	return err
}

func (c *CommandSlot) EgressTrusted(run string) error {
	_, err := c.call("egress", []string{"trusted", run}, nil)
	return err
}
