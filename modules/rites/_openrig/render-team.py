# Renders one declared OpenRig team (team.nix; docs/manual.md "OpenRig", teams):
#   render-team.py <input.json> <out> <team-default.json>
# writes <out>/spec (the team's folder: rig.yaml and its files) and
# <out>/seats.json (each seat's session name, runtime, agent_ref and, for a
# Claude Code seat that has its own rules, the claude_permissions it should
# carry; null otherwise). Fails on anything it can't place: a stale pin, an
# agent_ref outside the package, a `seats` entry naming no member, a member
# without an absolute cwd, `builtin:yolo` without allowYolo, a store or npm
# path in an agent_ref or cwd.
#
# Claude rules: OpenRig gives a seat of a `builtin:standard`/`open` team its
# team default (an allow list with `Bash(rig:*)`, asks for rig lifecycle
# verbs, and a PreToolUse hook) only while the seat records no rules of its
# own (native-permission-store.js). So a seat gets claude_permissions only
# when it asks for more (`claudeAllow`) or the spec gives it some; then the
# package's team allow and ask lists lead its rules, so only the hook is lost.
# The instance's allowances reach every Claude seat through managed settings.
import hashlib
import json
import os
import shutil
import sys

import yaml

TERMINAL_REF = "builtin:terminal"


def fail(msg):
    sys.exit(f"openrig team: {msg}")


def merge(base, over):
    if isinstance(base, dict) and isinstance(over, dict):
        out = dict(base)
        for k, v in over.items():
            out[k] = merge(base.get(k), v) if k in base else v
        return out
    return over


def main():
    inp = json.load(open(sys.argv[1]))
    out = sys.argv[2]
    # The package's team default lists (claude-permission-policies.cjs).
    team = json.load(open(sys.argv[3]))
    inp["teamAllow"], inp["teamAsk"] = team["allow"], team["ask"]
    name = inp["name"]
    cli = os.path.normpath(inp["cliRoot"])
    ref_root = inp["refRoot"].rstrip("/")
    spec_dir = os.path.join(out, "spec")

    base = {}
    if inp["from"] is not None:
        src = inp["from"]
        raw = open(os.path.join(src, "rig.yaml"), "rb").read()
        got = hashlib.sha256(raw).hexdigest()
        if inp["pin"] is None:
            fail(f"{inp['pinKey']} has no sha256 in pins.json; read it, then pin it ({got})")
        if got != inp["pin"]:
            fail(
                f"{inp['pinKey']} is not the file pinned in pins.json (sha256 {got}). "
                "A release changed it: re-read it, then update the pin."
            )
        base = yaml.safe_load(raw)
        shutil.copytree(src, spec_dir, symlinks=False)
        for root, dirs, files in os.walk(spec_dir):
            os.chmod(root, 0o755)
            for f in files:
                os.chmod(os.path.join(root, f), 0o644)
    else:
        os.makedirs(spec_dir)

    spec = merge(base, inp["spec"])
    # The team's name, also over the shipped spec's own.
    if inp["spec"].get("name", name) != name:
        fail(f"spec.name is {inp['spec']['name']!r}, the team is {name!r}")
    spec["name"] = name
    if inp["permissionPolicy"] is not None:
        spec["permission_policy"] = inp["permissionPolicy"]

    def check_policy(where, policy):
        if policy is not None and str(policy).strip() == "builtin:yolo" and not inp["allowYolo"]:
            fail(f"{where}: builtin:yolo needs allowYolo = true")

    check_policy("permission_policy", spec.get("permission_policy"))
    pods = spec.get("pods")
    if not isinstance(pods, list) or not pods:
        fail(f"team {name} has no pods")

    seats_cfg = inp["seats"]
    used = set()
    seats = []
    src_dir = inp["from"]
    for pod in pods:
        for m in pod.get("members", []):
            pid, mid = pod["id"], m["id"]
            s = seats_cfg.get(pid, {}).get(mid)
            if s is not None:
                used.add((pid, mid))
            keep = s["keepAlive"] if s and s["keepAlive"] is not None else inp["keepAlive"]
            m["keep_alive"] = keep
            if inp["cwd"] is not None and m.get("cwd") in (None, "", "."):
                m["cwd"] = inp["cwd"]
            # A relative cwd resolves to the team's own folder, which is
            # replaced at every daemon start: everything a seat wrote goes.
            cwd = m.get("cwd")
            if not isinstance(cwd, str) or not cwd.startswith("/"):
                fail(f"{pid}.{mid}: cwd {cwd!r} is not an absolute path; set teams.{name}.cwd (or the member's cwd)")
            check_policy(f"{pid}.{mid}.permission_policy", m.get("permission_policy"))
            ref = m.get("agent_ref", "")
            terminal = ref == TERMINAL_REF or m.get("runtime") == "terminal"
            seat = {"seat": f"{pid}-{mid}@{name}", "pod": pid, "member": mid}
            if terminal:
                if s is not None and (s["runtime"] or s["model"] or s["claudeAllow"]):
                    fail(f"seats.{pid}.{mid} is a terminal member: only keepAlive applies")
                seats.append(dict(seat, runtime="terminal", agentRef=ref, rules=None))
                continue

            # The agent's folder: local: is relative to the spec's own
            # folder (the shipped one), path: absolute.
            if ref.startswith("local:"):
                if src_dir is None:
                    fail(f"{pid}.{mid}: agent_ref {ref} is relative, but the team has no `from`; use path:{ref_root}/…")
                target = os.path.normpath(os.path.join(src_dir, ref[len("local:"):]))
            elif ref.startswith("path:" + ref_root + "/"):
                target = os.path.join(cli, ref[len("path:" + ref_root + "/"):])
            elif ref.startswith("path:"):
                fail(f"{pid}.{mid}: agent_ref {ref} is outside the package; name it as path:{ref_root}/…")
            else:
                fail(f"{pid}.{mid}: agent_ref {ref!r} is neither local: nor path:")
            rel = os.path.relpath(os.path.normpath(target), cli)
            if rel.startswith("..") or os.path.isabs(rel):
                fail(f"{pid}.{mid}: agent_ref {ref} leads outside the package")
            if not os.path.isfile(os.path.join(cli, rel, "agent.yaml")):
                fail(f"{pid}.{mid}: agent_ref {ref}: no agent.yaml in the package at {rel}")
            m["agent_ref"] = f"path:{ref_root}/{rel}"

            runtime = (s and s["runtime"]) or inp["runtime"]
            if m.get("runtime") != runtime:
                # A model is the shipped runtime's (gpt-… on a Codex seat).
                m.pop("model", None)
            m["runtime"] = runtime
            if s and s["model"]:
                m["model"] = s["model"]
            rules = None
            if runtime == "claude-code":
                extra = s["claudeAllow"] if s else []
                own = m.get("claude_permissions")
                if own is not None and not isinstance(own, dict):
                    fail(f"{pid}.{mid}.claude_permissions: expected an allow/ask/deny mapping")
                if extra or own is not None:
                    own = own or {}
                    allow, ask = list(own.get("allow", [])), list(own.get("ask", []))
                    if extra:
                        # Keep what the team default would have allowed and asked.
                        allow = inp["teamAllow"] + [r for r in allow if r not in inp["teamAllow"]]
                        ask = inp["teamAsk"] + [r for r in ask if r not in inp["teamAsk"]]
                        allow += [r for r in extra if r not in allow]
                    rules = {"allow": allow, "deny": list(own.get("deny", []))}
                    if ask:
                        rules["ask"] = ask
                    m["claude_permissions"] = rules
            else:
                if s and s["claudeAllow"]:
                    fail(f"seats.{pid}.{mid}.claudeAllow: only for claude-code seats")
                if "claude_permissions" in m:
                    fail(f"{pid}.{mid}: claude_permissions on a {runtime} seat")
            seats.append(dict(seat, runtime=runtime, agentRef=m["agent_ref"], rules=rules))

    for pid, members in seats_cfg.items():
        for mid in members:
            if (pid, mid) not in used:
                fail(f"seats.{pid}.{mid} names no member of team {name}")

    for rel, src in inp["files"].items():
        dest = os.path.normpath(os.path.join(spec_dir, rel))
        if not dest.startswith(spec_dir + "/") or rel == "rig.yaml":
            fail(f"files.{rel}: not a file of its own in the team's folder")
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        shutil.copyfile(src, dest)
        os.chmod(dest, 0o644)

    if inp["culture"]:
        culture = spec.get("culture_file")
        if culture is None:
            culture = "CULTURE.md"
            spec["culture_file"] = culture
        path = os.path.normpath(os.path.join(spec_dir, culture))
        if not path.startswith(spec_dir + "/"):
            fail(f"culture_file {culture} is outside the team's folder")
        old = open(path).read() if os.path.exists(path) else ""
        with open(path, "w") as f:
            f.write(old + ("\n" if old else "") + inp["culture"])

    text = yaml.safe_dump(spec, sort_keys=False, width=120)
    # Install paths break with the next package (or the npm install's removal).
    for pod in pods:
        for m in pod.get("members", []):
            for key in ("agent_ref", "cwd"):
                for bad in ("/nix/store", "npm-global"):
                    if bad in str(m.get(key, "")):
                        fail(f"{pod['id']}.{m['id']}.{key} names {bad}: {m.get(key)}")
    with open(os.path.join(spec_dir, "rig.yaml"), "w") as f:
        f.write(text)
    with open(os.path.join(out, "seats.json"), "w") as f:
        json.dump(seats, f, indent=2)


main()
