import hashlib
import os
import re
import secrets
import socket
import stat
import subprocess
import sys

from common import (
    APP_ROOT, DELETE, EXECUTABLE, FILE_LIMIT, HEADER, MAX_FILES, OPERATIONS, PROVIDERS, REGULAR,
    REQUEST_LIMIT, SYMLINK, TOFU, encode, parent_at, parts, provider_change, read_regular, replace,
    reply_records, require, safe_link,
)

MODES = {b'100644': REGULAR, b'100755': EXECUTABLE, b'120000': SYMLINK}
CLIENT_SECONDS = int('@clientSeconds@')
TAG = rb'v?[0-9][A-Za-z0-9_.-]*'
IMAGE = re.compile(
    rb'(?m)^([ \t]*image[ \t]*=[ \t]*"[a-z0-9][a-z0-9._/-]*(?::[0-9]+/[a-z0-9._/-]+)?:)'
    + TAG + rb'(?:@sha256:[a-f0-9]{64})?(";)'
)
REPOSITORY_TAG = re.compile(
    rb'(?m)^([ \t]*repository[ \t]*=[ \t]*"[a-z0-9][a-z0-9._/-]*";[ \t]*'
    rb'(?:\r?\n[ \t]*#[^\r\n]*)*\r?\n[ \t]*tag[ \t]*=[ \t]*")' + TAG + rb'(";)'
)
BARE_TAG = re.compile(rb'(?m)^([ \t]*(?:image\.tag|imageTag|tag)[ \t]*=[ \t]*")' + TAG + rb'(";)')
REPOSITORY_TAG_FILES = {
    'augur/glances/default.nix', 'cogitator/obsidian/default.nix', 'munitorum/yarr/_seerr/default.nix',
}
BARE_TAG_FILES = {
    'cogitator/kaneo/default.nix', 'enginarium/redis-operator/default.nix',
    'pharos/pocket-id/default.nix', 'scriptorium/ncps/_redis-haproxy.nix',
}


def normalize_render(name, data):
    relative = name.removeprefix(APP_ROOT)
    if relative != name and name.endswith('.nix'):
        data = IMAGE.sub(rb'\1[version]\2', data)
        if relative in REPOSITORY_TAG_FILES:
            data = REPOSITORY_TAG.sub(rb'\1[version]\2', data)
        if relative in BARE_TAG_FILES:
            data = BARE_TAG.sub(rb'\1[version]\2', data)
    return data


def git(*args, limit=8 * 1024**2):
    # Only Git object/index reads. No diff drivers, filters, fsmonitor, hooks,
    # discovery of an ancestor worktree, remote connections, or inherited config.
    env = {'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null',
           'GIT_NO_REPLACE_OBJECTS': '1', 'GIT_OPTIONAL_LOCKS': '0', 'LC_ALL': 'C'}
    argv = ['@git@', '--git-dir=.git', '--work-tree=.', '-c', 'core.fsmonitor=false', *args]
    with subprocess.Popen(argv, stdout=subprocess.PIPE, env=env) as child:
        try:
            result = child.stdout.read(limit + 1)
            require(len(result) <= limit, 'Git snapshot exceeds its limits')
            require(child.wait(timeout=10) == 0, 'cannot read checkout Git data')
            return result
        finally:
            if child.poll() is None:
                child.kill()


def name_entries(blob):
    for entry in blob.split(b'\0')[:-1]:
        attrs, path = entry.split(b'\t', 1)
        name = path.decode('ascii')
        parts(name)
        yield attrs.split(), name


def checkout():
    metadata = os.lstat('.git').st_mode
    require(stat.S_ISDIR(metadata) or stat.S_ISREG(metadata), 'run from a Git checkout root')
    tree = {}
    for (mode, kind, oid, size), name in name_entries(git('ls-tree', '-rlz', 'HEAD')):
        require(kind == b'blob' and mode in MODES and int(size) <= FILE_LIMIT,
                f'unsupported tracked Git entry: {name}')
        tree[name] = (MODES[mode], oid, int(size))
    index = {}
    for (mode, oid, stage), name in name_entries(git('ls-files', '--cached', '--stage', '-z')):
        require(stage == b'0' and mode in MODES and name not in index, f'unmerged or unsupported input: {name}')
        index[name] = (MODES[mode], oid)
    require(len(index) <= MAX_FILES and tree.keys() <= index.keys(), 'pending index deletions are not inputs')
    return tree, index


def snapshot(stream, root, operation, tree, index):
    stream.write(b'REQ1' + bytes([OPERATIONS.index(operation)]))
    size = 5 + HEADER.size * 2
    pending = {}
    for name, (mode, _) in index.items():
        with parent_at(root, name) as (fd, leaf):
            if mode == SYMLINK:
                actual, data = SYMLINK, os.fsencode(os.readlink(leaf, dir_fd=fd))
                safe_link(name, data)
            else:
                actual, data = read_regular(fd, leaf)
        require(actual == mode, f'pending mode change: {name}')
        size += HEADER.size + len(name) + len(data)
        if name not in tree:
            require(operation == 'render' and mode == REGULAR and name.startswith(APP_ROOT)
                    and name.endswith('.nix'), f'unsupported staged addition: {name}')
            pending[name] = (DELETE, b'', data)
        else:
            base_mode, oid, old_size = tree[name]
            require(base_mode == mode, f'pending mode change: {name}')
            h = hashlib.sha1() if len(oid) == 40 else hashlib.sha256()
            h.update(f'blob {len(data)}\0'.encode())
            h.update(data)
            if h.hexdigest().encode() != oid:
                allowed = mode == REGULAR and (
                    (operation == 'render' and name.startswith(APP_ROOT) and name.endswith('.nix'))
                    or (operation == 'tofu' and name == TOFU)
                )
                require(allowed, f'unrelated pending checkout change: {name}')
                previous = git('cat-file', 'blob', oid.decode('ascii'), limit=old_size)
                if operation == 'render':
                    require(normalize_render(name, previous) == normalize_render(name, data),
                            f'non-image input change: {name}')
                else:
                    provider_change(previous, data)
                pending[name] = (mode, previous, data)
        if name in pending:
            size += HEADER.size + len(name) + len(pending[name][1])
        require(size <= REQUEST_LIMIT, 'checkout exceeds worker input byte cap')
        encode(stream, name, mode, data)
    require(pending, 'no pending dependency changes')
    stream.write(bytes(HEADER.size))
    for name, (mode, previous, _) in pending.items():
        encode(stream, name, mode, previous)
    stream.write(bytes(HEADER.size))
    return pending


def check_destination(root, name, tree):
    try:
        with parent_at(root, name) as (fd, leaf):
            mode = os.stat(leaf, dir_fd=fd, follow_symlinks=False).st_mode
            require(name in tree and stat.S_ISREG(mode) and not mode & 0o7111,
                    f'unsafe artifact destination: {name}')
    except FileNotFoundError:
        require(name not in tree, f'tracked artifact destination disappeared: {name}')


def install(root, operation, records, tree, pending):
    if operation == 'tofu':
        _, old, current = pending[TOFU]
        pin = provider_change(old, current)
        new = next(data for name, _, data in records if name == TOFU)
        match = PROVIDERS.search(new, pin.start())
        require(match is not None and match[1] == pin[1]
                and replace(current, pin.span(3), match[3]) == new,
                'guest provider update must replace only the requested source hash')
    for name, kind, _ in records:
        require(kind != DELETE or name in tree, f'guest deleted an untracked path: {name}')
        check_destination(root, name, tree)
    # A complete response has passed both protocol and worktree checks. Renovate
    # decides which files to add to its index and publishes a single commit.
    for name, kind, data in records:
        with parent_at(root, name, create=kind != DELETE) as (fd, leaf):
            if kind == DELETE:
                os.unlink(leaf, dir_fd=fd)
            else:
                temp = '.renovate-' + secrets.token_hex(16)
                try:
                    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
                    with os.fdopen(os.open(temp, flags, 0o644, dir_fd=fd), 'wb') as out:
                        out.write(data)
                    os.replace(temp, leaf, src_dir_fd=fd, dst_dir_fd=fd)
                finally:
                    try:
                        os.unlink(temp, dir_fd=fd)
                    except FileNotFoundError:
                        pass


def main():
    require(len(sys.argv) == 2 and sys.argv[1] in OPERATIONS, 'usage: renovate-artifacts render|tofu')
    operation = sys.argv[1]
    tree, index = checkout()
    root = os.open('.', os.O_RDONLY | os.O_DIRECTORY)
    try:
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(CLIENT_SECONDS)
            sock.connect('@brokerSocket@')
            with sock.makefile('wb') as out:
                pending = snapshot(out, root, operation, tree, index)
            sock.shutdown(socket.SHUT_WR)
            with sock.makefile('rb') as reply:
                records = reply_records(operation, reply)
                require(not reply.read(1), 'trailing artifact data')
        install(root, operation, records, tree, pending)
    finally:
        os.close(root)


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as err:
        sys.exit(f'renovate-artifacts: {err}')
