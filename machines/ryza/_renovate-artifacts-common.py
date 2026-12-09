import contextlib
import os
import posixpath
import re
import stat
import struct

REQUEST_LIMIT = 384 * 1024**2
REPLY_LIMIT = 48 * 1024**2
FILE_LIMIT = 32 * 1024**2
MAX_FILES = 8000
REGULAR, EXECUTABLE, SYMLINK, DELETE = range(1, 5)
RENDER_ROOT = 'modules/noosphere/taghmata/nixidy/manifests/prod'
APP_ROOT = 'modules/taghmata/nixidy/apps/'
TOFU = 'modules/taghmata/tofunix.nix'
LOCK = '.terraform.lock.hcl'
OPERATIONS = ('render', 'tofu')
HEADER = struct.Struct('!BHI')
PATH_PART = re.compile(r'[A-Za-z0-9._+@()-]+\Z')
PROVIDERS = re.compile(
    rb'(?m)^[ \t]*"([a-z0-9-]+/[a-z0-9-]+)" = \{\n[ \t]*version = "([0-9]+\.[0-9]+\.[0-9]+)";'
    rb'\n[ \t]*hash = "(sha256-[A-Za-z0-9+/]{43}=)";\n[ \t]*\};'
)


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def replace(data, span, value):
    return data[:span[0]] + value + data[span[1]:]


def provider_change(before, after):
    old = {m[1]: m for m in PROVIDERS.finditer(before)}
    changed = [m for m in PROVIDERS.finditer(after) if m[1] in old and m[2] != old[m[1]][2]]
    require(len(changed) == 1, 'provider task requires exactly one version change')
    pin = changed[0]
    require(replace(before, old[pin[1]].span(2), pin[2]) == after,
            'provider task accepts only the version change as input')
    return pin


def parts(name):
    values = name.split('/')
    require(len(name) <= 1024 and all(
        PATH_PART.fullmatch(x) and x.lower() not in ('.', '..', '.git')
        for x in values
    ), f'invalid path: {name!r}')
    return values


def safe_link(name, data):
    target = data.decode('ascii')
    joined = posixpath.normpath(posixpath.join(posixpath.dirname(name), target))
    require(len(target) <= 1024, f'invalid tracked symlink: {name}')
    parts(joined)


def output_name(operation, name):
    parts(name)
    if operation == 'render':
        return name.startswith(RENDER_ROOT + '/') and name.endswith('.yaml')
    return name in (TOFU, LOCK)


def exact(stream, size):
    data = stream.read(size)
    require(len(data) == size, 'truncated worker message')
    return data


def encode(stream, name, kind, contents):
    parts(name)
    data = name.encode('ascii')
    require(len(contents) <= FILE_LIMIT, f'file too large: {name}')
    stream.write(HEADER.pack(kind, len(data), len(contents)))
    stream.write(data)
    stream.write(contents)


def decode(stream, budget, kinds):
    seen = set()
    while True:
        kind, length, size = HEADER.unpack(exact(stream, HEADER.size))
        if (kind, length, size) == (0, 0, 0):
            return
        budget -= HEADER.size + length + size
        require(kind in kinds and 0 < length <= 1024 and size <= FILE_LIMIT
                and budget >= HEADER.size and len(seen) < MAX_FILES,
                'worker message exceeds record limits or uses an invalid file type')
        require(kind != DELETE or size == 0, 'deletion contains file data')
        name = exact(stream, length).decode('ascii')
        parts(name)
        require(name not in seen, f'duplicate path: {name}')
        seen.add(name)
        yield name, kind, exact(stream, size)


@contextlib.contextmanager
def parent_at(root, name, create=False):
    """Never resolve a symlink, including at a parent of the final component."""
    *dirs, leaf = parts(name)
    fd = os.dup(root)
    try:
        for component in dirs:
            if create:
                try:
                    os.mkdir(component, 0o755, dir_fd=fd)
                except FileExistsError:
                    pass
            child = os.open(component, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = child
        yield fd, leaf
    finally:
        os.close(fd)


def read_regular(fd, leaf):
    require(stat.S_ISREG(os.stat(leaf, dir_fd=fd, follow_symlinks=False).st_mode),
            f'not an ordinary file: {leaf}')
    with os.fdopen(os.open(leaf, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd), 'rb') as src:
        st = os.fstat(src.fileno())
        require(stat.S_ISREG(st.st_mode) and not st.st_mode & 0o7000,
                f'not an ordinary file: {leaf}')
        require(st.st_size <= FILE_LIMIT, f'file too large: {leaf}')
        data = src.read(FILE_LIMIT + 1)
        require(len(data) <= FILE_LIMIT, f'file too large: {leaf}')
        return (EXECUTABLE if st.st_mode & 0o111 else REGULAR), data


def reply_records(operation, stream):
    magic = exact(stream, 4)
    if magic == b'ERR1':
        size = struct.unpack('!H', exact(stream, 2))[0]
        require(size <= 2048, 'invalid worker diagnostic')
        message = exact(stream, size).decode('utf-8', errors='replace')
        raise ValueError('guest task failed: ' + ''.join(c if ' ' <= c <= '~' else ' ' for c in message))
    require(magic == b'OUT1', 'VM did not return an artifact response')
    records = list(decode(stream, REPLY_LIMIT - 4, (REGULAR, DELETE)))
    names = {name for name, _, _ in records}
    for name, kind, _ in records:
        require(output_name(operation, name), f'guest output path not allowed: {name}')
        require(operation == 'render' or kind == REGULAR, 'provider artifacts cannot be deleted')
        ancestor = posixpath.dirname(name)
        while ancestor:
            require(ancestor not in names, f'conflicting guest output paths: {ancestor}, {name}')
            ancestor = posixpath.dirname(ancestor)
    if operation == 'tofu':
        require(names == {TOFU, LOCK}, 'incomplete provider artifacts')
    return records


def reply(stream, records):
    stream.write(b'OUT1')
    for name, kind, contents in records:
        encode(stream, name, kind, contents)
    stream.write(bytes(HEADER.size))
