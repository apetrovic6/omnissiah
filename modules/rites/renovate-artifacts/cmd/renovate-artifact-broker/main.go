package main

import (
	"bufio"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"time"

	"renovate-artifacts/internal/proto"
)

const (
	workspaceBytes  = 24 * 1024 * 1024 * 1024
	qemuStderrLimit = 64 * 1024
)

// boundedBuffer retains the trailing n bytes written to it, so a child
// process's stderr can be captured for diagnostics without unbounded growth.
// It is only written from the single os/exec copy goroutine and read after
// Wait returns, so it needs no locking.
type boundedBuffer struct {
	buf  []byte
	next int
	n    int
}

func newBoundedBuffer(n int) *boundedBuffer {
	return &boundedBuffer{buf: make([]byte, n)}
}

func (b *boundedBuffer) Write(p []byte) (int, error) {
	total := len(p)
	for len(p) > 0 {
		c := copy(b.buf[b.next:], p)
		b.next = (b.next + c) % len(b.buf)
		p = p[c:]
	}
	b.n += total
	return total, nil
}

func (b *boundedBuffer) String() string {
	if b.n < len(b.buf) {
		return string(b.buf[:b.n])
	}
	// The ring is full: the oldest retained byte sits at b.next.
	out := make([]byte, 0, len(b.buf))
	out = append(out, b.buf[b.next:]...)
	out = append(out, b.buf[:b.next]...)
	return string(out)
}

func qemuStderrDetail(capture *boundedBuffer) string {
	return strings.TrimSpace(capture.String())
}

// drive is one QEMU block drive.
type drive struct {
	path     string
	readonly bool
	serial   string
}

// driveArgs returns the -drive/-device pair for one drive. aio=io_uring keeps
// block I/O out of QEMU's thread pool. With the default aio=auto for
// cache=writeback QEMU falls back to aio=threads, whose pool grows to
// THREAD_POOL_MAX_THREADS_DEFAULT (64) workers under a heavy render's
// fsync/read I/O. Those 64 workers plus the fixed threads (-smp 4 vCPUs,
// main, slirp, RCU, KVM page helper) exceed the unit's TasksMax=64, so
// pthread_create fails with EAGAIN and QEMU aborts (SIGABRT,
// "qemu_thread_create: Resource temporarily unavailable"). io_uring performs
// the same buffered I/O without worker threads (measured: 0 workers, ~10
// threads), keeping the process within TasksMax=64 while the sandbox stays
// intact.
func driveArgs(i int, d drive) []string {
	ro := "off"
	if d.readonly {
		ro = "on"
	}
	return []string{
		"-drive", fmt.Sprintf("if=none,id=d%d,file=%s,format=raw,cache=writeback,aio=io_uring,readonly=%s", i, d.path, ro),
		"-device", fmt.Sprintf("virtio-blk-pci,drive=d%d,serial=artifact-%s,addr=%#x", i, d.serial, 5+i),
	}
}

type Config struct {
	VMSeconds      int    `json:"vm_seconds"`
	ProxyCASeconds int    `json:"proxy_ca_seconds"`
	RequestSeconds int    `json:"request_seconds"`
	MkfsSeconds    int    `json:"mkfs_seconds"`
	ReplySeconds   int    `json:"reply_seconds"`
	ErrorSeconds   int    `json:"error_seconds"`
	EgressSocket   string `json:"egress_socket"`
	QEMU           string `json:"qemu"`
	Mkfs           string `json:"mkfs"`
	Socat          string `json:"socat"`
	Accel          string `json:"accel"`
	CPU            string `json:"cpu"`
	Kernel         string `json:"kernel"`
	Initrd         string `json:"initrd"`
	Image          string `json:"image"`
	HostPath       string `json:"host_path"`
}

func fetchProxyCA(socketPath string, timeout time.Duration) ([]byte, error) {
	conn, err := net.DialTimeout("unix", socketPath, timeout)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(timeout)); err != nil {
		return nil, err
	}
	if _, err := conn.Write([]byte("GET /ca.pem HTTP/1.1\r\nHost: local\r\nConnection: close\r\n\r\n")); err != nil {
		return nil, err
	}
	br := bufio.NewReader(conn)
	status, err := readBoundedLine(br, 128)
	if err != nil || status != "HTTP/1.1 200 OK\r\n" {
		return nil, errors.New("egress proxy CA unavailable")
	}
	hdr, err := readBoundedLine(br, 128)
	if err != nil || !strings.HasPrefix(hdr, "Content-Length: ") {
		return nil, errors.New("invalid egress proxy CA response")
	}
	sizeStr := strings.TrimSpace(strings.TrimPrefix(hdr, "Content-Length: "))
	size, err := strconv.Atoi(sizeStr)
	if err != nil || size <= 0 || size > 8192 {
		return nil, errors.New("invalid egress proxy CA size")
	}
	blank, err := readBoundedLine(br, 4)
	if err != nil || blank != "\r\n" {
		return nil, errors.New("invalid egress proxy CA size")
	}
	return proto.ReadExact(br, size)
}

func readBoundedLine(br *bufio.Reader, limit int) (string, error) {
	var out []byte
	for len(out) < limit {
		b, err := br.ReadByte()
		if err != nil {
			return "", err
		}
		out = append(out, b)
		if b == '\n' {
			return string(out), nil
		}
	}
	return "", errors.New("line exceeds limit")
}

func copyInput(cfg Config, conn net.Conn, reqFile *os.File) (string, error) {
	cert, err := fetchProxyCA(cfg.EgressSocket, time.Duration(cfg.ProxyCASeconds)*time.Second)
	if err != nil {
		return "", err
	}
	var caLen [2]byte
	binary.BigEndian.PutUint16(caLen[:], uint16(len(cert)))
	if _, err := reqFile.Write(caLen[:]); err != nil {
		return "", err
	}
	if _, err := reqFile.Write(cert); err != nil {
		return "", err
	}

	deadline := time.Now().Add(time.Duration(cfg.RequestSeconds) * time.Second)
	if err := conn.SetReadDeadline(deadline); err != nil {
		return "", err
	}

	prefix := make([]byte, 5)
	if _, err := io.ReadFull(conn, prefix); err != nil || !time.Now().Before(deadline) {
		return "", errors.New("truncated worker request header")
	}
	if string(prefix[:4]) != "REQ1" || int(prefix[4]) >= len(proto.Operations) {
		return "", errors.New("invalid request header")
	}
	if _, err := reqFile.Write(prefix); err != nil {
		return "", err
	}

	left := int64(proto.RequestLimit - len(prefix))
	buf := make([]byte, 1024*1024)
	for {
		toRead := int64(len(buf))
		if left+1 < toRead {
			toRead = left + 1
		}
		n, readErr := conn.Read(buf[:toRead])
		if n > 0 {
			left -= int64(n)
			if left < 0 || !time.Now().Before(deadline) {
				return "", errors.New("artifact input exceeds broker cap")
			}
			if _, err := reqFile.Write(buf[:n]); err != nil {
				return "", err
			}
		}
		if errors.Is(readErr, io.EOF) {
			break
		}
		if readErr != nil {
			return "", readErr
		}
	}
	pos, err := reqFile.Seek(0, io.SeekCurrent)
	if err != nil {
		return "", err
	}
	padded := (pos + 511) &^ 511
	if err := reqFile.Truncate(padded); err != nil {
		return "", err
	}
	if err := reqFile.Sync(); err != nil {
		return "", err
	}
	return proto.Operations[prefix[4]], nil
}

func runVM(cfg Config, disk, request, response *os.File) error {
	// The only guest-writable host file descriptors are anonymous raw disks.
	// In particular the host never mounts or interprets a guest filesystem.
	if err := disk.Truncate(workspaceBytes); err != nil {
		return err
	}
	if err := response.Truncate(proto.ReplyLimit); err != nil {
		return err
	}
	for _, f := range []*os.File{disk, request, response} {
		if _, err := f.Seek(0, io.SeekStart); err != nil {
			return err
		}
	}

	mkfsCtx, mkfsCancel := context.WithTimeout(context.Background(), time.Duration(cfg.MkfsSeconds)*time.Second)
	defer mkfsCancel()
	mkfsCmd := exec.CommandContext(mkfsCtx, cfg.Mkfs, "-q", "-F", "-m", "0", "-E", "nodiscard", "/proc/self/fd/3")
	mkfsCmd.ExtraFiles = []*os.File{disk}
	if err := mkfsCmd.Run(); err != nil {
		return fmt.Errorf("mkfs.ext4 failed: %w", err)
	}

	// ExtraFiles[0..2] become child FDs 3, 4, 5 for QEMU.
	args := []string{
		"-nodefaults", "-no-user-config", "-no-reboot", "-display", "none",
		"-monitor", "none", "-serial", "none", "-parallel", "none", "-sandbox",
		// guestfwd's child calls setsid(), classified by QEMU as privileged.
		// The systemd unit denies identity changes and new privileges.
		"on,obsolete=deny,elevateprivileges=allow,spawn=allow,resourcecontrol=deny",
		"-machine", fmt.Sprintf("pc,accel=%s,dump-guest-core=off,mem-merge=off", cfg.Accel),
		"-cpu", cfg.CPU, "-m", "5120", "-smp", "4",
		"-kernel", cfg.Kernel, "-initrd", cfg.Initrd, "-append", "quiet panic=-1 rdinit=/init",
		"-netdev", fmt.Sprintf(
			"user,id=public,restrict=on,ipv6=off,guestfwd=tcp:10.0.2.100:3128-cmd:%s STDIO UNIX-CONNECT:%s",
			cfg.Socat, cfg.EgressSocket,
		),
		"-device", "virtio-net-pci,netdev=public,addr=0x9",
		"-object", "rng-random,id=seed,filename=/dev/urandom",
		"-device", "virtio-rng-pci,rng=seed,addr=0xa",
	}
	drives := []drive{
		{path: cfg.Image, readonly: true, serial: "base"},
		{path: "/proc/self/fd/3", readonly: false, serial: "work"},
		{path: "/proc/self/fd/4", readonly: true, serial: "request"},
		{path: "/proc/self/fd/5", readonly: false, serial: "response"},
	}
	for i, d := range drives {
		args = append(args, driveArgs(i, d)...)
	}

	vmCtx, vmCancel := context.WithTimeout(context.Background(), time.Duration(cfg.VMSeconds)*time.Second)
	defer vmCancel()
	vmCmd := exec.CommandContext(vmCtx, cfg.QEMU, args...)
	vmCmd.Env = []string{"PATH=" + cfg.HostPath}
	vmCmd.ExtraFiles = []*os.File{disk, request, response}
	qemuStderr := newBoundedBuffer(qemuStderrLimit)
	vmCmd.Stderr = qemuStderr
	if err := vmCmd.Run(); err != nil {
		if detail := qemuStderrDetail(qemuStderr); detail != "" {
			return fmt.Errorf("artifact VM failed: %w (qemu stderr: %s)", err, detail)
		}
		return fmt.Errorf("artifact VM failed: %w", err)
	}
	return nil
}

func anonymousTempFile(prefix string) (*os.File, error) {
	f, err := os.CreateTemp("", prefix)
	if err != nil {
		return nil, err
	}
	if err := os.Remove(f.Name()); err != nil {
		_ = f.Close()
		return nil, err
	}
	return f, nil
}

func handleConn(cfg Config, conn net.Conn, vmRunner func(Config, *os.File, *os.File, *os.File) error) {
	defer conn.Close()
	err := func() error {
		disk, err := anonymousTempFile("artifact-disk-*")
		if err != nil {
			return err
		}
		defer disk.Close()
		request, err := anonymousTempFile("artifact-req-*")
		if err != nil {
			return err
		}
		defer request.Close()
		response, err := anonymousTempFile("artifact-resp-*")
		if err != nil {
			return err
		}
		defer response.Close()

		op, err := copyInput(cfg, conn, request)
		if err != nil {
			return err
		}
		if err := vmRunner(cfg, disk, request, response); err != nil {
			return err
		}
		if _, err := response.Seek(0, io.SeekStart); err != nil {
			return err
		}
		// Do not forward the guest disk verbatim. Validate every record before
		// returning any, then emit only the canonical bounded artifact message.
		records, err := proto.ReplyRecords(op, bufio.NewReader(response))
		if err != nil {
			return err
		}
		if err := conn.SetWriteDeadline(time.Now().Add(time.Duration(cfg.ReplySeconds) * time.Second)); err != nil {
			return err
		}
		bw := bufio.NewWriter(conn)
		if err := proto.WriteReply(bw, records); err != nil {
			return err
		}
		return bw.Flush()
	}()
	if err != nil {
		// The broker's stderr is the systemd journal; record the full error
		// (including any captured QEMU stderr) so aborts are explained even
		// when the client cannot relay the protocol-truncated copy.
		fmt.Fprintf(os.Stderr, "renovate-artifact-broker: %v\n", err)
		detail := err.Error()
		var guestErr *proto.GuestError
		if errors.As(err, &guestErr) {
			detail = guestErr.Message
		}
		_ = conn.SetWriteDeadline(time.Now().Add(time.Duration(cfg.ErrorSeconds) * time.Second))
		_ = proto.WriteErr(conn, detail)
	}
}

func systemdListener() (net.Listener, error) {
	if os.Getenv("LISTEN_FDS") != "1" || os.Getenv("LISTEN_PID") != strconv.Itoa(os.Getpid()) {
		return nil, errors.New("worker broker requires its systemd socket")
	}
	f := os.NewFile(3, "systemd-socket")
	defer f.Close()
	return net.FileListener(f)
}

func main() {
	fs := flag.NewFlagSet("renovate-artifact-broker", flag.ContinueOnError)
	cfgPath := fs.String("config", "", "path to JSON configuration")
	if err := fs.Parse(os.Args[1:]); err != nil {
		fmt.Fprintf(os.Stderr, "renovate-artifact-broker: %v\n", err)
		os.Exit(1)
	}
	rawCfg, err := os.ReadFile(*cfgPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "renovate-artifact-broker: %v\n", err)
		os.Exit(1)
	}
	var cfg Config
	if err := json.Unmarshal(rawCfg, &cfg); err != nil {
		fmt.Fprintf(os.Stderr, "renovate-artifact-broker: %v\n", err)
		os.Exit(1)
	}
	ln, err := systemdListener()
	if err != nil {
		fmt.Fprintf(os.Stderr, "renovate-artifact-broker: %v\n", err)
		os.Exit(1)
	}
	defer ln.Close()
	for {
		conn, err := ln.Accept()
		if err != nil {
			continue
		}
		handleConn(cfg, conn, runVM)
	}
}
