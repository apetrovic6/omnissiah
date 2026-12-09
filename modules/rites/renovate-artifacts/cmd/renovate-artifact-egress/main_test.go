package main

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestIsPublicIPv4(t *testing.T) {
	tests := []struct {
		ip   string
		want bool
	}{
		{"1.1.1.1", true},
		{"140.82.121.4", true},
		{"185.199.108.133", true},
		{"0.0.0.0", false},
		{"10.0.2.2", false},
		{"100.64.0.1", false},
		{"127.0.0.1", false},
		{"169.254.169.254", false},
		{"172.16.0.1", false},
		{"192.0.0.1", false},
		{"192.0.2.1", false},
		{"192.168.1.105", false},
		{"192.168.1.251", false},
		{"198.18.0.1", false},
		{"198.51.100.1", false},
		{"203.0.113.1", false},
		{"224.0.0.1", false},
		{"240.0.0.1", false},
		{"255.255.255.255", false},
		{"::1", false},
	}
	for _, tc := range tests {
		t.Run(tc.ip, func(t *testing.T) {
			addr := netip.MustParseAddr(tc.ip)
			if got := isPublicIPv4(addr); got != tc.want {
				t.Fatalf("isPublicIPv4(%s) = %v, want %v", tc.ip, got, tc.want)
			}
		})
	}
}

func makeTestUpstreamTLS(t *testing.T, dnsName string, handler http.Handler) (*httptest.Server, string) {
	t.Helper()
	now := time.Now()
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	caTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "Test Upstream CA"},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(time.Hour),
		BasicConstraintsValid: true,
		IsCA:                  true,
		KeyUsage:              x509.KeyUsageCertSign,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, &caKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	caCert, err := x509.ParseCertificate(caDER)
	if err != nil {
		t.Fatal(err)
	}
	caFile := filepath.Join(t.TempDir(), "ca.pem")
	if err := os.WriteFile(caFile, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER}), 0o644); err != nil {
		t.Fatal(err)
	}

	leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	leafTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: dnsName},
		NotBefore:    now.Add(-time.Hour),
		NotAfter:     now.Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		DNSNames:     []string{dnsName},
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTmpl, caCert, &leafKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}

	srv := httptest.NewUnstartedServer(handler)
	srv.TLS = &tls.Config{
		Certificates: []tls.Certificate{{Certificate: [][]byte{leafDER}, PrivateKey: leafKey}},
	}
	srv.StartTLS()
	t.Cleanup(srv.Close)
	return srv, caFile
}

func TestValidateInnerRequest(t *testing.T) {
	_, caFile := makeTestUpstreamTLS(t, "ncps.noosphere.uk", http.NotFoundHandler())
	srv, err := newProxyServer(Config{
		Hosts:          []string{"ncps.noosphere.uk", "forge.ugalabugala.org", "github.com"},
		GitHosts:       []string{"forge.ugalabugala.org"},
		ForgeRepoPaths: []string{"/manjo/pilot", "/manjo/cuda-packages"},
		NcpsHost:       "ncps.noosphere.uk",
		ForgeHost:      "forge.ugalabugala.org",
		PublicCA:       caFile,
	})
	if err != nil {
		t.Fatal(err)
	}

	tests := []struct {
		name    string
		host    string
		method  string
		path    string
		headers map[string]string
		wantErr bool
	}{
		{name: "ncps nix-cache-info GET", host: "ncps.noosphere.uk", method: "GET", path: "/nix-cache-info"},
		{name: "ncps narinfo HEAD", host: "ncps.noosphere.uk", method: "HEAD", path: "/0123456789abcdfghijklmnpqrsvwxyz.narinfo"},
		{name: "ncps nar GET", host: "ncps.noosphere.uk", method: "GET", path: "/nar/abc123.nar.zst"},
		{name: "ncps PUT upload denied", host: "ncps.noosphere.uk", method: "PUT", path: "/upload/x", wantErr: true},
		{name: "ncps GET upload denied", host: "ncps.noosphere.uk", method: "GET", path: "/upload/x", wantErr: true},
		{name: "ncps GET metrics denied", host: "ncps.noosphere.uk", method: "GET", path: "/metrics", wantErr: true},
		{name: "ncps nar traversal denied", host: "ncps.noosphere.uk", method: "GET", path: "/nar/../upload", wantErr: true},
		{name: "forge allowed repo refs", host: "forge.ugalabugala.org", method: "GET", path: "/manjo/pilot/info/refs?service=git-upload-pack"},
		{name: "forge allowed git-upload-pack POST", host: "forge.ugalabugala.org", method: "POST", path: "/manjo/pilot/git-upload-pack", headers: map[string]string{"content-type": "application/x-git-upload-pack-request", "content-length": "12"}},
		{name: "forge other repo denied", host: "forge.ugalabugala.org", method: "GET", path: "/manjo/omnissiah/info/refs", wantErr: true},
		{name: "forge receive-pack denied", host: "forge.ugalabugala.org", method: "POST", path: "/manjo/pilot/git-receive-pack", headers: map[string]string{"content-type": "application/x-git-upload-pack-request", "content-length": "12"}, wantErr: true},
		{name: "non-git host POST denied", host: "github.com", method: "POST", path: "/org/repo/git-upload-pack", headers: map[string]string{"content-type": "application/x-git-upload-pack-request", "content-length": "12"}, wantErr: true},
		{name: "double slash denied", host: "github.com", method: "GET", path: "//evil.com/x", wantErr: true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			hdrs := tc.headers
			if hdrs == nil {
				hdrs = map[string]string{}
			}
			_, err := srv.validateInnerRequest(tc.host, tc.method, tc.path, hdrs)
			if (err != nil) != tc.wantErr {
				t.Fatalf("validateInnerRequest(%s %s %s) err=%v wantErr=%v", tc.host, tc.method, tc.path, err, tc.wantErr)
			}
		})
	}
}

func TestProxyMITMAndSecurityBoundaries(t *testing.T) {
	var gotAuth string
	upstream, caFile := makeTestUpstreamTLS(t, "ncps.noosphere.uk", http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		if r.URL.Path == "/nix-cache-info" {
			w.Header().Set("Content-Type", "text/plain")
			_, _ = io.WriteString(w, "StoreDir: /nix/store\nPriority: 10\n")
			return
		}
		http.NotFound(w, r)
	}))

	upstreamAddr := strings.TrimPrefix(upstream.URL, "https://")
	srv, err := newProxyServer(Config{
		Hosts:           []string{"ncps.noosphere.uk", "releases.nixos.org"},
		PinnedUpstreams: map[string]string{"ncps.noosphere.uk": upstreamAddr},
		NcpsHost:        "ncps.noosphere.uk",
		PublicCA:        caFile,
	})
	if err != nil {
		t.Fatal(err)
	}
	// Force releases.nixos.org to resolve to loopback to verify public-IP rejection.
	srv.lookupIPv4 = func(_ context.Context, host string) ([]netip.Addr, error) {
		if host == "releases.nixos.org" {
			return []netip.Addr{netip.MustParseAddr("127.0.0.1")}, nil
		}
		return nil, fmt.Errorf("unexpected lookup %s", host)
	}

	sock := filepath.Join(t.TempDir(), "egress.sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go srv.handleConn(c)
		}
	}()

	// 1. Fetch ephemeral CA via /ca.pem.
	caConn, err := net.Dial("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = io.WriteString(caConn, "GET /ca.pem HTTP/1.1\r\nHost: local\r\n\r\n")
	caResp, err := http.ReadResponse(bufio.NewReader(caConn), nil)
	if err != nil || caResp.StatusCode != 200 {
		t.Fatalf("/ca.pem failed: resp=%v err=%v", caResp, err)
	}
	caPEM, _ := io.ReadAll(caResp.Body)
	_ = caConn.Close()
	clientPool := x509.NewCertPool()
	if !clientPool.AppendCertsFromPEM(caPEM) {
		t.Fatal("failed to parse proxy CA PEM")
	}

	// 2. Disallowed chart host returns 403 at CONNECT.
	cDeny, err := net.Dial("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = io.WriteString(cDeny, "CONNECT charts.jetstack.io:443 HTTP/1.1\r\nHost: charts.jetstack.io:443\r\n\r\n")
	denyLine, _ := bufio.NewReader(cDeny).ReadString('\n')
	_ = cDeny.Close()
	if !strings.HasPrefix(denyLine, "HTTP/1.1 403 ") {
		t.Fatalf("expected 403 for removed chart host, got %q", denyLine)
	}

	// 3. Pinned ncps GET /nix-cache-info succeeds and strips Authorization.
	cNcps, err := net.Dial("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	defer cNcps.Close()
	_, _ = io.WriteString(cNcps, "CONNECT ncps.noosphere.uk:443 HTTP/1.1\r\nHost: ncps.noosphere.uk:443\r\n\r\n")
	br := bufio.NewReader(cNcps)
	if line, _ := br.ReadString('\n'); !strings.HasPrefix(line, "HTTP/1.1 200 ") {
		t.Fatalf("CONNECT ncps failed: %q", line)
	}
	_, _ = br.ReadString('\n')
	tlsNcps := tls.Client(&bufferedConn{Conn: cNcps, br: br}, &tls.Config{
		RootCAs:    clientPool,
		ServerName: "ncps.noosphere.uk",
	})
	if err := tlsNcps.Handshake(); err != nil {
		t.Fatalf("TLS handshake with proxy failed: %v", err)
	}
	_, _ = io.WriteString(tlsNcps, "GET /nix-cache-info HTTP/1.1\r\nHost: ncps.noosphere.uk\r\nAuthorization: Bearer secret-token\r\n\r\n")
	resp, err := http.ReadResponse(bufio.NewReader(tlsNcps), nil)
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("ncps GET failed: resp=%v err=%v", resp, err)
	}
	body, _ := io.ReadAll(resp.Body)
	if !strings.Contains(string(body), "Priority: 10") {
		t.Fatalf("unexpected body: %q", body)
	}
	if gotAuth != "" {
		t.Fatalf("proxy forwarded Authorization header: %q", gotAuth)
	}

	// 4. Public host resolving to private address fails closed after CONNECT.
	cPriv, err := net.Dial("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	defer cPriv.Close()
	_, _ = io.WriteString(cPriv, "CONNECT releases.nixos.org:443 HTTP/1.1\r\nHost: releases.nixos.org:443\r\n\r\n")
	brPriv := bufio.NewReader(cPriv)
	if line, _ := brPriv.ReadString('\n'); !strings.HasPrefix(line, "HTTP/1.1 200 ") {
		t.Fatalf("CONNECT releases.nixos.org failed: %q", line)
	}
	_, _ = brPriv.ReadString('\n')
	tlsPriv := tls.Client(&bufferedConn{Conn: cPriv, br: brPriv}, &tls.Config{
		RootCAs:    clientPool,
		ServerName: "releases.nixos.org",
	})
	if err := tlsPriv.Handshake(); err != nil {
		t.Fatalf("TLS handshake failed: %v", err)
	}
	_, _ = io.WriteString(tlsPriv, "GET / HTTP/1.1\r\nHost: releases.nixos.org\r\n\r\n")
	if _, err := http.ReadResponse(bufio.NewReader(tlsPriv), nil); err == nil {
		t.Fatal("expected private-IP upstream to fail closed")
	}
}
