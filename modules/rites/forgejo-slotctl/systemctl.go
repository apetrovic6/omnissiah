package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// CommandRunner executes a child command with stdin/stderr connected to /dev/null,
// capturing stdout, forwarding lockFDs across exec, and enforcing a timeout.
type CommandRunner func(argv []string, passFDs []int, timeout time.Duration) (stdout []byte, returncode int, err error)

func defaultCommandRunner(argv []string, passFDs []int, timeout time.Duration) ([]byte, int, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	// Duplicate each lock FD with CLOEXEC so os.File's close/finalizer owns only
	// the temporary duplicate and never closes our lockFD or the caller's --hold-fd.
	extraFiles := make([]*os.File, 0, len(passFDs))
	defer func() {
		for _, f := range extraFiles {
			_ = f.Close()
		}
	}()
	for _, fd := range passFDs {
		dupFD, _, errno := syscall.Syscall(syscall.SYS_FCNTL, uintptr(fd), syscall.F_DUPFD_CLOEXEC, 0)
		if errno != 0 {
			return nil, -1, errno
		}
		extraFiles = append(extraFiles, os.NewFile(dupFD, "lock"))
	}

	cmd := exec.CommandContext(ctx, argv[0], argv[1:]...)
	cmd.Stdin = nil  // /dev/null
	cmd.Stderr = nil // /dev/null
	cmd.ExtraFiles = extraFiles
	cmd.WaitDelay = 100 * time.Millisecond

	var out bytes.Buffer
	cmd.Stdout = &out
	err := cmd.Run()
	if ctx.Err() != nil {
		return nil, -1, ctx.Err()
	}
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			return out.Bytes(), exitErr.ExitCode(), err
		}
		return nil, -1, err
	}
	return out.Bytes(), 0, nil
}

type Systemctl struct {
	slot           string
	vm             string
	egress         string
	egressCleanup  string
	support        []string
	kinds          map[string]string
	run            CommandRunner
	path           string
	lockFDs        []int
	systemdRunPath string
	selfPath       string
	expiryMinutes  int64
}

func newSystemctl(
	slot string,
	run CommandRunner,
	path string,
	lockFDs []int,
	systemdRunPath string,
	selfPath string,
	expiryMinutes int64,
) *Systemctl {
	vm := fmt.Sprintf("microvm@%s.service", slot)
	support := slotSupportUnits(slot)
	kinds := make(map[string]string, 1+len(support))
	kinds[vm] = "vm"
	for i, u := range support {
		kinds[u] = supportUnits[i]
	}
	return &Systemctl{
		slot:           slot,
		vm:             vm,
		egress:         fmt.Sprintf("forgejo-ephemeral-trusted-egress@%s.service", slot),
		egressCleanup:  fmt.Sprintf("forgejo-ephemeral-trusted-egress-cleanup@%s.service", slot),
		support:        support,
		kinds:          kinds,
		run:            run,
		path:           path,
		lockFDs:        lockFDs,
		systemdRunPath: systemdRunPath,
		selfPath:       selfPath,
		expiryMinutes:  expiryMinutes,
	}
}

func (s *Systemctl) systemCommand(argv []string, missingOK bool, timeout time.Duration) ([]byte, error) {
	// A child issuing a systemd operation must keep the lock held
	// even if slotctl dies before the reply.
	out, code, err := s.run(argv, s.lockFDs, timeout)
	if err != nil {
		if missingOK && code == unitNotInstalled {
			return nil, nil
		}
		return nil, newSlotError("systemctl-failed")
	}
	return out, nil
}

func (s *Systemctl) call(action string, units []string, options []string, missingOK bool, timeout time.Duration) ([]byte, error) {
	argv := make([]string, 0, 4+len(options)+len(units))
	argv = append(argv, s.path, "--system", "--no-pager")
	argv = append(argv, options...)
	argv = append(argv, action)
	argv = append(argv, units...)
	return s.systemCommand(argv, missingOK, timeout)
}

func parseASCIIProperties(output []byte) (map[string]string, bool) {
	for _, b := range output {
		if b >= 0x80 {
			return nil, false
		}
	}
	lines := splitLines(string(output))
	props := make(map[string]string, len(lines))
	for _, line := range lines {
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			return nil, false
		}
		props[k] = v
	}
	return props, true
}

// splitLines matches Python's str.splitlines() for ASCII systemctl output.
func splitLines(s string) []string {
	if s == "" {
		return nil
	}
	var out []string
	start := 0
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '\n':
			out = append(out, s[start:i])
			start = i + 1
		case '\r':
			out = append(out, s[start:i])
			if i+1 < len(s) && s[i+1] == '\n' {
				i++
			}
			start = i + 1
		case '\v', '\f', 0x1c, 0x1d, 0x1e:
			out = append(out, s[start:i])
			start = i + 1
		}
	}
	if start < len(s) {
		out = append(out, s[start:])
	}
	return out
}

func (s *Systemctl) state(unit string) (active string, pending bool, result string, err error) {
	// One GetAll via systemctl show: checking ActiveState and list-jobs separately
	// permits an already-queued start to run between the two queries.
	output, err := s.call(
		"show",
		[]string{unit},
		[]string{"--all", "--property=LoadState,ActiveState,Job,Result"},
		false,
		10*time.Second,
	)
	if err != nil {
		return "", false, "", err
	}
	props, ok := parseASCIIProperties(output)
	if ok {
		loadState, hasLoad := props["LoadState"]
		act, hasAct := props["ActiveState"]
		job, hasJob := props["Job"]
		res, hasRes := props["Result"]
		if hasLoad && hasAct && hasJob && hasRes && loadState == "loaded" {
			jobValid := true
			jobPending := false
			if job != "" {
				if !jobIDRe.MatchString(job) {
					jobValid = false
				} else if n, convErr := strconv.ParseUint(job, 10, 64); convErr != nil {
					jobValid = false
				} else {
					jobPending = n != 0
				}
			}
			if jobValid {
				if !slices.Contains(results, res) {
					res = "other result"
				}
				if slices.Contains(statesIdle, act) || slices.Contains(statesBusy, act) {
					return act, jobPending, res, nil
				}
			}
		}
	}
	return "", false, "", newSlotError("unknown-state-" + s.kinds[unit])
}

func (s *Systemctl) observe(unit string) (idle bool, result string, err error) {
	active, pending, res, err := s.state(unit)
	if err != nil {
		return false, "", err
	}
	return slices.Contains(statesIdle, active) && !pending, res, nil
}

func (s *Systemctl) idle(unit string) (bool, error) {
	isIdle, _, err := s.observe(unit)
	return isIdle, err
}

// running reports whether the unit is up and settled: ActiveState=active with no job queued
// (not starting, stopping or queued to start).
func (s *Systemctl) running(unit string) (bool, error) {
	active, queued, _, err := s.state(unit)
	if err != nil {
		return false, err
	}
	return active == "active" && !queued, nil
}

func (s *Systemctl) expiryUnit(runName string) string {
	return fmt.Sprintf("forgejo-slot-expiry-%s-%s", s.slot, runName)
}

func (s *Systemctl) armExpiry(runName string) error {
	// Wait for PID 1 to activate the timer, not just queue its start. Its
	// service belongs to the slot host, not the dispatcher or SSH session.
	_, err := s.systemCommand([]string{
		s.systemdRunPath, "--system", "--quiet", "--collect",
		"--unit=" + s.expiryUnit(runName),
		fmt.Sprintf("--on-active=%dmin", s.expiryMinutes),
		"--timer-property=AccuracySec=1us", "--timer-property=RemainAfterElapse=no",
		"--service-type=exec", "--expand-environment=no",
		"--property=Restart=on-failure", "--property=RestartMode=direct",
		"--property=RestartSec=1s", "--property=StartLimitIntervalSec=0",
		"--property=RuntimeMaxSec=20s", "--property=TimeoutStopSec=2s",
		"--property=RestrictAddressFamilies=AF_UNIX", "--property=NoNewPrivileges=yes",
		"--property=ProtectSystem=strict", "--property=ProtectHome=yes", "--property=CapabilityBoundingSet=",
		"--",
		s.selfPath, "--slot", s.slot, "expire", runName,
	}, false, 10*time.Second)
	return err
}

func (s *Systemctl) disarmExpiry(runName string) error {
	unit := s.expiryUnit(runName)
	// Stop the trigger first, then cancel any already queued/running
	// expiry job. The canonical lock still excludes the expiry handler.
	for _, suffix := range []string{".timer", ".service"} {
		if _, err := s.call("stop", []string{unit + suffix}, []string{"--quiet"}, true, 10*time.Second); err != nil {
			return err
		}
	}
	return nil
}

func (s *Systemctl) expire() error {
	// Wait for completion. An unavailable manager, a failed job, or a
	// busy lock must cause PID 1 to retry, not consume the only cutoff.
	_, err := s.call("stop", []string{s.vm}, nil, false, 10*time.Second)
	return err
}

func (s *Systemctl) start() error {
	_, err := s.call("start", []string{s.vm}, []string{"--no-block", "--job-mode=fail"}, false, 10*time.Second)
	return err
}

func (s *Systemctl) stop() error {
	_, err := s.call("stop", []string{s.vm}, []string{"--no-block"}, false, 10*time.Second)
	return err
}

func (s *Systemctl) resetFailed() error {
	_, err := s.call("reset-failed", []string{s.vm}, nil, false, 10*time.Second)
	return err
}

func (s *Systemctl) stopSupport(units []string) error {
	_, err := s.call("stop", units, []string{"--no-block"}, false, 10*time.Second)
	return err
}

func (s *Systemctl) egressExit() (result, status, exited string, ok bool) {
	output, err := s.call(
		"show",
		[]string{s.egress},
		[]string{"--property=Result,ExecMainStatus,ExecMainExitTimestampMonotonic"},
		false,
		10*time.Second,
	)
	if err != nil {
		return "", "", "", false
	}
	props, valid := parseASCIIProperties(output)
	if !valid {
		return "", "", "", false
	}
	res, ok1 := props["Result"]
	st, ok2 := props["ExecMainStatus"]
	ex, ok3 := props["ExecMainExitTimestampMonotonic"]
	if !ok1 || !ok2 || !ok3 {
		return "", "", "", false
	}
	return res, st, ex, true
}

// startEgress waits until the unit is ready; a failed start's own exit status says why.
//
// 10 and 11 count only if this start ran ExecStart (a new main process exit) and it ended with an exit
// code. A start that never ran it (a failed dependency, a start limit, a lost reply) leaves the previous
// run's status in place, which must not be read as this run's refusal.
func (s *Systemctl) startEgress() error {
	_, _, before, ok := s.egressExit()
	if !ok {
		return newSlotError("egress-failed")
	}
	if _, err := s.call("start", []string{s.egress}, []string{"--job-mode=fail"}, false, 10*time.Second); err != nil {
		code := "egress-failed"
		if res, status, exited, ok := s.egressExit(); ok {
			if res == "exit-code" && exited != "0" && exited != "" && exited != before {
				if mapped, found := egressExits[status]; found {
					code = mapped
				}
			}
		}
		return newSlotError(code)
	}
	return nil
}

// cleanEgress runs the root cleanup unit to stop the egress unit, remove any rule or flow it left
// and clear its failed state. It fails while anything is left, and then so does this: the slot must not boot again.
func (s *Systemctl) cleanEgress() error {
	if _, err := s.call("start", []string{s.egressCleanup}, []string{"--job-mode=fail"}, false, cleanupWait); err != nil {
		return newSlotError("egress-cleanup-failed")
	}
	return nil
}
