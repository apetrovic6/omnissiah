package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"renovate-artifacts/internal/proto"
)

func startFakeEgressCA(t *testing.T, cert []byte) string {
	t.Helper()
	sock := filepath.Join(t.TempDir(), "egress.sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				buf := make([]byte, 256)
				_, _ = conn.Read(buf)
				resp := fmt.Sprintf("HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n", len(cert))
				_, _ = conn.Write([]byte(resp))
				_, _ = conn.Write(cert)
			}(c)
		}
	}()
	return sock
}

func TestBrokerHandleConn(t *testing.T) {
	caPEM := []byte("-----BEGIN CERTIFICATE-----\nTEST\n-----END CERTIFICATE-----\n")
	egressSock := startFakeEgressCA(t, caPEM)
	cfg := Config{
		ProxyCASeconds: 5,
		RequestSeconds: 5,
		ReplySeconds:   5,
		ErrorSeconds:   5,
		EgressSocket:   egressSock,
	}

	t.Run("pads request and validates canonical reply", func(t *testing.T) {
		c1, c2 := net.Pipe()
		defer c1.Close()

		wantPath := proto.RenderRoot + "/app/svc.yaml"
		done := make(chan struct{})
		go func() {
			defer close(done)
			handleConn(cfg, c2, func(_ Config, _, req, resp *os.File) error {
				st, err := req.Stat()
				if err != nil {
					return err
				}
				if st.Size()%512 != 0 {
					return fmt.Errorf("request not sector padded: %d", st.Size())
				}
				if _, err := req.Seek(0, io.SeekStart); err != nil {
					return err
				}
				caLenBytes, err := proto.ReadExact(req, 2)
				if err != nil {
					return err
				}
				ca, err := proto.ReadExact(req, int(binary.BigEndian.Uint16(caLenBytes)))
				if err != nil || !bytes.Equal(ca, caPEM) {
					return fmt.Errorf("CA mismatch: %q", ca)
				}
				return proto.WriteReply(resp, []proto.Record{
					{Name: wantPath, Kind: proto.KindRegular, Data: []byte("ok\n")},
				})
			})
		}()

		var reqBuf bytes.Buffer
		reqBuf.Write([]byte{'R', 'E', 'Q', '1', 0})
		_ = proto.WriteTerminator(&reqBuf)
		_ = proto.WriteTerminator(&reqBuf)
		go func() {
			_, _ = c1.Write(reqBuf.Bytes())
			_ = c1.Close()
		}()
		<-done
	})

	t.Run("rejects out-of-scope guest output and sends ERR1", func(t *testing.T) {
		sock := filepath.Join(t.TempDir(), "broker.sock")
		ln, err := net.Listen("unix", sock)
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()

		go func() {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			handleConn(cfg, conn, func(_ Config, _, _, resp *os.File) error {
				return proto.WriteReply(resp, []proto.Record{
					{Name: proto.RenderRoot + "/app/ok.yaml", Kind: proto.KindRegular, Data: []byte("ok")},
					{Name: "escape.txt", Kind: proto.KindRegular, Data: []byte("bad")},
				})
			})
		}()

		conn, err := net.Dial("unix", sock)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		_, _ = conn.Write([]byte{'R', 'E', 'Q', '1', 0})
		_ = conn.(*net.UnixConn).CloseWrite()

		_, err = proto.ReplyRecords(proto.OpRender, conn)
		if err == nil || !strings.Contains(err.Error(), "guest output path not allowed: escape.txt") {
			t.Fatalf("expected path rejection, got: %v", err)
		}
	})

	t.Run("relays guest ERR1 without double prefix", func(t *testing.T) {
		sock := filepath.Join(t.TempDir(), "broker.sock")
		ln, err := net.Listen("unix", sock)
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()

		go func() {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			handleConn(cfg, conn, func(_ Config, _, _, resp *os.File) error {
				return proto.WriteErr(resp, "missing from ncps")
			})
		}()

		conn, err := net.Dial("unix", sock)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		_, _ = conn.Write([]byte{'R', 'E', 'Q', '1', 0})
		_ = conn.(*net.UnixConn).CloseWrite()

		_, err = proto.ReplyRecords(proto.OpRender, conn)
		if err == nil || err.Error() != "guest task failed: missing from ncps" {
			t.Fatalf("got err=%v", err)
		}
	})

	t.Run("rejects invalid request magic", func(t *testing.T) {
		sock := filepath.Join(t.TempDir(), "broker.sock")
		ln, err := net.Listen("unix", sock)
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()

		go func() {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			handleConn(cfg, conn, func(_ Config, _, _, _ *os.File) error {
				t.Error("vm should not run on invalid header")
				return nil
			})
		}()

		conn, err := net.Dial("unix", sock)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		_, _ = conn.Write([]byte("BAD1\x00"))
		_ = conn.(*net.UnixConn).CloseWrite()

		_, err = proto.ReplyRecords(proto.OpRender, conn)
		if err == nil || !strings.Contains(err.Error(), "invalid request header") {
			t.Fatalf("expected invalid request header, got: %v", err)
		}
	})
}

func TestSystemdListenerRequiresEnv(t *testing.T) {
	t.Setenv("LISTEN_FDS", "")
	t.Setenv("LISTEN_PID", "")
	if _, err := systemdListener(); err == nil {
		t.Fatal("expected error without LISTEN_FDS/LISTEN_PID")
	}
}

func TestDriveArgsUseIoUring(t *testing.T) {
	d := drive{path: "/proc/self/fd/3", readonly: false, serial: "work"}
	args := driveArgs(1, d)
	if len(args) != 4 || args[0] != "-drive" || args[2] != "-device" {
		t.Fatalf("unexpected args: %v", args)
	}
	spec := args[1]
	if !strings.Contains(spec, "aio=io_uring") {
		t.Fatalf("drive spec missing aio=io_uring: %s", spec)
	}
	if !strings.Contains(spec, "readonly=off") {
		t.Fatalf("drive spec missing readonly=off: %s", spec)
	}
	if !strings.Contains(args[3], "serial=artifact-work") {
		t.Fatalf("device arg missing serial: %s", args[3])
	}

	ro := drive{path: "/nix/store/base", readonly: true, serial: "base"}
	roSpec := driveArgs(0, ro)[1]
	if !strings.Contains(roSpec, "readonly=on") {
		t.Fatalf("readonly drive spec missing readonly=on: %s", roSpec)
	}
}

func TestBoundedBufferKeepsTail(t *testing.T) {
	b := newBoundedBuffer(8)
	if got := b.String(); got != "" {
		t.Fatalf("empty buffer = %q", got)
	}
	if n, err := b.Write([]byte("abc")); n != 3 || err != nil {
		t.Fatalf("write = %d, %v", n, err)
	}
	if got := b.String(); got != "abc" {
		t.Fatalf("buffer = %q", got)
	}
	if n, err := b.Write([]byte("defghij")); n != 7 || err != nil {
		t.Fatalf("write = %d, %v", n, err)
	}
	if got := b.String(); got != "cdefghij" {
		t.Fatalf("tail after wrap = %q", got)
	}
	if n, err := b.Write([]byte("kl")); n != 2 || err != nil {
		t.Fatalf("write = %d, %v", n, err)
	}
	if got := b.String(); got != "efghijkl" {
		t.Fatalf("tail after second wrap = %q", got)
	}
	// A single write larger than the buffer keeps only the trailing bytes.
	big := newBoundedBuffer(4)
	_, _ = big.Write([]byte("0123456789"))
	if got := big.String(); got != "6789" {
		t.Fatalf("oversized write = %q", got)
	}
}
