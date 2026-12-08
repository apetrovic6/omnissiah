package main

import (
	"encoding/base64"
	"errors"
	"math/bits"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"time"
)

type StatfsResult struct {
	Bavail uint64
	Frsize uint64
}

type FstatvfsFunc func(fd int) (StatfsResult, error)

func defaultFstatvfs(fd int) (StatfsResult, error) {
	var st syscall.Statfs_t
	if err := syscall.Fstatfs(fd, &st); err != nil {
		return StatfsResult{}, err
	}
	frsize := st.Frsize
	if frsize == 0 {
		frsize = st.Bsize
	}
	if frsize < 0 {
		return StatfsResult{}, syscall.EINVAL
	}
	return StatfsResult{
		Bavail: st.Bavail,
		Frsize: uint64(frsize),
	}, nil
}

type RenameatFunc func(olddirfd int, oldpath string, newdirfd int, newpath string) error

func writeAllFD(fd int, data []byte) error {
	for len(data) > 0 {
		n, err := syscall.Write(fd, data)
		if err != nil {
			if errors.Is(err, syscall.EINTR) {
				continue
			}
			return err
		}
		data = data[n:]
	}
	return nil
}

func readLimitFD(fd int, limit int) ([]byte, error) {
	buf := make([]byte, 0, limit)
	tmp := make([]byte, 256)
	for len(buf) < limit {
		want := min(len(tmp), limit-len(buf))
		n, err := syscall.Read(fd, tmp[:want])
		if n > 0 {
			buf = append(buf, tmp[:n]...)
		}
		if err != nil {
			if errors.Is(err, syscall.EINTR) {
				continue
			}
			return nil, err
		}
		if n == 0 {
			break
		}
	}
	return buf, nil
}

func lstatAt(dirfd int, name string) (syscall.Stat_t, error) {
	var st syscall.Stat_t
	fd, err := syscall.Openat(dirfd, name, oPath|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0)
	if err != nil {
		return st, err
	}
	defer syscall.Close(fd)
	err = syscall.Fstat(fd, &st)
	return st, err
}

func unlinkFiles(directory string, names []string, removeDir bool) error {
	fd, err := syscall.Open(directory, dirFlags, 0)
	if err != nil {
		if errors.Is(err, syscall.ENOENT) {
			return nil
		}
		return err
	}
	var failure error
	for _, name := range names {
		if err := syscall.Unlinkat(fd, name); err != nil {
			if !errors.Is(err, syscall.ENOENT) {
				failure = err
			}
		}
	}
	_ = syscall.Close(fd)
	if failure != nil {
		return failure
	}
	if removeDir {
		return syscall.Rmdir(directory)
	}
	return nil
}

type SlotFiles struct {
	vmDir       string
	credentials string
	staging     string
	uid         int
	gid         int
	// Root-only (0700 root, files 0400 root): virtiofsd (root) serves it; QEMU's user never reads it.
	// Always cleaned (scrub, withdraw), the sccache names included even where this host
	// never delivers them, so turning delivery off never strands delivered keys. Builds
	// before HOM-32 PR 12 lack those names: drain and scrub before rolling back past it.
	trustDir string
	// Whether this slot's guest has the trust share: then stage creates it and deliver may fill it.
	deliverEnabled bool
	fixedPilot     bool
	// Whether this host has a second SNAT source for delivered runs.
	trustedEgress bool
	// Whether this slot stages sccache-ro-credentials into credDir (defaulting to none\n on 5-field stage).
	sccacheRO bool
	fstatvfs  FstatvfsFunc
	renameat  RenameatFunc
}

func newSlotFiles(
	vmDir, credDir string,
	uid, gid int,
	trustDir string,
	deliver, fixedPilot, trustedEgress, sccacheRO bool,
	fstatvfs FstatvfsFunc,
	renameat RenameatFunc,
) *SlotFiles {
	cleanVM := filepath.Clean(vmDir)
	cleanCred := filepath.Clean(credDir)
	cleanTrust := filepath.Clean(trustDir)
	staging := filepath.Join(filepath.Dir(cleanCred), "."+filepath.Base(cleanCred)+".staging")
	if fstatvfs == nil {
		fstatvfs = defaultFstatvfs
	}
	if renameat == nil {
		renameat = syscall.Renameat
	}
	return &SlotFiles{
		vmDir:          cleanVM,
		credentials:    cleanCred,
		staging:        staging,
		uid:            uid,
		gid:            gid,
		trustDir:       cleanTrust,
		deliverEnabled: deliver,
		fixedPilot:     fixedPilot,
		trustedEgress:  trustedEgress,
		sccacheRO:      sccacheRO,
		fstatvfs:       fstatvfs,
		renameat:       renameat,
	}
}

// delivered reports whether both credentials are in place as deliver leaves them: nonempty regular files.
func (f *SlotFiles) delivered() bool {
	fd, err := syscall.Open(f.trustDir, dirFlags, 0)
	if err != nil {
		return false
	}
	defer syscall.Close(fd)
	for _, name := range trustFiles {
		info, err := lstatAt(fd, name)
		if err != nil {
			return false
		}
		if (info.Mode&syscall.S_IFMT) != syscall.S_IFREG || info.Size == 0 {
			return false
		}
	}
	return true
}

func (f *SlotFiles) requireFreeSpace(minFreeBytes uint64) error {
	fd, err := syscall.Open(f.vmDir, dirFlags, 0)
	if err != nil {
		return newSlotError("disk-space-check")
	}
	space, statErr := f.fstatvfs(fd)
	_ = syscall.Close(fd)
	if statErr != nil {
		return newSlotError("disk-space-check")
	}
	hi, lo := bits.Mul64(space.Bavail, space.Frsize)
	if hi == 0 && lo < minFreeBytes {
		return newSlotError("disk-space-low")
	}
	return nil
}

func (f *SlotFiles) scrub() error {
	type target struct {
		dir    string
		names  []string
		remove bool
	}
	failed := false
	for _, t := range []target{
		{f.vmDir, images, false},
		{f.credentials, credentials, true},
		{f.staging, credentials, true},
		{f.trustDir, trustNames, true},
	} {
		if err := unlinkFiles(t.dir, t.names, t.remove); err != nil {
			failed = true
		}
	}
	if failed {
		return newSlotError("scrub-failed")
	}
	return nil
}

// withdraw removes delivered credentials, keeping the directory a running slot may still be serving.
func (f *SlotFiles) withdraw() error {
	if err := unlinkFiles(f.trustDir, trustNames, false); err != nil {
		return newSlotError("withdraw-failed")
	}
	return nil
}

// deliver atomically places each credential (0400, owned by slotctl: root) in the existing trust dir.
func (f *SlotFiles) deliver(secrets map[string][]byte) error {
	fd, err := syscall.Open(f.trustDir, dirFlags, 0)
	if err != nil {
		return newSlotError("trust-dir-missing")
	}
	defer syscall.Close(fd)

	var info syscall.Stat_t
	if err := syscall.Fstat(fd, &info); err != nil {
		return newSlotError("deliver-failed")
	}
	if info.Uid != uint32(os.Geteuid()) || (info.Mode&0o7777) != 0o700 {
		return newSlotError("trust-dir-unsafe")
	}

	order := make([]string, 0, len(trustFiles)+1)
	order = append(order, trustFiles...)
	order = append(order, sccacheFile)

	for _, name := range order {
		secret, ok := secrets[name]
		if !ok {
			continue
		}
		temporary := "." + name + ".tmp"
		if err := syscall.Unlinkat(fd, temporary); err != nil && !errors.Is(err, syscall.ENOENT) {
			return newSlotError("deliver-failed")
		}
		out, err := syscall.Openat(fd, temporary, syscall.O_WRONLY|syscall.O_CREAT|syscall.O_EXCL|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0o400)
		if err != nil {
			return newSlotError("deliver-failed")
		}
		writeErr := writeAllFD(out, secret)
		syncErr := syscall.Fsync(out)
		closeErr := syscall.Close(out)
		if writeErr != nil || syncErr != nil || closeErr != nil {
			return newSlotError("deliver-failed")
		}
		if err := f.renameat(fd, temporary, fd, name); err != nil {
			return newSlotError("deliver-failed")
		}
	}
	if err := syscall.Fsync(fd); err != nil {
		return newSlotError("deliver-failed")
	}
	return nil
}

func (f *SlotFiles) stage(runnerUUID, token, handle, url, label, sccacheRO string) error {
	if f.deliverEnabled {
		// Fresh and empty for every boot: virtiofsd needs it to exist when the slot starts.
		if err := syscall.Mkdir(f.trustDir, 0o700); err != nil {
			return newSlotError("trust-dir-create-failed")
		}
	}
	if err := syscall.Mkdir(f.staging, 0o700); err != nil {
		return newSlotError("stage-failed")
	}
	values := []string{runnerUUID, token, handle}
	if !f.fixedPilot {
		values = append(values, url, label)
		if f.sccacheRO {
			values = append(values, sccacheRO)
		}
	}
	for i, value := range values {
		name := credentials[i]
		fd, err := syscall.Open(filepath.Join(f.staging, name), syscall.O_WRONLY|syscall.O_CREAT|syscall.O_EXCL|syscall.O_CLOEXEC, 0o400)
		if err != nil {
			return newSlotError("stage-failed")
		}
		chownErr := syscall.Fchown(fd, f.uid, f.gid)
		var writeErr error
		if chownErr == nil {
			writeErr = writeAllFD(fd, []byte(value))
		}
		closeErr := syscall.Close(fd)
		if chownErr != nil || writeErr != nil || closeErr != nil {
			return newSlotError("stage-failed")
		}
	}
	if err := syscall.Chown(f.staging, f.uid, f.gid); err != nil {
		return newSlotError("stage-failed")
	}
	if err := syscall.Rename(f.staging, f.credentials); err != nil {
		return newSlotError("stage-failed")
	}
	return nil
}

type observeOutput struct {
	VM      [2]any   `json:"vm"`
	Support [][2]any `json:"support"`
	Again   [2]any   `json:"again"`
	Run     *string  `json:"run"`
	Paused  *bool    `json:"paused,omitempty"`
}

// Slot implements the verbs. Each checks its own input; nothing here trusts the caller.
type Slot struct {
	systemctl *Systemctl
	files     *SlotFiles
	pauseFile string
}

func (s *Slot) hostPaused() *bool {
	if s.pauseFile == "" {
		return nil
	}
	var dirSt syscall.Stat_t
	if err := syscall.Lstat(filepath.Dir(s.pauseFile), &dirSt); err != nil || (dirSt.Mode&syscall.S_IFMT) != syscall.S_IFDIR {
		// Parent directory is created by systemd-tmpfiles before slotctl runs; if missing or
		// not a real directory, fail closed so new claims stop while observe still succeeds.
		p := true
		return &p
	}
	var st syscall.Stat_t
	err := syscall.Lstat(s.pauseFile, &st)
	if err == nil {
		p := true
		return &p
	}
	if errors.Is(err, syscall.ENOENT) {
		p := false
		return &p
	}
	// Any error other than ENOENT (e.g. EACCES, ENOTDIR, ELOOP) fails closed so new claims stop
	// while observe still succeeds to monitor or scrub a running VM.
	p := true
	return &p
}

func (s *Slot) observe(current *string) (observeOutput, error) {
	vmIdle, vmRes, err := s.systemctl.observe(s.systemctl.vm)
	if err != nil {
		return observeOutput{}, err
	}
	support := make([][2]any, 0, len(s.systemctl.support))
	for _, unit := range s.systemctl.support {
		unitIdle, err := s.systemctl.idle(unit)
		if err != nil {
			return observeOutput{}, err
		}
		support = append(support, [2]any{unit, unitIdle})
	}
	// Again after the support units: a start queued meanwhile must show before any cleanup.
	againIdle, againRes, err := s.systemctl.observe(s.systemctl.vm)
	if err != nil {
		return observeOutput{}, err
	}
	return observeOutput{
		VM:      [2]any{vmIdle, vmRes},
		Support: support,
		Again:   [2]any{againIdle, againRes},
		Run:     current,
		Paused:  s.hostPaused(),
	}, nil
}

func (s *Slot) checkSpace(minFreeBytes uint64) error {
	return s.files.requireFreeSpace(minFreeBytes)
}

func (s *Slot) start(minFreeBytes uint64, runName string) error {
	if err := s.checkSpace(minFreeBytes); err != nil {
		return err
	}
	isIdle, err := s.systemctl.idle(s.systemctl.vm)
	if err != nil {
		return err
	}
	if !isIdle {
		return newSlotError("vm-not-stopped")
	}
	// Leave the timer in place even if the start reply is lost.
	if err := s.systemctl.armExpiry(runName); err != nil {
		// Regardless of the timer result, we have not asked PID 1 to start the VM.
		return newSlotError("watchdog-arm-failed")
	}
	return s.systemctl.start()
}

func (s *Slot) stop(runName string) error {
	isIdle, err := s.systemctl.idle(s.systemctl.vm)
	if err != nil {
		return err
	}
	if isIdle {
		return s.systemctl.disarmExpiry(runName)
	}
	// A queued stop is not a stopped VM. Keep the watchdog until
	// the idle stop/scrub path can safely cancel it.
	return s.systemctl.stop()
}

func (s *Slot) stage(payload any, saveRun func() error) error {
	obj, ok := payload.(map[string]any)
	if !ok {
		return &UsageError{}
	}
	hasBase := len(obj) == 5
	hasWithRO := s.files.sccacheRO && len(obj) == 6
	if !hasBase && !hasWithRO {
		return &UsageError{}
	}
	uuidVal, ok1 := obj["uuid"].(string)
	tokenVal, ok2 := obj["token"].(string)
	handleVal, ok3 := obj["handle"].(string)
	urlVal, ok4 := obj["url"].(string)
	labelVal, ok5 := obj["label"].(string)
	if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 {
		return &UsageError{}
	}
	roVal := ""
	if s.files.sccacheRO {
		roVal = sccacheRONone
	}
	if hasWithRO {
		rawRO, okRO := obj[sccacheROFile].(string)
		if !okRO || !trustShapes[sccacheFile].MatchString(rawRO) {
			return &UsageError{}
		}
		roVal = rawRO
	}
	if !matches(uuidRe, uuidVal) ||
		!matches(tokenRe, tokenVal) ||
		!handleOK(handleVal) ||
		!slices.Contains(forgeURLs, urlVal) ||
		!matches(labelNameRe, labelVal) ||
		(s.files.fixedPilot && (urlVal != forgeURLs[0] || labelVal != "nix-eph")) {
		return &UsageError{}
	}
	if err := saveRun(); err != nil {
		return err
	}
	return s.files.stage(uuidVal, tokenVal, handleVal, urlVal, labelVal, roVal)
}

func (s *Slot) cleanEgress() error {
	// End the trusted source if this host has one; report a failure only after the caller's cleanup.
	if !s.files.trustedEgress {
		return nil
	}
	return s.systemctl.cleanEgress()
}

func (s *Slot) scrub(runName *string) error {
	// The caller checked too, but the images and credentials go only once the VM is down.
	isIdle, err := s.systemctl.idle(s.systemctl.vm)
	if err != nil {
		return err
	}
	if !isIdle {
		return newSlotError("vm-not-stopped")
	}
	if runName != nil {
		if err := s.systemctl.disarmExpiry(*runName); err != nil {
			return err
		}
	}
	failure := s.cleanEgress()
	if err := s.files.scrub(); err != nil {
		return err
	}
	return failure
}

func (s *Slot) deliver(payload any, runName string) error {
	obj, ok := payload.(map[string]any)
	if !ok {
		return &UsageError{}
	}
	hasBase := len(obj) == len(trustFiles)
	hasWithSccache := s.files.trustedEgress && len(obj) == len(trustFiles)+1
	if !hasBase && !hasWithSccache {
		return &UsageError{}
	}
	for _, req := range trustFiles {
		if _, exists := obj[req]; !exists {
			return &UsageError{}
		}
	}
	if hasWithSccache {
		if _, exists := obj[sccacheFile]; !exists {
			return &UsageError{}
		}
	}

	secrets := make(map[string][]byte, len(obj))
	for name, rawVal := range obj {
		encoded, ok := rawVal.(string)
		if !ok || strings.ContainsAny(encoded, "\r\n") {
			return &UsageError{}
		}
		decoded, err := base64.StdEncoding.DecodeString(encoded)
		if err != nil {
			return &UsageError{}
		}
		shape := trustShapes[name]
		if shape == nil || !shape.Match(decoded) {
			return &UsageError{}
		}
		secrets[name] = decoded
	}

	if !s.files.deliverEnabled {
		return newSlotError("no-trust-share")
	}
	// Don't populate the share before trust preflight or while its stop hook is removing it.
	isRunning, err := s.systemctl.running(s.systemctl.vm)
	if err != nil {
		return err
	}
	if !isRunning {
		return newSlotError("vm-not-running")
	}
	if err := s.files.deliver(secrets); err != nil {
		return err
	}
	return s.systemctl.disarmExpiry(runName)
}

func (s *Slot) withdraw() error {
	// The source first: nothing may leave from it once the credentials are gone.
	failure := s.cleanEgress()
	if err := s.files.withdraw(); err != nil {
		return err
	}
	return failure
}

func (s *Slot) egressTrusted() error {
	if !s.files.trustedEgress {
		return newSlotError("no-trusted-egress")
	}
	if !s.files.deliverEnabled {
		return newSlotError("no-trust-share")
	}
	isRunning, err := s.systemctl.running(s.systemctl.vm)
	if err != nil {
		return err
	}
	if !isRunning {
		return newSlotError("vm-not-running")
	}
	// Only a run the dispatcher has resolved as trusted and delivered to.
	if !s.files.delivered() {
		return newSlotError("egress-not-delivered")
	}
	return s.systemctl.startEgress()
}

func requirePrivateFile(fd int, code string) error {
	var info syscall.Stat_t
	if err := syscall.Fstat(fd, &info); err != nil {
		return newSlotError(code)
	}
	if (info.Mode&syscall.S_IFMT) != syscall.S_IFREG ||
		info.Uid != uint32(os.Geteuid()) ||
		(info.Mode&0o7777) != 0o600 ||
		uint64(info.Nlink) != 1 {
		return newSlotError(code)
	}
	return nil
}

// acquireLock locks the inode created by tmpfiles. No write access to the shared lock directory.
func acquireLock(parent int, slot string, lockWait time.Duration) (int, error) {
	var info syscall.Stat_t
	if err := syscall.Fstat(parent, &info); err != nil {
		return -1, newSlotError("slot-lock")
	}
	if info.Uid != uint32(os.Geteuid()) || (info.Mode&0o022) != 0 {
		return -1, newSlotError("slot-lock")
	}

	fd, err := syscall.Openat(parent, slot+".lock", syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
	if err != nil {
		return -1, newSlotError("slot-lock")
	}
	locked := false
	defer func() {
		if !locked {
			_ = syscall.Close(fd)
		}
	}()

	if err := requirePrivateFile(fd, "slot-lock"); err != nil {
		return -1, err
	}

	deadline := time.Now().Add(lockWait)
	for {
		err := syscall.Flock(fd, syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			locked = true
			return fd, nil
		}
		if errors.Is(err, syscall.EINTR) {
			continue
		}
		if errors.Is(err, syscall.EWOULDBLOCK) || errors.Is(err, syscall.EAGAIN) {
			remaining := time.Until(deadline)
			if remaining <= 0 {
				return -1, newSlotError("slot-busy")
			}
			time.Sleep(min(50*time.Millisecond, remaining))
			continue
		}
		return -1, newSlotError("slot-lock")
	}
}

// RunMarker manages private slot state read and updated only under the canonical slot lock.
type RunMarker struct {
	parent  int
	name    string
	pattern *regexp.Regexp
}

func newRunMarker(parent int, slot string) *RunMarker {
	return &RunMarker{
		parent:  parent,
		name:    slot + ".run",
		pattern: runPattern(slot),
	}
}

func (m *RunMarker) read() (*string, error) {
	fd, err := syscall.Openat(m.parent, m.name, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
	if err != nil {
		if errors.Is(err, syscall.ENOENT) {
			return nil, nil
		}
		return nil, newSlotError("run-marker")
	}
	defer syscall.Close(fd)

	if err := requirePrivateFile(fd, "run-marker"); err != nil {
		return nil, err
	}
	raw, err := readLimitFD(fd, maxRun+1)
	if err != nil {
		return nil, newSlotError("run-marker")
	}
	for _, b := range raw {
		if b >= 0x80 {
			return nil, newSlotError("run-marker")
		}
	}
	value := string(raw)
	if !matches(m.pattern, value) {
		return nil, newSlotError("run-marker")
	}
	return &value, nil
}

func (m *RunMarker) save(runName string) error {
	temporary := "." + m.name + ".tmp"
	// A prior process may have died before rename. The directory is protected and locked.
	if err := syscall.Unlinkat(m.parent, temporary); err != nil && !errors.Is(err, syscall.ENOENT) {
		return newSlotError("run-marker")
	}
	fd, err := syscall.Openat(m.parent, temporary, syscall.O_WRONLY|syscall.O_CREAT|syscall.O_EXCL|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0o600)
	if err != nil {
		return newSlotError("run-marker")
	}
	writeErr := writeAllFD(fd, []byte(runName))
	syncErr := syscall.Fsync(fd)
	closeErr := syscall.Close(fd)
	if writeErr != nil || syncErr != nil || closeErr != nil {
		return newSlotError("run-marker")
	}
	if err := syscall.Renameat(m.parent, temporary, m.parent, m.name); err != nil {
		return newSlotError("run-marker")
	}
	return nil
}

func (m *RunMarker) clear() error {
	if err := syscall.Unlinkat(m.parent, m.name); err != nil && !errors.Is(err, syscall.ENOENT) {
		return newSlotError("run-marker")
	}
	return nil
}
