"""Compose ntfy's declarative auth from several clan-var env files into one EnvironmentFile.

Usage: _ntfy-auth-compose.py OUT INPUT...

ntfy reads NTFY_AUTH_USERS / NTFY_AUTH_ACCESS / NTFY_AUTH_TOKENS from its environment. Two
EnvironmentFiles with the same keys would not add up: the later one replaces the earlier lists. So
this joins each key's comma-separated entries in input order and writes one 0400 file atomically.
Inputs are parsed strictly (only `KEY='value'` lines of those three keys and blank lines; nothing is
evaluated by a shell); a user declared twice or anything unexpected refuses, leaving the old file.
"""

import os
import re
import sys
import tempfile
from pathlib import Path

KEYS = ("NTFY_AUTH_USERS", "NTFY_AUTH_ACCESS", "NTFY_AUTH_TOKENS")
LINE = re.compile(r"(NTFY_AUTH_USERS|NTFY_AUTH_ACCESS|NTFY_AUTH_TOKENS)='([^'\n]*)'")


def parse(path):
    found = {}
    for number, line in enumerate(Path(path).read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip():
            continue
        match = LINE.fullmatch(line.strip())
        if not match or match.group(1) in found:
            raise SystemExit(f"ntfy-auth-compose: {path}:{number}: unexpected line")
        found[match.group(1)] = match.group(2)
    return found


def compose(paths):
    merged = {key: [] for key in KEYS}
    for path in paths:
        for key, value in parse(path).items():
            merged[key] += [entry for entry in value.split(",") if entry]
    users = [entry.split(":", 1)[0] for entry in merged["NTFY_AUTH_USERS"]]
    if len(users) != len(set(users)):
        raise SystemExit("ntfy-auth-compose: a user is declared by two inputs")
    return "".join(f"{key}='{','.join(merged[key])}'\n" for key in KEYS)


def main(out, *inputs):
    if not inputs:
        raise SystemExit("ntfy-auth-compose: no inputs")
    text = compose(inputs)
    out = Path(out)
    old = os.umask(0o077)
    try:
        with tempfile.NamedTemporaryFile("w", dir=out.parent, delete=False, encoding="utf-8") as stream:
            stream.write(text)
        os.chmod(stream.name, 0o400)
        os.replace(stream.name, out)
    finally:
        os.umask(old)


if __name__ == "__main__":
    main(*sys.argv[1:])
