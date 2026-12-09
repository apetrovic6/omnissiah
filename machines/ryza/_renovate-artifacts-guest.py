import hashlib
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from common import (
    DELETE, EXECUTABLE, HEADER, LOCK, OPERATIONS, REGULAR, RENDER_ROOT, REPLY_LIMIT,
    REQUEST_LIMIT, SYMLINK, TOFU, decode, exact, output_name, parent_at, provider_change, read_regular,
    replace, reply, require, safe_link,
)

NIX = ['nix', '--option', 'accept-flake-config', 'false']
FAKE_HASH = b'sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
NCPS_MISS_HINTS = (
    b'helm-chart',
    b'helm pull',
    b'chart repository',
    b'Could not resolve host',
    b'no such host',
    b'Temporary failure in name resolution',
    b'network is unreachable',
    b'403 Forbidden',
    b'Failed to connect',
)


def run(*argv, capture=False, check=True):
    # The untrusted project can print arbitrary output. Keep diagnostics on the
    # guest disk and relay only a bounded tail, never the VM console or job data.
    with tempfile.TemporaryFile(dir='/work') as log:
        result = subprocess.run(argv, stdout=log, stderr=subprocess.STDOUT, check=False)
        if capture or (result.returncode and check):
            log.seek(max(0, log.tell() - 32768))
            detail = log.read()
            if result.returncode and check:
                raise ValueError(f'{argv[0]} exited {result.returncode}: '
                                 + detail[-1500:].decode('utf-8', errors='replace'))
            result.stdout = detail
        return result


def nix(command, *args, **kwargs):
    return run(*NIX, command, '--no-update-lock-file', *args, **kwargs)


def render_nix(command, *args):
    result = nix(command, *args, capture=True, check=False)
    if result.returncode:
        tail = result.stdout[-1200:].decode('utf-8', errors='replace')
        failed_build = (
            b"Cannot build '/nix/store/" in result.stdout
            or b"builder for '/nix/store/" in result.stdout
            or b"build of '/nix/store/" in result.stdout
        )
        if failed_build and any(hint in result.stdout for hint in NCPS_MISS_HINTS):
            raise ValueError(
                'render failed: chart or FOD missing from ncps '
                '(wait for trusted master CI to populate ncps after a flake.lock bump): ' + tail
            )
        raise ValueError(f'nix exited {result.returncode}: ' + tail)
    return result


def materialize(root, name, kind, data):
    with parent_at(root, name, create=kind != DELETE) as (fd, leaf):
        if kind == DELETE:
            os.unlink(leaf, dir_fd=fd)
        elif kind == SYMLINK:
            safe_link(name, data)
            os.symlink(os.fsdecode(data), leaf, dir_fd=fd)
        else:
            flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW
            with os.fdopen(os.open(leaf, flags, 0o755 if kind == EXECUTABLE else 0o644, dir_fd=fd), 'wb') as out:
                out.write(data)


def manifest_paths():
    target = Path(RENDER_ROOT)
    # os.walk does not traverse symlinks, so check that none are hidden in the
    # directory entries. Check the prefix as well before walking it.
    require(target.is_dir() and not any(p.is_symlink() for p in (target, *target.parents)),
            'renderer did not create an ordinary manifest directory')
    for directory, dirs, names in os.walk(target, followlinks=False):
        require(not any((Path(directory) / d).is_symlink() for d in dirs),
                'renderer returned a manifest directory symlink')
        for name in names:
            path = str(Path(directory) / name)
            require(output_name('render', path), f'unexpected render output: {path}')
            yield path


def render(root, originals):
    pending = {}
    for name, kind, before in originals:
        with parent_at(root, name) as (fd, leaf):
            pending[name] = read_regular(fd, leaf)
        materialize(root, name, kind, before)

    run('git', 'init', '-q', '--initial-branch=artifact-base')
    run('git', 'add', '--force', '--all')
    run('git', '-c', 'user.name=Artifact snapshot', '-c', 'user.email=artifact@invalid',
        'commit', '-qm', 'Isolated artifact input')
    old = {}
    for name in manifest_paths():
        with parent_at(root, name) as (fd, leaf):
            kind, data = read_regular(fd, leaf)
            require(kind == REGULAR, f'executable base manifest: {name}')
            old[name] = hashlib.sha256(data).digest()
    drift = '.#nixidyChecks.x86_64-linux.prod'
    # A stale baseline must not be absorbed into an unrelated Renovate change.
    render_nix('build', '--no-link', drift)
    for name, (kind, data) in pending.items():
        materialize(root, name, kind, data)
    run('git', 'add', '--force', '--', *pending)
    render_nix('run', '.#render-prod')
    records = []
    total = 4 + HEADER.size
    for name in sorted(manifest_paths()):
        with parent_at(root, name) as (fd, leaf):
            kind, data = read_regular(fd, leaf)
        require(kind == REGULAR, f'executable render output: {name}')
        if hashlib.sha256(data).digest() != old.pop(name, None):
            total += HEADER.size + len(name) + len(data)
            require(total <= REPLY_LIMIT, 'renderer output exceeds byte cap')
            records.append((name, REGULAR, data))
    # Stage only authorized outputs inside the guest, including additions and
    # deletions; a Git flake otherwise omits new files from the drift check.
    run('git', 'add', '--force', '--all', '--', RENDER_ROOT)
    render_nix('build', '--no-link', drift)
    records.extend((name, DELETE, b'') for name in sorted(old))
    return records


def tofu(originals):
    [(name, kind, before)] = originals
    require(name == TOFU and kind == REGULAR, 'invalid provider original')
    pin_file = Path(TOFU)
    current = pin_file.read_bytes()
    pin = provider_change(before, current)
    provider = pin[1].decode('ascii')
    pin_file.write_bytes(replace(current, pin.span(3), FAKE_HASH))
    target = f'.#tofunix.offline.sources."{provider}"'
    mismatch = nix('build', '--no-link', target, capture=True, check=False)
    derivation = re.escape(('opentofu-fetch-provider-spec-' + provider.replace('/', '-')).encode())
    match = re.search(
        rb"hash mismatch in fixed-output derivation '/nix/store/[a-z0-9]+-" + derivation
        + rb"\.drv':\s*specified:\s*" + re.escape(FAKE_HASH)
        + rb'\s*got:\s*(sha256-[A-Za-z0-9+/]{43}=)', mismatch.stdout
    )
    require(mismatch.returncode != 0 and match is not None, 'expected a hash mismatch for ' + provider
            + ': ' + mismatch.stdout[-1000:].decode('utf-8', errors='replace'))
    updated = replace(current, pin.span(3), match[1])
    pin_file.write_bytes(updated)
    built = nix('build', '--no-link', '--print-out-paths', '.#tofunix.offline', capture=True)
    paths = re.findall(rb'(?m)^/nix/store/[a-z0-9]{32}-[A-Za-z0-9._+?-]+$', built.stdout)
    require(len(paths) == 1, 'expected one offline output path')
    [out] = paths
    run(os.fsdecode(out) + '/bin/tofunix-offline', 'lock', str(Path(LOCK).resolve()))
    return [(TOFU, REGULAR, updated), (LOCK, REGULAR, Path(LOCK).read_bytes())]


def main():
    os.mkdir('/work/checkout')
    os.chdir('/work/checkout')
    root = os.open('.', os.O_RDONLY | os.O_DIRECTORY)
    try:
        with open('/dev/artifact-request', 'rb') as request:
            ca_length = int.from_bytes(exact(request, 2), 'big')
            require(0 < ca_length <= 8192, 'invalid proxy CA')
            Path('/work/worker-ca.pem').write_bytes(exact(request, ca_length))
            require(exact(request, 4) == b'REQ1', 'invalid request magic')
            operation = OPERATIONS[exact(request, 1)[0]]
            for name, kind, data in decode(request, REQUEST_LIMIT - 5, (REGULAR, EXECUTABLE, SYMLINK)):
                materialize(root, name, kind, data)
            originals = list(decode(request, REQUEST_LIMIT + 2 + ca_length - request.tell(), (REGULAR, DELETE)))
        records = render(root, originals) if operation == 'render' else tofu(originals)
        with open('/dev/artifact-response', 'wb') as response:
            reply(response, records)
    finally:
        os.close(root)


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, IndexError, subprocess.SubprocessError) as err:
        message = str(err).encode('utf-8', errors='replace')[-2048:]
        with open('/dev/artifact-response', 'wb') as response:
            response.write(b'ERR1' + len(message).to_bytes(2, 'big') + message)
        sys.exit(1)
