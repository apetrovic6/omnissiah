"""Compose ntfy's declarative auth from the ntfy-access var plus optional extra vars (HOM-64).

Usage: _ntfy-auth-compose.py OUT MANDATORY [OPTIONAL...]

ntfy reads NTFY_AUTH_USERS / NTFY_AUTH_ACCESS / NTFY_AUTH_TOKENS from its environment. Two
EnvironmentFiles with the same keys would not add up (the later replaces the earlier lists), so this
joins each key's comma-separated entries in input order into one 0400 file, written atomically. It
runs at every ntfy-sh start (RuntimeDirectory: nothing is kept between starts).

The first input (ntfy-access: Alertmanager and the phone) is mandatory and wins: if an optional input
is missing, unreadable, malformed (anything but `KEY='value'` lines of those three keys; nothing is
evaluated by a shell) or declares a user twice, the output is the mandatory file unchanged and the
problem is logged loudly. Failing the review notices is better than failing the alerts.
"""

import os
import re
import sys
import tempfile
from pathlib import Path

KEYS = ("NTFY_AUTH_USERS", "NTFY_AUTH_ACCESS", "NTFY_AUTH_TOKENS")
LINE = re.compile(r"(NTFY_AUTH_USERS|NTFY_AUTH_ACCESS|NTFY_AUTH_TOKENS)='([^'\n]*)'")


class Unusable(Exception):
    pass


def parse(path):
    try:
        text = Path(path).read_text(encoding="utf-8")
    except (OSError, UnicodeError) as error:
        raise Unusable(f"{path}: unreadable ({type(error).__name__})") from None
    found = {}
    for number, line in enumerate(text.splitlines(), 1):
        if not line.strip():
            continue
        match = LINE.fullmatch(line.strip())
        if not match or match.group(1) in found:
            raise Unusable(f"{path}:{number}: unexpected line")
        found[match.group(1)] = match.group(2)
    return found


def compose(paths):
    merged = {key: [] for key in KEYS}
    for path in paths:
        for key, value in parse(path).items():
            merged[key] += [entry for entry in value.split(",") if entry]
    users = [entry.split(":", 1)[0] for entry in merged["NTFY_AUTH_USERS"]]
    if len(users) != len(set(users)):
        raise Unusable("a user is declared by two inputs")
    return "".join(f"{key}='{','.join(merged[key])}'\n" for key in KEYS)


def write(out, data):
    out = Path(out)
    old = os.umask(0o077)
    try:
        with tempfile.NamedTemporaryFile("wb", dir=out.parent, delete=False) as stream:
            stream.write(data)
        os.chmod(stream.name, 0o400)
        os.replace(stream.name, out)
    finally:
        os.umask(old)


def main(out, mandatory, *optional):
    base = Path(mandatory).read_bytes()  # without it ntfy can't start anyway: fail
    try:
        data = compose((mandatory, *optional)).encode() if optional else base
    except Unusable as error:
        print(f"ntfy-auth-compose: WARNING: {error}; using {mandatory} alone (extra accounts are OFF)",
              file=sys.stderr, flush=True)
        data = base
    write(out, data)


if __name__ == "__main__":
    main(*sys.argv[1:])
