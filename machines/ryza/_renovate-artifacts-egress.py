import concurrent.futures
import http.client
import ipaddress
import json
import os
import re
import socket
import ssl
import subprocess
import tempfile
import threading
import time
from pathlib import Path

from common import exact, require

CFG = json.loads(Path('@egressConfig@').read_text())
HOSTS = frozenset(CFG['hosts'])
GIT_HOSTS = frozenset(CFG['git_hosts'])
NCPS_HOST = CFG['ncps_host']
FORGE_HOST = CFG['forge_host']
PUBLIC_CA = CFG['public_ca']


def _parse_pinned(raw):
    pinned = {}
    for host, addr in raw.items():
        ip, port = addr.rsplit(':', 1)
        pinned[host] = (str(ipaddress.IPv4Address(ip)), int(port))
    return pinned


PINNED_UPSTREAMS = _parse_pinned(CFG['pinned_upstreams'])
FORGE = re.compile(
    '(?:' + '|'.join(re.escape(p) for p in CFG['forge_repo_paths']) + ')'
    + r'(?:\.git)?'
    + r'(?:/?|/HEAD|/info/refs(?:\?service=git-upload-pack)?|/git-upload-pack'
    + r'|/objects/(?:info/packs|[a-f0-9]{2}/[a-f0-9]{38,62}|pack/pack-[a-f0-9]{40,64}\.(?:idx|pack)))\Z'
)
NCPS_PATH = re.compile(
    r'/(?:nix-cache-info|[0-9a-df-np-sv-z]{32}\.narinfo'
    r'|nar/[A-Za-z0-9_-][A-Za-z0-9._-]*(?:/[A-Za-z0-9_-][A-Za-z0-9._-]*)?)\Z'
)
KEY = re.compile(rb'[A-Za-z0-9!#$%&\x27*+.^_`|~-]+\Z')
GET_HEADERS = ('accept', 'accept-encoding', 'git-protocol', 'range', 'if-none-match', 'if-modified-since')
RESPONSE_HEADERS = (
    'content-type', 'content-encoding', 'content-range', 'etag', 'last-modified',
    'cache-control', 'location',
)
MAX_TRANSFER = 2 * 1024**3


def approved(host):
    return host in HOSTS


def certificates(directory):
    ca_key, ca, key, csr, cert, extensions = [str(directory / x) for x in ('ca.key', 'ca.pem', 'leaf.key', 'leaf.csr', 'leaf.pem', 'ext')]
    openssl = '@openssl@'
    quiet = dict(check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
    subprocess.run([openssl, 'req', '-new', '-x509', '-nodes', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1',
                    '-keyout', ca_key, '-out', ca, '-days', '3650', '-subj', '/CN=Disposable artifact proxy CA',
                    '-addext', 'basicConstraints=critical,CA:TRUE', '-addext', 'keyUsage=critical,keyCertSign'], **quiet)
    subprocess.run([openssl, 'req', '-new', '-nodes', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1',
                    '-keyout', key, '-out', csr, '-subj', '/CN=Artifact dependency proxy'], **quiet)
    names = sorted(HOSTS)
    Path(extensions).write_text('basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\n'
                                + 'subjectAltName=' + ','.join('DNS:' + name for name in names) + '\n')
    subprocess.run([openssl, 'x509', '-req', '-in', csr, '-CA', ca, '-CAkey', ca_key, '-CAcreateserial',
                    '-out', cert, '-days', '3650', '-extfile', extensions], **quiet)
    downstream = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    downstream.load_cert_chain(cert, key)
    upstream = ssl.create_default_context(cafile=PUBLIC_CA)
    return downstream, upstream, Path(ca).read_bytes()


def request(stream):
    line = stream.readline(8193)
    require(len(line) <= 8192 and line.endswith(b'\r\n'), 'invalid request line')
    method, target, version = line[:-2].decode('ascii').split(' ')
    require(version in ('HTTP/1.0', 'HTTP/1.1') and target
            and all(0x20 < ord(x) < 0x7f and x not in '\\#' for x in target), 'invalid HTTP target')
    headers = {}
    left = 32768
    while True:
        line = stream.readline(min(left, 8192) + 1)
        left -= len(line)
        require(left >= 0 and line.endswith(b'\r\n'), 'invalid or oversized HTTP header')
        if line == b'\r\n':
            break
        key, value = line[:-2].split(b':', 1)
        require(KEY.fullmatch(key) and all(0x20 <= c < 0x7f or c == 9 for c in value), 'invalid HTTP header')
        name = key.decode('ascii').lower()
        require(name not in headers, 'duplicate HTTP request header')
        headers[name] = value.decode('ascii').strip()
    require('transfer-encoding' not in headers and 'upgrade' not in headers, 'unsupported HTTP framing')
    return method, target, headers


class PublicHTTPS(http.client.HTTPSConnection):
    def connect(self):
        # Pinned split-horizon endpoints (ncps and the local public forge) dial
        # their exact configured LAN target while still verifying TLS for self.host.
        # Every other host must resolve exclusively to public global IPv4 addresses.
        if self.host in PINNED_UPSTREAMS:
            target = PINNED_UPSTREAMS[self.host]
            sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            try:
                sock.settimeout(self.timeout)
                sock.connect(target)
                self.sock = self._context.wrap_socket(sock, server_hostname=self.host)
                return
            except OSError:
                sock.close()
                raise
        info = socket.getaddrinfo(self.host, self.port, socket.AF_INET, socket.SOCK_STREAM)
        require(info, 'dependency host has no public IPv4 address')
        for entry in info:
            ip = ipaddress.IPv4Address(entry[4][0])
            require(ip.is_global and not ip.is_multicast and not ip.is_reserved,
                    f'non-public address returned for {self.host}')
        error = None
        for family, kind, proto, _, address in info:
            sock = socket.socket(family, kind, proto)
            try:
                sock.settimeout(self.timeout)
                sock.connect(address)
                self.sock = self._context.wrap_socket(sock, server_hostname=self.host)
                return
            except OSError as err:
                error = err
                sock.close()
        raise error


def proxy(conn, host, upstream):
    with conn.makefile('rb') as stream:
        method, path, headers = request(stream)
        require(path.startswith('/') and not path.startswith('//'), 'not an origin-form request')
        if host == NCPS_HOST:
            require(method in ('GET', 'HEAD') and headers.get('content-length', '0') == '0', 'ncps is read-only')
            require(NCPS_PATH.fullmatch(path) and '..' not in path, 'not an approved read-only ncps path')
        if host == FORGE_HOST:
            require(FORGE.fullmatch(path), 'not an approved public forge repository')
        body = None
        send = {name: headers[name] for name in GET_HEADERS if name in headers}
        send['User-Agent'] = 'renovate-artifacts/1'
        if method == 'POST':
            # Git smart HTTP fetch uses this POST; never forward receive-pack
            # or arbitrary writes and never pass through guest credentials.
            require(host in GIT_HOSTS
                    and re.fullmatch(r'/[A-Za-z0-9._/-]+/git-upload-pack', path)
                    and headers.get('content-type') == 'application/x-git-upload-pack-request', 'write request denied')
            length = headers.get('content-length', '')
            require(re.fullmatch(r'[0-9]{1,6}', length) and 0 < int(length) <= 65536, 'oversize Git request')
            body = exact(stream, int(length))
            send['Content-Type'] = headers['content-type']
        else:
            require(method in ('GET', 'HEAD') and headers.get('content-length', '0') == '0', 'write request denied')
    origin = PublicHTTPS(host, timeout=30, context=upstream)
    try:
        origin.request(method, path, body=body, headers=send)
        with origin.getresponse() as response:
            require(200 <= response.status <= 599, 'invalid upstream status')
            head = [f'HTTP/1.1 {response.status} Origin\r\n', 'Connection: close\r\n']
            for name in RESPONSE_HEADERS:
                value = response.getheader(name)
                if value is not None and all(' ' <= c <= '~' for c in value):
                    head.append(f'{name}: {value}\r\n')
            length = response.getheader('content-length')
            if length and length.isdecimal() and not response.chunked:
                require(int(length) <= MAX_TRANSFER, 'upstream response exceeds byte cap')
                head.append(f'content-length: {length}\r\n')
            conn.sendall((''.join(head) + '\r\n').encode('ascii'))
            deadline = time.monotonic() + 600
            left = MAX_TRANSFER
            while chunk := response.read(65536):
                left -= len(chunk)
                require(left >= 0 and time.monotonic() < deadline, 'upstream response exceeds transfer limits')
                conn.sendall(chunk)
    finally:
        origin.close()


def handle(conn, downstream, upstream, ca):
    with conn:
        conn.settimeout(10)
        try:
            with conn.makefile('rb') as stream:
                method, target, headers = request(stream)
            require(headers.get('content-length', '0') == '0', 'unexpected proxy request body')
            if method == 'GET' and target == '/ca.pem':
                conn.sendall(f'HTTP/1.1 200 OK\r\nContent-Length: {len(ca)}\r\n\r\n'.encode() + ca)
                return
            require(method == 'CONNECT' and target.endswith(':443') and approved(target[:-4]), 'destination denied')
        except (OSError, ValueError):
            try:
                conn.sendall(b'HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')
            except OSError:
                pass
            return
        try:
            conn.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\n')
            with downstream.wrap_socket(conn, server_side=True) as tunnel:
                tunnel.settimeout(30)
                proxy(tunnel, target[:-4], upstream)
        except (OSError, ValueError, http.client.HTTPException):
            # Fail closed (including on private addresses and unexpected redirects).
            pass


def main():
    require(os.environ.get('LISTEN_FDS') == '1' and int(os.environ.get('LISTEN_PID', '0')) == os.getpid(),
            'egress proxy requires its systemd socket')
    with tempfile.TemporaryDirectory() as work, socket.socket(fileno=3) as listener:
        downstream, upstream, ca = certificates(Path(work))
        slots = threading.BoundedSemaphore(16)
        with concurrent.futures.ThreadPoolExecutor(max_workers=16) as pool:
            def serve(conn):
                try:
                    handle(conn, downstream, upstream, ca)
                finally:
                    slots.release()

            while True:
                slots.acquire()
                conn, _ = listener.accept()
                pool.submit(serve, conn)


if __name__ == '__main__':
    main()
