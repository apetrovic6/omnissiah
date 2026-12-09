package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"renovate-artifacts/internal/proto"
)

const (
	maxTransferBytes = 2 * 1024 * 1024 * 1024
	maxReqLine       = 8192
	maxHeaderBytes   = 32768
	maxGitPostBytes  = 65536
	maxWorkers       = 16
)

type Config struct {
	Hosts           []string          `json:"hosts"`
	GitHosts        []string          `json:"git_hosts"`
	ForgeRepoPaths  []string          `json:"forge_repo_paths"`
	PinnedUpstreams map[string]string `json:"pinned_upstreams"`
	NcpsHost        string            `json:"ncps_host"`
	ForgeHost       string            `json:"forge_host"`
	PublicCA        string            `json:"public_ca"`
}

var (
	ncpsPathRe = regexp.MustCompile(
		`^/(?:nix-cache-info|[0-9a-df-np-sv-z]{32}\.narinfo|nar/[A-Za-z0-9_-][A-Za-z0-9._-]*(?:/[A-Za-z0-9_-][A-Za-z0-9._-]*)?)$`,
	)
	gitUploadPackRe = regexp.MustCompile(`^/[A-Za-z0-9._/-]+/git-upload-pack$`)
	headerKeyRe     = regexp.MustCompile(`^[A-Za-z0-9!#$%&'*+.^_` + "`" + `|~-]+$`)
	contentLenRe    = regexp.MustCompile(`^[0-9]{1,6}$`)

	getHeaders = []string{
		"accept",
		"accept-encoding",
		"git-protocol",
		"range",
		"if-none-match",
		"if-modified-since",
	}
	responseHeaders = []string{
		"content-type",
		"content-encoding",
		"content-range",
		"etag",
		"last-modified",
		"cache-control",
		"location",
	}

	nonPublicIPv4Prefixes = mustPrefixes(
		"0.0.0.0/8",
		"10.0.0.0/8",
		"100.64.0.0/10",
		"127.0.0.0/8",
		"169.254.0.0/16",
		"172.16.0.0/12",
		"192.0.0.0/24",
		"192.0.2.0/24",
		"192.88.99.0/24",
		"192.168.0.0/16",
		"198.18.0.0/15",
		"198.51.100.0/24",
		"203.0.113.0/24",
		"224.0.0.0/4",
		"240.0.0.0/4",
	)
)

func mustPrefixes(cidrs ...string) []netip.Prefix {
	out := make([]netip.Prefix, 0, len(cidrs))
	for _, c := range cidrs {
		out = append(out, netip.MustParsePrefix(c))
	}
	return out
}

func isPublicIPv4(addr netip.Addr) bool {
	if !addr.Is4() {
		return false
	}
	for _, p := range nonPublicIPv4Prefixes {
		if p.Contains(addr) {
			return false
		}
	}
	return true
}

type proxyServer struct {
	hosts           map[string]bool
	gitHosts        map[string]bool
	pinnedUpstreams map[string]string
	ncpsHost        string
	forgeHost       string
	forgeRe         *regexp.Regexp
	downstreamTLS   *tls.Config
	upstreamRoots   *x509.CertPool
	caPEM           []byte
	lookupIPv4      func(ctx context.Context, host string) ([]netip.Addr, error)
}

func newProxyServer(cfg Config) (*proxyServer, error) {
	if len(cfg.Hosts) == 0 {
		return nil, errors.New("empty host allowlist")
	}
	hosts := make(map[string]bool, len(cfg.Hosts))
	sortedHosts := make([]string, 0, len(cfg.Hosts))
	for _, h := range cfg.Hosts {
		if !hosts[h] {
			hosts[h] = true
			sortedHosts = append(sortedHosts, h)
		}
	}
	sort.Strings(sortedHosts)

	gitHosts := make(map[string]bool, len(cfg.GitHosts))
	for _, h := range cfg.GitHosts {
		gitHosts[h] = true
	}

	pinned := make(map[string]string, len(cfg.PinnedUpstreams))
	for h, addr := range cfg.PinnedUpstreams {
		ipStr, portStr, err := net.SplitHostPort(addr)
		if err != nil {
			return nil, fmt.Errorf("invalid pinned upstream %s=%s: %w", h, addr, err)
		}
		ip, err := netip.ParseAddr(ipStr)
		if err != nil || !ip.Is4() {
			return nil, fmt.Errorf("invalid pinned IPv4 for %s: %s", h, ipStr)
		}
		port, err := strconv.Atoi(portStr)
		if err != nil || port <= 0 || port > 65535 {
			return nil, fmt.Errorf("invalid pinned port for %s: %s", h, portStr)
		}
		pinned[h] = net.JoinHostPort(ip.String(), strconv.Itoa(port))
	}

	var forgeRe *regexp.Regexp
	if len(cfg.ForgeRepoPaths) > 0 {
		escaped := make([]string, 0, len(cfg.ForgeRepoPaths))
		for _, p := range cfg.ForgeRepoPaths {
			escaped = append(escaped, regexp.QuoteMeta(p))
		}
		pat := `^(?:` + strings.Join(escaped, "|") + `)(?:\.git)?` +
			`(?:/?|/HEAD|/info/refs(?:\?service=git-upload-pack)?|/git-upload-pack` +
			`|/objects/(?:info/packs|[a-f0-9]{2}/[a-f0-9]{38,62}|pack/pack-[a-f0-9]{40,64}\.(?:idx|pack)))$`
		var err error
		forgeRe, err = regexp.Compile(pat)
		if err != nil {
			return nil, err
		}
	}

	caBytes, err := os.ReadFile(cfg.PublicCA)
	if err != nil {
		return nil, err
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(caBytes) {
		return nil, errors.New("failed to parse public CA bundle")
	}

	downstreamTLS, caPEM, err := generateCertificates(sortedHosts)
	if err != nil {
		return nil, err
	}

	return &proxyServer{
		hosts:           hosts,
		gitHosts:        gitHosts,
		pinnedUpstreams: pinned,
		ncpsHost:        cfg.NcpsHost,
		forgeHost:       cfg.ForgeHost,
		forgeRe:         forgeRe,
		downstreamTLS:   downstreamTLS,
		upstreamRoots:   roots,
		caPEM:           caPEM,
		lookupIPv4:      defaultLookupIPv4,
	}, nil
}

func defaultLookupIPv4(ctx context.Context, host string) ([]netip.Addr, error) {
	ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip4", host)
	if err != nil {
		return nil, err
	}
	return ips, nil
}

func randomSerial() (*big.Int, error) {
	limit := new(big.Int).Lsh(big.NewInt(1), 128)
	return rand.Int(rand.Reader, limit)
}

func generateCertificates(hosts []string) (*tls.Config, []byte, error) {
	now := time.Now()
	notBefore := now.Add(-5 * time.Minute)
	notAfter := now.Add(3650 * 24 * time.Hour)

	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, err
	}
	caSerial, err := randomSerial()
	if err != nil {
		return nil, nil, err
	}
	caTmpl := &x509.Certificate{
		SerialNumber:          caSerial,
		Subject:               pkix.Name{CommonName: "Disposable artifact proxy CA"},
		NotBefore:             notBefore,
		NotAfter:              notAfter,
		BasicConstraintsValid: true,
		IsCA:                  true,
		KeyUsage:              x509.KeyUsageCertSign,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, &caKey.PublicKey, caKey)
	if err != nil {
		return nil, nil, err
	}
	caCert, err := x509.ParseCertificate(caDER)
	if err != nil {
		return nil, nil, err
	}
	caPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})

	leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, err
	}
	leafSerial, err := randomSerial()
	if err != nil {
		return nil, nil, err
	}
	leafTmpl := &x509.Certificate{
		SerialNumber:          leafSerial,
		Subject:               pkix.Name{CommonName: "Artifact dependency proxy"},
		NotBefore:             notBefore,
		NotAfter:              notAfter,
		BasicConstraintsValid: true,
		IsCA:                  false,
		KeyUsage:              x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		DNSNames:              hosts,
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTmpl, caCert, &leafKey.PublicKey, caKey)
	if err != nil {
		return nil, nil, err
	}
	leafTLSCert := tls.Certificate{
		Certificate: [][]byte{leafDER},
		PrivateKey:  leafKey,
	}
	tlsCfg := &tls.Config{
		Certificates: []tls.Certificate{leafTLSCert},
		MinVersion:   tls.VersionTLS12,
	}
	return tlsCfg, caPEM, nil
}

func readCRLFLine(br *bufio.Reader, limit int) ([]byte, error) {
	var line []byte
	for len(line) <= limit {
		b, err := br.ReadByte()
		if err != nil {
			return nil, err
		}
		line = append(line, b)
		if b == '\n' {
			if len(line) < 2 || line[len(line)-2] != '\r' || len(line) > limit {
				return nil, errors.New("invalid HTTP line")
			}
			return line, nil
		}
	}
	return nil, errors.New("oversized HTTP line")
}

func readHTTPRequest(br *bufio.Reader) (string, string, map[string]string, error) {
	line, err := readCRLFLine(br, maxReqLine)
	if err != nil {
		return "", "", nil, errors.New("invalid request line")
	}
	rawLine := line[:len(line)-2]
	if !proto.IsASCII(rawLine) {
		return "", "", nil, errors.New("invalid request line")
	}
	parts := strings.Split(string(rawLine), " ")
	if len(parts) != 3 {
		return "", "", nil, errors.New("invalid request line")
	}
	method, target, version := parts[0], parts[1], parts[2]
	if (version != "HTTP/1.0" && version != "HTTP/1.1") || target == "" {
		return "", "", nil, errors.New("invalid HTTP target")
	}
	for i := 0; i < len(target); i++ {
		c := target[i]
		if c <= 0x20 || c >= 0x7f || c == '\\' || c == '#' {
			return "", "", nil, errors.New("invalid HTTP target")
		}
	}

	headers := make(map[string]string)
	left := maxHeaderBytes
	for {
		lim := maxReqLine
		if left < lim {
			lim = left
		}
		if lim < 2 {
			return "", "", nil, errors.New("invalid or oversized HTTP header")
		}
		hline, err := readCRLFLine(br, lim)
		if err != nil {
			return "", "", nil, errors.New("invalid or oversized HTTP header")
		}
		left -= len(hline)
		if left < 0 {
			return "", "", nil, errors.New("invalid or oversized HTTP header")
		}
		if bytes.Equal(hline, []byte("\r\n")) {
			break
		}
		body := hline[:len(hline)-2]
		key, val, ok := bytes.Cut(body, []byte{':'})
		if !ok || !headerKeyRe.Match(key) {
			return "", "", nil, errors.New("invalid HTTP header")
		}
		for _, c := range val {
			if (c < 0x20 || c >= 0x7f) && c != '\t' {
				return "", "", nil, errors.New("invalid HTTP header")
			}
		}
		name := strings.ToLower(string(key))
		if _, dup := headers[name]; dup {
			return "", "", nil, errors.New("duplicate HTTP request header")
		}
		headers[name] = strings.TrimSpace(string(val))
	}
	if _, ok := headers["transfer-encoding"]; ok {
		return "", "", nil, errors.New("unsupported HTTP framing")
	}
	if _, ok := headers["upgrade"]; ok {
		return "", "", nil, errors.New("unsupported HTTP framing")
	}
	return method, target, headers, nil
}

func (s *proxyServer) approved(host string) bool {
	return s.hosts[host]
}

func (s *proxyServer) dialUpstreamTLS(ctx context.Context, host string) (net.Conn, error) {
	dialer := &net.Dialer{Timeout: 30 * time.Second}
	tlsCfg := &tls.Config{
		RootCAs:    s.upstreamRoots,
		ServerName: host,
		MinVersion: tls.VersionTLS12,
	}

	// Pinned split-horizon endpoints dial their exact configured LAN target
	// while still verifying TLS for host. Every other host must resolve
	// exclusively to public global IPv4 addresses.
	if target, pinned := s.pinnedUpstreams[host]; pinned {
		rawConn, err := dialer.DialContext(ctx, "tcp4", target)
		if err != nil {
			return nil, err
		}
		tlsConn := tls.Client(rawConn, tlsCfg)
		if err := tlsConn.HandshakeContext(ctx); err != nil {
			_ = rawConn.Close()
			return nil, err
		}
		return tlsConn, nil
	}

	lookupCtx, lookupCancel := context.WithTimeout(ctx, 10*time.Second)
	ips, err := s.lookupIPv4(lookupCtx, host)
	lookupCancel()
	if err != nil || len(ips) == 0 {
		return nil, errors.New("dependency host has no public IPv4 address")
	}
	for _, ip := range ips {
		if !isPublicIPv4(ip) {
			return nil, fmt.Errorf("non-public address returned for %s", host)
		}
	}
	var lastErr error
	for _, ip := range ips {
		rawConn, err := dialer.DialContext(ctx, "tcp4", net.JoinHostPort(ip.String(), "443"))
		if err != nil {
			lastErr = err
			continue
		}
		tlsConn := tls.Client(rawConn, tlsCfg)
		if err := tlsConn.HandshakeContext(ctx); err != nil {
			_ = rawConn.Close()
			lastErr = err
			continue
		}
		return tlsConn, nil
	}
	return nil, lastErr
}

func isPrintableASCIIString(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] < ' ' || s[i] > '~' {
			return false
		}
	}
	return true
}

func (s *proxyServer) validateInnerRequest(host, method, reqPath string, headers map[string]string) (int, error) {
	if !strings.HasPrefix(reqPath, "/") || strings.HasPrefix(reqPath, "//") {
		return 0, errors.New("not an origin-form request")
	}
	if host == s.ncpsHost {
		cl := headers["content-length"]
		if (method != "GET" && method != "HEAD") || (cl != "" && cl != "0") {
			return 0, errors.New("ncps is read-only")
		}
		if !ncpsPathRe.MatchString(reqPath) || strings.Contains(reqPath, "..") {
			return 0, errors.New("not an approved read-only ncps path")
		}
	}
	if host == s.forgeHost {
		if s.forgeRe == nil || !s.forgeRe.MatchString(reqPath) {
			return 0, errors.New("not an approved public forge repository")
		}
	}
	if method == "POST" {
		// Git smart HTTP fetch uses this POST; never forward receive-pack
		// or arbitrary writes and never pass through guest credentials.
		if !s.gitHosts[host] || !gitUploadPackRe.MatchString(reqPath) || headers["content-type"] != "application/x-git-upload-pack-request" {
			return 0, errors.New("write request denied")
		}
		cl := headers["content-length"]
		if !contentLenRe.MatchString(cl) {
			return 0, errors.New("oversize Git request")
		}
		n, err := strconv.Atoi(cl)
		if err != nil || n <= 0 || n > maxGitPostBytes {
			return 0, errors.New("oversize Git request")
		}
		return n, nil
	}
	cl := headers["content-length"]
	if (method != "GET" && method != "HEAD") || (cl != "" && cl != "0") {
		return 0, errors.New("write request denied")
	}
	return 0, nil
}

func (s *proxyServer) proxyTunnel(tunnel net.Conn, host string) error {
	br := bufio.NewReader(tunnel)
	method, reqPath, headers, err := readHTTPRequest(br)
	if err != nil {
		return err
	}
	bodyLen, err := s.validateInnerRequest(host, method, reqPath, headers)
	if err != nil {
		return err
	}
	var body []byte
	if bodyLen > 0 {
		body, err = proto.ReadExact(br, bodyLen)
		if err != nil {
			return err
		}
	}

	u, err := url.Parse("https://" + host + reqPath)
	if err != nil {
		return err
	}
	var bodyReader io.Reader
	if body != nil {
		bodyReader = bytes.NewReader(body)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 600*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, method, u.String(), bodyReader)
	if err != nil {
		return err
	}
	if body != nil {
		req.ContentLength = int64(len(body))
	}
	for _, h := range getHeaders {
		if v, ok := headers[h]; ok {
			req.Header.Set(h, v)
		}
	}
	req.Header.Set("User-Agent", "renovate-artifacts/1")
	if method == "POST" {
		req.Header.Set("Content-Type", headers["content-type"])
	}

	transport := &http.Transport{
		DisableKeepAlives:     true,
		DisableCompression:    true,
		ForceAttemptHTTP2:     false,
		TLSNextProto:          map[string]func(string, *tls.Conn) http.RoundTripper{},
		ResponseHeaderTimeout: 30 * time.Second,
		DialTLSContext: func(dctx context.Context, _, _ string) (net.Conn, error) {
			return s.dialUpstreamTLS(dctx, host)
		},
	}
	defer transport.CloseIdleConnections()

	client := &http.Client{
		Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}

	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode > 599 {
		return errors.New("invalid upstream status")
	}

	var head strings.Builder
	fmt.Fprintf(&head, "HTTP/1.1 %d Origin\r\nConnection: close\r\n", resp.StatusCode)
	for _, name := range responseHeaders {
		val := resp.Header.Get(name)
		if val != "" && isPrintableASCIIString(val) {
			fmt.Fprintf(&head, "%s: %s\r\n", name, val)
		}
	}
	if resp.ContentLength >= 0 {
		if resp.ContentLength > maxTransferBytes {
			return errors.New("upstream response exceeds byte cap")
		}
		fmt.Fprintf(&head, "content-length: %d\r\n", resp.ContentLength)
	}
	head.WriteString("\r\n")

	deadline := time.Now().Add(600 * time.Second)
	if err := tunnel.SetDeadline(deadline); err != nil {
		return err
	}
	if _, err := io.WriteString(tunnel, head.String()); err != nil {
		return err
	}

	var left int64 = maxTransferBytes
	buf := make([]byte, 65536)
	for {
		n, readErr := resp.Body.Read(buf)
		if n > 0 {
			left -= int64(n)
			if left < 0 || !time.Now().Before(deadline) {
				return errors.New("upstream response exceeds transfer limits")
			}
			if _, err := tunnel.Write(buf[:n]); err != nil {
				return err
			}
		}
		if errors.Is(readErr, io.EOF) {
			return nil
		}
		if readErr != nil {
			return readErr
		}
	}
}

func (s *proxyServer) handleConn(conn net.Conn) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))

	br := bufio.NewReader(conn)
	method, target, headers, err := readHTTPRequest(br)
	if err != nil {
		_, _ = io.WriteString(conn, "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
		return
	}
	if cl := headers["content-length"]; cl != "" && cl != "0" {
		_, _ = io.WriteString(conn, "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
		return
	}
	if method == "GET" && target == "/ca.pem" {
		_, _ = fmt.Fprintf(conn, "HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n", len(s.caPEM))
		_, _ = conn.Write(s.caPEM)
		return
	}
	if method != "CONNECT" || !strings.HasSuffix(target, ":443") || !s.approved(strings.TrimSuffix(target, ":443")) {
		_, _ = io.WriteString(conn, "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
		return
	}
	host := strings.TrimSuffix(target, ":443")
	if _, err := io.WriteString(conn, "HTTP/1.1 200 Connection Established\r\n\r\n"); err != nil {
		return
	}
	// If the bufio.Reader buffered any TLS ClientHello bytes, preserve them.
	wrappedConn := conn
	if br.Buffered() > 0 {
		wrappedConn = &bufferedConn{Conn: conn, br: br}
	}
	tunnel := tls.Server(wrappedConn, s.downstreamTLS)
	_ = tunnel.SetDeadline(time.Now().Add(30 * time.Second))
	if err := tunnel.Handshake(); err != nil {
		return
	}
	_ = s.proxyTunnel(tunnel, host)
	_ = tunnel.Close()
}

type bufferedConn struct {
	net.Conn
	br *bufio.Reader
}

func (c *bufferedConn) Read(p []byte) (int, error) {
	return c.br.Read(p)
}

func systemdListener() (net.Listener, error) {
	if os.Getenv("LISTEN_FDS") != "1" || os.Getenv("LISTEN_PID") != strconv.Itoa(os.Getpid()) {
		return nil, errors.New("egress proxy requires its systemd socket")
	}
	f := os.NewFile(3, "systemd-socket")
	defer f.Close()
	return net.FileListener(f)
}

func main() {
	fs := flag.NewFlagSet("renovate-artifact-egress", flag.ContinueOnError)
	cfgPath := fs.String("config", "", "path to JSON configuration")
	if err := fs.Parse(os.Args[1:]); err != nil {
		fmt.Fprintf(os.Stderr, "renovate-artifact-egress: %v\n", err)
		os.Exit(1)
	}
	rawCfg, err := os.ReadFile(*cfgPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "renovate-artifact-egress: %v\n", err)
		os.Exit(1)
	}
	var cfg Config
	if err := json.Unmarshal(rawCfg, &cfg); err != nil {
		fmt.Fprintf(os.Stderr, "renovate-artifact-egress: %v\n", err)
		os.Exit(1)
	}
	srv, err := newProxyServer(cfg)
	if err != nil {
		fmt.Fprintf(os.Stderr, "renovate-artifact-egress: %v\n", err)
		os.Exit(1)
	}
	ln, err := systemdListener()
	if err != nil {
		fmt.Fprintf(os.Stderr, "renovate-artifact-egress: %v\n", err)
		os.Exit(1)
	}
	defer ln.Close()

	slots := make(chan struct{}, maxWorkers)
	for {
		slots <- struct{}{}
		conn, err := ln.Accept()
		if err != nil {
			<-slots
			continue
		}
		go func(c net.Conn) {
			defer func() { <-slots }()
			srv.handleConn(c)
		}(conn)
	}
}
