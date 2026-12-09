import os
import socket
import subprocess
import tempfile
import time

from common import OPERATIONS, REPLY_LIMIT, REQUEST_LIMIT, exact, reply, reply_records, require

WORKSPACE = 24 * 1024**3
VM_SECONDS = int('@vmSeconds@')
PROXY_CA_SECONDS = int('@proxyCaSeconds@')
REQUEST_SECONDS = int('@requestSeconds@')
MKFS_SECONDS = int('@mkfsSeconds@')
REPLY_SECONDS = int('@replySeconds@')
ERROR_SECONDS = int('@errorSeconds@')


def proxy_ca():
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(PROXY_CA_SECONDS)
        sock.connect('@egressSocket@')
        sock.sendall(b'GET /ca.pem HTTP/1.1\r\nHost: local\r\nConnection: close\r\n\r\n')
        with sock.makefile('rb') as response:
            require(response.readline(128) == b'HTTP/1.1 200 OK\r\n', 'egress proxy CA unavailable')
            header = response.readline(128)
            require(header.startswith(b'Content-Length: '), 'invalid egress proxy CA response')
            size = int(header.removeprefix(b'Content-Length: '))
            require(0 < size <= 8192 and response.readline(4) == b'\r\n', 'invalid egress proxy CA size')
            return exact(response, size)


def copy_input(conn, request):
    cert = proxy_ca()
    request.write(len(cert).to_bytes(2, 'big'))
    request.write(cert)
    with conn.makefile('rb') as source:
        deadline = time.monotonic() + REQUEST_SECONDS
        prefix = b''
        while len(prefix) < 5:
            conn.settimeout(max(0.001, deadline - time.monotonic()))
            received = source.read1(5 - len(prefix))
            require(received and time.monotonic() < deadline, 'truncated worker request header')
            prefix += received
        require(prefix[:4] == b'REQ1' and prefix[4] < len(OPERATIONS), 'invalid request header')
        request.write(prefix)
        left = REQUEST_LIMIT - len(prefix)
        while True:
            conn.settimeout(max(0.001, deadline - time.monotonic()))
            chunk = source.read1(min(left + 1, 1024**2))
            if not chunk:
                break
            left -= len(chunk)
            require(left >= 0 and time.monotonic() < deadline, 'artifact input exceeds broker cap')
            request.write(chunk)
    request.truncate((request.tell() + 511) & ~511)
    request.flush()
    return OPERATIONS[prefix[4]]


def vm(disk, request, response):
    # The only guest-writable host file descriptors are anonymous raw disks.
    # In particular the host never mounts or interprets a guest filesystem.
    disk.truncate(WORKSPACE)
    response.truncate(REPLY_LIMIT)
    fds = (disk.fileno(), request.fileno(), response.fileno())
    fd = lambda file: f'/proc/self/fd/{file.fileno()}'
    subprocess.run(['@mkfs@', '-q', '-F', '-m', '0', '-E', 'nodiscard', fd(disk)],
                   pass_fds=(disk.fileno(),), check=True, timeout=MKFS_SECONDS)
    command = [
        '@qemu@', '-nodefaults', '-no-user-config', '-no-reboot', '-display', 'none',
        '-monitor', 'none', '-serial', 'none', '-parallel', 'none', '-sandbox',
        # guestfwd's child calls setsid(), classified by QEMU as privileged.
        # The systemd unit denies identity changes and new privileges.
        'on,obsolete=deny,elevateprivileges=allow,spawn=allow,resourcecontrol=deny',
        '-machine', 'pc,accel=@accel@,dump-guest-core=off,mem-merge=off',
        '-cpu', '@cpu@', '-m', '5120', '-smp', '4',
        '-kernel', '@kernel@', '-initrd', '@initrd@', '-append', 'quiet panic=-1 rdinit=/init',
        '-netdev', 'user,id=public,restrict=on,ipv6=off,guestfwd=tcp:10.0.2.100:3128-cmd:'
        '@socat@ STDIO UNIX-CONNECT:@egressSocket@',
        '-device', 'virtio-net-pci,netdev=public,addr=0x9',
        '-object', 'rng-random,id=seed,filename=/dev/urandom',
        '-device', 'virtio-rng-pci,rng=seed,addr=0xa',
    ]
    devices = [('@image@', True, 'base'), (fd(disk), False, 'work'),
               (fd(request), True, 'request'), (fd(response), False, 'response')]
    for i, (path, readonly, serial) in enumerate(devices):
        command.extend([
            '-drive', f'if=none,id=d{i},file={path},format=raw,cache=writeback,readonly={"on" if readonly else "off"}',
            '-device', f'virtio-blk-pci,drive=d{i},serial=artifact-{serial},addr={5 + i:#x}',
        ])
    subprocess.run(command, env={'PATH': '@hostPath@'}, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                   pass_fds=fds, check=True, timeout=VM_SECONDS)


def handle(conn):
    with tempfile.TemporaryFile() as disk, tempfile.TemporaryFile() as request, tempfile.TemporaryFile() as response:
        operation = copy_input(conn, request)
        vm(disk, request, response)
        response.seek(0)
        # Do not forward the guest disk verbatim. Validate every record before
        # returning any, then emit only the canonical bounded artifact message.
        records = reply_records(operation, response)
        conn.settimeout(REPLY_SECONDS)
        with conn.makefile('wb') as out:
            reply(out, records)


def main():
    require(os.environ.get('LISTEN_FDS') == '1' and int(os.environ.get('LISTEN_PID', '0')) == os.getpid(),
            'worker broker requires its systemd socket')
    listener = socket.socket(fileno=3)
    with listener:
        while True:
            conn, _ = listener.accept()
            with conn:
                try:
                    handle(conn)
                except (OSError, ValueError, subprocess.SubprocessError) as err:
                    detail = str(err).encode('utf-8', errors='replace')[-2048:]
                    try:
                        conn.settimeout(ERROR_SECONDS)
                        conn.sendall(b'ERR1' + len(detail).to_bytes(2, 'big') + detail)
                    except OSError:
                        pass


if __name__ == '__main__':
    main()
