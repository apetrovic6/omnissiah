#!/usr/bin/env nix-shell
#!nix-shell -i python3 -p "python3.withPackages (p: [ p.pycurl ])"
#
# Pause a NAR download from ncps the way Nix does, then resume it, and report
# whether the proxy kept the response alive (docs/manual.md "Lessons from the luna
# canary": slow readers lose NAR downloads from ncps).
#
# Nix pauses a transfer (curl_easy_pause(RECV) from the write callback) when
# its download buffer is full and continues once the store writer drained it.
# Caddy on Cerberus aborts a response whose write stalls for its write_idle
# (30m in machines/cerberus/proxy.nix; Caddy's default is 1 minute), and ncps
# has no Range support, so a cut NAR fails the whole build. Read-only GETs.
#
# Usage: rituals/ncps-pause-test.py <h1|h2> <pause after MiB> <pause s> <second stream 0|1>
#   IP     address to connect to, SNI ncps.noosphere.uk (default 192.168.1.105,
#          Cerberus's Caddy; 192.168.1.251 is the Traefik VIP directly)
#   SPEED  receive cap in bytes/s (default none)
#   e.g.   rituals/ncps-pause-test.py h1 20 330 0
#          rituals/ncps-pause-test.py h2 20 330 1   (second stream on the same connection)
# Pass: "A OK: 418580042 bytes" (and "B OK") and exit 0; any "FAILED" line
# exits 1. Over HTTP/2 a write_idle cut shows as curl 92 (stream reset,
# INTERNAL_ERROR) near 20.9 MB, over HTTP/1.1 as curl 56.
# The two NARs must still be in ncps; pick other large /nar/ paths if not.
import os
import sys
import time

import pycurl

ver, pause_after_mib, pause_secs, companion = (
    sys.argv[1],
    int(sys.argv[2]),
    int(sys.argv[3]),
    sys.argv[4] == "1",
)
IP = os.environ.get("IP", "192.168.1.105")
SPEED = int(os.environ.get("SPEED", "0"))
HOST = "ncps.noosphere.uk"
A = f"https://{HOST}/nar/0i7bllvnfw2jb5ij3xzqlfl5fblv47bda0knz7jz1bia82bvgfq6.nar.zst"  # 418580042 bytes
B = f"https://{HOST}/nar/1pks4zpv58ssnkp72xawiw8npqd57m4ka8l9yfkgf20pdvv3ll1f.nar.zst"  # 524883730 bytes
t0 = time.time()


def log(*a):
    print(f"[{ver} pause={pause_secs}s +{time.time() - t0:6.1f}]", *a, flush=True)


m = pycurl.CurlMulti()
m.setopt(pycurl.M_PIPELINING, 2)  # CURLPIPE_MULTIPLEX, as Nix
m.setopt(pycurl.M_MAX_TOTAL_CONNECTIONS, 25)  # Nix's http-connections
state = {"A": 0, "B": 0, "paused_at": None, "resumed": False}


def mk(url, name):
    c = pycurl.Curl()
    c.setopt(pycurl.URL, url)
    c.setopt(pycurl.RESOLVE, [f"{HOST}:443:{IP}"])
    if SPEED:
        c.setopt(pycurl.MAX_RECV_SPEED_LARGE, SPEED)
    c.setopt(
        pycurl.HTTP_VERSION,
        pycurl.CURL_HTTP_VERSION_2TLS if ver == "h2" else pycurl.CURL_HTTP_VERSION_1_1,
    )
    c.setopt(pycurl.PIPEWAIT, 1)
    c.setopt(pycurl.NOSIGNAL, 1)
    # Nix's stall timeout (300 s) does not fire while a transfer is paused.
    c.setopt(pycurl.LOW_SPEED_LIMIT, 1)
    c.setopt(pycurl.LOW_SPEED_TIME, 300)
    c.setopt(pycurl.TCP_KEEPALIVE, 1)
    c.setopt(pycurl.TCP_KEEPIDLE, 30)
    c.setopt(pycurl.TCP_KEEPINTVL, 30)

    def w(data):
        state[name] += len(data)
        if name == "A" and state["paused_at"] is None and state["A"] >= pause_after_mib << 20:
            state["paused_at"] = time.time()
            log(f"pausing A at {state['A']} bytes")
            c.pause(pycurl.PAUSE_RECV)
        return len(data)

    c.setopt(pycurl.WRITEFUNCTION, w)
    c.name = name
    return c


hs = [mk(A, "A")] + ([mk(B, "B")] if companion else [])
for h in hs:
    m.add_handle(h)
left = len(hs)
failed = 0
while left:
    while True:
        r, n = m.perform()
        if r != pycurl.E_CALL_MULTI_PERFORM:
            break
    if state["paused_at"] and not state["resumed"] and time.time() - state["paused_at"] >= pause_secs:
        state["resumed"] = True
        log(f"resuming A (still {state['A']} bytes)")
        hs[0].pause(pycurl.PAUSE_CONT)
        continue
    q, ok, err = m.info_read()
    for c in ok:
        log(
            f"{c.name} OK: {state[c.name]} bytes, http {c.getinfo(pycurl.RESPONSE_CODE)}, "
            f"version {c.getinfo(pycurl.INFO_HTTP_VERSION)}, conns {c.getinfo(pycurl.NUM_CONNECTS)}"
        )
        left -= 1
    for c, code, msg in err:
        log(
            f"{c.name} FAILED: curl {code} {msg!r} after {state[c.name]} bytes, "
            f"http {c.getinfo(pycurl.RESPONSE_CODE)}"
        )
        left -= 1
        failed += 1
    m.select(1.0)
log("done" if not failed else f"done, {failed} FAILED", pycurl.version)
sys.exit(1 if failed else 0)
