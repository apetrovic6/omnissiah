package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

var errHelpRequested = errors.New("help requested")

type Arguments struct {
	Slot           string
	Machine        string
	VMDeadline     int64
	UntrustedLimit int64
	Slotctl        string
	SSHCommand     string
	Pools          string
	StateDir       string
	ClaimStates    string
	PauseFile      string
	HostPauseFile  string
	TrustedJobs    bool
	TrustedEgress  bool
	TrustedOnly    bool
	AllowOffline   bool
}

const usageText = `usage: forgejo-dispatcher --slot SLOT --machine MACHINE --vm-deadline SECONDS --untrusted-limit SECONDS (--slotctl PATH | --ssh-command PATH) --pools PATH --state-dir PATH --claim-states PATH [--pause-file PATH] [--host-pause-file PATH] [--trusted-jobs] [--trusted-egress] [--trusted-only] [--allow-offline]
`

func parseArguments(argv []string) (Arguments, error) {
	// Every slot setting is required: a dispatcher must never fall back to another slot's identity.
	args := Arguments{
		PauseFile:     defaultPauseFile,
		HostPauseFile: defaultHostPauseFile,
	}

	var (
		hasSlot           bool
		hasMachine        bool
		hasVMDeadline     bool
		vmDeadlineRaw     string
		hasUntrustedLimit bool
		untrustedLimitRaw string
		hasSlotctl        bool
		hasSSHCommand     bool
		hasPools          bool
		hasStateDir       bool
		hasClaimStates    bool
	)

	nextValue := func(i *int, flag string) (string, error) {
		cur := argv[*i]
		if strings.HasPrefix(cur, flag+"=") {
			return cur[len(flag)+1:], nil
		}
		if *i+1 >= len(argv) {
			return "", &UsageError{Message: fmt.Sprintf("argument %s: expected one argument", flag)}
		}
		*i++
		return argv[*i], nil
	}

	for i := 0; i < len(argv); i++ {
		arg := argv[i]
		switch {
		case arg == "-h" || arg == "--help":
			return Arguments{}, errHelpRequested
		case arg == "--trusted-jobs":
			args.TrustedJobs = true
		case arg == "--trusted-egress":
			args.TrustedEgress = true
		case arg == "--trusted-only":
			args.TrustedOnly = true
		case arg == "--allow-offline":
			args.AllowOffline = true
		case arg == "--slot" || strings.HasPrefix(arg, "--slot="):
			val, err := nextValue(&i, "--slot")
			if err != nil {
				return Arguments{}, err
			}
			args.Slot = val
			hasSlot = true
		case arg == "--machine" || strings.HasPrefix(arg, "--machine="):
			val, err := nextValue(&i, "--machine")
			if err != nil {
				return Arguments{}, err
			}
			args.Machine = val
			hasMachine = true
		case arg == "--vm-deadline" || strings.HasPrefix(arg, "--vm-deadline="):
			val, err := nextValue(&i, "--vm-deadline")
			if err != nil {
				return Arguments{}, err
			}
			vmDeadlineRaw = val
			hasVMDeadline = true
		case arg == "--untrusted-limit" || strings.HasPrefix(arg, "--untrusted-limit="):
			val, err := nextValue(&i, "--untrusted-limit")
			if err != nil {
				return Arguments{}, err
			}
			untrustedLimitRaw = val
			hasUntrustedLimit = true
		case arg == "--slotctl" || strings.HasPrefix(arg, "--slotctl="):
			val, err := nextValue(&i, "--slotctl")
			if err != nil {
				return Arguments{}, err
			}
			if hasSSHCommand {
				return Arguments{}, &UsageError{Message: "argument --slotctl: not allowed with argument --ssh-command"}
			}
			args.Slotctl = val
			hasSlotctl = true
		case arg == "--ssh-command" || strings.HasPrefix(arg, "--ssh-command="):
			val, err := nextValue(&i, "--ssh-command")
			if err != nil {
				return Arguments{}, err
			}
			if hasSlotctl {
				return Arguments{}, &UsageError{Message: "argument --ssh-command: not allowed with argument --slotctl"}
			}
			args.SSHCommand = val
			hasSSHCommand = true
		case arg == "--pools" || strings.HasPrefix(arg, "--pools="):
			val, err := nextValue(&i, "--pools")
			if err != nil {
				return Arguments{}, err
			}
			args.Pools = val
			hasPools = true
		case arg == "--state-dir" || strings.HasPrefix(arg, "--state-dir="):
			val, err := nextValue(&i, "--state-dir")
			if err != nil {
				return Arguments{}, err
			}
			args.StateDir = val
			hasStateDir = true
		case arg == "--claim-states" || strings.HasPrefix(arg, "--claim-states="):
			val, err := nextValue(&i, "--claim-states")
			if err != nil {
				return Arguments{}, err
			}
			args.ClaimStates = val
			hasClaimStates = true
		case arg == "--pause-file" || strings.HasPrefix(arg, "--pause-file="):
			val, err := nextValue(&i, "--pause-file")
			if err != nil {
				return Arguments{}, err
			}
			args.PauseFile = val
		case arg == "--host-pause-file" || strings.HasPrefix(arg, "--host-pause-file="):
			val, err := nextValue(&i, "--host-pause-file")
			if err != nil {
				return Arguments{}, err
			}
			args.HostPauseFile = val
		default:
			return Arguments{}, &UsageError{Message: fmt.Sprintf("unrecognized argument: %s", arg)}
		}
	}

	if !hasSlot || !hasMachine || !hasVMDeadline || !hasUntrustedLimit ||
		(!hasSlotctl && !hasSSHCommand) || !hasPools || !hasStateDir || !hasClaimStates {
		return Arguments{}, &UsageError{Message: "missing required arguments"}
	}

	vmd, err := strconv.ParseInt(strings.TrimSpace(vmDeadlineRaw), 10, 64)
	if err != nil {
		return Arguments{}, &UsageError{Message: "invalid --vm-deadline"}
	}
	ul, err := strconv.ParseInt(strings.TrimSpace(untrustedLimitRaw), 10, 64)
	if err != nil {
		return Arguments{}, &UsageError{Message: "invalid --untrusted-limit"}
	}
	if vmd <= 0 {
		return Arguments{}, &UsageError{Message: "--vm-deadline must be positive"}
	}
	if ul <= 0 {
		return Arguments{}, &UsageError{Message: "--untrusted-limit must be positive"}
	}
	args.VMDeadline = vmd
	args.UntrustedLimit = ul

	transportPath := args.Slotctl
	if hasSSHCommand {
		transportPath = args.SSHCommand
	}
	for _, p := range []string{transportPath, args.Pools, args.StateDir, args.ClaimStates, args.PauseFile, args.HostPauseFile} {
		if !isAbsCleanPath(p) {
			return Arguments{}, &UsageError{Message: "dispatcher paths must be absolute"}
		}
	}
	args.Slotctl = cleanIfSet(args.Slotctl)
	args.SSHCommand = cleanIfSet(args.SSHCommand)
	args.Pools = filepath.Clean(args.Pools)
	args.StateDir = filepath.Clean(args.StateDir)
	args.ClaimStates = filepath.Clean(args.ClaimStates)
	args.PauseFile = filepath.Clean(args.PauseFile)
	args.HostPauseFile = filepath.Clean(args.HostPauseFile)

	if args.TrustedOnly && !args.TrustedJobs {
		return Arguments{}, &UsageError{Message: "--trusted-only requires --trusted-jobs"}
	}

	// Last, so a refused command line never leaves the process half configured.
	if err := configure(args.Slot, args.Machine); err != nil {
		return Arguments{}, &UsageError{Message: err.Error()}
	}
	return args, nil
}

func cleanIfSet(p string) string {
	if p == "" {
		return ""
	}
	return filepath.Clean(p)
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
		if errno != 0 && errno != syscall.EBADF {
			return errno
		}
	}
	return nil
}

type MainOptions struct {
	ClaimRoot      string
	ExpectedUID    *uint32
	CredentialDir  string
	ForgeBaseURLs  map[string]string
	MaxTicks       int // 0 means run forever
	Sleep          func(seconds float64)
	ProcessCleanup bool
}

func runMain(argv []string, stdout io.Writer, stderr io.Writer, opts MainOptions) (exitCode int) {
	prevWriter := logWriter
	logWriter = stderr
	defer func() {
		logWriter = prevWriter
	}()

	args, err := parseArguments(argv)
	if err != nil {
		if errors.Is(err, errHelpRequested) {
			_, _ = io.WriteString(stdout, usageText)
			return 0
		}
		_, _ = fmt.Fprintf(stderr, "%sforgejo-dispatcher: error: %s\n", usageText, err.Error())
		return 2
	}

	slotID := currentSlot
	defer func() {
		if r := recover(); r != nil {
			// Never emit a traceback or an exception constructed from an HTTP payload.
			logMsg(slotID.Slot, nil, "dispatcher stopped unexpectedly; check local slot configuration and durable state")
			exitCode = 1
		}
	}()

	syscall.Umask(0o077)
	if opts.ProcessCleanup {
		if err := markCloseOnExec(); err != nil {
			logMsg(slotID.Slot, nil, "dispatcher stopped unexpectedly; check local slot configuration and durable state")
			return 1
		}
	}

	claimRoot := opts.ClaimRoot
	if claimRoot == "" {
		claimRoot = defaultClaimRoot
	}
	expectedUID := uint32(0)
	if opts.ExpectedUID != nil {
		expectedUID = *opts.ExpectedUID
	}
	sleepFn := opts.Sleep
	if sleepFn == nil {
		sleepFn = func(seconds float64) {
			if seconds > 0 {
				time.Sleep(time.Duration(seconds * float64(time.Second)))
			}
		}
	}

	run := func() error {
		if err := syscall.Mkdir(args.StateDir, 0o700); err != nil && !errors.Is(err, syscall.EEXIST) {
			return err
		}
		var info syscall.Stat_t
		if err := syscall.Lstat(args.StateDir, &info); err != nil {
			return err
		}
		if (info.Mode&syscall.S_IFMT) != syscall.S_IFDIR || info.Uid != expectedUID || (info.Mode&0o7777) != 0o700 {
			return newStateError("state directory must be root-owned with mode 0700")
		}

		lockPath := filepath.Join(args.StateDir, "state.lock")
		lockFD, err := syscall.Open(lockPath, syscall.O_CREAT|syscall.O_RDWR|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0o600)
		if err != nil {
			return err
		}
		defer syscall.Close(lockFD)

		if err := syscall.Flock(lockFD, syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
			if errors.Is(err, syscall.EWOULDBLOCK) || errors.Is(err, syscall.EAGAIN) {
				return newStateError("another dispatcher holds the state lock")
			}
			return err
		}

		remote := args.SSHCommand != ""
		cmdPath := args.Slotctl
		var holdLockPtr *int
		if remote {
			cmdPath = args.SSHCommand
		} else {
			holdLockPtr = &lockFD
		}
		slot := &CommandSlot{
			Command:  []string{cmdPath},
			Identity: &slotID,
			LockFD:   holdLockPtr,
			Remote:   remote,
		}

		pools, err := loadPools(args.Pools)
		if err != nil {
			return err
		}
		if err := checkRemovedPools(args.StateDir, pools, slotID.Slot); err != nil {
			return err
		}
		states, err := loadClaimStates(args.ClaimStates, args.StateDir, slotID.Slot)
		if err != nil {
			return err
		}

		var trust *Trust
		if args.TrustedJobs {
			trust = &Trust{Sources: opts.CredentialDir}
		}

		queues := make([]*Queue, 0, len(pools))
		for _, pool := range pools {
			var patFile string
			if opts.CredentialDir != "" {
				patFile = filepath.Join(opts.CredentialDir, "forgejo-pat-"+pool.Forge)
			}
			var baseURL string
			if opts.ForgeBaseURLs != nil {
				baseURL = opts.ForgeBaseURLs[pool.Forge]
			}
			st, err := loadStore(args.StateDir, pool.StateFile, slotID.Slot)
			if err != nil {
				return err
			}
			q, err := newQueue(
				&Forgejo{
					Pool:     pool,
					PatFile:  patFile,
					SlotName: slotID.Slot,
					BaseURL:  baseURL,
				},
				slot,
				st,
				newClaims(claimRoot, states, pool, slotID.Slot),
				QueueOptions{
					VMDeadline:     args.VMDeadline,
					UntrustedLimit: args.UntrustedLimit,
					Trust:          trust,
					CredentialDir:  opts.CredentialDir,
					TrustedEgress:  args.TrustedEgress,
					TrustedOnly:    args.TrustedOnly,
				},
			)
			if err != nil {
				return err
			}
			queues = append(queues, q)
		}

		dispatcher, err := newDispatcher(queues, DispatcherOptions{
			Pause:        args.PauseFile,
			HostPause:    args.HostPauseFile,
			AllowOffline: args.AllowOffline,
		})
		if err != nil {
			return err
		}

		// Withdraw previous delivery even if trust is now off. If still on,
		// the new dispatcher must re-resolve trust before delivering again.
		if err := dispatcher.Withdraw(); err != nil {
			var transportErr *TransportError
			if args.AllowOffline && errors.As(err, &transportErr) {
				dispatcher.deferWithdraw(transportErr.Error())
			} else {
				var slotErr *SlotError
				if errors.As(err, &slotErr) {
					logMsg(slotID.Slot, nil, slotErr.Error())
					return errAlreadyLogged
				}
				return err
			}
		}

		for tickCount := 0; opts.MaxTicks <= 0 || tickCount < opts.MaxTicks; tickCount++ {
			wait, err := dispatcher.Tick()
			if err != nil {
				return err
			}
			if opts.MaxTicks > 0 && tickCount+1 >= opts.MaxTicks {
				return errCleanTestStop
			}
			sleepFn(wait)
		}
		return errCleanTestStop
	}

	err = run()
	if errors.Is(err, errCleanTestStop) {
		return 0
	}
	if errors.Is(err, errAlreadyLogged) {
		return 1
	}
	var stateErr *StateError
	if errors.As(err, &stateErr) {
		logMsg(slotID.Slot, nil, stateErr.Error())
		return 1
	}
	// Never emit a traceback or an exception constructed from an HTTP payload.
	logMsg(slotID.Slot, nil, "dispatcher stopped unexpectedly; check local slot configuration and durable state")
	return 1
}

var (
	errAlreadyLogged = errors.New("already logged")
	errCleanTestStop = errors.New("clean test stop")
)

func processMainWith(opts MainOptions) int {
	// Catch SIGPIPE so broken stderr pipes become write errors rather than signal death,
	// while resetting SIGPIPE to default in slotctl and ssh children across exec.
	signal.Notify(make(chan os.Signal, 1), syscall.SIGPIPE)
	opts.ProcessCleanup = true
	return runMain(os.Args[1:], os.Stdout, os.Stderr, opts)
}

func processMain() int {
	return processMainWith(MainOptions{
		CredentialDir: os.Getenv("CREDENTIALS_DIRECTORY"),
	})
}

func main() {
	os.Exit(processMain())
}
