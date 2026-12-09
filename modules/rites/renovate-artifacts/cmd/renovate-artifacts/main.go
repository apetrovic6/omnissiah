package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"

	"renovate-artifacts/internal/proto"
)

type Config struct {
	Git           string `json:"git"`
	BrokerSocket  string `json:"broker_socket"`
	ClientSeconds int    `json:"client_seconds"`
}

const gitOutputLimit = 8 * 1024 * 1024

var (
	gitModes = map[string]byte{
		"100644": proto.KindRegular,
		"100755": proto.KindExecutable,
		"120000": proto.KindSymlink,
	}

	tagPattern = `v?[0-9][A-Za-z0-9_.-]*`
	imageRe    = regexp.MustCompile(
		`(?m)^([ \t]*image[ \t]*=[ \t]*"[a-z0-9][a-z0-9._/-]*(?::[0-9]+/[a-z0-9._/-]+)?:)` +
			tagPattern + `(?:@sha256:[a-f0-9]{64})?(";)`,
	)
	repositoryTagRe = regexp.MustCompile(
		`(?m)^([ \t]*repository[ \t]*=[ \t]*"[a-z0-9][a-z0-9._/-]*";[ \t]*` +
			`(?:\r?\n[ \t]*#[^\r\n]*)*\r?\n[ \t]*tag[ \t]*=[ \t]*")` + tagPattern + `(";)`,
	)
	bareTagRe = regexp.MustCompile(
		`(?m)^([ \t]*(?:image\.tag|imageTag|tag)[ \t]*=[ \t]*")` + tagPattern + `(";)`,
	)

	repositoryTagFiles = map[string]bool{
		"augur/glances/default.nix":         true,
		"cogitator/obsidian/default.nix":    true,
		"munitorum/yarr/_seerr/default.nix": true,
	}
	bareTagFiles = map[string]bool{
		"cogitator/kaneo/default.nix":           true,
		"enginarium/redis-operator/default.nix": true,
		"pharos/pocket-id/default.nix":          true,
		"scriptorium/ncps/_redis-haproxy.nix":   true,
	}
)

type treeEntry struct {
	mode byte
	oid  string
	size int
}

type indexEntry struct {
	mode byte
	oid  string
}

type pendingChange struct {
	origKind byte
	previous []byte
	current  []byte
}

func normalizeRender(name string, data []byte) []byte {
	rel, ok := strings.CutPrefix(name, proto.AppRoot)
	if ok && strings.HasSuffix(name, ".nix") {
		data = imageRe.ReplaceAll(data, []byte("${1}[version]${2}"))
		if repositoryTagFiles[rel] {
			data = repositoryTagRe.ReplaceAll(data, []byte("${1}[version]${2}"))
		}
		if bareTagFiles[rel] {
			data = bareTagRe.ReplaceAll(data, []byte("${1}[version]${2}"))
		}
	}
	return data
}

func runGit(gitBin string, limit int, args ...string) ([]byte, error) {
	// Only Git object/index reads. No diff drivers, filters, fsmonitor, hooks,
	// discovery of an ancestor worktree, remote connections, or inherited config.
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	argv := append([]string{"--git-dir=.git", "--work-tree=.", "-c", "core.fsmonitor=false"}, args...)
	cmd := exec.CommandContext(ctx, gitBin, argv...)
	cmd.Env = []string{
		"GIT_CONFIG_NOSYSTEM=1",
		"GIT_CONFIG_GLOBAL=/dev/null",
		"GIT_NO_REPLACE_OBJECTS=1",
		"GIT_OPTIONAL_LOCKS=0",
		"LC_ALL=C",
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, errors.New("cannot read checkout Git data")
	}
	data, readErr := io.ReadAll(io.LimitReader(stdout, int64(limit)+1))
	if len(data) > limit {
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
		return nil, errors.New("Git snapshot exceeds its limits")
	}
	waitErr := cmd.Wait()
	if readErr != nil || waitErr != nil {
		return nil, errors.New("cannot read checkout Git data")
	}
	return data, nil
}

type nameEntry struct {
	attrs []string
	name  string
}

func parseNameEntries(blob []byte) ([]nameEntry, error) {
	if len(blob) == 0 {
		return nil, nil
	}
	rawEntries := bytes.Split(blob, []byte{0})
	if len(rawEntries) > 0 && len(rawEntries[len(rawEntries)-1]) == 0 {
		rawEntries = rawEntries[:len(rawEntries)-1]
	}
	out := make([]nameEntry, 0, len(rawEntries))
	for _, entry := range rawEntries {
		attrsRaw, pathRaw, ok := bytes.Cut(entry, []byte{'\t'})
		if !ok {
			return nil, errors.New("invalid Git listing entry")
		}
		if !proto.IsASCII(pathRaw) {
			return nil, fmt.Errorf("invalid path: %q", string(pathRaw))
		}
		name := string(pathRaw)
		if _, err := proto.Parts(name); err != nil {
			return nil, err
		}
		out = append(out, nameEntry{
			attrs: strings.Fields(string(attrsRaw)),
			name:  name,
		})
	}
	return out, nil
}

func readCheckout(gitBin string) (map[string]treeEntry, map[string]indexEntry, error) {
	info, err := os.Lstat(".git")
	if err != nil || (!info.IsDir() && !info.Mode().IsRegular()) {
		return nil, nil, errors.New("run from a Git checkout root")
	}

	treeBlob, err := runGit(gitBin, gitOutputLimit, "ls-tree", "-rlz", "HEAD")
	if err != nil {
		return nil, nil, err
	}
	treeRows, err := parseNameEntries(treeBlob)
	if err != nil {
		return nil, nil, err
	}
	tree := make(map[string]treeEntry, len(treeRows))
	for _, row := range treeRows {
		if len(row.attrs) != 4 {
			return nil, nil, fmt.Errorf("unsupported tracked Git entry: %s", row.name)
		}
		mode, ok := gitModes[row.attrs[0]]
		size, sizeErr := strconv.Atoi(row.attrs[3])
		if row.attrs[1] != "blob" || !ok || sizeErr != nil || size < 0 || size > proto.FileLimit {
			return nil, nil, fmt.Errorf("unsupported tracked Git entry: %s", row.name)
		}
		tree[row.name] = treeEntry{mode: mode, oid: row.attrs[2], size: size}
	}

	indexBlob, err := runGit(gitBin, gitOutputLimit, "ls-files", "--cached", "--stage", "-z")
	if err != nil {
		return nil, nil, err
	}
	indexRows, err := parseNameEntries(indexBlob)
	if err != nil {
		return nil, nil, err
	}
	index := make(map[string]indexEntry, len(indexRows))
	for _, row := range indexRows {
		if len(row.attrs) != 3 {
			return nil, nil, fmt.Errorf("unmerged or unsupported input: %s", row.name)
		}
		mode, ok := gitModes[row.attrs[0]]
		if _, dup := index[row.name]; dup || row.attrs[2] != "0" || !ok {
			return nil, nil, fmt.Errorf("unmerged or unsupported input: %s", row.name)
		}
		index[row.name] = indexEntry{mode: mode, oid: row.attrs[1]}
	}

	if len(index) > proto.MaxFiles {
		return nil, nil, errors.New("pending index deletions are not inputs")
	}
	for name := range tree {
		if _, ok := index[name]; !ok {
			return nil, nil, errors.New("pending index deletions are not inputs")
		}
	}
	return tree, index, nil
}

func gitBlobHash(oid string, data []byte) string {
	hdr := fmt.Sprintf("blob %d\x00", len(data))
	if len(oid) == 40 {
		h := sha1.New()
		_, _ = h.Write([]byte(hdr))
		_, _ = h.Write(data)
		return hex.EncodeToString(h.Sum(nil))
	}
	h := sha256.New()
	_, _ = h.Write([]byte(hdr))
	_, _ = h.Write(data)
	return hex.EncodeToString(h.Sum(nil))
}

func snapshot(w io.Writer, gitBin string, rootFD int, op string, tree map[string]treeEntry, index map[string]indexEntry) (map[string]pendingChange, error) {
	opIdx, ok := proto.OpIndex(op)
	if !ok {
		return nil, errors.New("usage: renovate-artifacts render|tofu")
	}
	if _, err := w.Write([]byte{'R', 'E', 'Q', '1', opIdx}); err != nil {
		return nil, err
	}
	var size int64 = 5 + proto.HeaderSize*2
	pending := make(map[string]pendingChange)

	names := make([]string, 0, len(index))
	for name := range index {
		names = append(names, name)
	}
	sort.Strings(names)

	for _, name := range names {
		idx := index[name]
		dirFD, leaf, err := proto.ParentAt(rootFD, name, false)
		if err != nil {
			return nil, err
		}
		var actual byte
		var data []byte
		if idx.mode == proto.KindSymlink {
			data, err = proto.ReadLinkAt(dirFD, leaf)
			_ = syscall.Close(dirFD)
			if err != nil {
				return nil, err
			}
			if err := proto.SafeLink(name, data); err != nil {
				return nil, err
			}
			actual = proto.KindSymlink
		} else {
			actual, data, err = proto.ReadRegular(dirFD, leaf)
			_ = syscall.Close(dirFD)
			if err != nil {
				return nil, err
			}
		}
		if actual != idx.mode {
			return nil, fmt.Errorf("pending mode change: %s", name)
		}
		size += int64(proto.HeaderSize) + int64(len(name)) + int64(len(data))

		base, inTree := tree[name]
		if !inTree {
			if op != proto.OpRender || idx.mode != proto.KindRegular || !strings.HasPrefix(name, proto.AppRoot) || !strings.HasSuffix(name, ".nix") {
				return nil, fmt.Errorf("unsupported staged addition: %s", name)
			}
			pending[name] = pendingChange{origKind: proto.KindDelete, current: data}
		} else {
			if base.mode != idx.mode {
				return nil, fmt.Errorf("pending mode change: %s", name)
			}
			if gitBlobHash(base.oid, data) != base.oid {
				allowed := idx.mode == proto.KindRegular && ((op == proto.OpRender && strings.HasPrefix(name, proto.AppRoot) && strings.HasSuffix(name, ".nix")) ||
					(op == proto.OpTofu && name == proto.TofuFile))
				if !allowed {
					return nil, fmt.Errorf("unrelated pending checkout change: %s", name)
				}
				previous, err := runGit(gitBin, base.size, "cat-file", "blob", base.oid)
				if err != nil {
					return nil, err
				}
				if op == proto.OpRender {
					if !bytes.Equal(normalizeRender(name, previous), normalizeRender(name, data)) {
						return nil, fmt.Errorf("non-image input change: %s", name)
					}
				} else {
					if _, err := proto.ProviderChange(previous, data); err != nil {
						return nil, err
					}
				}
				pending[name] = pendingChange{origKind: idx.mode, previous: previous, current: data}
			}
		}
		if ch, isPending := pending[name]; isPending {
			size += int64(proto.HeaderSize) + int64(len(name)) + int64(len(ch.previous))
		}
		if size > proto.RequestLimit {
			return nil, errors.New("checkout exceeds worker input byte cap")
		}
		if err := proto.Encode(w, name, idx.mode, data); err != nil {
			return nil, err
		}
	}
	if len(pending) == 0 {
		return nil, errors.New("no pending dependency changes")
	}
	if err := proto.WriteTerminator(w); err != nil {
		return nil, err
	}
	pendingNames := make([]string, 0, len(pending))
	for name := range pending {
		pendingNames = append(pendingNames, name)
	}
	sort.Strings(pendingNames)
	for _, name := range pendingNames {
		ch := pending[name]
		if err := proto.Encode(w, name, ch.origKind, ch.previous); err != nil {
			return nil, err
		}
	}
	if err := proto.WriteTerminator(w); err != nil {
		return nil, err
	}
	return pending, nil
}

func checkDestination(rootFD int, name string, tree map[string]treeEntry) error {
	_, inTree := tree[name]
	dirFD, leaf, err := proto.ParentAt(rootFD, name, false)
	if err != nil {
		if errors.Is(err, syscall.ENOENT) {
			if inTree {
				return fmt.Errorf("tracked artifact destination disappeared: %s", name)
			}
			return nil
		}
		return err
	}
	defer syscall.Close(dirFD)

	st, err := proto.LstatAt(dirFD, leaf)
	if err != nil {
		if errors.Is(err, syscall.ENOENT) {
			if inTree {
				return fmt.Errorf("tracked artifact destination disappeared: %s", name)
			}
			return nil
		}
		return err
	}
	if !inTree || (st.Mode&syscall.S_IFMT) != syscall.S_IFREG || (st.Mode&0o7111) != 0 {
		return fmt.Errorf("unsafe artifact destination: %s", name)
	}
	return nil
}

func randomTempName() (string, error) {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", err
	}
	return ".renovate-" + hex.EncodeToString(raw[:]), nil
}

func installRecords(rootFD int, op string, records []proto.Record, tree map[string]treeEntry, pending map[string]pendingChange) error {
	if op == proto.OpTofu {
		ch := pending[proto.TofuFile]
		pin, err := proto.ProviderChange(ch.previous, ch.current)
		if err != nil {
			return err
		}
		var newData []byte
		found := false
		for _, rec := range records {
			if rec.Name == proto.TofuFile {
				newData = rec.Data
				found = true
				break
			}
		}
		if !found {
			return errors.New("guest provider update must replace only the requested source hash")
		}
		match, ok := proto.FindProviderPinAt(newData, pin.Full.Start)
		if !ok || match.Name != pin.Name || !bytes.Equal(proto.ReplaceSpan(ch.current, pin.HashSp, match.Hash), newData) {
			return errors.New("guest provider update must replace only the requested source hash")
		}
	}

	for _, rec := range records {
		if rec.Kind == proto.KindDelete {
			if _, inTree := tree[rec.Name]; !inTree {
				return fmt.Errorf("guest deleted an untracked path: %s", rec.Name)
			}
		}
		if err := checkDestination(rootFD, rec.Name, tree); err != nil {
			return err
		}
	}

	// A complete response has passed both protocol and worktree checks. Renovate
	// decides which files to add to its index and publishes a single commit.
	for _, rec := range records {
		dirFD, leaf, err := proto.ParentAt(rootFD, rec.Name, rec.Kind != proto.KindDelete)
		if err != nil {
			return err
		}
		if rec.Kind == proto.KindDelete {
			err = proto.UnlinkAt(dirFD, leaf)
			_ = syscall.Close(dirFD)
			if err != nil {
				return err
			}
			continue
		}
		tmpName, err := randomTempName()
		if err != nil {
			_ = syscall.Close(dirFD)
			return err
		}
		writeErr := proto.WriteFileAt(
			dirFD,
			tmpName,
			rec.Data,
			syscall.O_WRONLY|syscall.O_CREAT|syscall.O_EXCL|syscall.O_NOFOLLOW,
			0o644,
		)
		if writeErr == nil {
			writeErr = proto.RenameAt(dirFD, tmpName, dirFD, leaf)
		}
		_ = proto.UnlinkAt(dirFD, tmpName)
		_ = syscall.Close(dirFD)
		if writeErr != nil {
			return writeErr
		}
	}
	return nil
}

func run(cfg Config, args []string) error {
	if len(args) != 1 {
		return errors.New("usage: renovate-artifacts render|tofu")
	}
	op := args[0]
	if _, ok := proto.OpIndex(op); !ok {
		return errors.New("usage: renovate-artifacts render|tofu")
	}

	tree, index, err := readCheckout(cfg.Git)
	if err != nil {
		return err
	}
	rootFD, err := syscall.Open(".", syscall.O_RDONLY|syscall.O_DIRECTORY|syscall.O_CLOEXEC, 0)
	if err != nil {
		return err
	}
	defer syscall.Close(rootFD)

	timeout := time.Duration(cfg.ClientSeconds) * time.Second
	conn, err := net.DialTimeout("unix", cfg.BrokerSocket, timeout)
	if err != nil {
		return err
	}
	defer conn.Close()

	unixConn, ok := conn.(*net.UnixConn)
	if !ok {
		return errors.New("expected unix socket connection")
	}
	if err := unixConn.SetDeadline(time.Now().Add(timeout)); err != nil {
		return err
	}

	bw := bufio.NewWriterSize(unixConn, 64*1024)
	pending, err := snapshot(bw, cfg.Git, rootFD, op, tree, index)
	if err != nil {
		return err
	}
	if err := bw.Flush(); err != nil {
		return err
	}
	if err := unixConn.CloseWrite(); err != nil {
		return err
	}

	br := bufio.NewReaderSize(unixConn, 64*1024)
	records, err := proto.ReplyRecords(op, br)
	if err != nil {
		return err
	}
	var trailing [1]byte
	if n, err := br.Read(trailing[:]); n > 0 || (err != nil && !errors.Is(err, io.EOF)) {
		return errors.New("trailing artifact data")
	}
	return installRecords(rootFD, op, records, tree, pending)
}

func main() {
	fs := flag.NewFlagSet("renovate-artifacts", flag.ContinueOnError)
	cfgPath := fs.String("config", "", "path to JSON configuration")
	if err := fs.Parse(os.Args[1:]); err != nil {
		fmt.Fprintf(os.Stderr, "renovate-artifacts: %v\n", err)
		os.Exit(1)
	}
	rawCfg, err := os.ReadFile(*cfgPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "renovate-artifacts: %v\n", err)
		os.Exit(1)
	}
	var cfg Config
	if err := json.Unmarshal(rawCfg, &cfg); err != nil {
		fmt.Fprintf(os.Stderr, "renovate-artifacts: %v\n", err)
		os.Exit(1)
	}
	if err := run(cfg, fs.Args()); err != nil {
		fmt.Fprintf(os.Stderr, "renovate-artifacts: %v\n", err)
		os.Exit(1)
	}
}
