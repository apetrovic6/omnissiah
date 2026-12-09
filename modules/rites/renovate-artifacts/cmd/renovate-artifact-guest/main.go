package main

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"syscall"

	"renovate-artifacts/internal/proto"
)

var (
	fakeHash = []byte("sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")

	storePathLineRe = regexp.MustCompile(`(?m)^/nix/store/[a-z0-9]{32}-[A-Za-z0-9._+?-]+$`)

	ncpsMissHints = [][]byte{
		[]byte("helm-chart"),
		[]byte("helm pull"),
		[]byte("chart repository"),
		[]byte("Could not resolve host"),
		[]byte("no such host"),
		[]byte("Temporary failure in name resolution"),
		[]byte("network is unreachable"),
		[]byte("403 Forbidden"),
		[]byte("Failed to connect"),
	}
)

type guestEnv struct {
	workDir      string
	requestDev   string
	responseDev  string
	caPath       string
	runCommandFn func(workDir string, capture bool, check bool, argv ...string) (int, []byte, error)
}

func defaultEnv() guestEnv {
	return guestEnv{
		workDir:      "/work",
		requestDev:   "/dev/artifact-request",
		responseDev:  "/dev/artifact-response",
		caPath:       "/work/worker-ca.pem",
		runCommandFn: runCommand,
	}
}

func runCommand(workDir string, capture bool, check bool, argv ...string) (int, []byte, error) {
	// The untrusted project can print arbitrary output. Keep diagnostics on the
	// guest disk and relay only a bounded tail, never the VM console or job data.
	logFile, err := os.CreateTemp(workDir, "cmd-log-*")
	if err != nil {
		return -1, nil, err
	}
	defer func() {
		name := logFile.Name()
		_ = logFile.Close()
		_ = os.Remove(name)
	}()

	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.Stdout = logFile
	cmd.Stderr = logFile
	runErr := cmd.Run()

	exitCode := 0
	if runErr != nil {
		var ee *exec.ExitError
		if errors.As(runErr, &ee) {
			exitCode = ee.ExitCode()
		} else {
			return -1, nil, runErr
		}
	}

	if capture || (exitCode != 0 && check) {
		size, err := logFile.Seek(0, io.SeekCurrent)
		if err != nil {
			return exitCode, nil, err
		}
		start := size - 32768
		if start < 0 {
			start = 0
		}
		if _, err := logFile.Seek(start, io.SeekStart); err != nil {
			return exitCode, nil, err
		}
		detail, err := io.ReadAll(logFile)
		if err != nil {
			return exitCode, nil, err
		}
		if exitCode != 0 && check {
			tail := detail
			if len(tail) > 1500 {
				tail = tail[len(tail)-1500:]
			}
			return exitCode, detail, fmt.Errorf("%s exited %d: %s", argv[0], exitCode, string(tail))
		}
		return exitCode, detail, nil
	}
	return exitCode, nil, nil
}

func (e guestEnv) run(capture, check bool, argv ...string) (int, []byte, error) {
	return e.runCommandFn(e.workDir, capture, check, argv...)
}

func (e guestEnv) nix(capture, check bool, command string, args ...string) (int, []byte, error) {
	argv := append([]string{"nix", "--option", "accept-flake-config", "false", command, "--no-update-lock-file"}, args...)
	return e.run(capture, check, argv...)
}

func formatRenderNixError(exitCode int, out []byte) error {
	tail := out
	if len(tail) > 1200 {
		tail = tail[len(tail)-1200:]
	}
	failedBuild := bytes.Contains(out, []byte("Cannot build '/nix/store/")) ||
		bytes.Contains(out, []byte("builder for '/nix/store/")) ||
		bytes.Contains(out, []byte("build of '/nix/store/"))
	if failedBuild {
		for _, hint := range ncpsMissHints {
			if bytes.Contains(out, hint) {
				return fmt.Errorf(
					"render failed: chart or FOD missing from ncps "+
						"(wait for trusted master CI to populate ncps after a flake.lock bump): %s",
					string(tail),
				)
			}
		}
	}
	return fmt.Errorf("nix exited %d: %s", exitCode, string(tail))
}

func (e guestEnv) renderNix(command string, args ...string) error {
	code, out, err := e.nix(true, false, command, args...)
	if err != nil {
		return err
	}
	if code != 0 {
		return formatRenderNixError(code, out)
	}
	return nil
}

func materialize(rootFD int, name string, kind byte, data []byte) error {
	dirFD, leaf, err := proto.ParentAt(rootFD, name, kind != proto.KindDelete)
	if err != nil {
		return err
	}
	defer syscall.Close(dirFD)

	switch kind {
	case proto.KindDelete:
		return proto.UnlinkAt(dirFD, leaf)
	case proto.KindSymlink:
		if err := proto.SafeLink(name, data); err != nil {
			return err
		}
		return proto.SymlinkAt(string(data), dirFD, leaf)
	default:
		var perm uint32 = 0o644
		if kind == proto.KindExecutable {
			perm = 0o755
		}
		return proto.WriteFileAt(
			dirFD,
			leaf,
			data,
			syscall.O_WRONLY|syscall.O_CREAT|syscall.O_TRUNC|syscall.O_NOFOLLOW,
			perm,
		)
	}
}

func manifestPaths() ([]string, error) {
	// Verify every prefix component up to RenderRoot is an ordinary directory,
	// never a symlink.
	segs := strings.Split(proto.RenderRoot, "/")
	cur := ""
	for _, seg := range segs {
		if cur == "" {
			cur = seg
		} else {
			cur = cur + "/" + seg
		}
		info, err := os.Lstat(cur)
		if err != nil || !info.IsDir() || (info.Mode()&os.ModeSymlink) != 0 {
			return nil, errors.New("renderer did not create an ordinary manifest directory")
		}
	}

	var out []string
	var walk func(relDir string) error
	walk = func(relDir string) error {
		entries, err := os.ReadDir(relDir)
		if err != nil {
			return err
		}
		for _, entry := range entries {
			full := relDir + "/" + entry.Name()
			if entry.Type()&os.ModeSymlink != 0 {
				// Reject symlink directories explicitly; file symlinks are
				// checked by ReadRegular (for consistent diagnostic text)
				// unless they point at directories or fail output_name.
				info, statErr := os.Stat(full)
				if statErr == nil && info.IsDir() {
					return errors.New("renderer returned a manifest directory symlink")
				}
				ok, err := proto.OutputName(proto.OpRender, full)
				if err != nil {
					return err
				}
				if !ok {
					return fmt.Errorf("unexpected render output: %s", full)
				}
				out = append(out, full)
				continue
			}
			if entry.IsDir() {
				if err := walk(full); err != nil {
					return err
				}
				continue
			}
			ok, err := proto.OutputName(proto.OpRender, full)
			if err != nil {
				return err
			}
			if !ok {
				return fmt.Errorf("unexpected render output: %s", full)
			}
			out = append(out, full)
		}
		return nil
	}
	if err := walk(proto.RenderRoot); err != nil {
		return nil, err
	}
	sort.Strings(out)
	return out, nil
}

func (e guestEnv) render(rootFD int, originals []proto.Record) ([]proto.Record, error) {
	type savedFile struct {
		kind byte
		data []byte
	}
	pending := make(map[string]savedFile, len(originals))
	for _, orig := range originals {
		dirFD, leaf, err := proto.ParentAt(rootFD, orig.Name, false)
		if err != nil {
			return nil, err
		}
		kind, data, err := proto.ReadRegular(dirFD, leaf)
		_ = syscall.Close(dirFD)
		if err != nil {
			return nil, err
		}
		pending[orig.Name] = savedFile{kind: kind, data: data}
		if err := materialize(rootFD, orig.Name, orig.Kind, orig.Data); err != nil {
			return nil, err
		}
	}

	if _, _, err := e.run(false, true, "git", "init", "-q", "--initial-branch=artifact-base"); err != nil {
		return nil, err
	}
	if _, _, err := e.run(false, true, "git", "add", "--force", "--all"); err != nil {
		return nil, err
	}
	if _, _, err := e.run(false, true, "git", "-c", "user.name=Artifact snapshot", "-c", "user.email=artifact@invalid", "commit", "-qm", "Isolated artifact input"); err != nil {
		return nil, err
	}

	basePaths, err := manifestPaths()
	if err != nil {
		return nil, err
	}
	oldHashes := make(map[string][32]byte, len(basePaths))
	for _, name := range basePaths {
		dirFD, leaf, err := proto.ParentAt(rootFD, name, false)
		if err != nil {
			return nil, err
		}
		kind, data, err := proto.ReadRegular(dirFD, leaf)
		_ = syscall.Close(dirFD)
		if err != nil {
			return nil, err
		}
		if kind != proto.KindRegular {
			return nil, fmt.Errorf("executable base manifest: %s", name)
		}
		oldHashes[name] = sha256.Sum256(data)
	}

	const drift = ".#nixidyChecks.x86_64-linux.prod"
	// A stale baseline must not be absorbed into an unrelated Renovate change.
	if err := e.renderNix("build", "--no-link", drift); err != nil {
		return nil, err
	}

	pendingNames := make([]string, 0, len(pending))
	for name := range pending {
		pendingNames = append(pendingNames, name)
	}
	sort.Strings(pendingNames)
	for _, name := range pendingNames {
		s := pending[name]
		if err := materialize(rootFD, name, s.kind, s.data); err != nil {
			return nil, err
		}
	}
	gitAddArgs := append([]string{"git", "add", "--force", "--"}, pendingNames...)
	if _, _, err := e.run(false, true, gitAddArgs...); err != nil {
		return nil, err
	}
	if err := e.renderNix("run", ".#render-prod"); err != nil {
		return nil, err
	}

	afterPaths, err := manifestPaths()
	if err != nil {
		return nil, err
	}
	var records []proto.Record
	total := 4 + proto.HeaderSize
	for _, name := range afterPaths {
		dirFD, leaf, err := proto.ParentAt(rootFD, name, false)
		if err != nil {
			return nil, err
		}
		kind, data, err := proto.ReadRegular(dirFD, leaf)
		_ = syscall.Close(dirFD)
		if err != nil {
			return nil, err
		}
		if kind != proto.KindRegular {
			return nil, fmt.Errorf("executable render output: %s", name)
		}
		sum := sha256.Sum256(data)
		prev, existed := oldHashes[name]
		delete(oldHashes, name)
		if !existed || prev != sum {
			total += proto.HeaderSize + len(name) + len(data)
			if total > proto.ReplyLimit {
				return nil, errors.New("renderer output exceeds byte cap")
			}
			records = append(records, proto.Record{Name: name, Kind: proto.KindRegular, Data: data})
		}
	}

	// Stage only authorized outputs inside the guest, including additions and
	// deletions; a Git flake otherwise omits new files from the drift check.
	if _, _, err := e.run(false, true, "git", "add", "--force", "--all", "--", proto.RenderRoot); err != nil {
		return nil, err
	}
	if err := e.renderNix("build", "--no-link", drift); err != nil {
		return nil, err
	}

	deleted := make([]string, 0, len(oldHashes))
	for name := range oldHashes {
		deleted = append(deleted, name)
	}
	sort.Strings(deleted)
	for _, name := range deleted {
		records = append(records, proto.Record{Name: name, Kind: proto.KindDelete})
	}
	return records, nil
}

func parseProviderHashMismatch(provider string, out []byte) ([]byte, error) {
	drvName := regexp.QuoteMeta("opentofu-fetch-provider-spec-" + strings.ReplaceAll(provider, "/", "-"))
	re := regexp.MustCompile(
		`hash mismatch in fixed-output derivation '/nix/store/[a-z0-9]+-` + drvName +
			`\.drv':\s*specified:\s*` + regexp.QuoteMeta(string(fakeHash)) +
			`\s*got:\s*(sha256-[A-Za-z0-9+/]{43}=)`,
	)
	m := re.FindSubmatch(out)
	if m == nil {
		tail := out
		if len(tail) > 1000 {
			tail = tail[len(tail)-1000:]
		}
		return nil, fmt.Errorf("expected a hash mismatch for %s: %s", provider, string(tail))
	}
	return append([]byte(nil), m[1]...), nil
}

func (e guestEnv) tofu(originals []proto.Record) ([]proto.Record, error) {
	if len(originals) != 1 || originals[0].Name != proto.TofuFile || originals[0].Kind != proto.KindRegular {
		return nil, errors.New("invalid provider original")
	}
	before := originals[0].Data
	current, err := os.ReadFile(proto.TofuFile)
	if err != nil {
		return nil, err
	}
	pin, err := proto.ProviderChange(before, current)
	if err != nil {
		return nil, err
	}
	if err := os.WriteFile(proto.TofuFile, proto.ReplaceSpan(current, pin.HashSp, fakeHash), 0o644); err != nil {
		return nil, err
	}

	target := fmt.Sprintf(`.#tofunix.offline.sources."%s"`, pin.Name)
	code, mismatchOut, err := e.nix(true, false, "build", "--no-link", target)
	if err != nil {
		return nil, err
	}
	if code == 0 {
		return nil, fmt.Errorf("expected a hash mismatch for %s", pin.Name)
	}
	gotHash, err := parseProviderHashMismatch(pin.Name, mismatchOut)
	if err != nil {
		return nil, err
	}

	updated := proto.ReplaceSpan(current, pin.HashSp, gotHash)
	if err := os.WriteFile(proto.TofuFile, updated, 0o644); err != nil {
		return nil, err
	}
	_, builtOut, err := e.nix(true, true, "build", "--no-link", "--print-out-paths", ".#tofunix.offline")
	if err != nil {
		return nil, err
	}
	paths := storePathLineRe.FindAll(builtOut, -1)
	if len(paths) != 1 {
		return nil, errors.New("expected one offline output path")
	}
	lockAbs, err := filepath.Abs(proto.LockFile)
	if err != nil {
		return nil, err
	}
	if _, _, err := e.run(false, true, string(paths[0])+"/bin/tofunix-offline", "lock", lockAbs); err != nil {
		return nil, err
	}
	lockBytes, err := os.ReadFile(proto.LockFile)
	if err != nil {
		return nil, err
	}
	return []proto.Record{
		{Name: proto.TofuFile, Kind: proto.KindRegular, Data: updated},
		{Name: proto.LockFile, Kind: proto.KindRegular, Data: lockBytes},
	}, nil
}

type countingReader struct {
	r io.Reader
	n int64
}

func (c *countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += int64(n)
	return n, err
}

func (e guestEnv) execute() error {
	checkoutDir := filepath.Join(e.workDir, "checkout")
	if err := os.Mkdir(checkoutDir, 0o755); err != nil {
		return err
	}
	if err := os.Chdir(checkoutDir); err != nil {
		return err
	}
	rootFD, err := syscall.Open(".", syscall.O_RDONLY|syscall.O_DIRECTORY|syscall.O_CLOEXEC, 0)
	if err != nil {
		return err
	}
	defer syscall.Close(rootFD)

	reqFile, err := os.Open(e.requestDev)
	if err != nil {
		return err
	}
	cr := &countingReader{r: bufio.NewReader(reqFile)}
	caLenRaw, err := proto.ReadExact(cr, 2)
	if err != nil {
		_ = reqFile.Close()
		return err
	}
	caLen := int(binary.BigEndian.Uint16(caLenRaw))
	if caLen <= 0 || caLen > 8192 {
		_ = reqFile.Close()
		return errors.New("invalid proxy CA")
	}
	caBytes, err := proto.ReadExact(cr, caLen)
	if err != nil {
		_ = reqFile.Close()
		return err
	}
	if err := os.WriteFile(e.caPath, caBytes, 0o644); err != nil {
		_ = reqFile.Close()
		return err
	}
	magic, err := proto.ReadExact(cr, 4)
	if err != nil || string(magic) != "REQ1" {
		_ = reqFile.Close()
		return errors.New("invalid request magic")
	}
	opByte, err := proto.ReadExact(cr, 1)
	if err != nil || int(opByte[0]) >= len(proto.Operations) {
		_ = reqFile.Close()
		return errors.New("invalid operation")
	}
	op := proto.Operations[opByte[0]]

	files, err := proto.Decode(cr, proto.RequestLimit-5, map[byte]bool{
		proto.KindRegular:    true,
		proto.KindExecutable: true,
		proto.KindSymlink:    true,
	})
	if err != nil {
		_ = reqFile.Close()
		return err
	}
	for _, f := range files {
		if err := materialize(rootFD, f.Name, f.Kind, f.Data); err != nil {
			_ = reqFile.Close()
			return err
		}
	}
	remBudget := int64(proto.RequestLimit+2+caLen) - cr.n
	originals, err := proto.Decode(cr, remBudget, map[byte]bool{
		proto.KindRegular: true,
		proto.KindDelete:  true,
	})
	_ = reqFile.Close()
	if err != nil {
		return err
	}

	var records []proto.Record
	if op == proto.OpRender {
		records, err = e.render(rootFD, originals)
	} else {
		records, err = e.tofu(originals)
	}
	if err != nil {
		return err
	}

	respFile, err := os.OpenFile(e.responseDev, os.O_WRONLY, 0)
	if err != nil {
		return err
	}
	bw := bufio.NewWriter(respFile)
	if err := proto.WriteReply(bw, records); err != nil {
		_ = respFile.Close()
		return err
	}
	if err := bw.Flush(); err != nil {
		_ = respFile.Close()
		return err
	}
	return respFile.Close()
}

func main() {
	env := defaultEnv()
	if err := env.execute(); err != nil {
		if respFile, openErr := os.OpenFile(env.responseDev, os.O_WRONLY, 0); openErr == nil {
			_ = proto.WriteErr(respFile, err.Error())
			_ = respFile.Close()
		}
		os.Exit(1)
	}
}
