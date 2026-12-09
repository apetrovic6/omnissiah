import concurrent.futures
import http.client
import ipaddress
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

# Dependency origins and their download/redirect endpoints, not the lab's
# internal services. Wildcards are confined to public package/chart hosts.
HOSTS = frozenset('''
    api.flakehub.com api.github.com api.opentofu.org auth.docker.io bitnami.com cache.nixos.org
    charts.jetstack.io charts.longhorn.io cloudnative-pg.io codeload.github.com code.forgejo.org codeberg.org
    dl.k8s.io docker.io download.docker.com flakehub.com forge.ugalabugala.org ghcr.io git.clan.lol
    github.com gitlab.com gitlab.gnome.org gitea.com gnu.org go.dev go.uber.org golang.org
    helm.goharbor.io helm.nginx.com helm.noste.dev kubernetes.github.io nixos.org
    objects.githubusercontent.com pkg-containers.githubusercontent.com production.cloudflare.docker.com proxy.golang.org
    quay.io raw.githubusercontent.com registry-1.docker.io registry.npmjs.org
    registry.opentofu.org registry.terraform.io release-assets.githubusercontent.com
    releases.hashicorp.com releases.nixos.org s3.amazonaws.com spectrum-os.org
    storage.googleapis.com sum.golang.org tarballs.nixos.org
    www.gnu.org www.openssl.org www.python.org zlib.net
'''.split())
SUFFIXES = ('github.io', 'cachix.org')
FORGE = re.compile(
    r'/manjo/(?:cuda-packages|pilot|rust-app-template)(?:\.git)?'
    r'(?:/?|/HEAD|/info/refs(?:\?service=git-upload-pack)?|/git-upload-pack'
    r'|/objects/(?:info/packs|[a-f0-9]{2}/[a-f0-9]{38,62}|pack/pack-[a-f0-9]{40,64}\.(?:idx|pack)))\Z'
)
HOST_LABEL = re.compile(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\Z')
KEY = re.compile(rb'[A-Za-z0-9!#$%&\x27*+.^_`|~-]+\Z')
GET_HEADERS = ('accept', 'accept-encoding', 'git-protocol', 'range', 'if-none-match', 'if-modified-since')
RESPONSE_HEADERS = (
    'content-type', 'content-encoding', 'content-range', 'etag', 'last-modified',
    'cache-control', 'location', 'www-authenticate', 'docker-content-digest', 'docker-distribution-api-version',
)
MAX_TRANSFER = 2 * 1024**3


def approved(host):
    return host in HOSTS or any(
        host.endswith('.' + suffix) and HOST_LABEL.fullmatch(host.removesuffix('.' + suffix))
        for suffix in SUFFIXES
    )


def oci_bearer_allowed(host, path):
    if host == 'code.forgejo.org':
        return path.startswith('/v2/forgejo-helm/forgejo/')
    return host in ('ghcr.io', 'quay.io', 'registry-1.docker.io') and path.startswith('/v2/')


def certificates(directory):
    ca_key, ca, key, csr, cert, extensions = [str(directory / x) for x in ('ca.key', 'ca.pem', 'leaf.key', 'leaf.csr', 'leaf.pem', 'ext')]
    openssl = '@openssl@'
    quiet = dict(check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
    subprocess.run([openssl, 'req', '-new', '-x509', '-nodes', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1',
                    '-keyout', ca_key, '-out', ca, '-days', '3650', '-subj', '/CN=Disposable artifact proxy CA',
                    '-addext', 'basicConstraints=critical,CA:TRUE', '-addext', 'keyUsage=critical,keyCertSign'], **quiet)
    subprocess.run([openssl, 'req', '-new', '-nodes', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1',
                    '-keyout', key, '-out', csr, '-subj', '/CN=Artifact dependency proxy'], **quiet)
    names = sorted(HOSTS | {'*.' + suffix for suffix in SUFFIXES})
    Path(extensions).write_text('basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\n'
                                + 'subjectAltName=' + ','.join('DNS:' + name for name in names) + '\n')
    subprocess.run([openssl, 'x509', '-req', '-in', csr, '-CA', ca, '-CAkey', ca_key, '-CAcreateserial',
                    '-out', cert, '-days', '3650', '-extfile', extensions], **quiet)
    downstream = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    downstream.load_cert_chain(cert, key)
    upstream = ssl.create_default_context(cafile='@publicCa@')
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
        # Do not let TLS or a second DNS lookup pick an unchecked address. The
        # guest cannot send DNS and only approved names are ever resolved here.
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
        if host == 'forge.ugalabugala.org':
            require(FORGE.fullmatch(path), 'not an approved public forge repository')
        body = None
        send = {name: headers[name] for name in GET_HEADERS if name in headers}
        send['User-Agent'] = 'renovate-artifacts/1'
        if method == 'POST':
            # Git smart HTTP fetch uses this POST; never forward receive-pack
            # or arbitrary writes and never pass through guest credentials.
            require(host in ('forge.ugalabugala.org', 'github.com', 'gitlab.com', 'codeberg.org', 'spectrum-os.org')
                    and re.fullmatch(r'/[A-Za-z0-9._/-]+/git-upload-pack', path)
                    and headers.get('content-type') == 'application/x-git-upload-pack-request', 'write request denied')
            length = headers.get('content-length', '')
            require(re.fullmatch(r'[0-9]{1,6}', length) and 0 < int(length) <= 65536, 'oversize Git request')
            body = exact(stream, int(length))
            send['Content-Type'] = headers['content-type']
        else:
            require(method in ('GET', 'HEAD') and headers.get('content-length', '0') == '0', 'write request denied')
        auth = headers.get('authorization', '')
        if oci_bearer_allowed(host, path) and re.fullmatch(r'Bearer [A-Za-z0-9._~+/-]+=*', auth):
            # Only for anonymous public OCI token exchanges; the proxy itself
            # has no credentials, client certs, cookies, or netrc.
            send['Authorization'] = auth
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
