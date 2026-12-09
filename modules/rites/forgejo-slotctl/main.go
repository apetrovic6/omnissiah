package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"os/user"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Compiled in via -ldflags -X in _package.nix; overridable in tests via Options.
var (
	defaultSystemctlPath  = "@systemctl@"
	defaultSystemdRunPath = "@systemd_run@"
	defaultLockRoot       = "/run/forgejo-slotctl"
)

type LookupIDsFunc func(userName, groupName string) (uid int, gid int, err error)

func defaultLookupIDs(userName, groupName string) (int, int, error) {
	// The static build uses the local passwd/group files, not NSS; slot users are local.
	u, err := user.Lookup(userName)
	if err != nil {
		var unknownUser user.UnknownUserError
		if errors.As(err, &unknownUser) {
			return 0, 0, newSlotError("slot-user-missing")
		}
		return 0, 0, err
	}
	g, err := user.LookupGroup(groupName)
	if err != nil {
		var unknownGroup user.UnknownGroupError
		if errors.As(err, &unknownGroup) {
			return 0, 0, newSlotError("slot-user-missing")
		}
		return 0, 0, err
	}
	uid, err1 := strconv.Atoi(u.Uid)
	gid, err2 := strconv.Atoi(g.Gid)
	if err1 != nil || err2 != nil {
		return 0, 0, fmt.Errorf("invalid numeric uid/gid")
	}
	return uid, gid, nil
}

// Options configures host paths and test doubles for runMain.
// In production, paths come from build-time ldflags and the Nix wrapper script.
type Options struct {
	ConfigPath     string
	SystemctlPath  string
	SystemdRunPath string
	SelfPath       string
	LockRoot       string
	LockWait       time.Duration
	Run            CommandRunner
	Fstatvfs       FstatvfsFunc
	LookupIDs      LookupIDsFunc
	Renameat       RenameatFunc

	// Only the CLI owns the process-wide descriptor table.
	processBoundary bool
}

func isAbsNoNul(p string) bool {
	return strings.HasPrefix(p, "/") && !strings.ContainsRune(p, 0)
}

// markCloseOnExec makes descriptor inheritance opt-in through ExtraFiles. Go
// opens its own descriptors with CLOEXEC, including the procfs directory here.
func markCloseOnExec() error {
	entries, err := os.ReadDir("/proc/self/fd")
	if err != nil {
		return err
	}
	for _, entry := range entries {
		fd, err := strconv.Atoi(entry.Name())
		if err != nil || fd <= 2 {
			continue
		}
		_, _, errno := syscall.Syscall(syscall.SYS_FCNTL, uintptr(fd), syscall.F_SETFD, syscall.FD_CLOEXEC)
		// In particular, ReadDir has already closed its directory descriptor.
		if errno != 0 && errno != syscall.EBADF {
			return errno
		}
	}
	return nil
}

func reportExit(stderr io.Writer, status int, code string) int {
	if _, err := fmt.Fprintln(stderr, code); err != nil {
		return 3
	}
	return status
}

func runMain(argv []string, stdin io.Reader, stdout io.Writer, stderr io.Writer, opts Options) (exitCode int) {
	defer func() {
		if r := recover(); r != nil {
			exitCode = reportExit(stderr, 3, "unexpected-failure")
		}
	}()

	if opts.SystemctlPath == "" {
		opts.SystemctlPath = defaultSystemctlPath
	}
	if opts.SystemdRunPath == "" {
		opts.SystemdRunPath = defaultSystemdRunPath
	}
	if opts.LockRoot == "" {
		opts.LockRoot = defaultLockRoot
	}
	if opts.LockWait <= 0 {
		opts.LockWait = defaultLockWait
	}
	if opts.Run == nil {
		opts.Run = defaultCommandRunner
	}
	if opts.LookupIDs == nil {
		opts.LookupIDs = defaultLookupIDs
	}

	parent := -1
	lockFD := -1
	markerParent := -1
	defer func() {
		// Close just our copy: a surviving systemctl must keep the flock held.
		if lockFD >= 0 {
			_ = syscall.Close(lockFD)
		}
		if parent >= 0 {
			_ = syscall.Close(parent)
		}
		if markerParent >= 0 {
			_ = syscall.Close(markerParent)
		}
	}()

	err := func() error {
		args, err := parseCommand(argv, false)
		if err != nil {
			return err
		}
		if !isAbsNoNul(opts.SystemctlPath) || !isAbsNoNul(opts.SystemdRunPath) || !isAbsNoNul(opts.SelfPath) || !isAbsNoNul(opts.LockRoot) {
			return &UsageError{}
		}
		if args.holdFD != nil {
			// A caller-passed descriptor survives exec without CLOEXEC. Open
			// descriptors created by the Go runtime are not valid hold FDs.
			flags, _, errno := syscall.Syscall(syscall.SYS_FCNTL, uintptr(*args.holdFD), syscall.F_GETFD, 0)
			if errno != 0 || flags&syscall.FD_CLOEXEC != 0 {
				return &UsageError{}
			}
		}
		if opts.processBoundary {
			// Check the selected FD first, then mark it too: only its
			// explicit ExtraFiles entry should reach a child.
			if err := markCloseOnExec(); err != nil {
				return err
			}
		}
		entry, err := loadConfig(opts.ConfigPath, args.slot)
		if err != nil {
			return err
		}

		// An incomplete local or SSH request must not hold up the watchdog.
		var payload []byte
		if args.verb == "stage" || args.verb == "deliver" {
			payload, err = io.ReadAll(io.LimitReader(stdin, maxInput+1))
			if err != nil {
				return err
			}
		}

		parent, err = syscall.Open(opts.LockRoot, dirFlags, 0)
		if err != nil {
			parent = -1
			return newSlotError("slot-lock")
		}
		lockFD, err = acquireLock(parent, args.slot, opts.LockWait)
		if err != nil {
			lockFD = -1
			return err
		}

		var lockFDs []int
		if args.holdFD == nil {
			lockFDs = []int{lockFD}
		} else {
			lockFDs = []int{*args.holdFD, lockFD}
		}

		systemctl := newSystemctl(
			args.slot,
			opts.Run,
			opts.SystemctlPath,
			lockFDs,
			opts.SystemdRunPath,
			opts.SelfPath,
			entry.ExpiryMinutes,
		)

		var marker *RunMarker
		var current *string
		if slices.Contains(runVerbs, args.verb) || args.verb == "observe" || args.verb == "expire" {
			credParent := filepath.Dir(filepath.Clean(entry.CredentialDir))
			markerParent, err = syscall.Open(credParent, dirFlags, 0)
			if err != nil {
				markerParent = -1
				return newSlotError("run-marker")
			}
			var info syscall.Stat_t
			if err := syscall.Fstat(markerParent, &info); err != nil {
				return newSlotError("run-marker")
			}
			if info.Uid != uint32(os.Geteuid()) || (info.Mode&0o022) != 0 {
				return newSlotError("run-marker")
			}
			marker = newRunMarker(markerParent, args.slot)
			current, err = marker.read()
			if err != nil {
				return err
			}
			if args.verb == "expire" {
				if current != nil && *current == *args.runName {
					if err := systemctl.expire(); err != nil {
						return err
					}
				}
				return nil // A delayed expiry must not affect the next run.
			}
			if args.verb == "stage" && current != nil {
				return newSlotError("run-exists")
			}
			if slices.Contains(runVerbs, args.verb) && args.verb != "stage" {
				if (current == nil) != (args.runName == nil) || (current != nil && *current != *args.runName) {
					return newSlotError("run-mismatch")
				}
			}
		}

		uid, gid, err := opts.LookupIDs(entry.User, entry.Group)
		if err != nil {
			return err
		}

		slot := &Slot{
			systemctl: systemctl,
			files: newSlotFiles(
				entry.VMDir,
				entry.CredentialDir,
				uid,
				gid,
				entry.TrustDir,
				entry.Deliver,
				entry.FixedPilot,
				entry.TrustedEgress,
				entry.SccacheRO,
				opts.Fstatvfs,
				opts.Renameat,
			),
			pauseFile: entry.PauseFile,
		}

		switch args.verb {
		case "observe":
			obs, err := slot.observe(current)
			if err != nil {
				return err
			}
			encoded, err := json.Marshal(obs)
			if err != nil {
				return err
			}
			if _, err := stdout.Write(encoded); err != nil {
				return err
			}
		case "check-space":
			return slot.checkSpace(entry.MinFreeBytes)
		case "start":
			return slot.start(entry.MinFreeBytes, *args.runName)
		case "stop":
			return slot.stop(*args.runName)
		case "reset-failed":
			return slot.systemctl.resetFailed()
		case "stop-support":
			isIdle, err := slot.systemctl.idle(slot.systemctl.vm)
			if err != nil {
				return err
			}
			if !isIdle {
				return newSlotError("vm-not-stopped")
			}
			return slot.systemctl.stopSupport(args.arguments)
		case "stage":
			parsed, err := readInput(payload)
			if err != nil {
				return err
			}
			return slot.stage(parsed, func() error { return marker.save(*args.runName) })
		case "scrub":
			if err := slot.scrub(args.runName); err != nil {
				return err
			}
			return marker.clear()
		case "deliver":
			parsed, err := readInput(payload)
			if err != nil {
				return err
			}
			return slot.deliver(parsed, *args.runName)
		case "egress":
			return slot.egressTrusted()
		default:
			return slot.withdraw()
		}
		return nil
	}()

	if err == nil {
		return 0
	}
	var usageErr *UsageError
	if errors.As(err, &usageErr) {
		return reportExit(stderr, 2, "invalid-request")
	}
	var slotErr *SlotError
	if errors.As(err, &slotErr) {
		return reportExit(stderr, 1, slotErr.Code)
	}
	return reportExit(stderr, 3, "unexpected-failure")
}

type ExecvFunc func(executable string, argv []string) error

func defaultExecv(executable string, argv []string) error {
	return syscall.Exec(executable, argv, os.Environ())
}

// forcedMain validates SSH's original command and execs only the configured per-slot launcher.
func forcedMain(launchers map[string]string, sshCommand string, stderr io.Writer, execv ExecvFunc) (exitCode int) {
	defer func() {
		if r := recover(); r != nil {
			exitCode = reportExit(stderr, 3, "unexpected-failure")
		}
	}()

	if execv == nil {
		execv = defaultExecv
	}

	validate := func() (string, parsedCommand, error) {
		if sshCommand == "" || len(sshCommand) > maxCommand || strings.ContainsRune(sshCommand, 0) {
			return "", parsedCommand{}, &UsageError{}
		}
		for i := 0; i < len(sshCommand); i++ {
			if sshCommand[i] >= 0x80 {
				return "", parsedCommand{}, &UsageError{}
			}
		}
		argv, err := shlexSplit(sshCommand)
		if err != nil {
			return "", parsedCommand{}, &UsageError{}
		}
		args, err := parseCommand(argv, true)
		if err != nil {
			return "", parsedCommand{}, &UsageError{}
		}
		launcher, ok := launchers[args.slot]
		if !ok || !isAbsNoNul(launcher) {
			return "", parsedCommand{}, &UsageError{}
		}
		return launcher, args, nil
	}

	launcher, args, err := validate()
	if err != nil {
		return reportExit(stderr, 2, "invalid-request")
	}

	execArgv := make([]string, 0, 4+len(args.arguments))
	execArgv = append(execArgv, launcher, "--slot", args.slot, args.verb)
	execArgv = append(execArgv, args.arguments...)
	if err := execv(launcher, execArgv); err != nil {
		return reportExit(stderr, 1, "remote-launch")
	}
	return 0 // Only an injected execv returns on success.
}

func parseForcedLaunchers(raw string) (map[string]string, error) {
	decoded, err := decodeStrictJSON([]byte(raw))
	if err != nil {
		return nil, &UsageError{}
	}
	obj, ok := decoded.(map[string]any)
	if !ok {
		return nil, &UsageError{}
	}
	out := make(map[string]string, len(obj))
	for k, v := range obj {
		s, ok := v.(string)
		if !ok {
			return nil, &UsageError{}
		}
		out[k] = s
	}
	return out, nil
}

func processMain(opts Options) int {
	// Report a broken stdout/stderr pipe as a write failure, not a signal death.
	// Notify, not Ignore: an ignored signal survives exec, so systemctl,
	// systemd-run and the forced-command launcher would inherit SIGPIPE
	// ignored. A caught one resets to the default in children, as in Python.
	signal.Notify(make(chan os.Signal, 1), syscall.SIGPIPE)
	if rawLaunchers, isForced := os.LookupEnv("SLOTCTL_FORCED_LAUNCHERS"); isForced {
		if len(os.Args) != 1 {
			return reportExit(os.Stderr, 2, "invalid-request")
		}
		launchers, err := parseForcedLaunchers(rawLaunchers)
		if err != nil {
			return reportExit(os.Stderr, 2, "invalid-request")
		}
		if err := markCloseOnExec(); err != nil {
			return reportExit(os.Stderr, 3, "unexpected-failure")
		}
		return forcedMain(launchers, os.Getenv("SSH_ORIGINAL_COMMAND"), os.Stderr, defaultExecv)
	}

	opts.ConfigPath = os.Getenv("SLOTCTL_CONFIG")
	opts.SelfPath = os.Getenv("SLOTCTL_SELF")
	opts.processBoundary = true
	return runMain(os.Args[1:], os.Stdin, os.Stdout, os.Stderr, opts)
}

func main() {
	os.Exit(processMain(Options{}))
}
