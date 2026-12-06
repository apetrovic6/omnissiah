#!/usr/bin/env python3
"""Deterministic fake slotctl / ssh-command binary for differential testing."""

import fcntl
import json
import os
from pathlib import Path
import shlex
import sys

state_file = Path(os.environ["FAKE_SLOTCTL_STATE"])
log_file = Path(os.environ["FAKE_SLOTCTL_LOG"])
stdin_data = sys.stdin.buffer.read()

mode = os.environ.get("FAKE_SLOTCTL_MODE", "local")
argv = sys.argv[1:]
hold_locked = False

if mode == "ssh":
    parsed = shlex.split(argv[0]) if argv else []
else:
    parsed = list(argv)
    if "--hold-fd" in parsed:
        idx = parsed.index("--hold-fd")
        fd = int(parsed[idx + 1])
        flags = fcntl.fcntl(fd, fcntl.F_GETFD)
        assert (flags & fcntl.FD_CLOEXEC) == 0, "hold-fd has CLOEXEC set"
        hold_locked = True

# Normalize --hold-fd <N> -> --hold-fd <HOLD_FD> so Python's raw fd number and Go's fd 3 compare cleanly,
# while recording hold_locked=True.
norm_argv = list(argv)
if mode == "local" and "--hold-fd" in norm_argv:
    idx = norm_argv.index("--hold-fd")
    norm_argv[idx + 1] = "<HOLD_FD>"

with log_file.open("a", encoding="utf-8") as lf:
    lf.write(
        json.dumps(
            {
                "mode": mode,
                "argv": norm_argv,
                "stdin": json.loads(stdin_data.decode("utf-8")) if stdin_data else None,
                "hold_locked": hold_locked,
            }
        )
        + "\n"
    )

st = json.loads(state_file.read_text(encoding="utf-8"))

i = 0
slot = "ryza-eph-1"
while i < len(parsed):
    if parsed[i] == "--slot":
        slot = parsed[i + 1]
        i += 2
    elif parsed[i] == "--hold-fd":
        i += 2
    else:
        break
verb = parsed[i] if i < len(parsed) else ""
rest = parsed[i + 1 :] if i < len(parsed) else []

overrides = st.get("verb_replies", {}).get(verb, [])
if overrides:
    rep = overrides.pop(0)
    state_file.write_text(json.dumps(st), encoding="utf-8")
    sys.stdout.buffer.write(rep.get("stdout", "").encode("latin1"))
    sys.stderr.buffer.write(rep.get("stderr", "").encode("latin1"))
    sys.exit(rep.get("code", 0))

if verb == "observe":
    sup_units = [
        f"microvm-{u}@{slot}.service"
        for u in ("tap-interfaces", "macvtap-interfaces", "pci-devices", "virtiofsd", "set-booted")
    ]
    sup_idle = st.get("support_idle", True)
    obs = {
        "vm": [st.get("vm_idle", True), st.get("vm_result", "success")],
        "support": [[u, sup_idle] for u in sup_units],
        "again": [
            st.get("again_idle", st.get("vm_idle", True)),
            st.get("again_result", st.get("vm_result", "success")),
        ],
        "run": st.get("run", None),
    }
    sys.stdout.buffer.write(json.dumps(obs, separators=(",", ":")).encode("utf-8"))
    sys.exit(0)
elif verb == "stage":
    st["run"] = rest[0]
    state_file.write_text(json.dumps(st), encoding="utf-8")
    sys.exit(0)
elif verb == "start":
    st["vm_idle"] = False
    st["again_idle"] = False
    state_file.write_text(json.dumps(st), encoding="utf-8")
    sys.exit(0)
elif verb == "stop":
    st["stop_requested"] = True
    state_file.write_text(json.dumps(st), encoding="utf-8")
    sys.exit(0)
elif verb == "stop-support":
    st["support_idle"] = True
    state_file.write_text(json.dumps(st), encoding="utf-8")
    sys.exit(0)
elif verb == "reset-failed":
    st["vm_result"] = "success"
    st["again_result"] = "success"
    state_file.write_text(json.dumps(st), encoding="utf-8")
    sys.exit(0)
elif verb == "scrub":
    st["run"] = None
    st["delivered"] = None
    st["egress_open"] = False
    state_file.write_text(json.dumps(st), encoding="utf-8")
    sys.exit(0)
elif verb == "deliver":
    st["delivered"] = json.loads(stdin_data.decode("utf-8"))
    state_file.write_text(json.dumps(st), encoding="utf-8")
    sys.exit(0)
elif verb == "withdraw":
    st["delivered"] = None
    st["egress_open"] = False
    state_file.write_text(json.dumps(st), encoding="utf-8")
    sys.exit(0)
elif verb == "egress":
    st["egress_open"] = True
    state_file.write_text(json.dumps(st), encoding="utf-8")
    sys.exit(0)
elif verb == "check-space":
    sys.exit(0)

sys.stderr.buffer.write(b"invalid-request\n")
sys.exit(2)
