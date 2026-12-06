#!/usr/bin/env python3
"""Differential scenario & cross-restart harness: Python vs Go forgejo-dispatcher (HOM-62)."""

import argparse
from collections import deque
import contextlib
import fcntl
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit

HARNESS_DIR = Path(__file__).resolve().parent
GO_DISP_DIR = HARNESS_DIR.parent
FAKE_SLOTCTL = HARNESS_DIR / "fake_slotctl.py"

REPO, OWNER, ORG_ID, HERMES = 17, 42, 64, 77
PAT = "synthetic-dispatcher-pat-not-a-secret"
TOKEN = "synthetic-ephemeral-runner-token-not-a-secret"
REPO_NAME = "rust-app-template"
ORG = "monolith-softworks"

SIGNING_SECRET = "c3ludGhldGljLXNpZ25pbmcta2V5LW5vdC1hLXNlY3JldC1ub3QtYS1zZWNyZXQtcGFkZGluZy1wYWRkaW5nLXg="  # gitleaks:allow (synthetic)
SIGNING_KEY = f"ci.noosphere.uk-2:{SIGNING_SECRET}"
NETRC_PW = "0123456789abcdef-synthetic-netrc-password-not-a-secret"  # gitleaks:allow (synthetic)
NETRC = f"machine ncps.noosphere.uk\nlogin forgejo-runner\npassword {NETRC_PW}\n"
SCCACHE_SECRET = "0123456789abcdef" * 4  # gitleaks:allow (synthetic)
SCCACHE_CREDS = f"[default]\naws_access_key_id = GK{'ab' * 12}\naws_secret_access_key = {SCCACHE_SECRET}\n"

DEFAULT_TRUST_SOURCES = {
    "trusted-ci-signing-key": SIGNING_KEY,
    "trusted-ncps-netrc": NETRC,
    "sccache-credentials": SCCACHE_CREDS,
}

PILOT_POOL = {
    "forge": "ugalabugala",
    "host": "forge.ugalabugala.org",
    "login": "manjo",
    "scope": {"user": "manjo"},
    "labels": ["nix-eph"],
    "dispatch": [REPO],
    "maxSlots": 2,
    "trust": {"repos": {str(REPO): {"owner": "manjo", "name": REPO_NAME, "schedules": False}}, "users": ["manjo"]},
}

ORG_POOL = {
    "forge": "noosphere",
    "host": "forge.noosphere.uk",
    "login": "manjo",
    "scope": {"org": ORG},
    "labels": ["nix-eph"],
    "dispatch": "owner",
    "maxSlots": 2,
    "trust": {"repos": {str(REPO): {"owner": ORG, "name": "inanna", "schedules": False}}, "users": ["manjo"]},
}


def protection(branch="master", **fields):
    return {
        "branch_name": branch,
        "rule_name": branch,
        "enable_push": True,
        "enable_push_whitelist": True,
        "push_whitelist_usernames": ["manjo"],
        "push_whitelist_teams": [],
        "push_whitelist_deploy_keys": False,
        "enable_merge_whitelist": True,
        "merge_whitelist_usernames": ["manjo"],
        "merge_whitelist_teams": [],
        "protected_file_patterns": "",
        "unprotected_file_patterns": "",
        "apply_to_admins": False,
    } | fields


def job(job_id=1, handle="opaque/attempt-1", **fields):
    return {
        "id": job_id,
        "handle": handle,
        "owner_id": OWNER,
        "repo_id": REPO,
        "status": "waiting",
        "runs_on": ["nix-eph"],
        "attempt": 1,
        "task_id": 0,
    } | fields


def task(task_id=71, run_number=7, **fields):
    return {"id": task_id, "run_number": run_number, "head_sha": "c0ffee", "workflow_id": "ci.yml", "status": "running"} | fields


def run_obj(index=7, **fields):
    return {
        "id": 500 + index,
        "index_in_repo": index,
        "title": TOKEN,
        "repository": {"id": REPO, "name": REPO_NAME, "default_branch": "master", "owner": {"id": OWNER, "login": "manjo"}},
        "trigger_user": {"id": OWNER, "login": "manjo"},
        "is_fork_pull_request": False,
        "need_approval": False,
        "approved_by": 0,
        "event": "push",
        "trigger_event": "push",
        "ScheduleID": 0,
        "prettyref": "master",
        "commit_sha": "c0ffee",
        "workflow_id": "ci.yml",
        "status": "running",
        "event_payload": "{}",
    } | fields


def uuid_for(n):
    return f"00000000-0000-4000-a000-{n:012x}"


class HarnessForge:
    def __init__(self, scope=None, repo_name=REPO_NAME, labels="nix-eph"):
        self.owner_id = OWNER if scope is None else ORG_ID
        self.runners_path = "/api/v1/user/actions/runners" if scope is None else f"/api/v1/orgs/{scope}/actions/runners"
        self.jobs_path = f"{self.runners_path}/jobs?labels={labels}"
        self.org = None if scope is None else {"name": scope, "id": self.owner_id}
        self.repository_path = f"/api/v1/repos/{scope or 'manjo'}/{repo_name}"
        self.calls_by_step = {}
        self.current_step = -1
        self.faults = {}
        self.identity = {"login": "manjo", "id": OWNER}
        self.jobs = None
        self.runners = {}
        self.next_id = 100
        self.page_size = 50
        self.repository = {"id": REPO, "name": repo_name, "owner": {"id": self.owner_id, "login": scope or "manjo"}, "mirror": False}
        self.protections = [protection()]
        self.collaborators = []
        self.permissions = {}
        self.teams = [{"id": 123}] if scope else []
        self.members = {123: [{"id": OWNER, "login": "manjo"}]}
        self.users = {}
        self.tasks = [task()]
        self.runs = [run_obj()]
        self.keys = [{"id": 3, "title": "ro", "read_only": True}]
        self.runner_status = "active"

        parent = self

        class Handler(BaseHTTPRequestHandler):
            def do_ALL(self):
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length) if length else b""
                payload = json.loads(raw) if raw else None
                parent.calls_by_step.setdefault(parent.current_step, []).append(
                    {
                        "method": self.command,
                        "path": self.path,
                        "auth": self.headers.get("Authorization", ""),
                        "accept": self.headers.get("Accept", ""),
                        "ctype": self.headers.get("Content-Type", ""),
                        "payload": payload,
                    }
                )
                status, body, hdrs = parent.route(self.command, self.path, payload)
                data = b"" if status == 204 else (body if isinstance(body, bytes) else json.dumps(body).encode())
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                for k, v in hdrs.items():
                    self.send_header(k, v)
                self.end_headers()
                if data:
                    self.wfile.write(data)

            do_GET = do_POST = do_DELETE = do_ALL

            def log_message(self, *_):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.005}, daemon=True)
        self.thread.start()

    @property
    def url(self):
        return f"http://127.0.0.1:{self.server.server_port}"

    def connect(self):
        return http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)

    def close(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def apply_patch(self, patch):
        for k, v in patch.items():
            if k == "faults":
                for fk, reps in v.items():
                    method, path = fk.split(" ", 1)
                    for r in reps:
                        body = r.get("raw_bytes").encode("latin1") if "raw_bytes" in r else r.get("body")
                        self.faults.setdefault((method, path), deque()).append((r["status"], body, r.get("headers", {})))
            elif k == "add_runners":
                for ar in v:
                    rid = self.next_id
                    self.next_id += 1
                    self.runners[rid] = {
                        "id": rid,
                        "uuid": uuid_for(rid),
                        "name": ar["name"],
                        "owner_id": ar.get("owner_id", self.owner_id),
                        "repo_id": ar.get("repo_id", 0),
                        "ephemeral": ar.get("ephemeral", True),
                    }
            elif k == "clear_runners":
                self.runners.clear()
            elif k == "members":
                self.members = {int(tid): rows for tid, rows in v.items()}
            else:
                setattr(self, k, v)

    def route(self, method, path, payload):
        if scripted := self.faults.get((method, path)):
            return scripted.popleft()
        if method == "GET" and path == "/api/v1/user":
            return 200, self.identity, {}
        if self.org is not None and method == "GET" and path == f"/api/v1/orgs/{self.org['name']}":
            return 200, self.org, {}
        if method == "GET" and path == self.jobs_path:
            return 200, self.jobs, {}
        if method == "GET" and path.startswith(self.runners_path + "?"):
            q = parse_qs(urlsplit(path).query)
            page = int(q["page"][0])
            end = page * self.page_size
            hdrs = {"X-Total-Count": str(len(self.runners))}
            if end < len(self.runners):
                hdrs["Link"] = f'<{self.url}/next>; rel="next"'
            return 200, list(self.runners.values())[end - self.page_size : end], hdrs
        if method == "POST" and path == self.runners_path:
            rid = self.next_id
            self.next_id += 1
            self.runners[rid] = {
                "id": rid,
                "uuid": uuid_for(rid),
                "name": payload["name"],
                "owner_id": self.owner_id,
                "repo_id": 0,
                "ephemeral": True,
            }
            return 201, {"id": rid, "uuid": uuid_for(rid), "token": TOKEN}, {}
        if method == "GET" and re.fullmatch(re.escape(self.runners_path) + r"/[0-9]+", path):
            row = self.runners.get(int(path.rsplit("/", 1)[1]))
            if row is None:
                return 404, {"error": "not found"}, {}
            return 200, {"status": self.runner_status} | row, {}
        if method == "DELETE" and path.startswith(self.runners_path + "/"):
            rid = int(path.rsplit("/", 1)[1])
            return (204 if self.runners.pop(rid, None) is not None else 404), None, {}
        if method == "GET" and path == self.repository_path:
            return 200, self.repository, {}
        if method == "GET" and path.startswith(self.repository_path + "/actions/tasks?"):
            q = parse_qs(urlsplit(path).query)
            page = int(q["page"][0])
            rows = sorted((r for r in self.tasks if r["status"] == "running"), key=lambda r: -r["id"])
            return 200, {"total_count": len(rows), "workflow_runs": rows[(page - 1) * 50 : page * 50]}, {}
        if method == "GET" and path.startswith(self.repository_path + "/keys?"):
            q = parse_qs(urlsplit(path).query)
            page = int(q["page"][0])
            return 200, self.keys[(page - 1) * 50 : page * 50], {"X-Total-Count": str(len(self.keys))}
        if method == "GET" and path == self.repository_path + "/branch_protections":
            return 200, self.protections, {}
        if method == "GET" and path == self.repository_path + "/teams":
            return 200, self.teams, {}
        if method == "GET":
            u = urlsplit(path)
            if u.path == self.repository_path + "/collaborators":
                rows = self.collaborators
            elif m := re.fullmatch(r"/api/v1/teams/(\d+)/members", u.path):
                rows = self.members[int(m[1])]
            elif u.path.startswith(self.repository_path + "/collaborators/") and u.path.endswith("/permission"):
                login = u.path.split("/")[-2]
                user = next(r for r in self.collaborators if r["login"].lower() == login)
                return 200, {"permission": self.permissions[login], "user": user}, {}
            else:
                rows = None
            if rows is not None:
                page = int(parse_qs(u.query)["page"][0])
                end = page * self.page_size
                return 200, rows[end - self.page_size : end], {"X-Total-Count": str(len(rows))}
        if method == "GET" and path.startswith("/api/v1/users/"):
            uname = path[len("/api/v1/users/") :]
            if uname in self.users:
                return 200, self.users[uname], {}
        if method == "GET" and path.startswith(self.repository_path + "/actions/runs?"):
            q = parse_qs(urlsplit(path).query)
            rows = [r for r in self.runs if r["index_in_repo"] == int(q["run_number"][0])]
            return 200, {"total_count": len(rows), "workflow_runs": rows}, {}
        return 404, {"error": "unexpected"}, {}


class ControlServer:
    def __init__(self, forges, slotctl_log):
        self.forges = forges
        self.slotctl_log = slotctl_log
        self.slotctl_by_step = {}
        self.current_step = -1
        parent = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length))
                parent.flush_slotctl()
                parent.current_step = body["step"]
                for f in parent.forges.values():
                    f.current_step = body["step"]
                patches = body.get("patches") or {}
                for fname, fpatch in patches.items():
                    parent.forges[fname].apply_patch(fpatch)
                self.send_response(200)
                self.end_headers()

            def log_message(self, *_):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.005}, daemon=True)
        self.thread.start()

    @property
    def url(self):
        return f"http://127.0.0.1:{self.server.server_port}"

    def flush_slotctl(self):
        if self.slotctl_log.exists():
            lines = [json.loads(line) for line in self.slotctl_log.read_text(encoding="utf-8").splitlines() if line]
            self.slotctl_log.unlink()
            if lines:
                self.slotctl_by_step.setdefault(self.current_step, []).extend(lines)

    def close(self):
        self.flush_slotctl()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()


RUN_RE = re.compile(r"eph-([0-9a-f]{12})-([a-z0-9-]+)-[0-9a-f]{32}")


def canonicalize_runs(obj):
    mapping = {}

    def replace_str(s):
        def repl(m):
            full = m.group(0)
            if full not in mapping:
                mapping[full] = f"<RUN_{len(mapping) + 1}:{m.group(1)}:{m.group(2)}>"
            return mapping[full]

        return RUN_RE.sub(repl, s)

    def walk(v):
        if isinstance(v, str):
            return replace_str(v)
        if isinstance(v, list):
            return [walk(x) for x in v]
        if isinstance(v, dict):
            return {walk(k): walk(val) for k, val in v.items()}
        return v

    return walk(obj)


def setup_forges(scen):
    forges = {}
    for _, pcfg in scen["pools"].items():
        fname = pcfg["forge"]
        if fname in forges:
            continue
        scope = pcfg["scope"].get("org")
        labels = ",".join(pcfg["labels"])
        repo_name = next(iter(pcfg["trust"]["repos"].values()))["name"] if pcfg["trust"]["repos"] else REPO_NAME
        forges[fname] = HarnessForge(scope=scope, repo_name=repo_name, labels=labels)
    return forges


def snapshot_disk(work_dir):
    state_dir = work_dir / "state"
    claim_dir = work_dir / "claims"
    states = {}
    if state_dir.exists():
        for p in sorted(state_dir.iterdir()):
            if p.name == "state.lock":
                continue
            st = p.lstat()
            states[p.name] = {
                "mode": stat.S_IMODE(st.st_mode),
                "data": json.loads(p.read_text(encoding="utf-8")),
            }
    claims = {}
    if claim_dir.exists():
        for root, _, files in os.walk(claim_dir):
            for fn in sorted(files):
                fp = Path(root) / fn
                rel = str(fp.relative_to(claim_dir))
                claims[rel] = stat.S_IMODE(fp.lstat().st_mode)
    return {"states": states, "claims": claims}


def run_python_scenario(D, fake_slotctl, scen, work_dir):
    slot = scen.get("slot", "ryza-eph-1")
    machine = scen.get("machine", "ryza")
    D.configure(slot, machine)

    forges = setup_forges(scen)
    slotctl_state = work_dir / "slotctl_state.json"
    slotctl_log = work_dir / "slotctl_log.jsonl"
    slotctl_state.write_text(json.dumps({"vm_idle": True, "vm_result": "success"}), encoding="utf-8")
    ctrl = ControlServer(forges, slotctl_log)

    state_dir = work_dir / "state"
    claim_root = work_dir / "claims"
    sources_dir = work_dir / "sources"
    pause_file = work_dir / "pause"
    host_pause_file = work_dir / "host-pause"
    pools_file = work_dir / "pools.json"
    for d in (state_dir, claim_root, sources_dir):
        d.mkdir(mode=0o700, exist_ok=True)

    pools_file.write_text(json.dumps(scen["pools"]), encoding="utf-8")
    for k, v in scen.get("trust_sources", DEFAULT_TRUST_SOURCES).items():
        (sources_dir / k).write_text(v, encoding="utf-8")
    pat_file = work_dir / "pat"
    if scen.get("pat", PAT + "\n") is not None:
        pat_file.write_text(scen.get("pat", PAT + "\n"), encoding="utf-8")

    for fname, obj in scen.get("initial_states", {}).items():
        if not (state_dir / fname).exists():
            (state_dir / fname).write_text(json.dumps(obj), encoding="utf-8")

    state_dirs = {slot: state_dir}
    for peer_slot, files in scen.get("peer_states", {}).items():
        pdir = work_dir / f"peer-{peer_slot}"
        pdir.mkdir(mode=0o700, exist_ok=True)
        state_dirs[peer_slot] = pdir
        for fname, obj in files.items():
            (pdir / fname).write_text(json.dumps(obj), encoding="utf-8")

    lock_fd = os.open(state_dir / "state.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)

    old_env = os.environ.copy()
    os.environ["FAKE_SLOTCTL_STATE"] = str(slotctl_state)
    os.environ["FAKE_SLOTCTL_LOG"] = str(slotctl_log)
    os.environ["FAKE_SLOTCTL_MODE"] = "ssh" if scen.get("remote", False) else "local"

    now = [0.0]
    mono_fn = lambda: now[0]
    wall_fn = lambda: 1_800_000_000 + now[0]

    def classify_exc(exc):
        if isinstance(exc, D.StateError):
            return f"error:StateError:{exc}"
        if isinstance(exc, D.SlotError):
            return f"error:SlotError:{exc}"
        if isinstance(exc, D.ApiError):
            return f"error:ApiError:{exc}"
        return f"error:Other:{exc}"

    disp_box = [None]

    def build_disp():
        pools = D.load_pools(pools_file)
        remote = scen.get("remote", False)
        cmd_slot = D.CommandSlot(fake_slotctl, lock_fd=None if remote else lock_fd, remote=remote)
        tr = D.Trust(sources_dir) if scen.get("trusted_jobs", False) else None
        qs = [
            D.Queue(
                D.Forgejo(p, pat_file, forges[p.forge].connect),
                cmd_slot,
                D.Store(state_dir, p.state_file),
                D.Claims(claim_root, state_dirs, p),
                mono_fn,
                wall_fn,
                vm_deadline=scen.get("vm_deadline", 11820),
                untrusted_limit=scen.get("untrusted_limit", 5400),
                trust=tr,
                trusted_egress=scen.get("trusted_egress", False),
            )
            for p in pools
        ]
        disp_box[0] = D.Dispatcher(qs, mono_fn, pause=pause_file, host_pause=host_pause_file)

    def notify(step_idx, patches):
        conn = http.client.HTTPConnection("127.0.0.1", ctrl.server.server_port, timeout=5)
        conn.request("POST", "/__step", json.dumps({"step": step_idx, "patches": patches}).encode(), {"Content-Type": "application/json"})
        conn.getresponse().read()
        conn.close()

    results = []
    try:
        buf = io.StringIO()
        notify(-1, None)
        with contextlib.redirect_stderr(buf):
            try:
                build_disp()
            except Exception as exc:
                results.append({"outcome": classify_exc(exc), "sleep": 0, "logs": buf.getvalue().splitlines()})
                ctrl.close()
                return canonicalize_runs(
                    {
                        "steps": results,
                        "forge_calls": {k: f.calls_by_step for k, f in forges.items()},
                        "slotctl_calls": ctrl.slotctl_by_step,
                        "disk": snapshot_disk(work_dir),
                    }
                )

        for idx, step in enumerate(scen["steps"]):
            notify(idx, step.get("forge_patches"))
            now[0] += step.get("advance", 0)
            if "pause" in step and step["pause"] is not None:
                if step["pause"]:
                    pause_file.write_bytes(b"")
                else:
                    pause_file.unlink(missing_ok=True)
            if "host_pause" in step and step["host_pause"] is not None:
                if step["host_pause"]:
                    host_pause_file.write_bytes(b"")
                else:
                    host_pause_file.unlink(missing_ok=True)
            if "pat" in step and step["pat"] is not None:
                if step["pat"] == "__DELETE__":
                    pat_file.unlink(missing_ok=True)
                else:
                    pat_file.write_text(step["pat"], encoding="utf-8")
            if "pools_rewrite" in step and step["pools_rewrite"] is not None:
                pools_file.write_text(json.dumps(step["pools_rewrite"]), encoding="utf-8")
            if "slot_state" in step and step["slot_state"] is not None:
                cur = json.loads(slotctl_state.read_text(encoding="utf-8"))
                cur.update(step["slot_state"])
                slotctl_state.write_text(json.dumps(cur), encoding="utf-8")

            buf = io.StringIO()
            outcome = "ok"
            sleep_val = 0
            with contextlib.redirect_stderr(buf):
                try:
                    act = step["action"]
                    if act == "withdraw":
                        disp_box[0].withdraw()
                    elif act == "tick":
                        sleep_val = disp_box[0].tick()
                    elif act == "restart":
                        build_disp()
                    elif act == "check_removed_pools":
                        pools = D.load_pools(pools_file)
                        D.check_removed_pools(state_dir, pools)
                except Exception as exc:
                    outcome = classify_exc(exc)
            results.append({"outcome": outcome, "sleep": sleep_val, "logs": buf.getvalue().splitlines()})
    finally:
        os.close(lock_fd)
        os.environ.clear()
        os.environ.update(old_env)
        ctrl.close()
        for f in forges.values():
            f.close()
        D.configure("ryza-eph-1", "ryza")

    return canonicalize_runs(
        {
            "steps": results,
            "forge_calls": {k: f.calls_by_step for k, f in forges.items()},
            "slotctl_calls": ctrl.slotctl_by_step,
            "disk": snapshot_disk(work_dir),
        }
    )


def build_godrv(go_bin, build_dir, out_bin):
    build_dir.mkdir(parents=True, exist_ok=True)
    for src in ("go.mod", "dispatcher.go", "forgejo.go", "slotctl.go", "state.go", "queue.go", "main.go"):
        text = (GO_DISP_DIR / src).read_text(encoding="utf-8")
        if src == "main.go":
            target = "func main() {\n\tos.Exit(processMain())\n}"
            assert target in text, "expected main() entry point in main.go"
            text = text.replace(target, "func main() {\n\tos.Exit(runScenarioMain())\n}")
        (build_dir / src).write_text(text, encoding="utf-8")
    shutil.copy2(HARNESS_DIR / "godrv_runner.go", build_dir / "godrv_runner.go")
    subprocess.run(
        [go_bin, "build", "-tags", "harness", "-o", str(out_bin), "."],
        cwd=build_dir,
        env={**os.environ, "CGO_ENABLED": "0", "GOTOOLCHAIN": "local"},
        check=True,
    )


def run_go_scenario(godrv_bin, fake_slotctl_wrapper, scen, work_dir):
    forges = setup_forges(scen)
    slotctl_state = work_dir / "slotctl_state.json"
    slotctl_log = work_dir / "slotctl_log.jsonl"
    slotctl_state.write_text(json.dumps({"vm_idle": True, "vm_result": "success"}), encoding="utf-8")
    ctrl = ControlServer(forges, slotctl_log)

    scen_with_defaults = {
        "trust_sources": DEFAULT_TRUST_SOURCES,
        "pat": PAT + "\n",
        **scen,
    }
    scen_file = work_dir / "scenario.json"
    scen_file.write_text(json.dumps(scen_with_defaults), encoding="utf-8")

    env = {
        **os.environ,
        "HARNESS_SCENARIO_FILE": str(scen_file),
        "HARNESS_WORK_DIR": str(work_dir),
        "HARNESS_FAKE_SLOTCTL": str(fake_slotctl_wrapper),
        "HARNESS_SLOTCTL_STATE": str(slotctl_state),
        "HARNESS_FORGE_URLS": json.dumps({k: f.url for k, f in forges.items()}),
        "HARNESS_CONTROL_URL": ctrl.url,
        "FAKE_SLOTCTL_STATE": str(slotctl_state),
        "FAKE_SLOTCTL_LOG": str(slotctl_log),
        "FAKE_SLOTCTL_MODE": "ssh" if scen.get("remote", False) else "local",
    }
    try:
        proc = subprocess.run([str(godrv_bin)], env=env, capture_output=True, text=True, check=True)
        steps = json.loads(proc.stdout)
    finally:
        ctrl.close()
        for f in forges.values():
            f.close()

    return canonicalize_runs(
        {
            "steps": steps,
            "forge_calls": {k: f.calls_by_step for k, f in forges.items()},
            "slotctl_calls": ctrl.slotctl_by_step,
            "disk": snapshot_disk(work_dir),
        }
    )


def build_scenarios():
    S = {}

    S["lifecycle_untrusted_two_jobs"] = {
        "pools": {"ugalabugala": PILOT_POOL},
        "steps": [
            {"action": "withdraw"},
            {"action": "tick", "forge_patches": {"ugalabugala": {"jobs": [job(20, "h-second"), job(10, "h-first")]}}},
            {"action": "tick", "advance": 7, "forge_patches": {"ugalabugala": {"jobs": [job(10, "h-first", status="running", task_id=71), job(20, "h-second")]}}},
            {"action": "tick", "advance": 15},
            {"action": "tick", "advance": 7, "slot_state": {"vm_idle": True, "again_idle": True}, "forge_patches": {"ugalabugala": {"jobs": [job(20, "h-second")]}}},
        ],
    }

    S["round_robin_multi_pool_org"] = {
        "pools": {"ugalabugala": PILOT_POOL, "monolith-softworks": ORG_POOL},
        "steps": [
            {
                "action": "tick",
                "forge_patches": {
                    "ugalabugala": {"jobs": [job(1, "u-1")]},
                    "noosphere": {"jobs": [job(2, "o-1", owner_id=ORG_ID, repo_id=99)]},
                },
            },
            {"action": "tick", "advance": 7, "slot_state": {"vm_idle": True, "again_idle": True}, "forge_patches": {"ugalabugala": {"jobs": []}}},
            {"action": "restart"},
            {"action": "withdraw"},
            {"action": "tick", "advance": 7},
            {"action": "tick", "advance": 7, "slot_state": {"vm_idle": True, "again_idle": True}, "forge_patches": {"noosphere": {"jobs": []}}},
            {"action": "check_removed_pools", "pools_rewrite": {"ugalabugala": PILOT_POOL}},
        ],
    }

    S["trusted_push_delivery_and_egress"] = {
        "trusted_jobs": True,
        "trusted_egress": True,
        "pools": {"ugalabugala": PILOT_POOL | {"sccache": True}},
        "steps": [
            {"action": "withdraw"},
            {"action": "tick", "forge_patches": {"ugalabugala": {"jobs": [job(1, "t-push")]}}},
            {"action": "tick", "advance": 7},
            {"action": "tick", "advance": 7, "forge_patches": {"ugalabugala": {"jobs": [job(1, "t-push", status="running", task_id=71)]}}},
            {"action": "tick", "advance": 7},
            {"action": "tick", "advance": 7, "slot_state": {"vm_idle": True, "again_idle": True}, "forge_patches": {"ugalabugala": {"jobs": []}}},
        ],
    }

    S["trusted_dispatch_after_unconfirmed_pickup"] = {
        "trusted_jobs": True,
        "trusted_egress": True,
        "pools": {"ugalabugala": PILOT_POOL},
        "steps": [
            {
                "action": "tick",
                "forge_patches": {
                    "ugalabugala": {
                        "jobs": [job(1, "t-disp")],
                        "runner_status": "idle",
                        "runs": [run_obj(7, event="", trigger_event="workflow_dispatch", prettyref="master")],
                    }
                },
            },
            {"action": "tick", "advance": 7, "forge_patches": {"ugalabugala": {"jobs": [job(1, "t-disp", status="running", task_id=71)]}}},
            {"action": "tick", "advance": 7, "forge_patches": {"ugalabugala": {"runner_status": "offline"}}},
            {"action": "tick", "advance": 7, "forge_patches": {"ugalabugala": {"runner_status": "active"}}},
        ],
    }

    for sched_enabled in (False, True):
        S[f"schedule_trust_{sched_enabled}"] = {
            "trusted_jobs": True,
            "pools": {
                "ugalabugala": PILOT_POOL
                | {
                    "trust": {"repos": {str(REPO): {"owner": "manjo", "name": REPO_NAME, "schedules": sched_enabled}}, "users": ["manjo"]},
                }
            },
            "steps": [
                {
                    "action": "tick",
                    "forge_patches": {
                        "ugalabugala": {
                            "jobs": [job(1, "t-sched")],
                            "runs": [run_obj(7, event="schedule", trigger_event="schedule", ScheduleID=5, trigger_user={"id": -2, "login": "forgejo-actions"})],
                        }
                    },
                },
                {"action": "tick", "advance": 7, "forge_patches": {"ugalabugala": {"jobs": [job(1, "t-sched", status="running", task_id=71)]}}},
            ],
        }

    for name, patch in (
        ("fork_pr", {"runs": [run_obj(7, is_fork_pull_request=True, event="pull_request", trigger_event="pull_request")]}),
        ("non_default_branch_push", {"runs": [run_obj(7, prettyref="feature/branch")]}),
        ("non_default_branch_dispatch", {"runs": [run_obj(7, event="", trigger_event="workflow_dispatch", prettyref="pull/5/head")]}),
        ("write_deploy_key", {"keys": [{"id": 3, "read_only": False}]}),
        ("pull_mirror", {"repository": {"id": REPO, "name": REPO_NAME, "owner": {"id": OWNER, "login": "manjo"}, "mirror": True}}),
        (
            "collaborator_gap",
            {
                "collaborators": [{"id": HERMES, "login": "hermes"}],
                "permissions": {"hermes": "write"},
            },
        ),
        ("protection_gap_team", {"protections": [protection(merge_whitelist_teams=["ops"])]}),
    ):
        S[f"untrusted_{name}"] = {
            "trusted_jobs": True,
            "trusted_egress": True,
            "pools": {"ugalabugala": PILOT_POOL},
            "steps": [
                {"action": "tick", "forge_patches": {"ugalabugala": {"jobs": [job(1, f"h-{name}")], **patch}}},
                {"action": "tick", "advance": 7, "forge_patches": {"ugalabugala": {"jobs": [job(1, f"h-{name}", status="running", task_id=71)]}}},
            ],
        }

    S["trusted_restart_revalidation_ok_then_fail"] = {
        "trusted_jobs": True,
        "trusted_egress": True,
        "pools": {"ugalabugala": PILOT_POOL},
        "steps": [
            {"action": "tick", "forge_patches": {"ugalabugala": {"jobs": [job(1, "t-reval")]}}},
            {"action": "tick", "advance": 7, "forge_patches": {"ugalabugala": {"jobs": [job(1, "t-reval", status="running", task_id=71)]}}},
            {"action": "tick", "advance": 5700},
            {"action": "restart"},
            {"action": "withdraw"},
            {"action": "tick", "advance": 7},
            {"action": "restart"},
            {"action": "withdraw"},
            {"action": "tick", "advance": 7, "forge_patches": {"ugalabugala": {"runs": [run_obj(7, is_fork_pull_request=True)]}}},
        ],
    }

    S["egress_conflict_and_transient_recovery"] = {
        "trusted_jobs": True,
        "trusted_egress": True,
        "pools": {"ugalabugala": PILOT_POOL},
        "steps": [
            {"action": "tick", "forge_patches": {"ugalabugala": {"jobs": [job(1, "eg-1")]}}},
            {
                "action": "tick",
                "advance": 7,
                "slot_state": {"verb_replies": {"egress": [{"code": 1, "stderr": "egress-failed\n"}]}},
                "forge_patches": {"ugalabugala": {"jobs": [job(1, "eg-1", status="running", task_id=71)]}},
            },
            {"action": "tick", "advance": 7, "slot_state": {"verb_replies": {"egress": [{"code": 1, "stderr": "egress-failed\n"}]}}},
            {"action": "tick", "advance": 60},
            {"action": "tick", "advance": 7, "slot_state": {"vm_idle": True, "again_idle": True}, "forge_patches": {"ugalabugala": {"jobs": [job(2, "eg-2")]}}},
            {
                "action": "tick",
                "advance": 7,
                "slot_state": {"verb_replies": {"egress": [{"code": 1, "stderr": "egress-address-conflict\n"}]}},
                "forge_patches": {"ugalabugala": {"jobs": [job(2, "eg-2", status="running", task_id=71)]}},
            },
            {"action": "tick", "advance": 60},
        ],
    }

    S["cancel_during_boot_resets_timeout"] = {
        "pools": {"ugalabugala": PILOT_POOL},
        "steps": [
            {"action": "tick", "forge_patches": {"ugalabugala": {"jobs": [job(1, "c-1")]}}},
            {"action": "tick", "advance": 7, "forge_patches": {"ugalabugala": {"jobs": None}}},
            {"action": "tick", "advance": 15},
            {"action": "tick", "advance": 15},
            {"action": "tick", "advance": 15},
            {"action": "tick", "advance": 7, "slot_state": {"vm_idle": True, "vm_result": "timeout", "again_idle": True, "again_result": "timeout"}},
        ],
    }

    S["missed_pickup_and_legacy_migration"] = {
        "pools": {"ugalabugala": PILOT_POOL},
        "initial_states": {
            "state.json": {
                "version": 2,
                "slot": "ryza-eph-1",
                "owner_id": OWNER,
                "active": None,
                "ambiguous": {},
                "retired": [],
                "refusals": {},
                "unpicked": {"held-job": 5},
            },
        },
        "steps": [
            {"action": "tick", "forge_patches": {"ugalabugala": {"jobs": [job(1, "held-job")]}}},
            {"action": "tick", "advance": 7},
            {"action": "tick", "advance": 7, "slot_state": {"vm_idle": True, "again_idle": True}},
            {"action": "tick", "advance": 1799},
            {"action": "tick", "advance": 1},
        ],
    }

    S["ambiguous_recovery_and_intent_expiry"] = {
        "pools": {"ugalabugala": PILOT_POOL},
        "steps": [
            {
                "action": "tick",
                "forge_patches": {
                    "ugalabugala": {
                        "jobs": [job(1, "amb-1")],
                        "faults": {"POST /api/v1/user/actions/runners": [{"status": 502}]},
                    }
                },
            },
            {"action": "tick", "advance": 300, "forge_patches": {"ugalabugala": {"jobs": None}}},
            {"action": "tick", "advance": 86399},
            {"action": "tick", "advance": 301},
        ],
    }

    S["refusal_budget_to_retirement"] = {
        "pools": {"ugalabugala": PILOT_POOL},
        "steps": [
            {
                "action": "tick",
                "forge_patches": {
                    "ugalabugala": {
                        "jobs": [job(1, "ref-h")],
                        "faults": {
                            "POST /api/v1/user/actions/runners": [
                                {"status": 307, "headers": {"Location": "https://evil.example/"}},
                                {"status": 429},
                                {"status": 403},
                                {"status": 403},
                            ]
                        },
                    }
                },
            },
            {"action": "tick", "advance": 7},
            {"action": "tick", "advance": 3592},
            {"action": "tick", "advance": 14},
        ],
    }

    S["check_space_and_start_refusal_escalation"] = {
        "pools": {"ugalabugala": PILOT_POOL},
        "steps": [
            {
                "action": "tick",
                "slot_state": {"verb_replies": {"check-space": [{"code": 1, "stderr": "disk-space-low\n"}]}},
                "forge_patches": {"ugalabugala": {"jobs": [job(1, "sp-1")]}},
            },
            {"action": "tick", "advance": 7, "slot_state": {"verb_replies": {"check-space": [{"code": 1, "stderr": "disk-space-low\n"}]}}},
            {"action": "tick", "advance": 7, "slot_state": {"verb_replies": {"start": [{"code": 1, "stderr": "slot-busy\n"}]}}},
            {
                "action": "tick",
                "advance": 7,
                "slot_state": {"verb_replies": {"start": [{"code": 1, "stderr": "slot-busy\n"}]}},
                "forge_patches": {"ugalabugala": {"jobs": [job(2, "sp-2")]}},
            },
        ],
    }

    S["remote_ssh_transport_and_release"] = {
        "slot": "terra-eph-1",
        "machine": "terra",
        "remote": True,
        "pools": {"ugalabugala": PILOT_POOL},
        "steps": [
            {"action": "withdraw"},
            {
                "action": "tick",
                "slot_state": {"verb_replies": {"observe": [{"code": 255, "stderr": TOKEN}]}},
                "forge_patches": {"ugalabugala": {"jobs": [job(1, "ssh-1")]}},
            },
            {"action": "tick", "advance": 7, "slot_state": {"verb_replies": {"stage": [{"code": 255}]}}},
            {"action": "tick", "advance": 7},
            {"action": "tick", "advance": 7},
            {"action": "tick", "advance": 7},
        ],
    }

    S["support_units_pause_and_missing_pat"] = {
        "pools": {"ugalabugala": PILOT_POOL},
        "steps": [
            {"action": "tick", "pause": True, "forge_patches": {"ugalabugala": {"jobs": [job(1, "sup-1")]}}},
            {"action": "tick", "advance": 7, "pause": False},
            {"action": "tick", "advance": 7, "pat": "__DELETE__", "slot_state": {"vm_idle": True, "again_idle": True, "support_idle": False}},
            {"action": "tick", "advance": 7},
            {"action": "tick", "advance": 7, "pat": PAT + "\n", "forge_patches": {"ugalabugala": {"jobs": []}}},
        ],
    }

    S["untrusted_limit_and_vm_deadline_log"] = {
        "vm_deadline": 3000,
        "untrusted_limit": 5400,
        "pools": {"ugalabugala": PILOT_POOL},
        "steps": [
            {"action": "tick", "forge_patches": {"ugalabugala": {"jobs": [job(1, "lim-1")]}}},
            {"action": "tick", "advance": 3001},
            {"action": "tick", "advance": 2399},
        ],
    }

    return S


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--python-dispatcher",
        default=os.environ.get("PY_DISPATCHER"),
        required=not bool(os.environ.get("PY_DISPATCHER")),
        help="Path to historical _forgejo-ephemeral-dispatcher.py extracted from git history",
    )
    parser.add_argument(
        "--go-bin",
        default=os.environ.get("GO_BIN") or shutil.which("go"),
        help="Path to Go toolchain binary (defaults to GO_BIN or go on PATH)",
    )
    args = parser.parse_args()
    if not args.go_bin:
        sys.exit("error: go binary not found; pass --go-bin or set GO_BIN")

    py_path = Path(args.python_dispatcher).resolve()
    spec = importlib.util.spec_from_file_location("dispatcher", py_path)
    D = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(D)

    with tempfile.TemporaryDirectory() as build_tmp:
        tmp_path = Path(build_tmp)
        godrv_bin = tmp_path / "godrv"
        # Create an executable wrapper targeting the active sys.executable so /usr/bin/env is not required in Nix sandboxes.
        fake_wrapper = tmp_path / "fake-slotctl"
        fake_wrapper.write_text(f"#!{sys.executable} -I\nimport runpy\nrunpy.run_path({str(FAKE_SLOTCTL)!r}, run_name='__main__')\n", encoding="utf-8")
        fake_wrapper.chmod(0o700)

        print("Building godrv from production forgejo-dispatcher sources...")
        build_godrv(args.go_bin, tmp_path / "src", godrv_bin)

        proc = subprocess.run([str(godrv_bin)], env={**os.environ, "HARNESS_UNICODE_SWEEP": "1"}, capture_output=True, text=True, check=True)
        go_ranges = json.loads(proc.stdout)
        go_set = set()
        for lo, hi in go_ranges:
            go_set.update(range(lo, hi + 1))
        py_set = {cp for cp in range(0x110000) if not (0xD800 <= cp <= 0xDFFF) and D.handle_ok(chr(cp))}
        only_go = len(go_set - py_set)
        only_py = len(py_set - go_set)
        print(f"Unicode handle_ok sweep (0..0x10FFFF): only_in_go={only_go}, only_in_py={only_py}")

        scenarios = build_scenarios()
        diffs = 0
        total_steps = 0
        cross_restarts = 0

        for name, scen in scenarios.items():
            with tempfile.TemporaryDirectory() as py_tmp, tempfile.TemporaryDirectory() as go_tmp:
                py_res = run_python_scenario(D, (str(fake_wrapper),), scen, Path(py_tmp))
                go_res = run_go_scenario(godrv_bin, fake_wrapper, scen, Path(go_tmp))
                total_steps += len(scen["steps"])

                if py_res != go_res:
                    diffs += 1
                    print(f"DIFF in scenario {name}:")
                    for key in ("steps", "forge_calls", "slotctl_calls", "disk"):
                        if py_res[key] != go_res[key]:
                            print(f"  [{key}]")
                            print(f"    py = {json.dumps(py_res[key], sort_keys=True)}")
                            print(f"    go = {json.dumps(go_res[key], sort_keys=True)}")
                else:
                    follow_up = {
                        **scen,
                        "steps": [
                            {"action": "withdraw"},
                            {"action": "tick", "advance": 7, "slot_state": {"vm_idle": True, "again_idle": True}},
                        ],
                    }
                    with tempfile.TemporaryDirectory() as py2go_tmp, tempfile.TemporaryDirectory() as go2py_tmp:
                        for src_root, dst_root in ((Path(py_tmp), Path(py2go_tmp)), (Path(go_tmp), Path(go2py_tmp))):
                            for sub in ("state", "claims"):
                                if (src_root / sub).exists():
                                    shutil.copytree(src_root / sub, dst_root / sub)
                                    (dst_root / "state" / "state.lock").unlink(missing_ok=True)
                        r_go_from_py = run_go_scenario(godrv_bin, fake_wrapper, follow_up, Path(py2go_tmp))
                        r_py_from_go = run_python_scenario(D, (str(fake_wrapper),), follow_up, Path(go2py_tmp))
                        cross_restarts += 2
                        if r_go_from_py != r_py_from_go:
                            diffs += 1
                            print(f"CROSS-RESTART DIFF in scenario {name}:")
                            print(f"  go_from_py = {json.dumps(r_go_from_py['steps'])}")
                            print(f"  py_from_go = {json.dumps(r_py_from_go['steps'])}")

        print(f"Differential summary: {len(scenarios)} scenarios, {total_steps} steps, {cross_restarts} cross-version restarts, {diffs} diffs")
        sys.exit(1 if diffs else 0)


if __name__ == "__main__":
    main()
