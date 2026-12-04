#!/usr/bin/env python3
"""Loopback Forgejo contract and fixed-slot lifecycle tests (no real credentials or units).

CommandSlot sends argv and stdin to the real Go slotctl. Its systemd calls go to fake executables
that relay requests back to the test process; slot state is kept in real temporary files.
The host-side unit tests live with the Go binary.
"""

import base64
import contextlib
import grp
import http.client
import importlib.util
import io
import json
import os
import pwd
import re
import shlex
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
import uuid
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

spec = importlib.util.spec_from_file_location("dispatcher", Path(__file__).with_name("_forgejo-ephemeral-dispatcher.py"))
D = importlib.util.module_from_spec(spec)
spec.loader.exec_module(D)

USER = "/api/v1/user"
RUNNERS = USER + "/actions/runners"
JOBS = RUNNERS + "/jobs?labels=nix-eph"
LIST = RUNNERS + "?visible=false&page={}&limit=50"
SLOT_RUN = f"eph-{'0' * 12}-ryza-{'a' * 32}"
VM = "microvm@ryza-eph-1.service"
STD_DEADLINE, LARGE_DEADLINE = 11820, 22620
UNTRUSTED_LIMIT = 90 * 60
UNREACHABLE_FREE_SPACE = (1 << 64) - 1
REPO, OWNER = 17, 42
PAT = "synthetic-dispatcher-pat-not-a-secret"
TOKEN = "synthetic-ephemeral-runner-token-not-a-secret"
REPO_NAME = "rust-app-template"
REPOSITORY = f"/api/v1/repos/manjo/{REPO_NAME}"
TASKS = REPOSITORY + "/actions/tasks?status=running&page={}&limit=50"
KEYS = REPOSITORY + "/keys?page={}&limit=50"
PROTECTIONS = REPOSITORY + "/branch_protections"
COLLABORATORS = REPOSITORY + "/collaborators?page={}&limit=50"
RUN = REPOSITORY + "/actions/runs?run_number={}&limit=50"
HERMES = 77
# Synthetic, shaped like the real files (nix-store --generate-binary-cache-key; reliquary-ncps netrc).
SIGNING_SECRET = "c3ludGhldGljLXNpZ25pbmcta2V5LW5vdC1hLXNlY3JldC1ub3QtYS1zZWNyZXQtcGFkZGluZy1wYWRkaW5nLXg="  # gitleaks:allow (synthetic; differs from the real key)
SIGNING_KEY = f"ci.noosphere.uk-2:{SIGNING_SECRET}".encode()
NETRC_PASSWORD = "0123456789abcdef-synthetic-netrc-password-not-a-secret"
NETRC = f"machine ncps.noosphere.uk\nlogin forgejo-runner\npassword {NETRC_PASSWORD}\n".encode()
SCCACHE_SECRET = "0123456789abcdef" * 4  # gitleaks:allow (synthetic)
SCCACHE_CREDENTIALS = (
    f"[default]\naws_access_key_id = GK{'ab' * 12}\naws_secret_access_key = {SCCACHE_SECRET}\n"
).encode()
PILOT_URL = "https://forge.ugalabugala.org"
NOOSPHERE_URL = "https://forge.noosphere.uk"
LABEL = "nix-eph"
GUEST_CREDENTIALS = {"runner-uuid", "runner-token", "job-handle", "forgejo-url", "runner-label"}
PILOT_POOL = {
    "forge": "ugalabugala", "host": "forge.ugalabugala.org", "login": "manjo", "scope": {"user": "manjo"},
    "labels": [LABEL], "dispatch": [REPO], "maxSlots": 2,
    "trust": {"repos": {str(REPO): {"owner": "manjo", "name": REPO_NAME, "schedules": False}}, "users": ["manjo"]},
}
SCHEDULE_POOL = PILOT_POOL | {
    "trust": {"repos": {str(REPO): {"owner": "manjo", "name": REPO_NAME, "schedules": True}}, "users": ["manjo"]},
}
ORG = "monolith-softworks"
ORG_ID = 64
ORG_POOL = PILOT_POOL | {
    "forge": "noosphere", "host": "forge.noosphere.uk", "scope": {"org": ORG}, "dispatch": "owner",
    "trust": {"repos": {str(REPO): {"owner": ORG, "name": "inanna", "schedules": False}}, "users": ["manjo"]},
}


def protection(branch="master", **fields):
    """The default branch rule a trusted repo needs, as Forgejo v15.0.12 serializes it (convert.ToBranchProtection)."""
    return {
        "branch_name": branch, "rule_name": branch,
        "enable_push": True, "enable_push_whitelist": True,
        "push_whitelist_usernames": ["manjo"], "push_whitelist_teams": [], "push_whitelist_deploy_keys": False,
        "enable_merge_whitelist": True, "merge_whitelist_usernames": ["manjo"], "merge_whitelist_teams": [],
        "protected_file_patterns": "", "unprotected_file_patterns": "", "apply_to_admins": False,
    } | fields


def make_queue(pool, forge, slot, state_dirs, claim_root, clock, pat_file, trust=None, *, vm_deadline=STD_DEADLINE, trusted_egress=False):
    return D.Queue(
        D.Forgejo(pool, pat_file, forge.connect), slot, D.Store(state_dirs[D.SLOT], pool.state_file),
        D.Claims(claim_root, state_dirs, pool), clock.monotonic, clock.wall, vm_deadline=vm_deadline,
        untrusted_limit=UNTRUSTED_LIMIT, trust=trust, trusted_egress=trusted_egress,
    )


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


def uuid_for(number):
    return f"00000000-0000-4000-a000-{number:012x}"


def task(task_id=71, run_number=7, **fields):
    return {"id": task_id, "run_number": run_number, "head_sha": "c0ffee", "workflow_id": "ci.yml", "status": "running"} | fields


def run(index=7, **fields):
    """A master push merged by manjo, as Forgejo v15.0.12 serializes it (services/convert/action.go)."""
    return {
        "id": 500 + index,
        "index_in_repo": index,
        "title": TOKEN,  # Job-controlled text must never reach the logs.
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


def setUpModule():
    global SLOTCTL_BINARY, SLOT_LOCK_ROOT, SYSTEMCTL, SYSTEMD_RUN
    SLOTCTL_BINARY = os.environ["SLOTCTL_TEST_BINARY"]
    root = Path(os.environ["SLOTCTL_TEST_ROOT"])
    root.mkdir(mode=0o700, exist_ok=True)
    SLOT_LOCK_ROOT = root / "locks"
    SLOT_LOCK_ROOT.mkdir(mode=0o700, exist_ok=True)
    SYSTEMCTL, SYSTEMD_RUN = str(root / "systemctl"), str(root / "systemd-run")
    source = f"#!{sys.executable} -IS\n" + """\
import json
import os
import socket
import sys

with socket.socket(socket.AF_UNIX) as relay:
    relay.connect(b'\\0' + os.fsencode(os.environ['SLOTCTL_TEST_SOCKET']))
    relay.sendall(json.dumps(sys.argv).encode() + b'\\n')
    with relay.makefile('rb') as reply:
        code, stdout, stderr = json.load(reply)
sys.stdout.buffer.write(stdout.encode('latin1'))
sys.stderr.buffer.write(stderr.encode('latin1'))
raise SystemExit(code)
"""
    for path in (Path(SYSTEMCTL), Path(SYSTEMD_RUN)):
        path.write_text(source)
        path.chmod(0o755)


EGRESS = f"forgejo-ephemeral-trusted-egress@{D.SLOT}.service"
CLEANUP = f"forgejo-ephemeral-trusted-egress-cleanup@{D.SLOT}.service"


def write_slotctl_config(
    path, slot, vm_dir, credential_dir, trust_dir=None, *, deliver=False, min_free_bytes=1, trusted_egress=False,
):
    """What the slot module generates per host, pointed at temporary directories and the current user."""
    entry = ({"trusted_egress": True} if trusted_egress else {}) | {
        "vm_dir": str(vm_dir),
        "credential_dir": str(credential_dir),
        "trust_dir": str(credential_dir.with_name(f"{slot}-trust") if trust_dir is None else trust_dir),
        "deliver": deliver,
        "fixed_pilot": False,
        "user": pwd.getpwuid(os.getuid()).pw_name,
        "group": grp.getgrgid(os.getgid()).gr_name,
        "min_free_bytes": min_free_bytes,
        "expiry_minutes": 75,
    }
    path.write_text(json.dumps({"slots": {slot: entry}}))
    return path


class SlotctlProcess:
    """Run the Go CLI, answering each systemd call in the parent to keep test hooks live."""

    def __init__(self, config, systemctl_run):
        (SLOT_LOCK_ROOT / f"{D.SLOT}.lock").touch(mode=0o600)
        self.env = os.environ.copy()
        self.env.pop("SLOTCTL_FORCED_LAUNCHERS", None)
        self.env.update(SLOTCTL_CONFIG=str(config), SLOTCTL_SELF=SLOTCTL_BINARY)
        self.systemctl_run = systemctl_run
        self.calls = []

    def __call__(self, argv, **options):
        self.calls.append(tuple(argv))
        failures = []
        with socket.socket(socket.AF_UNIX) as listener:
            address = b"\0forgejo-slotctl-" + uuid.uuid4().hex.encode("ascii")
            listener.bind(address)
            listener.listen()

            def serve():
                while True:
                    connection, _ = listener.accept()
                    with connection, connection.makefile("rb") as request:
                        line = request.readline()
                        if not line:  # Parent wakes the listener once slotctl has exited.
                            return
                        try:
                            try:
                                result = self.systemctl_run(tuple(json.loads(line)))
                            except subprocess.CalledProcessError as error:
                                result = error
                            reply = [
                                result.returncode, (result.stdout or b"").decode("latin1"),
                                (result.stderr or b"").decode("latin1"),
                            ]
                        except BaseException as error:
                            # A simulated dispatcher crash (or assertion) must reach the caller, not
                            # get mistaken for a systemd failure because it happened in this thread.
                            failures.append(error)
                            reply = [1, "", ""]
                        connection.sendall(json.dumps(reply).encode())

            worker = threading.Thread(target=serve)
            worker.start()
            try:
                env = self.env | {"SLOTCTL_TEST_SOCKET": os.fsdecode(address[1:])}
                return subprocess.run(argv, env=env, **options)
            finally:
                with socket.socket(socket.AF_UNIX) as wakeup:
                    wakeup.connect(address)
                worker.join()
                if failures:
                    raise failures[0]


def command_slot(config, systemctl_run, *, lock_fd=None):
    slotctl = SlotctlProcess(config, systemctl_run)
    return D.CommandSlot((SLOTCTL_BINARY,), slotctl, lock_fd=lock_fd), slotctl


class FakeForge:
    def __init__(self, *, scope=None, labels=LABEL, repo_name=REPO_NAME):
        self.owner_id = OWNER if scope is None else ORG_ID
        self.runners_path = RUNNERS if scope is None else f"/api/v1/orgs/{scope}/actions/runners"
        self.jobs_path = f"{self.runners_path}/jobs?labels={labels}"
        self.list_path = self.runners_path + "?visible=false&page={}&limit=50"
        self.org = None if scope is None else {"name": scope, "id": self.owner_id}
        self.repository_path = f"/api/v1/repos/{scope or 'manjo'}/{repo_name}"
        self.calls = []
        self.faults = {}
        self.identity = {"login": "manjo", "id": OWNER}
        self.jobs = None
        self.runners = {}
        self.next_id = 100
        self.page_size = 50
        self.next_link = None
        self.observe_post = None
        self.repository = {
            "id": REPO, "name": repo_name, "owner": {"id": self.owner_id, "login": scope or "manjo"}, "mirror": False,
        }
        self.protections = [protection()]
        self.collaborators = []
        self.permissions = {}
        self.teams = [{"id": 123}] if scope else []
        self.members = {123: [{"id": OWNER, "login": "manjo"}]}
        self.users = {}
        self.tasks = []
        self.runs = []
        self.keys = [{"id": 3, "title": "read-only mirror", "read_only": True}]
        # What GET <runners>/<id> reports for a runner without its own "status": "active" models a
        # slot runner that holds its task (it sends UpdateLog every second).
        self.runner_status = "active"

        class Handler(BaseHTTPRequestHandler):
            def respond(handler):
                data = handler.rfile.read(int(handler.headers.get("Content-Length", "0")))
                payload = json.loads(data) if data else None
                self.calls.append((handler.command, handler.path, handler.headers, payload))
                status, body, headers = self.route(handler.command, handler.path, payload)
                if isinstance(body, threading.Event):
                    body.wait(5)
                    handler.close_connection = True
                    return
                data = body if isinstance(body, bytes) else json.dumps(body).encode()
                if status == 204:
                    data = b""
                try:
                    handler.send_response(status)
                    handler.send_header("Content-Type", "application/json")
                    handler.send_header("Content-Length", str(len(data)))
                    for name, value in headers.items():
                        handler.send_header(name, value)
                    handler.end_headers()
                    handler.wfile.write(data)
                except (BrokenPipeError, ConnectionResetError):
                    pass

            do_GET = do_POST = do_DELETE = respond

            def log_message(self, *_args):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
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

    def reply_once(self, method, path, status, body=None, **headers):
        self.faults.setdefault((method, path), deque()).append((status, body, headers))

    def add_runner(self, name, **fields):
        runner_id = self.next_id
        self.next_id += 1
        self.runners[runner_id] = {
            "id": runner_id,
            "uuid": uuid_for(runner_id),
            "name": name,
            "owner_id": self.owner_id,
            "repo_id": 0,
            "ephemeral": True,
        } | fields
        return runner_id

    def route(self, method, path, payload):
        if scripted := self.faults.get((method, path)):
            return scripted.popleft()
        if method == "GET" and path == USER:
            return 200, self.identity, {}
        if self.org is not None and method == "GET" and path == f"/api/v1/orgs/{self.org['name']}":
            return 200, self.org, {}
        if method == "GET" and path == self.jobs_path:
            return 200, self.jobs, {}
        if method == "GET" and path.startswith(self.runners_path + "?"):
            query = parse_qs(urlsplit(path).query)
            if query.get("visible") != ["false"] or query.get("limit") != ["50"]:
                return 400, {"error": "unexpected runner inventory query"}, {}
            page = int(query["page"][0])
            end = page * self.page_size
            headers = {"X-Total-Count": str(len(self.runners))}
            if end < len(self.runners):
                link = self.next_link or self.url + self.list_path.format(page + 1)
                headers["Link"] = f'<{link}>; rel="next"'
            return 200, list(self.runners.values())[end - self.page_size : end], headers
        if method == "POST" and path == self.runners_path:
            if self.observe_post is not None:
                self.observe_post()
            if payload.keys() != {"name", "ephemeral"} or payload["ephemeral"] is not True:
                return 400, {"error": "unexpected registration payload"}, {}
            runner_id = self.add_runner(payload["name"])
            return 201, {"id": runner_id, "uuid": uuid_for(runner_id), "token": TOKEN}, {}
        if method == "GET" and re.fullmatch(re.escape(self.runners_path) + r"/[0-9]+", path):
            row = self.runners.get(int(path.rsplit("/", 1)[1]))
            if row is None:
                return 404, {"error": "runner not found"}, {}
            return 200, {"status": self.runner_status} | row, {}
        if method == "DELETE" and path.startswith(self.runners_path + "/"):
            runner_id = int(path.rsplit("/", 1)[1])
            return (204 if self.runners.pop(runner_id, None) is not None else 404), None, {}
        if method == "GET" and path == self.repository_path:
            return 200, self.repository, {}
        if method == "GET" and path.startswith(self.repository_path + "/actions/tasks?"):
            query = parse_qs(urlsplit(path).query)
            if query.get("limit") != ["50"] or query.get("status") != ["running"]:
                return 400, {"error": "unexpected task query"}, {}
            page = int(query["page"][0])
            rows = sorted((row for row in self.tasks if row["status"] == "running"), key=lambda row: -row["id"])
            return 200, {"total_count": len(rows), "workflow_runs": rows[(page - 1) * 50 : page * 50]}, {}
        if method == "GET" and path.startswith(self.repository_path + "/keys?"):
            query = parse_qs(urlsplit(path).query)
            if query.get("limit") != ["50"]:
                return 400, {"error": "unexpected key query"}, {}
            page = int(query["page"][0])
            return 200, self.keys[(page - 1) * 50 : page * 50], {"X-Total-Count": str(len(self.keys))}
        if method == "GET" and path == self.repository_path + "/branch_protections":
            return 200, self.protections, {}
        if method == "GET" and path == self.repository_path + "/teams":
            return 200, self.teams, {}
        if method == "GET":
            url = urlsplit(path)
            if url.path == self.repository_path + "/collaborators":
                rows = self.collaborators
            elif match := re.fullmatch(r"/api/v1/teams/(\d+)/members", url.path):
                rows = self.members[int(match[1])]
            elif url.path.startswith(self.repository_path + "/collaborators/") and url.path.endswith("/permission"):
                login = url.path.split("/")[-2]
                user = next(row for row in self.collaborators if row["login"].lower() == login)
                return 200, {"permission": self.permissions[login], "user": user}, {}
            else:
                rows = None
            if rows is not None:
                query = parse_qs(url.query)
                end = int(query["page"][0]) * self.page_size
                return 200, rows[end - self.page_size : end], {"X-Total-Count": str(len(rows))}
        if method == "GET" and path.startswith("/api/v1/users/") and path[len("/api/v1/users/"):] in self.users:
            return 200, self.users[path[len("/api/v1/users/"):]], {}
        if method == "GET" and path.startswith(self.repository_path + "/actions/runs?"):
            query = parse_qs(urlsplit(path).query)
            if query.get("limit") != ["50"] or "status" in query:
                return 400, {"error": "unexpected run query"}, {}
            rows = [row for row in self.runs if row["index_in_repo"] == int(query["run_number"][0])]
            return 200, {"total_count": len(rows), "workflow_runs": rows}, {}
        return 404, {"error": "unexpected request"}, {}

    def paths(self, method=None):
        return [path for verb, path, _, _ in self.calls if method is None or method == verb]


class Crash(BaseException):
    pass


class FakeClock:
    now = 0

    def monotonic(self):
        return self.now

    def wall(self):
        return 1_800_000_000 + self.now


class FakeSystemctl:
    def __init__(self):
        self.states = {}
        self.vm = D.VM
        self.calls = []
        self.start_mode = "queued"
        self.on_show = None
        self.on_start = None
        self.on_reset = None
        self.reset_fails = 0
        self.watchdogs = set()
        # The trusted egress oneshot: its ExecMainStatus after a start ("0" succeeds), and whether it is up.
        self.egress_exit = "0"
        self.egress_active = False
        self.egress_exited = 0  # ExecMainExitTimestampMonotonic: advances when a main process exits
        self.egress_result = "success"
        self.egress_status = "0"
        # The root cleanup unit (withdraw, scrub) fails while a rule or flow is left.
        self.egress_cleanup_fails = False

    def egress_calls(self, verb):
        return [argv for argv in self.calls if argv[-1] == EGRESS and verb in argv]

    def cleanups(self):
        return [argv for argv in self.calls if argv[-1] == CLEANUP]

    def set(self, unit=None, *, active="inactive", pending="", result="success", loaded="loaded"):
        self.states[unit or self.vm] = f"LoadState={loaded}\nActiveState={active}\nJob={pending}\nResult={result}\n".encode()

    def run(self, argv):
        self.calls.append(argv)
        if argv[0] == SYSTEMD_RUN:
            stem = next(arg.removeprefix("--unit=") for arg in argv if arg.startswith("--unit="))
            self.watchdogs.update((f"{stem}.timer", f"{stem}.service"))
            return subprocess.CompletedProcess(argv, 0, stdout=b"")
        assert argv[:3] == (SYSTEMCTL, "--system", "--no-pager")
        if argv[-1] in (EGRESS, CLEANUP):
            return self._egress(argv)
        if "show" in argv:
            assert "--all" in argv and "--property=LoadState,ActiveState,Job,Result" in argv
            unit = argv[-1]
            if self.on_show:
                self.on_show(unit)
            data = self.states.get(unit, b"LoadState=loaded\nActiveState=inactive\nJob=\nResult=success\n")
            return subprocess.CompletedProcess(argv, 0, stdout=data)
        if "reset-failed" in argv:
            assert argv == (SYSTEMCTL, "--system", "--no-pager", "reset-failed", self.vm), argv
            if self.on_reset:
                self.on_reset()
            if self.reset_fails:
                self.reset_fails -= 1
                raise subprocess.CalledProcessError(1, argv)
            self.set()
            return subprocess.CompletedProcess(argv, 0, stdout=b"")
        if argv[-1].startswith("forgejo-slot-expiry-"):
            assert argv[-2] == "stop" and "--no-block" not in argv
            if argv[-1] not in self.watchdogs:
                raise subprocess.CalledProcessError(5, argv)
            self.watchdogs.remove(argv[-1])
            return subprocess.CompletedProcess(argv, 0, stdout=b"")
        assert "--no-block" in argv
        if "start" in argv:
            assert argv[-2:] == ("start", self.vm) and "--job-mode=fail" in argv
            if self.on_start:
                self.on_start()
            self.set(pending="71")
            if self.start_mode == "uncertain":
                # PID 1 queued the start, but the reply failed; no need to wait out a real timeout.
                raise subprocess.CalledProcessError(1, argv, stderr=TOKEN.encode())
            if self.start_mode == "crash":
                raise Crash
        else:
            assert "stop" in argv
            units = argv[argv.index("stop") + 1 :]
            assert units == (self.vm,) or all(unit in D.SUPPORT for unit in units)
            for unit in units:
                self.set(unit, active="deactivating", pending="72")
        return subprocess.CompletedProcess(argv, 0, stdout=b"")

    def _egress(self, argv):
        """Blocking start/stop of the oneshot, and the status slotctl reads after a failed start."""
        if argv[3:] == ("--property=Result,ExecMainStatus,ExecMainExitTimestampMonotonic", "show", EGRESS):
            text = f"Result={self.egress_result}\nExecMainStatus={self.egress_status}\nExecMainExitTimestampMonotonic={self.egress_exited}\n"
            return subprocess.CompletedProcess(argv, 0, stdout=text.encode())
        if argv[3:] == ("--job-mode=fail", "start", CLEANUP):
            # Stops the unit, then removes what is left, unless it cannot.
            self.egress_active = False
            if self.egress_cleanup_fails:
                raise subprocess.CalledProcessError(1, argv)
            self.egress_result = "success"
            return subprocess.CompletedProcess(argv, 0, stdout=b"")
        assert argv[3:] == ("--job-mode=fail", "start", EGRESS), argv
        if self.egress_exit != "0":
            self.egress_exited += 1
            self.egress_result, self.egress_status = "exit-code", self.egress_exit
            raise subprocess.CalledProcessError(1, argv)
        self.egress_active = True
        return subprocess.CompletedProcess(argv, 0, stdout=b"")

    def mutations(self, verb=None):
        return [args for args in self.calls if args[0] == SYSTEMCTL and not args[-1].startswith("forgejo-slot-expiry-")
                and (verb in args if verb else "show" not in args)]


class DispatcherTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.state_dir = root / "state"
        self.vm_dir = root / "vm"
        self.credential_dir = root / "credentials" / "ryza-eph-1"
        for directory in (self.state_dir, self.vm_dir, self.credential_dir.parent):
            directory.mkdir(mode=0o700)
        self.pat_file = root / "forgejo-pat"
        self.pause = root / "pause"
        self.host_pause = root / "host-pause"
        self.claim_root = root / "claims"
        self.claim_root.mkdir()
        self.state_dirs = {D.SLOT: self.state_dir, "ryza-eph-2": root / "state-2"}
        self.pat_file.write_text(PAT + "\n")
        self.forge = FakeForge()
        self.addCleanup(self.forge.close)
        self.pool = D.Pool("ugalabugala", **PILOT_POOL)
        self.more_pools = []
        self.system = FakeSystemctl()
        self.staging = self.credential_dir.with_name(f".{self.credential_dir.name}.staging")
        self.config = root / "slotctl.json"
        self.write_config()
        self.clock = FakeClock()
        self.logs = io.StringIO()
        self.enterContext(contextlib.redirect_stderr(self.logs))
        self.restart()

    def write_config(self, *, vm_dir=None, min_free_bytes=1):
        write_slotctl_config(
            self.config, D.SLOT, self.vm_dir if vm_dir is None else vm_dir, self.credential_dir,
            min_free_bytes=min_free_bytes,
        )

    def tearDown(self):
        surface = self.logs.getvalue() + repr(self.system.calls) + repr(self.slotctl.calls)
        for state_file in self.state_dir.glob("state.json*"):
            surface += state_file.read_text()
        self.assertFalse(PAT in surface or TOKEN in surface, "credential found outside the HTTP header or slot staging")

    def restart(self):
        slot, self.slotctl = command_slot(self.config, self.system.run)
        self.queue, *others = self.queues_for(slot)
        self.dispatcher = D.Dispatcher(
            [self.queue, *others], self.clock.monotonic, pause=self.pause, host_pause=self.host_pause,
        )

    def queues_for(self, slot):
        return [
            make_queue(pool, forge, slot, self.state_dirs, self.claim_root, self.clock, self.pat_file)
            for pool, forge in [(self.pool, self.forge), *self.more_pools]
        ]

    def add_pool(self, name, config, **forge_options):
        forge = FakeForge(**forge_options)
        self.addCleanup(forge.close)
        self.more_pools.append((D.Pool(name, **config), forge))
        return forge

    def tick(self, advance=0):
        self.clock.now += advance
        return self.dispatcher.tick()

    def state(self):
        return json.loads((self.state_dir / "state.json").read_text())

    def leave_images(self):
        for name in ("nix-store-overlay.img", "var.img"):
            (self.vm_dir / name).touch()

    def assert_scrubbed(self):
        self.assertFalse((self.vm_dir / "nix-store-overlay.img").exists())
        self.assertFalse((self.vm_dir / "var.img").exists())
        self.assertFalse(self.credential_dir.exists())
        self.assertFalse(self.staging.exists())

    @contextlib.contextmanager
    def second_slot(self):
        pilot = (D.SLOT, D.MACHINE)
        slot = "ryza-eph-2"
        D.configure(slot, *pilot[1:])
        try:
            root = self.state_dir.parent
            vm_dir = root / "vm-2"
            vm_dir.mkdir(exist_ok=True)
            state_dir = self.state_dirs[slot]
            state_dir.mkdir(exist_ok=True)
            config = write_slotctl_config(root / "slotctl-2.json", slot, vm_dir, self.credential_dir.with_name(slot))
            system = FakeSystemctl()
            transport, _ = command_slot(config, system.run)
            dispatcher = D.Dispatcher(
                self.queues_for(transport), self.clock.monotonic, pause=root / "pause-2", host_pause=self.host_pause,
            )
            yield dispatcher, system
        finally:
            D.configure(*pilot)

    def claim_file(self, handle):
        return self.queue.claims.directory / D.handle_digest(handle)

    def test_round_robin_uses_oldest_eligible_job_in_each_pool(self):
        other = self.add_pool(
            "noosphere", PILOT_POOL | {"forge": "noosphere", "host": "forge.noosphere.uk", "labels": ["nix-eph", "nix-nightly"]},
            labels="nix-eph,nix-nightly",
        )
        first, second = job(40, "pilot-oldest"), job(50, "pilot-next")
        self.forge.jobs = [second, first]
        other.jobs = [
            job(4, "noosphere-next"),
            job(3, "noosphere-oldest", runs_on=["nix-nightly"]),
            job(2, "multi-label", runs_on=["nix-eph", "nix-nightly"]),
            job(1, "unavailable-label", runs_on=["unavailable"]),
        ]
        self.restart()
        self.tick()
        self.assertEqual(first["handle"], self.state()["active"]["handle"])
        self.assertEqual(PILOT_URL, (self.credential_dir / "forgejo-url").read_text())
        self.forge.jobs = [second]
        self.system.set()
        self.tick(D.POLL)
        self.assertEqual([other.runners_path], other.paths("POST"))
        self.assertEqual("noosphere-oldest", (self.credential_dir / "job-handle").read_text())
        self.assertEqual(NOOSPHERE_URL, (self.credential_dir / "forgejo-url").read_text())
        self.assertEqual("nix-nightly", (self.credential_dir / "runner-label").read_text())
        self.assertIn(other.jobs_path, other.paths("GET"))
        self.system.set()
        self.tick(D.POLL)
        self.assertEqual(second["handle"], self.state()["active"]["handle"])
        self.assertIn("[noosphere] registering runner for job 3", self.logs.getvalue())

    def test_machines_label_only_reaches_large_slotctl(self):
        # Return the full queue even to a std poll, so the dispatcher must
        # reject the mismatched or multi-label jobs before registration.
        mixed = job(1, "ambiguous-labels", runs_on=["nix", "nix-machines"])
        machines = job(2, "five-hour-machines", runs_on=["nix-machines"])
        std = job(3, "std-job", runs_on=["nix-vm"])
        self.forge.jobs = [machines, mixed, std]
        self.forge.jobs_path = f"{RUNNERS}/jobs?labels=nix-vm,nix-eph"
        self.pool = D.Pool("ugalabugala", **(PILOT_POOL | {"labels": ["nix-vm", "nix-eph"]}))
        self.restart()
        self.tick()
        self.assertEqual("std-job", self.state()["active"]["handle"])
        self.assertEqual("nix-vm", (self.credential_dir / "runner-label").read_text())

        # The same pool name and scope keep a shared claim namespace.
        # Large also filters the multi-label job even though both labels
        # are in its pool. Stage the exact long-workflow label, never an alias.
        self.forge.jobs = [mixed, machines]
        self.forge.jobs_path = f"{RUNNERS}/jobs?labels=nix,nix-machines"
        self.pool = D.Pool("ugalabugala", **(PILOT_POOL | {"labels": ["nix", "nix-machines"]}))
        with self.second_slot() as (large, system):
            large.tick()
            cred = self.credential_dir.with_name("ryza-eph-2")
            self.assertEqual("five-hour-machines", (cred / "job-handle").read_text())
            self.assertEqual("nix-machines", (cred / "runner-label").read_text())
            self.assertEqual(1, len(system.mutations("start")))

    def test_pool_capacity_is_recovered_from_claims_without_blocking_other_pool(self):
        self.pool = D.Pool("ugalabugala", **(PILOT_POOL | {"maxSlots": 1}))
        org = self.add_pool("monolith-softworks", ORG_POOL, scope=ORG)
        self.forge.jobs = [job(), job(2, "waiting-behind-cap")]
        org.jobs = [job(owner_id=ORG_ID, repo_id=90)]  # Same opaque handle, different owner and forge.
        self.restart()
        self.tick()
        claim = self.claim_file(job()["handle"])
        claim.unlink()  # Peer's active intent remains durable after /run is lost.
        with self.second_slot() as (peer, system):
            self.assertTrue(claim.is_file())
            peer.tick()
            self.assertEqual([RUNNERS], self.forge.paths("POST"))
            self.assertEqual([org.runners_path], org.paths("POST"))
            self.assertEqual(1, len(system.mutations("start")))
            self.assertIsNone(peer.queues[0].store.data["active"])
        self.system.set()
        self.forge.jobs.pop(0)
        self.tick(D.POLL)
        self.assertEqual([RUNNERS, RUNNERS], self.forge.paths("POST"))
        self.assertEqual("waiting-behind-cap", self.state()["active"]["handle"])

    def test_org_scope_inventory_registration_jobs_and_cleanup_survive_restart(self):
        org = self.add_pool("monolith-softworks", ORG_POOL, scope=ORG)
        self.forge.reply_once("GET", USER, 503)  # One forge can fail without blocking idle peers.
        org.jobs = [job(owner_id=ORG_ID, repo_id=90)]
        self.restart()
        self.tick()
        org_endpoint = f"/api/v1/orgs/{ORG}"
        runner_endpoint = f"{org_endpoint}/actions/runners"
        self.assertEqual([USER, org_endpoint, runner_endpoint + "?visible=false&page=1&limit=50",
                          runner_endpoint + "/jobs?labels=nix-eph", runner_endpoint], org.paths())
        self.assertEqual([], self.forge.paths("POST"))
        with self.assertRaisesRegex(D.StateError, "removed pool still owns registrations"):
            D.check_removed_pools(self.state_dir, [self.pool])
        self.restart()
        self.dispatcher.withdraw()
        self.tick(D.POLL)
        self.assertEqual(1, len(self.system.mutations("start")))
        self.assertEqual([USER], self.forge.paths())  # Busy polling does not look at the unrelated pool.
        org.jobs = []
        self.system.set()
        self.tick(D.POLL)
        self.assertEqual([runner_endpoint + "/100"], org.paths("DELETE"))
        self.assertEqual([], self.forge.paths("DELETE"))
        D.check_removed_pools(self.state_dir, [self.pool])  # Drain allows removal without deleting state.

    def test_org_job_with_wrong_owner_is_not_dispatched(self):
        org = self.add_pool("monolith-softworks", ORG_POOL, scope=ORG)
        org.jobs = [job()]  # The PAT owner's personal job is not an org job.
        self.restart()
        self.tick()
        self.assertEqual([], org.paths("POST"))
        self.assertIn("unexpected job metadata", self.logs.getvalue())

    def test_claim_collision_skips_to_next_job_and_cleanup_releases_claim(self):
        first, second, third = job(), job(2, "attempt-2"), job(3, "attempt-3")
        self.forge.jobs = [third, second, first]
        self.tick()
        self.assertTrue(self.claim_file(first["handle"]).is_file())
        with self.second_slot() as (peer, system):
            peer.tick()
            active = peer.queues[0].store.data["active"]
            self.assertEqual(second["handle"], active["handle"])
            self.assertRegex(active["name"], r"^eph-[0-9a-f]{12}-ryza-eph-2-[0-9a-f]{32}$")
            self.assertEqual(1, len(system.mutations("start")))
            self.assertEqual(2, len(self.forge.paths("POST")))
            self.assertTrue(self.claim_file(second["handle"]).is_file())
        self.forge.jobs = [second, third]
        self.system.set()
        self.tick()
        self.assertFalse(self.claim_file(first["handle"]).exists())
        self.assertEqual(third["handle"], self.state()["active"]["handle"])
        self.assertEqual(3, len(self.forge.paths("POST")))

    def test_peer_recovers_claim_before_previous_owner_restarts(self):
        waiting = job()
        self.forge.jobs = [waiting]
        self.tick()
        claim = self.claim_file(waiting["handle"])
        claim.unlink()  # /run was lost, but slot 1's durable state is still present.
        with self.second_slot() as (peer, system):
            self.assertTrue(claim.is_file())
            peer.tick()
            self.assertIsNone(peer.queues[0].store.data["active"])
            self.assertEqual([], system.mutations())
        self.restart()
        self.tick()
        self.assertEqual(1, len(self.forge.paths("POST")))
        self.assertEqual(1, len(self.system.mutations("start")))

    def test_stale_claim_is_removed_without_removing_unresolved_registration(self):
        waiting = job()
        self.forge.jobs = [waiting]
        stale = self.claim_file("orphan-from-before-intent-save")
        stale.touch()
        self.forge.reply_once("POST", RUNNERS, 502, {})
        self.tick()
        self.tick(D.INVENTORY_POLL)
        self.assertIn(waiting["handle"], self.state()["ambiguous"])
        self.restart()
        self.assertFalse(stale.exists())
        self.assertTrue(self.claim_file(waiting["handle"]).is_file())

    def test_host_pause_blocks_both_slots_but_slot_pause_only_blocks_one(self):
        waiting = job()
        self.forge.jobs = [waiting]
        self.host_pause.touch()
        self.pause.touch()
        self.tick()
        with self.second_slot() as (peer, _):
            peer.tick()
            self.assertEqual([], self.forge.paths("POST"))
            self.host_pause.unlink()
            peer.tick()
            self.assertEqual(waiting["handle"], peer.queues[0].store.data["active"]["handle"])
        self.tick()
        self.assertIsNone(self.state()["active"])
        self.assertEqual(1, len(self.forge.paths("POST")))

    def test_ssh_failure_refuses_reuse_even_with_waiting_job(self):
        def disconnected(argv, **options):
            return subprocess.CompletedProcess(argv, 255, stderr=TOKEN.encode())

        self.forge.jobs = [job()]
        self.queue.slot = D.CommandSlot(("/nix/store/x-ssh-slotctl",), disconnected, remote=True)
        self.tick()
        self.assertIn("SSH transport failed", self.logs.getvalue())
        self.assertEqual([], self.forge.paths())

    def test_low_disk_space_leaves_waiting_job_unclaimed(self):
        waiting = job()
        self.forge.jobs = [waiting]
        self.write_config(min_free_bytes=UNREACHABLE_FREE_SPACE)
        self.tick()
        self.tick(D.POLL)
        self.tick(D.POLL)
        self.write_config(vm_dir=self.vm_dir.with_name("missing-vm"))
        self.tick(D.POLL)
        self.tick(D.POLL)
        self.assertEqual(1, self.logs.getvalue().count("insufficient free space"))
        self.assertEqual(1, self.logs.getvalue().count("cannot check free space"))
        self.assertIsNone(self.state()["active"])
        self.assertFalse(self.claim_file(waiting["handle"]).exists())
        self.assertEqual([], self.forge.paths("POST"))
        self.assertEqual([], self.system.mutations("start"))
        self.write_config()
        self.tick(D.POLL)
        self.assertEqual(1, self.logs.getvalue().count("pre-claim check-space recovered"))
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.assertEqual(1, len(self.system.mutations("start")))

    def test_disk_space_can_drop_after_registration_without_retiring_job(self):
        waiting = job()
        handle = waiting["handle"]
        self.forge.jobs = [waiting]
        # The pre-claim probe succeeded. Make the real Go start gate see the new space requirement
        # after Forgejo receives the registration, before the dispatcher can submit a VM start.
        self.forge.observe_post = lambda: self.write_config(min_free_bytes=UNREACHABLE_FREE_SPACE)
        self.tick()
        self.forge.observe_post = None
        self.write_config()
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.assertEqual([], self.system.mutations("start"))
        self.assertIn("insufficient free space", self.logs.getvalue())
        self.restart()
        self.tick(D.POLL)
        self.assert_scrubbed()
        self.assertFalse(self.claim_file(handle).exists())
        self.assertEqual([], self.state()["retired"])
        self.assertEqual([RUNNERS + "/100"], self.forge.paths("DELETE"))
        self.assertNotIn("VM idle (success)", self.logs.getvalue())
        self.tick(D.POLL - 1)
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.tick(1)
        self.assertEqual([RUNNERS, RUNNERS], self.forge.paths("POST"))
        self.assertEqual(1, len(self.system.mutations("start")))

    def test_start_refusal_backoff_is_slot_wide_capped_escalates_once_and_resets(self):
        self.forge.jobs = [job(1, "refusal-0")]
        delays = (7, 14, 28, 56, 112, 224, 448, 600, 600)
        with patch.object(self.queue.slot, "start", side_effect=D.StartRefused("pre-submission refusal")):
            for index, delay in enumerate(delays):
                self.tick(1 if index else 0)
                self.assertEqual(index + 1, len(self.forge.paths("POST")))
                self.forge.jobs = [job(index + 2, f"refusal-{index + 1}")]
                self.tick(delay - 1)
                self.assertEqual(index + 1, len(self.forge.paths("DELETE")))
                self.assertEqual(index + 1, len(self.forge.paths("POST")))
                self.assertFalse(self.claim_file(f"refusal-{index}").exists())
                if index < 4:
                    self.assertNotIn("consecutive start refusals", self.logs.getvalue())
        self.assertEqual(1, self.logs.getvalue().count("5 consecutive start refusals"))
        self.assertEqual([], self.system.mutations("start"))
        self.tick(1)
        self.assertEqual(1, len(self.system.mutations("start")))
        self.system.set()
        self.forge.jobs = [job(99, "fresh-refusal")]
        with patch.object(self.queue.slot, "start", side_effect=D.StartRefused("pre-submission refusal")):
            self.tick(D.POLL)
        self.forge.jobs = [job(100, "fresh-after-refusal")]
        self.tick(6)
        self.assertEqual(1, len(self.system.mutations("start")))
        self.tick(1)
        self.assertEqual(2, len(self.system.mutations("start")))
        self.assertEqual(1, self.logs.getvalue().count("5 consecutive start refusals"))

    def test_pre_start_ssh_failure_releases_job_with_backoff(self):
        real_slotctl = self.slotctl
        calls = []

        def transport(argv, **options):
            _, command = argv
            args = shlex.split(command)
            reply = real_slotctl((SLOTCTL_BINARY, *args), **options)
            if args[2] == "stage" and len(calls) < 2:
                # Lose the reply after remote staging; nothing submitted a start.
                calls.append(args[2])
                return subprocess.CompletedProcess(argv, 255)
            return reply

        self.queue.slot = D.CommandSlot(("/nix/store/x-ssh-slotctl",), transport, remote=True)
        self.forge.jobs = [job()]
        self.tick()
        self.assertTrue(self.credential_dir.exists())
        self.tick(D.POLL)
        self.assert_scrubbed()
        self.tick(D.POLL)
        self.tick(D.POLL)
        self.assertEqual(2, len(self.forge.paths("DELETE")))
        self.assertEqual([], self.state()["retired"])
        self.assertFalse(self.claim_file(job()["handle"]).exists())
        self.assertEqual([], self.system.mutations("start"))
        self.tick(2 * D.POLL - 1)
        self.assertEqual(2, len(self.forge.paths("POST")))
        self.tick(1)
        self.assertEqual(3, len(self.forge.paths("POST")))
        self.assertEqual(1, len(self.system.mutations("start")))
        self.assertEqual(1, sum(unit.endswith(".timer") for unit in self.system.watchdogs))

    def test_unknown_run_marker_is_scrubbed_only_when_vm_is_idle(self):
        self.forge.jobs = [job()]
        self.pause.touch()
        token = self.credential_dir / "runner-token"
        marker = self.credential_dir.parent / f"{D.SLOT}.run"
        self.queue.slot.stage(SLOT_RUN, uuid_for(99), TOKEN, job()["handle"], PILOT_URL, LABEL)
        self.leave_images()
        self.system.set(pending="71")
        self.restart()
        with self.assertRaisesRegex(D.SlotError, "unknown slot run"):
            self.dispatcher.withdraw()
        self.tick()
        self.assertTrue(token.exists())
        self.assertTrue(marker.exists())
        self.assertEqual([], self.forge.calls)
        self.system.set()
        self.dispatcher.withdraw()  # Startup must reach normal idle reconciliation.
        self.tick()
        self.assert_scrubbed()
        self.assertFalse(marker.exists())
        self.assertIn("scrubbing idle slot with unknown run marker", self.logs.getvalue())
        self.pause.unlink()
        self.tick(D.POLL)
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.assertEqual(1, len(self.system.mutations("start")))

    def test_contract_oldest_exact_waiting_handle_then_next(self):
        first = job(14)
        second = job(23, "another-attempt")
        self.forge.jobs = [
            second, first, first,
            job(6, "wrong-label", runs_on=["nix-eph", "another"]),
            job(5, "wrong-repository", repo_id=55),
            job(4, "already-assigned", status="running", task_id=8),
        ]
        posted, started = [], []
        self.forge.observe_post = lambda: posted.append(self.state())
        self.system.on_start = lambda: started.append(self.state())
        self.tick()
        active = self.state()["active"]
        name = active["name"]
        self.assertEqual([USER, LIST.format(1), JOBS, RUNNERS], self.forge.paths())
        self.assertTrue(all(headers.get("Authorization") == "token " + PAT for _, _, headers, _ in self.forge.calls))
        self.assertTrue(all(headers.get("Accept") == "application/json" for _, _, headers, _ in self.forge.calls))
        _, _, headers, payload = self.forge.calls[-1]
        self.assertEqual("application/json", headers["Content-Type"])
        self.assertEqual({"name": name, "ephemeral": True}, payload)
        self.assertRegex(name, r"^eph-[0-9a-f]{12}-ryza-[0-9a-f]{32}$")
        self.assertEqual(OWNER, posted[0]["owner_id"])
        self.assertEqual("intent", posted[0]["active"]["phase"])
        self.assertEqual(first["handle"], posted[0]["active"]["handle"])
        self.assertIsNone(posted[0]["active"]["runner"])
        self.assertEqual(active, started[0]["active"])
        self.assertEqual("start", active["phase"])
        self.assertEqual({"id": 100, "uuid": uuid_for(100)}, active["runner"])
        self.assertEqual(self.clock.wall(), active["queued_at"])
        self.assertEqual(0o600, stat.S_IMODE((self.state_dir / "state.json").stat().st_mode))
        self.assertEqual(0o700, stat.S_IMODE(self.credential_dir.stat().st_mode))
        self.assertEqual(GUEST_CREDENTIALS, {path.name for path in self.credential_dir.iterdir()})
        self.assertEqual(uuid_for(100), (self.credential_dir / "runner-uuid").read_text())
        self.assertTrue((self.credential_dir / "runner-token").read_text() == TOKEN)
        self.assertEqual(first["handle"], (self.credential_dir / "job-handle").read_text())
        for file in self.credential_dir.iterdir():
            info = file.stat()
            self.assertEqual((0o400, os.getuid(), os.getgid()), (stat.S_IMODE(info.st_mode), info.st_uid, info.st_gid))
        self.assertFalse(self.staging.exists())

        self.leave_images()
        self.system.set(active="active")
        self.forge.jobs = [row if row["handle"] != first["handle"] else row | {"status": "running", "task_id": 71}
                           for row in self.forge.jobs]
        self.tick(7)
        self.assertEqual(1, len(self.system.mutations("start")))
        self.system.set()
        self.tick(7)
        self.assertEqual([RUNNERS + "/100"], self.forge.paths("DELETE"))
        self.assertEqual([RUNNERS, RUNNERS], self.forge.paths("POST"))
        self.assertEqual(second["handle"], (self.credential_dir / "job-handle").read_text())
        self.assertEqual([first["handle"]], self.state()["retired"])
        self.assertFalse((self.vm_dir / "var.img").exists())

    def test_null_and_bad_job_response_do_not_allocate(self):
        self.tick()
        self.assertEqual([USER, LIST.format(1), JOBS], self.forge.paths())
        self.forge.jobs = {"error": PAT}
        self.tick(7)
        self.assertIn("unexpected response", self.logs.getvalue())
        self.assertEqual([], self.forge.paths("POST"))
        self.assertEqual([], self.system.mutations())

    def test_no_pickup_evidence_does_not_grant_a_longer_budget(self):
        self.forge.jobs = [job()]
        self.tick()
        self.system.set(active="active")
        self.leave_images()
        self.restart()
        self.tick(UNTRUSTED_LIMIT - 1)
        self.assertEqual([], self.system.mutations("stop"))
        self.forge.reply_once("GET", USER, 503)
        self.tick(1)
        self.assertTrue(self.credential_dir.exists())
        self.assertTrue((self.vm_dir / "var.img").exists())
        self.assertEqual([], self.forge.paths("DELETE"))
        self.assertEqual(1, len(self.system.mutations("stop")))
        self.assertIn("untrusted job reached its 90 min limit", self.logs.getvalue())
        self.system.set(active="deactivating", pending="8", result="timeout")
        self.tick(7)
        self.assertTrue(self.credential_dir.exists())
        self.system.set(active="failed", result="timeout")
        self.forge.jobs = []
        self.tick(7)
        self.tick(D.POLL)  # The first cleanup API request fails; retry it.
        self.assert_scrubbed()
        self.assertEqual([RUNNERS + "/100"], self.forge.paths("DELETE"))
        self.assertIn("VM idle (timeout)", self.logs.getvalue())
        self.assertIsNone(self.state()["active"])

    def test_cancelled_before_declare_stops_vm_at_busy_poll_then_cleans(self):
        self.forge.jobs = [job()]
        self.tick()
        self.system.set(active="activating", pending="71")
        self.leave_images()
        self.tick(7)
        self.forge.jobs = None
        calls = self.forge.paths()
        self.tick(D.BUSY_POLL_FAST - 1)
        self.assertEqual(calls, self.forge.paths())
        self.tick(1)
        self.assertEqual(calls + [USER, JOBS], self.forge.paths())
        self.assertEqual([], self.system.mutations("stop"))
        self.tick(D.BUSY_POLL_FAST)
        self.assertEqual(calls + [USER, JOBS, USER, JOBS], self.forge.paths())
        [stop] = self.system.mutations("stop")
        self.assertEqual(("stop", VM), stop[-2:])
        self.assertIn("target absent from consecutive job polls", self.logs.getvalue())
        self.tick(7)
        self.assertTrue((self.vm_dir / "var.img").exists())
        self.assertTrue(self.credential_dir.exists())
        self.assertEqual([], self.forge.paths("DELETE"))
        self.system.set()
        self.tick(7)
        self.assert_scrubbed()
        self.assertIsNone(self.state()["active"])
        self.assertEqual([RUNNERS + "/100"], self.forge.paths("DELETE"))

    def test_cancelled_after_declare_frees_slot_for_waiting_job(self):
        self.forge.jobs = [job(), job(2, "other")]
        self.tick()
        self.system.set(active="active")
        self.forge.runners[100].update(status="idle", version="13.2.1", labels=["nix-eph"])
        self.forge.jobs = [job(2, "other")]
        self.tick(7)
        self.assertEqual([], self.system.mutations("stop"))
        self.tick(D.BUSY_POLL_FAST)
        self.assertEqual(1, len(self.system.mutations("stop")))
        self.assertEqual([], self.forge.paths("DELETE"))
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.assertNotIn(RUNNERS + "/100", self.forge.paths("GET"))
        self.system.set()
        self.tick(7)
        self.assertEqual([RUNNERS + "/100"], self.forge.paths("DELETE"))
        self.assertEqual([RUNNERS, RUNNERS], self.forge.paths("POST"))
        self.assertEqual("other", self.state()["active"]["handle"])

    def test_cancel_during_boot_queues_one_stop_then_resets_the_timeout_failure(self):
        # Live 2026-11-25: cancelled before pickup, the booting guest ignored the ACPI powerdown, the
        # stop was logged on every poll while deactivating, and the unit ended failed/timeout.
        self.forge.jobs = [job()]
        self.tick()
        self.system.set(active="activating", pending="71")
        self.leave_images()
        self.tick(7)
        self.forge.jobs = None
        self.tick(D.BUSY_POLL_FAST)
        self.tick(D.BUSY_POLL_FAST)
        self.assertEqual(1, len(self.system.mutations("stop")))
        for _ in range(3):  # Deactivating for TimeoutStopSec: no second stop, no second log.
            self.tick(D.BUSY_POLL_FAST)
        self.assertEqual(1, len(self.system.mutations("stop")))
        self.assertEqual(1, self.logs.getvalue().count("queued VM stop"))
        self.assertEqual([], self.system.mutations("reset-failed"))

        scrubbed_first = []
        self.system.on_reset = lambda: scrubbed_first.append(
            not (self.vm_dir / "var.img").exists() and not self.credential_dir.exists()
        )
        self.system.set(active="failed", result="timeout")
        self.tick(7)
        self.assertEqual([True], scrubbed_first)
        self.assertEqual(
            [(SYSTEMCTL, "--system", "--no-pager", "reset-failed", VM)], self.system.mutations("reset-failed")
        )
        self.assertIn(f"reset {VM} after its cancellation stop timed out", self.logs.getvalue())
        self.assertNotIn("left failed", self.logs.getvalue())
        self.assert_scrubbed()
        self.assertEqual([RUNNERS + "/100"], self.forge.paths("DELETE"))
        self.assertIsNone(self.state()["active"])
        self.tick(7)
        self.assertEqual(1, len(self.system.mutations("reset-failed")))  # Result is success again.

    def test_stop_is_requeued_only_if_the_slot_is_still_busy_after_the_retry_window(self):
        self.forge.jobs = [job()]
        self.tick()
        self.system.set(active="active")
        self.tick(7)
        self.forge.jobs = None
        self.tick(D.BUSY_POLL_FAST)
        self.tick(D.BUSY_POLL_FAST)
        self.assertEqual(1, len(self.system.mutations("stop")))
        self.system.set(active="active")  # The stop job was lost; the slot is still running.
        elapsed = 0
        while elapsed + D.BUSY_POLL_FAST < D.STOP_RETRY:
            self.tick(D.BUSY_POLL_FAST)
            elapsed += D.BUSY_POLL_FAST
        self.assertEqual(1, len(self.system.mutations("stop")))
        self.tick(D.BUSY_POLL_FAST)
        self.assertEqual(2, len(self.system.mutations("stop")))
        self.assertEqual(2, self.logs.getvalue().count("queued VM stop"))

    def cancel_until_stop(self):
        self.forge.jobs = [job()]
        self.tick()
        self.system.set(active="activating", pending="71")
        self.leave_images()
        self.tick(7)
        self.forge.jobs = None
        self.tick(D.BUSY_POLL_FAST)
        self.tick(D.BUSY_POLL_FAST)
        self.assertEqual(1, len(self.system.mutations("stop")))

    def test_reset_failed_error_is_logged_and_retried_without_blocking_cleanup(self):
        self.cancel_until_stop()
        self.system.set(active="failed", result="timeout")
        self.system.reset_fails = 1
        self.tick(7)
        self.assert_scrubbed()
        self.assertIn("systemctl reset-failed failed or timed out", self.logs.getvalue())
        self.assertEqual([RUNNERS + "/100"], self.forge.paths("DELETE"))
        self.tick(7)
        self.assertEqual(2, len(self.system.mutations("reset-failed")))
        self.assertIn(f"reset {VM} after its cancellation stop timed out", self.logs.getvalue())
        self.tick(7)
        self.assertEqual(2, len(self.system.mutations("reset-failed")))

    def test_failures_other_than_our_stop_timing_out_are_left_failed(self):
        for result, cancelled in (("exit-code", False), ("timeout", False), ("signal", True), ("exit-code", True)):
            with self.subTest(result=result, cancelled=cancelled):
                self.setUp()
                if cancelled:
                    self.cancel_until_stop()
                else:
                    self.forge.jobs = [job()]
                    self.tick()
                    self.forge.jobs = [job(status="running", task_id=71)]
                    self.leave_images()
                self.system.set(active="failed", result=result)
                for _ in range(3):
                    self.tick(7)
                self.assert_scrubbed()
                self.assertEqual([], self.system.mutations("reset-failed"))
                self.assertEqual(1, self.logs.getvalue().count(f"slot ended {result}; left failed for inspection"))
                self.assertEqual([RUNNERS + "/100"], self.forge.paths("DELETE"))

    def test_timeout_after_a_dispatcher_restart_is_left_failed(self):
        self.cancel_until_stop()
        self.restart()  # stop_queued is in memory only: the restarted dispatcher can't vouch for the timeout.
        self.system.set(active="failed", result="timeout")
        self.tick(7)
        self.assertEqual([], self.system.mutations("reset-failed"))
        self.assertIn("slot ended timeout; left failed for inspection", self.logs.getvalue())

    def test_clean_exit_is_not_reset(self):
        self.forge.jobs = [job()]
        self.tick()
        self.system.set(active="active")
        self.tick(7)
        self.system.set()
        self.tick(7)
        self.tick(7)
        self.assertEqual([], self.system.mutations("reset-failed"))
        self.assertEqual([RUNNERS + "/100"], self.forge.paths("DELETE"))

    def test_running_exact_handle_resets_absence_streak(self):
        first = job()
        self.forge.jobs = [first]
        self.tick()
        self.system.set(active="active")
        similar = job(handle=first["handle"] + "0")
        self.forge.jobs = [similar]
        self.tick(7)
        self.forge.jobs = [first | {"status": "running", "task_id": 71}]
        self.tick(D.BUSY_POLL_FAST)
        self.forge.jobs = [similar]
        self.tick(D.BUSY_POLL_FAST)
        self.assertEqual([], self.system.mutations("stop"))
        self.tick(D.BUSY_POLL_FAST)
        self.assertEqual(1, len(self.system.mutations("stop")))

    def test_busy_poll_cadence_uses_queued_start_even_across_restart(self):
        self.forge.jobs = [job()]
        self.tick()
        self.system.set(active="active")
        delay = self.tick(7)
        count = self.forge.paths("GET").count(JOBS)
        self.assertEqual(7, delay)
        delay = self.tick(delay)
        self.assertEqual(7, delay)
        delay = self.tick(delay)
        self.assertEqual(1, delay)
        self.assertEqual(count, self.forge.paths("GET").count(JOBS))
        self.tick(delay)
        self.assertEqual(count + 1, self.forge.paths("GET").count(JOBS))

        self.restart()
        self.tick(280 - self.clock.now)
        count = self.forge.paths("GET").count(JOBS)
        self.tick(14)
        self.assertEqual(count, self.forge.paths("GET").count(JOBS))
        self.tick(1)
        self.assertEqual(count + 1, self.forge.paths("GET").count(JOBS))

        self.restart()
        self.tick(5)
        count = self.forge.paths("GET").count(JOBS)
        self.assertEqual(2, self.tick(58))
        self.assertEqual(count, self.forge.paths("GET").count(JOBS))
        self.tick(2)
        self.assertEqual(count + 1, self.forge.paths("GET").count(JOBS))

    def test_unavailable_or_malformed_jobs_are_not_cancellation_evidence(self):
        self.forge.jobs = [job()]
        self.tick()
        self.system.set(active="active")
        self.forge.jobs = None
        self.tick(7)
        for endpoint, status, body in (
            (JOBS, 503, None),
            (JOBS, 200, b"{"),
            (JOBS, 200, [job(repo_id=None)]),
            (USER, 401, None),
        ):
            with self.subTest(endpoint=endpoint, status=status, body=body):
                self.forge.reply_once("GET", endpoint, status, body)
                self.tick(D.BUSY_POLL_FAST)
                self.tick(D.BUSY_POLL_FAST)
                self.assertEqual([], self.system.mutations("stop"))
        self.system.set()
        self.tick()
        self.assertEqual([RUNNERS + "/100"], self.forge.paths("DELETE"))
        self.assert_scrubbed()

    def test_uncertain_start_and_pending_jobs_block_cleanup_and_second_start(self):
        self.forge.jobs = [job(), job(2, "other")]
        self.system.start_mode = "uncertain"
        self.tick()
        self.assertEqual(1, sum(unit.endswith(".timer") for unit in self.system.watchdogs))
        queued_at = self.state()["active"]["queued_at"]
        self.restart()
        self.tick(7)  # ActiveState=inactive with a queued start is not idle.
        self.system.set(active="activating", pending="71")
        self.tick(7)
        self.system.set(active="active")
        self.tick(7)
        self.assertEqual(queued_at, self.state()["active"]["queued_at"])
        self.assertEqual(1, len(self.system.mutations("start")))
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.assertEqual([], self.forge.paths("DELETE"))
        self.assertTrue(self.credential_dir.exists())

    def test_crash_after_queuing_start_is_adopted_without_another_start(self):
        self.forge.jobs = [job()]
        self.system.start_mode = "crash"
        with self.assertRaises(Crash):
            self.tick()
        self.restart()
        self.tick(7)
        self.assertEqual(1, len(self.system.mutations("start")))
        self.assertEqual([], self.forge.paths("DELETE"))
        self.assertTrue(self.credential_dir.exists())

    def miss_pickup(self):
        """The booted guest powers off without a task while the forge still lists the job as waiting."""
        self.system.set(active="active")
        self.tick(D.POLL)
        self.leave_images()
        self.system.set()
        self.tick(D.POLL)

    def test_lost_pickup_backs_off_durably_up_to_the_cap_and_never_retires(self):
        # HOM-51: Forgejo lists a job held behind a concurrency group as waiting, so the guest
        # finds no task. Back off and keep trying; retiring would strand the job once unblocked.
        waiting = job()
        handle = waiting["handle"]
        self.forge.jobs = [waiting]
        self.tick()
        for attempt in range(1, 8):
            if attempt == 1:
                self.system.set(active="active")
                self.tick(D.POLL)
                self.leave_images()
                self.system.set()
                self.forge.reply_once("GET", JOBS, 503)
                self.tick(D.POLL)
                self.assertTrue(self.claim_file(handle).exists())
                self.assertFalse(self.forge.runners)
                self.restart()  # Resume cleanup using a fresh queue snapshot.
                self.tick(D.POLL)
            else:
                self.miss_pickup()
            self.assert_scrubbed()
            self.assertFalse(self.claim_file(handle).exists())
            self.assertFalse(self.forge.runners)
            self.assertIsNone(self.state()["active"])
            delay = min(D.UNPICKED_MAX_BACKOFF, D.UNPICKED_BACKOFF * 2 ** (attempt - 1))
            self.assertIn(f"VM ended without pickup ({attempt}); job still waiting", self.logs.getvalue())
            self.assertIn(f"retry in {delay}s", self.logs.getvalue())
            self.assertEqual([], self.state()["retired"])
            self.assertEqual({handle: {"count": attempt, "retry_at": self.clock.wall() + delay}}, self.state()["unpicked"])
            self.assertEqual(attempt, len(self.system.mutations("start")))
            self.tick(delay - 1)
            if attempt == 2:
                self.restart()  # The retry time is on disk, so a restart doesn't boot early.
                self.tick()
            self.assertEqual(attempt, len(self.system.mutations("start")))
            self.tick(1)
            self.assertEqual(attempt + 1, len(self.system.mutations("start")))
        self.assertEqual(D.UNPICKED_MAX_BACKOFF, delay)
        self.assertNotIn("retiring", self.logs.getvalue())
        # One distinct line when the backoff first reaches the cap (count 6, after 1+2+4+8+16 min).
        cap = f"job {D.handle_digest(handle)} held 6 boots over at least 31m; retrying every 30m"
        self.assertEqual(1, self.logs.getvalue().count(cap))
        self.assertEqual(1, self.logs.getvalue().count(" boots over at least "))

    def test_missed_pickup_count_escalates_across_slots(self):
        held = job(1, "held")
        self.forge.jobs = [held]
        self.tick()
        self.miss_pickup()  # Slot 1: count 1, retry in one minute.
        with self.second_slot() as (peer, system):
            self.clock.now += D.UNPICKED_BACKOFF
            peer.tick()
            self.assertEqual("held", peer.queues[0].store.data["active"]["handle"])
            system.set(active="active")
            self.clock.now += D.POLL
            peer.tick()
            system.set()
            self.clock.now += D.POLL
            peer.tick()
            data = peer.queues[0].store.data
            self.assertIsNone(data["active"])
            # The peer continues slot 1's count, not its own.
            delay = 2 * D.UNPICKED_BACKOFF
            self.assertEqual({"held": {"count": 2, "retry_at": self.clock.wall() + delay}}, data["unpicked"])
        self.assertIn("VM ended without pickup (2)", self.logs.getvalue())
        # Slot 1's own retry time passed long ago; the peer's later one holds it.
        self.tick(delay - 1)
        self.assertEqual(1, len(self.system.mutations("start")))
        self.tick(1)
        self.assertEqual(2, len(self.system.mutations("start")))
        self.miss_pickup()
        self.assertEqual(3, self.state()["unpicked"]["held"]["count"])
        self.assertIn(f"retry in {4 * D.UNPICKED_BACKOFF}s", self.logs.getvalue())

    def test_retry_time_beyond_the_cap_is_a_clock_step_and_does_not_hold_the_job(self):
        waiting = job()
        handle = waiting["handle"]
        self.forge.jobs = [waiting]
        self.tick()
        self.miss_pickup()
        # Recorded while the clock was a month ahead; NTP has since stepped it back.
        stepped = {handle: {"count": 1, "retry_at": self.clock.wall() + 30 * 24 * 60 * 60}}
        (self.state_dir / "state.json").write_text(json.dumps(self.state() | {"unpicked": stepped}))
        self.restart()
        self.tick()
        self.assertEqual(2, len(self.system.mutations("start")))
        self.assertEqual(handle, self.state()["active"]["handle"])

    def test_held_job_is_deferred_for_every_slot_while_other_jobs_run(self):
        held, other = job(1, "held"), job(2, "other")
        self.forge.jobs = [held]
        self.tick()
        self.miss_pickup()
        self.assertEqual({"held"}, self.state()["unpicked"].keys())
        self.forge.jobs = [held, other]
        with self.second_slot() as (peer, system):
            peer.tick()
            # The peer skips the held job (lower ID) for the next eligible one.
            self.assertEqual("other", peer.queues[0].store.data["active"]["handle"])
            self.assertEqual(1, len(system.mutations("start")))
        self.tick()
        self.assertIsNone(self.state()["active"])
        self.assertEqual(1, len(self.system.mutations("start")))
        self.assertEqual(2, len(self.forge.paths("POST")))
        self.tick(D.UNPICKED_BACKOFF - 1)
        self.assertEqual(1, len(self.system.mutations("start")))
        self.tick(1)
        self.assertEqual("held", self.state()["active"]["handle"])
        self.assertEqual(2, len(self.system.mutations("start")))

    def test_unblocked_job_is_claimed_by_any_slot_and_runs(self):
        held = job(1, "held")
        self.forge.jobs = [held]
        self.tick()
        self.miss_pickup()
        with self.second_slot() as (peer, system):
            self.clock.now += D.UNPICKED_BACKOFF - 1
            peer.tick()
            self.assertIsNone(peer.queues[0].store.data["active"])
            self.assertEqual([], system.mutations("start"))
            # The concurrency group is released: the next boot, on whichever slot, picks it up.
            self.clock.now += 1
            peer.tick()
            self.assertEqual("held", peer.queues[0].store.data["active"]["handle"])
            self.assertEqual(1, len(system.mutations("start")))
        # Back as slot 1 (outside second_slot, D.SLOT is slot 1 again): its backoff has passed, so
        # only the peer's durable claim keeps it from booting the same job.
        polls, posts = self.forge.paths("GET").count(JOBS), len(self.forge.paths("POST"))
        self.tick(D.POLL)
        self.assertEqual(polls + 1, self.forge.paths("GET").count(JOBS))
        self.assertEqual(posts, len(self.forge.paths("POST")))
        self.assertIsNone(self.state()["active"])
        self.assertEqual(1, len(self.system.mutations("start")))
        self.assertNotIn("slotctl observe failed", self.logs.getvalue())
        self.assertEqual({"held"}, self.state()["unpicked"].keys())
        self.forge.jobs = [job(1, "held", status="running", task_id=71)]
        with self.second_slot() as (peer, system):
            system.set(active="active")
            self.clock.now += D.POLL
            peer.tick()
            self.forge.jobs = []
            system.set()
            self.clock.now += D.POLL
            peer.tick()
            self.assertIsNone(peer.queues[0].store.data["active"])
            self.assertEqual([], system.mutations("start"))  # Resumed the picked-up run, no new boot.
        self.assertEqual(1, self.logs.getvalue().count("VM ended without pickup"))
        # Slot 1 keeps its entry while the job is queued and forgets it once the job leaves.
        self.tick(D.POLL)
        self.assertNotIn("unpicked", self.state())
        self.assertEqual(1, len(self.system.mutations("start")))

    def test_missed_pickup_count_from_older_dispatcher_carries_over(self):
        waiting = job()
        handle = waiting["handle"]
        self.forge.jobs = [waiting]
        self.tick()
        self.miss_pickup()
        # The previous release stored only the count and backed off in memory.
        (self.state_dir / "state.json").write_text(json.dumps(self.state() | {"unpicked": {handle: 2}}))
        self.restart()
        self.tick()
        self.assertEqual(2, len(self.system.mutations("start")))
        self.miss_pickup()
        delay = D.UNPICKED_BACKOFF * 4
        self.assertIn(f"VM ended without pickup (3); job still waiting", self.logs.getvalue())
        self.assertEqual({handle: {"count": 3, "retry_at": self.clock.wall() + delay}}, self.state()["unpicked"])

    def test_leftover_support_units_stopped_before_scrub_and_delete(self):
        self.forge.jobs = [job()]
        self.tick()
        self.leave_images()
        self.system.set(pending="72")
        for unit in D.SUPPORT:
            self.system.set(unit, active="active")
        self.restart()
        self.tick(7)
        self.assertEqual([], self.system.mutations("stop"))
        self.system.set()
        self.tick(7)
        required = {
            "microvm-tap-interfaces@ryza-eph-1.service",
            "microvm-virtiofsd@ryza-eph-1.service",
            "microvm-set-booted@ryza-eph-1.service",
        }
        [stop] = self.system.mutations("stop")
        self.assertTrue(required.issubset(stop))
        self.assertEqual([], self.forge.paths("DELETE"))
        self.assertTrue(self.credential_dir.exists())
        for unit in D.SUPPORT:
            self.system.set(unit)
        self.tick(7)
        self.assert_scrubbed()
        self.assertEqual([RUNNERS + "/100"], self.forge.paths("DELETE"))

    def test_recheck_vm_after_support_status_prevents_a_racy_stop_and_scrub(self):
        self.forge.jobs = [job()]
        self.tick()
        self.system.set()
        self.system.set(D.SUPPORT[0], active="active")
        self.system.on_show = lambda unit: self.system.set(pending="73") if unit == D.SUPPORT[-1] else None
        self.tick(7)
        self.assertEqual([], self.system.mutations("stop"))
        self.assertEqual([], self.forge.paths("DELETE"))
        self.assertTrue(self.credential_dir.exists())

    def test_scrubs_exact_files_and_crashed_staging_but_refuses_unexpected_files(self):
        self.leave_images()
        declared = self.vm_dir / "current"
        declared.symlink_to("declaration")
        self.credential_dir.mkdir()
        unexpected = self.credential_dir / "do-not-delete"
        unexpected.touch()
        (self.credential_dir / "runner-token").write_text(TOKEN)
        self.staging.mkdir()
        (self.staging / "runner-token").write_text(TOKEN)
        sibling = self.credential_dir.with_name("other-vm")
        sibling.mkdir()
        self.tick()
        self.assertTrue(declared.is_symlink())
        self.assertTrue(unexpected.is_file())
        self.assertTrue(sibling.is_dir())
        self.assertFalse((self.credential_dir / "runner-token").exists())
        self.assertFalse(self.staging.exists())
        self.assertFalse((self.vm_dir / "var.img").exists())
        self.assertEqual([], self.forge.calls)

    def test_missing_host_pat_does_not_prevent_local_cleanup(self):
        self.forge.jobs = [job()]
        self.tick()
        self.leave_images()
        self.system.set()
        self.pat_file.unlink()
        self.restart()
        self.tick()
        self.assert_scrubbed()
        self.assertEqual("cleanup", self.state()["active"]["phase"])
        self.assertIn("forgejo-pat-ugalabugala credential is unavailable", self.logs.getvalue())
        self.assertEqual([], self.forge.paths("DELETE"))
        self.pat_file.write_text(PAT)
        self.tick(7)
        self.assertIsNone(self.state()["active"])

    def test_malformed_registration_token_keeps_known_runner_for_cleanup(self):
        self.forge.jobs = [job()]
        runner_id = self.forge.add_runner("fake-known-runner")
        self.forge.reply_once("POST", RUNNERS, 201, {"uuid": uuid_for(runner_id), "id": runner_id})
        self.tick()
        self.assertEqual("registered", self.state()["active"]["phase"])
        self.assertEqual([], self.system.mutations())
        self.assert_scrubbed()
        self.tick(7)
        self.assertEqual([RUNNERS + f"/{runner_id}"], self.forge.paths("DELETE"))
        self.assertEqual([RUNNERS], self.forge.paths("POST"))

    def test_crash_after_stage_before_start_intent_scrubs_without_booting(self):
        self.forge.jobs = [job()]
        store = self.queue.store
        durable_save = store.save

        def crash_before_start(**changes):
            if changes.get("active", {}).get("phase") == "start":
                raise Crash
            durable_save(**changes)

        with patch.object(store, "save", side_effect=crash_before_start), self.assertRaises(Crash):
            self.tick()
        self.assertTrue(self.credential_dir.exists())
        self.assertEqual("registered", self.state()["active"]["phase"])
        self.restart()
        self.tick(7)
        self.assert_scrubbed()
        self.assertEqual([], self.system.mutations())
        self.assertEqual([RUNNERS + "/100"], self.forge.paths("DELETE"))

    def test_crash_after_post_discovers_and_deletes_exact_owned_runner(self):
        self.forge.jobs = [job()]
        durable_save = self.queue.store.save

        def crash_after_post(**changes):
            if changes.get("active", {}).get("phase") == "registered":
                raise Crash
            durable_save(**changes)

        with patch.object(self.queue.store, "save", side_effect=crash_after_post), self.assertRaises(Crash):
            self.tick()
        original = self.state()["active"]
        self.assertEqual("intent", original["phase"])
        self.assertEqual(original["name"], self.forge.runners[100]["name"])
        self.restart()
        self.tick()
        self.assertEqual([RUNNERS + "/100"], self.forge.paths("DELETE"))
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.assertEqual([], self.system.mutations())
        self.assertEqual({}, self.state()["ambiguous"])

    def test_late_ambiguous_post_rescans_pages_and_deletes_only_exact_matches(self):
        self.forge.jobs = [job()]
        self.forge.reply_once("POST", RUNNERS, 502, {"secret_echo": TOKEN})
        self.tick()
        original = self.state()["active"]
        self.tick(D.INVENTORY_POLL)
        self.assertEqual({original["handle"]: {"name": original["name"], "runners": None}}, self.state()["ambiguous"])
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.assertEqual([], self.forge.paths("DELETE"))

        sink = FakeForge()
        self.addCleanup(sink.close)
        self.forge.page_size = 2
        self.forge.next_link = sink.url + "/must-not-forward-authorization"
        name = original["name"]
        self.forge.add_runner(name + "-not-exact")
        match1 = self.forge.add_runner(name)
        self.forge.add_runner(name, owner_id=OWNER + 1)
        self.forge.add_runner(name, ephemeral=False)
        self.forge.add_runner(name, repo_id=REPO)
        match2 = self.forge.add_runner(name)
        self.forge.jobs.append(job(2, "different-job"))
        self.tick(D.INVENTORY_POLL)
        self.assertEqual([], sink.calls)
        self.assertIn(LIST.format(2), self.forge.paths("GET"))
        self.assertIn(LIST.format(3), self.forge.paths("GET"))
        self.assertEqual([RUNNERS + f"/{match1}", RUNNERS + f"/{match2}"], self.forge.paths("DELETE"))
        self.assertEqual({}, self.state()["ambiguous"])
        self.assertEqual("different-job", self.state()["active"]["handle"])
        self.assertEqual(5, len(self.forge.runners))  # Four nonmatches plus the new allocation.

    def test_unresolved_empty_inventory_allows_other_handle_not_original(self):
        self.forge.jobs = [job(), job(2, "other")]
        with patch.object(self.queue.api, "register", side_effect=Crash), self.assertRaises(Crash):
            self.tick()
        old_name = self.state()["active"]["name"]
        self.assertEqual([], self.forge.paths("POST"))
        self.restart()
        self.tick(7)
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.assertEqual("other", self.state()["active"]["handle"])
        self.assertEqual(old_name, self.state()["ambiguous"][job()["handle"]]["name"])

    def test_recovered_ids_are_durable_before_delete_and_replayed_on_404(self):
        self.forge.jobs = [job()]
        self.forge.reply_once("POST", RUNNERS, 403)
        self.tick()
        self.forge.reply_once("POST", RUNNERS, 201, b"{broken JSON " + TOKEN.encode())
        self.tick(7)
        entry = self.state()["active"]
        self.assertIn(entry["handle"], self.state()["refusals"])
        runner_id = self.forge.add_runner(entry["name"])
        with patch.object(self.queue.api, "delete", side_effect=Crash), self.assertRaises(Crash):
            self.tick(D.INVENTORY_POLL)
        self.assertEqual(
            [{"id": runner_id, "uuid": uuid_for(runner_id)}], self.state()["ambiguous"][entry["handle"]]["runners"]
        )
        self.assertEqual({}, self.state()["refusals"])
        del self.forge.runners[runner_id]  # DELETE succeeded remotely, but the client never got the reply.
        self.restart()
        self.tick()
        self.assertEqual([RUNNERS + f"/{runner_id}"], self.forge.paths("DELETE"))
        self.assertIn("HTTP 404", self.logs.getvalue())
        self.assertEqual({}, self.state()["ambiguous"])
        self.assertEqual([RUNNERS, RUNNERS], self.forge.paths("POST"))

    def test_delete_errors_back_off_after_local_teardown_and_keep_slot_reserved(self):
        self.forge.jobs = [job(), job(2, "other")]
        self.tick()
        self.leave_images()
        self.system.set()
        endpoint = RUNNERS + "/100"
        for status in (401, 403, 429, 503):
            self.forge.reply_once("DELETE", endpoint, status, {"error": TOKEN})
        for index, (advance, status) in enumerate(((0, 401), (7, 403), (14, 429), (28, 503)), start=1):
            self.tick(advance)
            self.assertEqual([endpoint] * index, self.forge.paths("DELETE"))
            self.assertEqual("cleanup", self.state()["active"]["phase"])
            self.assertEqual([RUNNERS], self.forge.paths("POST"))
            self.assertIn(f"HTTP {status}", self.logs.getvalue())
            self.assert_scrubbed()
            self.tick(0)
            self.assertEqual([endpoint] * index, self.forge.paths("DELETE"))
        del self.forge.runners[100]  # Forgejo may auto-delete after a completed job.
        self.tick(56)
        self.assertEqual([endpoint] * 5, self.forge.paths("DELETE"))
        self.assertEqual([RUNNERS, RUNNERS], self.forge.paths("POST"))
        self.assertEqual("other", self.state()["active"]["handle"])
        self.assertIn("HTTP 404", self.logs.getvalue())

    def test_account_change_blocks_old_id_cleanup_and_new_dispatch(self):
        self.forge.jobs = [job(), job(2, "other")]
        self.tick()
        self.system.set()
        self.forge.identity = {"login": "manjo", "id": OWNER + 1}
        self.tick()
        self.assert_scrubbed()
        self.assertEqual("cleanup", self.state()["active"]["phase"])
        self.assertEqual([], self.forge.paths("DELETE"))
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.assertIn("account ID changed", self.logs.getvalue())
        self.forge.identity = {"login": "wrong-account", "id": OWNER}
        self.tick(7)
        self.assertEqual([], self.forge.paths("DELETE"))
        self.assertIn("not the expected manjo account", self.logs.getvalue())

    def test_timeout_is_ambiguous_and_does_not_repost(self):
        self.forge.jobs = [job()]
        release = threading.Event()
        self.forge.reply_once("POST", RUNNERS, 201, release)
        try:
            with patch.object(D, "REQUEST_TIMEOUT", 0.5):
                self.tick()
        finally:
            release.set()
        self.assertIn("connection failed or timed out", self.logs.getvalue())
        self.assertEqual("intent", self.state()["active"]["phase"])
        self.assertEqual({}, self.state()["refusals"])
        self.tick(7)
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.assertEqual([], self.system.mutations())
        self.assertIn(job()["handle"], self.state()["ambiguous"])

    def test_api_redirect_is_not_followed(self):
        sink = FakeForge()
        self.addCleanup(sink.close)
        self.forge.jobs = [job()]
        self.forge.reply_once("POST", RUNNERS, 307, {"message": PAT}, Location=sink.url + "/outside")
        self.tick()
        self.assertEqual([], sink.calls)
        self.assertIn("HTTP 307", self.logs.getvalue())
        self.assertEqual([], self.system.mutations())
        self.assertIsNone(self.state()["active"])
        self.assertEqual([], self.state()["retired"])
        self.assertEqual({}, self.state()["ambiguous"])
        self.assertEqual(1, self.state()["refusals"][job()["handle"]]["count"])

    def test_scope_recovery_resends_same_handle_after_restart(self):
        queued = job()
        self.forge.jobs = [queued]
        self.forge.reply_once("POST", RUNNERS, 403, {"error": TOKEN})
        self.tick()
        self.assertIn("register runner: HTTP 403", self.logs.getvalue())
        self.assertIsNone(self.state()["active"])
        self.assertEqual({}, self.state()["ambiguous"])
        self.assertEqual([], self.state()["retired"])
        self.assertEqual(1, self.state()["refusals"][queued["handle"]]["count"])
        self.restart()
        self.tick()
        self.assertEqual([RUNNERS, RUNNERS], self.forge.paths("POST"))
        self.assertEqual(queued["handle"], self.state()["active"]["handle"])
        self.assertEqual({}, self.state()["refusals"])
        self.assertEqual(1, self.forge.paths("GET").count(LIST.format(1)))

    def test_rate_limit_and_http_408_retry_with_global_backoff(self):
        queued = job()
        self.forge.jobs = [queued, job(2, "other")]
        self.forge.reply_once("POST", RUNNERS, 429)
        self.forge.reply_once("POST", RUNNERS, 408)
        for count, advance, delay in ((1, 0, 7), (2, 1, 14)):
            self.tick(advance)
            self.assertIsNone(self.state()["active"])
            self.assertEqual({}, self.state()["ambiguous"])
            self.assertEqual([], self.state()["retired"])
            self.assertEqual(count, self.state()["refusals"][queued["handle"]]["count"])
            paths = self.forge.paths()
            self.tick(delay - 1)
            self.assertEqual(paths, self.forge.paths())
        self.tick(1)
        self.assertEqual([RUNNERS] * 3, self.forge.paths("POST"))
        self.assertEqual(queued["handle"], self.state()["active"]["handle"])
        self.assertEqual({}, self.state()["refusals"])
        self.assertEqual(1, self.forge.paths("GET").count(LIST.format(1)))

    def test_refusal_budget_requires_three_refusals_even_after_an_hour(self):
        handle = job()["handle"]
        self.forge.jobs = [job()]
        for _ in range(3):
            self.forge.reply_once("POST", RUNNERS, 403)
        self.tick()
        self.restart()
        self.tick(3600)
        self.assertEqual([], self.state()["retired"])
        self.assertEqual(2, self.state()["refusals"][handle]["count"])
        self.restart()
        self.tick(7)
        self.assertEqual([handle], self.state()["retired"])
        self.assertEqual({}, self.state()["refusals"])

    def test_three_early_refusals_do_not_retire_handle_until_full_hour(self):
        handle = job()["handle"]
        self.forge.jobs = [job()]
        for _ in range(4):
            self.forge.reply_once("POST", RUNNERS, 429)
        self.tick()
        first_at = self.clock.wall()
        self.tick(7)
        self.restart()
        self.tick(3592)
        self.assertEqual([], self.state()["retired"])
        self.assertEqual({"count": 3, "first_at": first_at}, self.state()["refusals"][handle])
        self.restart()
        self.tick(1)
        self.assertEqual([handle], self.state()["retired"])
        self.assertIsNone(self.state()["active"])
        self.assertEqual({}, self.state()["refusals"])
        self.restart()
        self.tick()
        self.assertEqual([RUNNERS] * 4, self.forge.paths("POST"))
        self.assertEqual(1, self.forge.paths("GET").count(LIST.format(1)))

    def test_refusal_budget_is_per_handle_and_cleared_only_by_valid_absence(self):
        first, second = job(), job(2, "other")
        self.forge.jobs = [first, second]
        self.forge.reply_once("POST", RUNNERS, 403)
        self.tick()
        self.forge.jobs = [first | {"status": "running", "task_id": 71}, second]
        self.forge.reply_once("POST", RUNNERS, 429)
        self.tick(7)
        budget = self.state()["refusals"]
        self.assertEqual({first["handle"], second["handle"]}, budget.keys())
        self.assertEqual([1, 1], [item["count"] for item in budget.values()])

        self.pause.touch()
        self.forge.jobs = [second]
        self.forge.reply_once("GET", JOBS, 200, {"invalid": True})
        self.tick(14)
        self.assertEqual(budget, self.state()["refusals"])
        self.tick(28)
        self.assertEqual({second["handle"]: budget[second["handle"]]}, self.state()["refusals"])
        self.assertEqual([RUNNERS, RUNNERS], self.forge.paths("POST"))

        self.restart()
        self.pause.unlink()
        self.forge.jobs = [first, second]
        self.forge.reply_once("POST", RUNNERS, 403)
        self.tick(3600)
        self.assertEqual({"count": 1, "first_at": self.clock.wall()}, self.state()["refusals"][first["handle"]])
        self.assertEqual(budget[second["handle"]], self.state()["refusals"][second["handle"]])
        self.assertEqual([], self.state()["retired"])

    def test_inventory_is_throttled_and_never_runs_while_busy(self):
        original = job()
        self.forge.jobs = [original, job(2, "other")]
        self.forge.reply_once("POST", RUNNERS, 502)
        self.tick()
        self.tick(7)
        self.assertEqual("other", self.state()["active"]["handle"])
        intent = self.state()["ambiguous"][original["handle"]]
        later = self.forge.add_runner(intent["name"])
        self.system.set(active="active")
        self.tick(D.INVENTORY_POLL)
        self.tick(D.BUSY_POLL)
        self.assertEqual(1, self.forge.paths("GET").count(LIST.format(1)))
        self.assertEqual([], self.forge.paths("DELETE"))
        self.pause.touch()
        self.system.set()
        self.tick(7)
        self.assertEqual([RUNNERS + "/100", RUNNERS + f"/{later}"], self.forge.paths("DELETE"))
        self.assertEqual(2, self.forge.paths("GET").count(LIST.format(1)))
        self.assertEqual({}, self.state()["ambiguous"])
        self.assertIsNone(self.state()["active"])
        self.assert_scrubbed()

    def test_absent_handle_expiry_is_durable_and_reappearance_resets_it(self):
        handle = job()["handle"]
        self.forge.jobs = [job()]
        self.forge.reply_once("POST", RUNNERS, 502)
        self.tick()
        self.forge.jobs = None
        self.tick(D.INVENTORY_POLL)
        started = self.state()["ambiguous"][handle]["absent_since"]
        self.assertEqual(self.clock.wall(), started)
        self.restart()
        self.tick(D.INTENT_EXPIRY // 2)
        self.assertEqual(started, self.state()["ambiguous"][handle]["absent_since"])
        self.forge.jobs = [job()]
        self.tick(D.POLL)
        self.assertNotIn("absent_since", self.state()["ambiguous"][handle])
        self.forge.jobs = None
        self.tick(D.POLL)
        self.assertNotIn("absent_since", self.state()["ambiguous"][handle])
        self.tick(D.INVENTORY_POLL - 2 * D.POLL)
        self.assertEqual(self.clock.wall(), self.state()["ambiguous"][handle]["absent_since"])
        self.restart()
        self.tick(D.INTENT_EXPIRY - 1)
        self.assertIn(handle, self.state()["ambiguous"])
        self.restart()
        self.tick(1)
        self.assertEqual({}, self.state()["ambiguous"])
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.assertIn("expired registration intent", self.logs.getvalue())

    def test_expiry_requires_complete_successful_inventories_and_jobs(self):
        handle = job()["handle"]
        self.forge.jobs = [job()]
        self.forge.reply_once("POST", RUNNERS, 502)
        self.tick()
        self.forge.jobs = None
        self.forge.reply_once("GET", LIST.format(1), 502)
        self.tick(D.INVENTORY_POLL)
        self.assertNotIn("absent_since", self.state()["ambiguous"][handle])
        for _ in range(5):
            self.tick(D.POLL)
        self.assertEqual(2, self.forge.paths("GET").count(LIST.format(1)))
        self.assertEqual(0, self.logs.getvalue().count("unresolved registration(s)"))
        self.tick(D.INVENTORY_POLL - 5 * D.POLL)
        self.assertEqual(self.clock.wall(), self.state()["ambiguous"][handle]["absent_since"])
        self.forge.reply_once(
            "GET", LIST.format(1), 200, [], **{"X-Total-Count": "1", "Link": '<ignored>; rel="next"'}
        )
        self.tick(D.INTENT_EXPIRY)
        self.assertIn(handle, self.state()["ambiguous"])
        self.forge.reply_once("GET", JOBS, 503)
        self.tick(D.INVENTORY_POLL)
        self.assertIn(handle, self.state()["ambiguous"])
        self.tick(D.POLL)
        self.assertIn(handle, self.state()["ambiguous"])
        self.tick(D.INVENTORY_POLL - D.POLL)
        self.assertEqual({}, self.state()["ambiguous"])

    def test_pause_persists_across_restart_and_does_not_block_known_cleanup(self):
        self.forge.jobs = [job(), job(2, "other")]
        self.pause.touch()
        self.tick()
        self.tick(7)
        identity_message = "Forgejo PAT identity verified as manjo"
        self.assertEqual(1, self.logs.getvalue().count(identity_message))
        self.assertEqual([], self.forge.paths("POST"))
        self.pause.unlink()
        self.tick(7)
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.leave_images()
        self.pause.touch()
        self.system.set(active="active")
        self.forge.jobs = [job(status="running", task_id=71), job(2, "other")]
        self.tick(7)
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.system.set()
        self.restart()
        self.tick(7)
        self.assertEqual(2, self.logs.getvalue().count(identity_message))
        self.assertEqual([RUNNERS + "/100"], self.forge.paths("DELETE"))
        self.assertEqual([RUNNERS], self.forge.paths("POST"))
        self.assertIsNone(self.state()["active"])
        self.assert_scrubbed()
        self.pause.unlink()
        self.tick(7)
        self.assertEqual([RUNNERS, RUNNERS], self.forge.paths("POST"))
        self.assertEqual("other", self.state()["active"]["handle"])

    def test_unknown_systemd_states_and_unowned_vm_fail_closed(self):
        self.forge.jobs = [job()]
        self.leave_images()
        for attributes in ({"loaded": "not-found"}, {"pending": "unknown"}, {"active": "maintenance"}, {"active": "active"}):
            with self.subTest(attributes=attributes):
                self.system.set(**attributes)
                self.tick(7)
                self.assertEqual([], self.forge.calls)
                self.assertEqual([], self.system.mutations())
                self.assertTrue((self.vm_dir / "var.img").exists())

    def test_lost_state_with_named_runner_and_invalid_state_fail_closed(self):
        runner_id = self.forge.add_runner("eph-0123456789ab-ryza-0123456789abcdef0123456789abcdef")
        self.forge.jobs = [job()]
        self.tick()
        self.assertIn(runner_id, self.forge.runners)
        self.assertIn("state.json absent", self.logs.getvalue())
        self.assertEqual([], self.forge.paths("POST"))
        self.assertEqual([], self.forge.paths("DELETE"))
        (self.state_dir / "state.json").write_text('{"version":999}')
        with self.assertRaises(D.StateError):
            self.restart()

    def test_invalid_current_state_fields_fail_closed(self):
        self.forge.jobs = [job()]
        self.tick()
        data = self.state()
        for invalid in (
            data | {"active": data["active"] | {"assigned": True}},
            data | {"active": data["active"] | {"queued_at": None}},
            data | {"refusals": {job()["handle"]: {"count": True, "first_at": self.clock.wall()}}},
            data | {"refusals": {job()["handle"]: {"count": 1, "first_at": float("nan")}}},
            data | {"trust_ids": []},
            data | {"trust_ids": {"Manjo": OWNER}},
            data | {"trust_ids": {"manjo": 0}},
            data | {"trust_ids": {"bad/login": OWNER}},
            data | {"trust_ids": {"manjo": True}},
            data | {"unpicked": {job()["handle"]: True}},
            data | {"unpicked": {job()["handle"]: {"count": 1}}},
            data | {"unpicked": {job()["handle"]: {"count": 0, "retry_at": self.clock.wall()}}},
            data | {"unpicked": {job()["handle"]: {"count": 1, "retry_at": False}}},
            data | {"unpicked": {job()["handle"]: {"count": 1, "retry_at": -1}}},
        ):
            with self.subTest(invalid=invalid):
                (self.state_dir / "state.json").write_text(json.dumps(invalid))
                with self.assertRaises(D.StateError):
                    self.restart()
        # Pinned trust users ride along with the rest of the state, readable by every peer slot.
        (self.state_dir / "state.json").write_text(json.dumps(data | {"trust_ids": {"manjo": OWNER, "hermes": HERMES}}))
        self.restart()


class TrustedJobTests(unittest.TestCase):
    """HOM-31: every slot boots untrusted; CI upload credentials only follow an exact, trusted run."""

    def setUp(self):
        self.surfaces = []
        self.build()

    def build(self, trusted=True, *, pool=None, egress=False, **forge_options):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.state_dir, self.vm_dir = root / "state", root / "vm"
        self.credential_dir = root / "credentials" / "ryza-eph-1"
        self.trust_dir = root / "credentials" / "ryza-eph-1-trust"
        self.sources = root / "sources"
        for directory in (self.state_dir, self.vm_dir, self.credential_dir.parent, self.sources):
            directory.mkdir(mode=0o700)
        (self.sources / "trusted-ci-signing-key").write_bytes(SIGNING_KEY)
        (self.sources / "trusted-ncps-netrc").write_bytes(NETRC)
        self.pat_file = root / "forgejo-pat"
        self.pat_file.write_text(PAT)
        self.pause = root / "pause"
        self.pool = D.Pool("ugalabugala", **PILOT_POOL) if pool is None else pool
        self.forge = FakeForge(**forge_options)
        self.addCleanup(self.forge.close)
        self.forge.tasks = [task(70, 6), task()]
        self.forge.runs = [run(6, commit_sha="old"), run()]
        self.system = FakeSystemctl()
        self.config = write_slotctl_config(
            root / "slotctl.json", "ryza-eph-1", self.vm_dir, self.credential_dir, self.trust_dir, deliver=trusted,
            trusted_egress=egress,
        )
        self.slotctls = []
        self.clock = FakeClock()
        self.logs = io.StringIO()
        self.enterContext(contextlib.redirect_stderr(self.logs))
        self.surfaces.append((self.logs, self.system, self.state_dir, self.slotctls))
        self.trusted = trusted
        self.egress = egress
        self.vm_deadline = STD_DEADLINE
        self.restart()

    def tearDown(self):
        for logs, system, state_dir, slotctls in self.surfaces:
            surface = logs.getvalue() + repr(system.calls) + repr([slotctl.calls for slotctl in slotctls])
            for state_file in state_dir.glob("state.json*"):
                surface += state_file.read_text()
            for secret in (PAT, TOKEN, SIGNING_SECRET, NETRC_PASSWORD, SCCACHE_SECRET):
                self.assertNotIn(secret, surface)

    def restart(self):
        slot, slotctl = command_slot(self.config, self.system.run)
        self.slotctls.append(slotctl)
        queue = make_queue(
            self.pool, self.forge, slot, {D.SLOT: self.state_dir}, self.state_dir.parent, self.clock, self.pat_file,
            trust=D.Trust(self.sources) if self.trusted else None, vm_deadline=self.vm_deadline,
            trusted_egress=self.egress,
        )
        self.dispatcher = D.Dispatcher([queue], self.clock.monotonic, pause=self.pause)

    def tick(self, advance=0):
        self.clock.now += advance
        return self.dispatcher.tick()

    def boot(self):
        """Dispatch job 1 and let the VM come up with the job still unassigned."""
        self.forge.jobs = [job()]
        self.tick()
        self.system.set(active="active")

    def pick_up(self, task_id=71, advance=D.POLL):
        self.forge.jobs = [job(status="running", task_id=task_id)]
        return self.tick(advance)

    def delivered(self):
        return {path.name: path.read_bytes() for path in self.trust_dir.iterdir()} if self.trust_dir.exists() else None

    def polls(self):
        return self.forge.paths("GET").count(JOBS)

    def assert_settled_cadence(self):
        self.tick(D.POLL)  # The poll scheduled while resolving; it picks the normal busy interval.
        polls = self.polls()
        self.tick(D.POLL)
        self.assertEqual(polls, self.polls())

    def lookups(self):
        return [path for path in self.forge.paths("GET") if path.startswith("/api/v1/repos/")]

    def test_boots_untrusted_and_delivers_after_exact_trusted_pickup(self):
        self.boot()
        self.assertEqual({}, self.delivered())
        self.assertEqual(0o700, stat.S_IMODE(self.trust_dir.stat().st_mode))
        self.assertEqual(GUEST_CREDENTIALS, {p.name for p in self.credential_dir.iterdir()})
        polls = self.polls()
        self.tick(D.POLL)  # Not picked up yet: fast polls but no repository lookups.
        self.assertEqual(polls + 1, self.polls())
        self.assertEqual([], self.lookups())
        polls = self.forge.paths("GET").count(JOBS)
        self.pick_up()
        self.assertEqual({"ncps-netrc": NETRC, "ci-signing-key": SIGNING_KEY}, self.delivered())
        for path in self.trust_dir.iterdir():
            info = path.stat()
            self.assertEqual((0o400, os.getuid()), (stat.S_IMODE(info.st_mode), info.st_uid))
        self.assertEqual(
            [REPOSITORY, TASKS.format(1), RUN.format(7), KEYS.format(1), COLLABORATORS.format(1), PROTECTIONS, RUN.format(7)], self.lookups()
        )
        self.assertEqual(polls + 2, self.forge.paths("GET").count(JOBS))  # The poll plus the pre-delivery recheck.
        self.assertIn("trusted: run #7 (push); delivered CI upload credentials", self.logs.getvalue())
        self.assert_settled_cadence()
        self.assertEqual(7, len(self.lookups()))
        self.assertEqual([], self.system.mutations("stop"))
        self.system.set()
        self.tick(D.POLL)
        self.assertFalse(self.trust_dir.exists())
        self.assertFalse(self.credential_dir.exists())

    def test_a_job_taken_by_another_runner_gets_no_delivery_or_egress(self):
        """A label shared with another runner (`nix` with the node host runners until PR 14): the claimed job can run elsewhere (PR 12 review L1)."""
        self.build(egress=True)
        self.boot()
        self.forge.runner_status = "idle"
        self.pick_up()  # Running, but this slot's runner only polls FetchTask.
        message = "target running; this slot's pickup unconfirmed (runner 100 idle); nothing delivered"
        self.assertEqual({}, self.delivered())
        self.assertEqual([], self.lookups())
        self.assertNotIn("deliver", self.verbs())
        self.assertNotIn("egress", self.verbs())
        self.assertEqual([], self.system.egress_calls("start"))
        self.assertIn(message, self.logs.getvalue())
        self.assertNotIn("trusted: run", self.logs.getvalue())
        for status in ("offline", "idle"):
            self.forge.runner_status = status
            self.tick(D.POLL)
        self.assertEqual(1, self.logs.getvalue().count("pickup unconfirmed"))  # Logged once per run.
        self.assertEqual({}, self.delivered())
        # Gone (deleted once its task ended) is not a pickup either.
        runner = self.forge.runners.pop(100)
        self.tick(D.POLL)
        self.assertEqual({}, self.delivered())
        self.forge.runners[100] = runner
        # The runner then reports its task: deliver, then open egress.
        self.forge.runner_status = "active"
        self.tick(D.POLL)
        self.assertEqual({"ncps-netrc": NETRC, "ci-signing-key": SIGNING_KEY}, self.delivered())
        self.assertEqual(["deliver", "egress"], [verb for verb in self.verbs() if verb in ("deliver", "egress")])
        self.assertIn("trusted: run #7 (push); delivered CI upload credentials", self.logs.getvalue())
        # Confirmed once is enough: a later idle report does not withdraw.
        self.forge.runner_status = "idle"
        self.tick(D.BUSY_POLL)
        self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))

    def test_a_confirmed_pickup_is_not_rechecked_before_a_deferred_delivery(self):
        self.boot()
        self.trust_dir.chmod(0o755)
        self.pick_up()
        self.assertIn("delivery pending: trust directory has unexpected ownership or mode", self.logs.getvalue())
        self.forge.runner_status = "idle"  # Between two UpdateLog calls; the pickup was already seen.
        self.trust_dir.chmod(0o700)
        self.tick(D.POLL)
        self.assertEqual({"ncps-netrc": NETRC, "ci-signing-key": SIGNING_KEY}, self.delivered())
        self.assertEqual(1, sum(path == RUNNERS + "/100" for path in self.forge.paths("GET")))

    def test_an_unconfirmed_pickup_gives_up_untrusted_at_the_trust_deadline(self):
        self.boot()
        self.forge.runner_status = "idle"
        self.pick_up()
        self.tick(D.TRUST_DEADLINE)
        self.assertIn("untrusted: trust lookup gave up after 10 min (trust lookup deadline reached)", self.logs.getvalue())
        self.forge.runner_status = "active"
        self.tick(D.POLL)
        self.assertEqual({}, self.delivered())
        self.assertEqual([], self.lookups())

    def test_a_mismatched_runner_status_row_is_not_a_pickup(self):
        self.boot()
        self.forge.runners[100]["uuid"] = uuid_for(999)
        self.pick_up()
        self.assertEqual({}, self.delivered())
        self.assertIn("trust lookup pending: Forgejo runner status: invalid or mismatched runner", self.logs.getvalue())

    def test_sccache_delivery_is_late_trusted_and_pool_opt_in(self):
        for opted_in, fork in ((True, False), (True, True), (False, False)):
            with self.subTest(opted_in=opted_in, fork=fork):
                self.build(pool=D.Pool("ugalabugala", sccache=opted_in, **PILOT_POOL), egress=True)
                (self.sources / "sccache-credentials").write_bytes(SCCACHE_CREDENTIALS)
                self.forge.runs[-1]["is_fork_pull_request"] = fork
                self.boot()
                self.assertEqual({}, self.delivered())
                self.assertEqual(GUEST_CREDENTIALS, {p.name for p in self.credential_dir.iterdir()})
                self.pick_up()
                expected = {} if fork else {"ncps-netrc": NETRC, "ci-signing-key": SIGNING_KEY}
                if opted_in and not fork:
                    expected["sccache-credentials"] = SCCACHE_CREDENTIALS
                self.assertEqual(expected, self.delivered())
                self.assertEqual(not fork, bool(self.system.egress_calls("start")))
                self.system.set()
                self.tick(D.POLL)
                self.assertFalse(self.trust_dir.exists())

    def test_bad_trust_source_is_named_and_blocks_sccache_delivery(self):
        for source in ("trusted-ncps-netrc", "trusted-ci-signing-key", "sccache-credentials"):
            with self.subTest(source=source):
                self.build(pool=D.Pool("ugalabugala", sccache=True, **PILOT_POOL), egress=True)
                (self.sources / "sccache-credentials").write_bytes(SCCACHE_CREDENTIALS)
                (self.sources / source).write_bytes(b"invalid credential")
                self.boot()
                self.pick_up()
                self.assertEqual({}, self.delivered())
                self.assertEqual([], self.system.egress_calls("start"))
                self.assertIn(f"untrusted: {source} credential missing or malformed; withheld", self.logs.getvalue())

    def test_org_trust_allowlist_and_schedule_identity(self):
        repository = {"id": REPO, "name": "inanna", "default_branch": "master", "owner": {"id": ORG_ID, "login": ORG}}
        for repo_id, overrides, expected in (
            (REPO + 1, {}, "repository not in the trust allowlist"),
            (REPO, {"repository": repository | {"owner": {"id": ORG_ID, "login": "other-org"}}}, "repository mismatch"),
            (REPO, {"trigger_user": {"id": HERMES, "login": "hermes"}}, "push user not in the trust allowlist"),
            (REPO, {"event": "workflow_dispatch", "trigger_event": "workflow_dispatch"}, None),
            (REPO, {"event": "", "trigger_event": "workflow_dispatch"}, None),
            (REPO, {"trigger_event": "schedule", "ScheduleID": 1}, "schedule not triggered by forgejo-actions"),
            (REPO, {"trigger_event": "schedule", "ScheduleID": 1, "trigger_user": {"id": -2}}, "schedule trust not enabled for this repository"),
            (REPO, {"trigger_event": "schedule", "ScheduleID": 1, "trigger_user": {"id": -2}, "schedules": True}, None),
            (REPO, {}, None),
        ):
            with self.subTest(repo_id=repo_id, overrides=overrides):
                overrides = dict(overrides)
                schedules = overrides.pop("schedules", False)
                trust = {"repos": {str(REPO): {"owner": ORG, "name": "inanna", "schedules": schedules}}, "users": ["manjo"]}
                self.build(pool=D.Pool("monolith-softworks", **(ORG_POOL | {"trust": trust})), scope=ORG, repo_name="inanna")
                self.forge.runs = [run(**({"repository": repository} | overrides))]
                waiting = job(repo_id=repo_id, owner_id=ORG_ID)
                self.forge.jobs = [waiting]
                self.tick()
                self.assertEqual({}, self.delivered())
                self.system.set(active="active")
                self.forge.jobs = [waiting | {"status": "running", "task_id": 71}]
                self.tick(D.POLL)
                if expected is None:
                    self.assertEqual({"ncps-netrc": NETRC, "ci-signing-key": SIGNING_KEY}, self.delivered())
                else:
                    self.assertIn(expected, self.logs.getvalue())
                    self.assertEqual({}, self.delivered())
                if repo_id != REPO:
                    self.assertEqual([], self.lookups())
                else:
                    root = f"/api/v1/repos/{ORG}/inanna"
                    self.assertEqual(root, self.lookups()[0])
                    self.assertTrue(all(path.startswith(root) for path in self.lookups()))

    def test_trusted_schedules_and_manual_dispatches(self):
        for fields in (
            {"trigger_event": "schedule", "ScheduleID": 3, "trigger_user": {"id": D.ACTIONS_USER}},
            {"event": "schedule", "trigger_event": "schedule", "ScheduleID": 3, "trigger_user": {"id": -2}},
            {"event": "workflow_dispatch", "trigger_event": "workflow_dispatch", "prettyref": "master"},
            # The shape Forgejo v15.0.12's API really returns for a dispatch: Event() has no workflow_dispatch case.
            {"event": "", "trigger_event": "workflow_dispatch", "prettyref": "master"},
        ):
            with self.subTest(fields=fields):
                self.build(pool=D.Pool("ugalabugala", **SCHEDULE_POOL))
                self.forge.runs = [run(**fields)]
                self.boot()
                self.pick_up()
                self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))

    def test_untrusted_runs_get_nothing_and_keep_running(self):
        fork = {"is_fork_pull_request": True, "event": "pull_request", "trigger_event": "pull_request"}
        for reason, fields in (
            ("fork or AGit pull request", fork | {"trigger_user": {"id": HERMES}}),
            ("fork or AGit pull request", fork | {"trigger_user": {"id": OWNER}}),  # AGit by manjo is still a fork.
            ("fork or AGit pull request", fork | {"trigger_user": {"id": HERMES}, "approved_by": OWNER}),
            ("awaiting approval", {"need_approval": True}),
            ("push user not in the trust allowlist", {"trigger_user": {"id": HERMES, "login": "hermes"}}),
            ("event is not push", {"event": "pull_request", "trigger_event": "pull_request"}),
            ("event is not push", {"event": "pull_request", "trigger_event": "pull_request_target"}),
            ("event is not push", {"event": "issue_comment", "trigger_event": "issue_comment"}),
            *(
                ("dispatch not on the default branch", {"event": "workflow_dispatch", "trigger_event": "workflow_dispatch", "prettyref": ref})
                for ref in ("pull/5/head", "#12", "0123456789abcdef0123456789abcdef01234567", "v1.0", "feature", "Master")
            ),
            ("push not on the default branch", {"prettyref": "feature"}),
            ("push not on the default branch", {"prettyref": "v1.0"}),
            ("schedule not on the default branch", {"trigger_event": "schedule", "ScheduleID": 4, "trigger_user": {"id": -2}, "prettyref": "old"}),
            ("invalid run metadata", {"repository": {"id": REPO, "default_branch": "", "owner": {"id": OWNER, "login": "manjo"}}}),
            ("invalid run metadata", {"repository": {"id": REPO, "default_branch": None, "owner": {"id": OWNER, "login": "manjo"}}}),
            ("invalid run metadata", {"prettyref": ""}),
            ("dispatch user not in the trust allowlist", {"event": "workflow_dispatch", "trigger_event": "workflow_dispatch", "trigger_user": {"id": HERMES, "login": "hermes"}}),
            ("dispatch user not in the trust allowlist", {"event": "", "trigger_event": "workflow_dispatch", "trigger_user": {"id": HERMES, "login": "hermes"}}),
            ("dispatch not on the default branch", {"event": "", "trigger_event": "workflow_dispatch", "prettyref": "feature"}),
            # An empty event is accepted only with a workflow_dispatch trigger_event.
            ("event is not push", {"event": "", "trigger_event": "push"}),
            ("event is not push", {"event": "", "trigger_event": "pull_request"}),
            ("event is not push", {"event": "", "trigger_event": ""}),
            ("push run carries a schedule", {"ScheduleID": 4}),
            ("schedule run without a schedule", {"trigger_event": "schedule", "trigger_user": {"id": -2}}),
            ("schedule not triggered by forgejo-actions", {"trigger_event": "schedule", "ScheduleID": 4}),
            ("repository mismatch", {"repository": {"id": REPO + 1, "default_branch": "master", "owner": {"id": OWNER, "login": "manjo"}}}),
            ("repository mismatch", {"repository": {"id": REPO, "default_branch": "master", "owner": {"id": OWNER, "login": "hermes"}}}),
            ("invalid run metadata", {"is_fork_pull_request": None}),
            ("invalid run metadata", {"ScheduleID": "0"}),
            ("invalid run metadata", {"trigger_user": None}),
            ("task and run disagree", {"commit_sha": "other"}),
            ("task and run disagree", {"workflow_id": "other.yml"}),
        ):
            with self.subTest(reason=reason, fields=fields):
                self.build()
                self.forge.runs = [run(**fields)]
                self.boot()
                self.pick_up()
                self.assertEqual({}, self.delivered())
                self.assertIn(f"untrusted: run #7 ({reason}", self.logs.getvalue())
                lookups = len(self.lookups())
                self.tick(D.BUSY_POLL_FAST)
                self.assertEqual(lookups, len(self.lookups()))
                self.assertEqual([], self.system.mutations("stop"))

    def test_missing_fields_are_untrusted(self):
        for missing in ("ScheduleID", "event", "trigger_event", "need_approval", "prettyref", "repository"):
            with self.subTest(missing=missing):
                self.build()
                entry = run()
                del entry[missing]
                self.forge.runs = [entry]
                self.boot()
                self.pick_up()
                self.assertEqual({}, self.delivered())
                self.assertIn("untrusted: run #7 (invalid run metadata)", self.logs.getvalue())

    def test_lookup_failures_withhold_then_give_up_at_deadline(self):
        for endpoint, status, body in (
            (REPOSITORY, 403, {"message": PAT}),
            (TASKS.format(1), 500, None),
            (TASKS.format(1), 200, {"total_count": 0, "workflow_runs": []}),
            (TASKS.format(1), 200, b"{" + TOKEN.encode()),
            (TASKS.format(1), 200, {"total_count": 1, "workflow_runs": [task(run_number="7")]}),
            (RUN.format(7), 200, {"total_count": 2, "workflow_runs": [run(), run()]}),
            (RUN.format(7), 200, {"total_count": 1, "workflow_runs": [run(8)]}),
            (RUN.format(7), 404, None),
            (KEYS.format(1), 403, None),
            (KEYS.format(1), 200, [{"id": 3, "read_only": True}]),  # No X-Total-Count.
            (KEYS.format(1), 200, {"keys": []}),
        ):
            with self.subTest(endpoint=endpoint, status=status):
                self.build()
                for _ in range(200):
                    self.forge.reply_once("GET", endpoint, status, body)
                self.boot()
                self.pick_up()
                self.assertEqual({}, self.delivered())
                self.assertIn("trust lookup pending", self.logs.getvalue())
                if status == 403:
                    self.assertIn("read:repository", self.logs.getvalue())
                polls = self.polls()
                self.tick(D.POLL)  # Pending: keep polling fast.
                self.assertEqual(polls + 1, self.polls())
                self.tick(D.TRUST_DEADLINE - 2 * D.POLL)
                self.assertNotIn("gave up", self.logs.getvalue())
                self.tick(D.POLL)
                self.assertIn("untrusted: trust lookup gave up after 10 min", self.logs.getvalue())
                self.assert_settled_cadence()
                self.assertEqual({}, self.delivered())
                lookups = len(self.lookups())
                self.forge.faults.clear()
                self.tick(D.BUSY_POLL)
                self.assertEqual(lookups, len(self.lookups()))
                self.assertEqual([], self.system.mutations("stop"))

    def test_recovers_from_a_transient_lookup_error_before_the_deadline(self):
        self.boot()
        self.forge.reply_once("GET", TASKS.format(1), 503)
        self.pick_up()
        self.assertEqual({}, self.delivered())
        self.tick(D.POLL)
        self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))

    def test_task_lookup_pages_and_stops_at_older_tasks(self):
        self.forge.tasks = [task(1000 + n, 900 + n) for n in range(60)] + [task()]
        self.forge.runs = [run()]
        self.boot()
        self.pick_up()
        self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))
        self.assertIn(TASKS.format(2), self.lookups())
        self.build()
        self.forge.tasks = [task(10)]
        self.boot()
        self.pick_up()
        self.assertEqual([REPOSITORY, TASKS.format(1)], self.lookups())
        self.assertIn("job's task is not listed", self.logs.getvalue())

    def test_recheck_catches_a_changed_job_or_run_before_delivery(self):
        self.boot()
        self.forge.reply_once("GET", JOBS, 200, [job(status="running", task_id=71)])
        self.forge.reply_once("GET", JOBS, 200, [job(status="running", task_id=72)])
        self.pick_up()
        self.assertEqual({}, self.delivered())
        self.assertIn("job changed before delivery", self.logs.getvalue())

        self.build()
        self.boot()
        self.forge.reply_once("GET", RUN.format(7), 200, {"total_count": 1, "workflow_runs": [run()]})
        self.forge.reply_once(
            "GET", RUN.format(7), 200, {"total_count": 1, "workflow_runs": [run(is_fork_pull_request=True)]}
        )
        self.pick_up()
        self.assertEqual({}, self.delivered())
        self.assertIn("untrusted: run #7 (fork or AGit pull request)", self.logs.getvalue())

        self.build()
        self.boot()
        self.forge.reply_once("GET", RUN.format(7), 200, {"total_count": 1, "workflow_runs": [run()]})
        self.forge.reply_once("GET", RUN.format(7), 200, {"total_count": 1, "workflow_runs": [run(id=999)]})
        self.pick_up()
        self.assertEqual({}, self.delivered())
        self.assertIn("run changed before delivery", self.logs.getvalue())

    def test_job_finishing_before_pickup_is_seen_delivers_nothing(self):
        self.boot()
        self.forge.jobs = [job()]
        self.tick(D.POLL)
        self.system.set()
        self.tick(D.POLL)
        self.assertFalse(self.trust_dir.exists())
        self.assertEqual([], self.lookups())

    def test_bad_credential_sources_withhold(self):
        for name, value in (
            ("trusted-ci-signing-key", b""),
            ("trusted-ci-signing-key", b"no-colon-here"),
            ("trusted-ncps-netrc", b"machine evil.example\nlogin x\npassword y\n"),
            ("trusted-ncps-netrc", None),
        ):
            with self.subTest(name=name, value=value):
                self.build()
                if value is None:
                    (self.sources / name).unlink()
                else:
                    (self.sources / name).write_bytes(value)
                self.boot()
                self.pick_up()
                self.assertEqual({}, self.delivered())
                self.assertIn("credential missing or malformed; withheld", self.logs.getvalue())

    def test_restart_after_65_minutes_withdraws_and_revalidates_the_same_run(self):
        self.boot()
        self.pick_up()
        self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))
        self.tick(UNTRUSTED_LIMIT + 5 * 60)
        self.dispatcher.withdraw()  # What main() does before a new dispatcher runs.
        self.assertEqual({}, self.delivered())
        self.restart()
        self.tick(D.POLL)
        self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))
        self.assertEqual([], self.system.mutations("stop"))
        self.forge.runs = [run(is_fork_pull_request=True)]
        self.dispatcher.withdraw()
        self.restart()
        self.tick(D.POLL)
        self.assertEqual({}, self.delivered())
        self.assertEqual(1, len(self.system.mutations("stop")))
        self.assertIn("previously trusted job failed revalidation", self.logs.getvalue())

    def test_revalidation_timeout_cannot_be_reset_by_further_restarts(self):
        self.boot()
        self.pick_up()
        self.tick(UNTRUSTED_LIMIT)
        self.restart()
        self.dispatcher.withdraw()
        self.forge.reply_once("GET", USER, 503)
        self.tick(D.POLL)
        self.assertEqual([], self.system.mutations("stop"))
        self.assertEqual({}, self.delivered())
        self.restart()
        self.dispatcher.withdraw()
        self.forge.reply_once("GET", USER, 503)
        self.tick(D.TRUST_DEADLINE - D.POLL - 1)
        self.assertEqual([], self.system.mutations("stop"))
        self.tick(1)
        self.assertEqual(1, len(self.system.mutations("stop")))
        self.assertIn("trust revalidation timed out", self.logs.getvalue())

    def test_restart_refuses_different_task_even_if_it_has_an_eligible_run(self):
        self.boot()
        self.pick_up()
        self.tick(UNTRUSTED_LIMIT)
        self.restart()
        self.dispatcher.withdraw()
        self.forge.tasks = [task(task_id=72)]
        self.pick_up(task_id=72)
        self.assertEqual({}, self.delivered())
        self.assertEqual(1, len(self.system.mutations("stop")))
        self.assertIn("task changed since delivery", self.logs.getvalue())

    def test_trust_dir_is_fresh_for_every_boot(self):
        self.trust_dir.mkdir()
        (self.trust_dir / "ci-signing-key").write_bytes(SIGNING_KEY)
        (self.trust_dir / ".ncps-netrc.tmp").write_bytes(NETRC)
        self.boot()
        self.assertEqual({}, self.delivered())
        self.build()
        self.trust_dir.mkdir()
        (self.trust_dir / "unexpected").touch()
        self.forge.jobs = [job()]
        self.tick()
        self.assertIn("cannot scrub", self.logs.getvalue())
        self.assertEqual([], self.forge.paths("POST"))
        self.assertEqual([], self.system.mutations())

    def test_delivery_refuses_a_trust_dir_with_the_wrong_mode(self):
        self.boot()
        self.trust_dir.chmod(0o755)
        self.pick_up()
        self.assertEqual({}, self.delivered())
        self.assertIn("trust directory has unexpected ownership or mode", self.logs.getvalue())

    def test_stopped_slot_gets_nothing_even_if_trusted(self):
        self.boot()
        self.system.on_show = lambda unit: self.system.set() if TASKS.format(1) in self.lookups() else None
        self.pick_up()
        self.assertEqual({}, self.delivered())
        self.tick(D.POLL)
        self.assertIsNone(self.delivered())  # Scrubbed by the local pass, never written.

    def test_write_deploy_keys_disable_trust(self):
        for keys in (
            [{"id": 3, "read_only": False}],
            [{"id": 3, "read_only": True}, {"id": 4}],
            [{"id": 3, "read_only": True}, {"id": 4, "read_only": "true"}],
            [{"id": n, "read_only": True} for n in range(1, 60)] + [{"id": 99, "read_only": False}],
        ):
            with self.subTest(keys=len(keys)):
                self.build()
                self.forge.keys = keys
                self.boot()
                self.pick_up()
                self.assertEqual({}, self.delivered())
                self.assertIn("untrusted: run #7 (repository has a write deploy key)", self.logs.getvalue())

    def test_read_only_deploy_keys_across_pages_keep_trust(self):
        for keys in ([], [{"id": n, "read_only": True} for n in range(1, 61)]):
            with self.subTest(keys=len(keys)):
                self.build()
                self.forge.keys = keys
                self.boot()
                self.pick_up()
                self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))
        self.assertIn(KEYS.format(2), self.lookups())

    def test_deploy_key_list_changing_during_pagination_is_not_trusted_yet(self):
        self.forge.keys = [{"id": n, "read_only": True} for n in range(1, 61)]
        self.boot()
        self.forge.reply_once("GET", KEYS.format(2), 200, [{"id": 60, "read_only": True}], **{"X-Total-Count": "61"})
        self.pick_up()
        self.assertEqual({}, self.delivered())
        self.assertIn("list changed during pagination", self.logs.getvalue())

    def test_only_running_tasks_are_searched(self):
        self.forge.tasks = [task(1000 + n, 900 + n, status="success") for n in range(80)] + [task()]
        self.boot()
        self.pick_up()
        self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))
        self.assertNotIn(TASKS.format(2), self.lookups())

    def test_delivery_errors_give_up_at_the_deadline(self):
        self.boot()
        self.trust_dir.chmod(0o755)
        self.pick_up()
        self.assertIn("delivery pending: trust directory has unexpected ownership or mode", self.logs.getvalue())
        self.tick(D.TRUST_DEADLINE)
        self.assertIn("untrusted: trust lookup gave up after 10 min", self.logs.getvalue())
        lookups = len(self.lookups())
        self.tick(D.POLL)
        self.tick(D.BUSY_POLL)
        self.assertEqual(lookups, len(self.lookups()))
        self.assertEqual({}, self.delivered())

    def test_gate_off_stops_65_minutes_after_pickup_even_after_restart_and_api_failure(self):
        self.build(trusted=False)
        self.assertIn("trust allowlist configured but trusted jobs are off", self.logs.getvalue())
        self.boot()
        self.tick(3 * 60 - D.BUSY_POLL_FAST)  # Still waiting shortly before the pickup poll.
        self.pick_up(advance=D.BUSY_POLL_FAST)
        self.restart()
        self.pause.touch()
        self.forge.reply_once("GET", USER, 503)
        self.tick(UNTRUSTED_LIMIT - 1)
        self.assertEqual([], self.system.mutations("stop"))
        self.tick(1)
        self.assertEqual(1, len(self.system.mutations("stop")))
        self.assertIn("untrusted job reached its 90 min limit", self.logs.getvalue())
        self.assertEqual([], self.lookups())
        self.assertFalse(self.trust_dir.exists())

    def test_late_pickup_observation_does_not_restart_the_untrusted_budget(self):
        self.build(trusted=False)
        self.boot()
        self.forge.reply_once("GET", JOBS, 503)
        self.tick(D.POLL)
        self.pick_up(advance=UNTRUSTED_LIMIT - D.POLL - 1)
        self.assertEqual([], self.system.mutations("stop"))
        self.tick(1)
        self.assertEqual(1, len(self.system.mutations("stop")))

    def test_pending_trust_becomes_untrusted_then_stops_at_pickup_limit(self):
        self.boot()
        self.forge.reply_once("GET", COLLABORATORS.format(1), 403)
        self.pick_up()
        self.assertIn("trust lookup pending: Forgejo collaborators: HTTP 403", self.logs.getvalue())
        self.assertEqual({}, self.delivered())
        self.tick(D.TRUST_DEADLINE)  # Access recovered, but the trust window already closed.
        self.assertIn("untrusted: trust lookup gave up after 10 min", self.logs.getvalue())
        self.tick(UNTRUSTED_LIMIT - D.TRUST_DEADLINE - 1)
        self.assertEqual([], self.system.mutations("stop"))
        self.assertEqual({}, self.delivered())
        self.tick(1)
        self.tick(D.POLL)
        self.assertEqual(1, len(self.system.mutations("stop")))

    def test_trusted_slot_uses_its_class_deadline_estimate_not_the_untrusted_cap(self):
        for estimate in (STD_DEADLINE, LARGE_DEADLINE):
            with self.subTest(estimate=estimate):
                self.build()
                self.vm_deadline = estimate
                self.restart()
                self.boot()
                self.pick_up()
                self.tick(estimate - D.POLL - 1)
                self.assertNotIn("past its recorded deadline", self.logs.getvalue())
                self.assertEqual([], self.system.mutations("stop"))
                self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))
                self.tick(1)
                self.assertIn("past its recorded deadline", self.logs.getvalue())
                self.assertEqual([], self.system.mutations("stop"))  # The estimate is diagnostic; systemd enforces it.

    SCHEDULE = {"trigger_event": "schedule", "ScheduleID": 9, "trigger_user": {"id": -2, "login": "forgejo-actions"}}

    def org_round(self, run_fields, *, schedules=False, users=("manjo",), login="manjo", identity=None, protections=None):
        """One org-pool job (monolith-softworks/inanna) picked up with the given run; returns what was delivered."""
        trust = {"repos": {str(REPO): {"owner": ORG, "name": "inanna", "schedules": schedules}}, "users": list(users)}
        self.build(pool=D.Pool("monolith-softworks", **(ORG_POOL | {"login": login, "trust": trust})), scope=ORG, repo_name="inanna")
        if identity is not None:
            self.forge.identity = identity
        if protections is not None:
            self.forge.protections = protections
        repository = {"id": REPO, "name": "inanna", "default_branch": "master", "owner": {"id": ORG_ID, "login": ORG}}
        self.forge.runs = [run(**({"repository": repository} | run_fields))]
        waiting = job(owner_id=ORG_ID)
        self.forge.jobs = [waiting]
        self.tick()
        self.system.set(active="active")
        self.forge.jobs = [waiting | {"status": "running", "task_id": 71}]
        self.tick(D.POLL)
        return self.delivered()

    def test_schedules_are_untrusted_unless_the_repository_opts_in(self):
        # Review probe F1: an allowlisted repo without trust.users is now a configuration error.
        with self.assertRaises(ValueError):
            D.Pool("monolith-softworks", **(ORG_POOL | {"trust": ORG_POOL["trust"] | {"users": []}}))
        # sccache is for trusted runs only: a pool without a trust allowlist can't opt in.
        D.Pool("ugalabugala", sccache=True, **PILOT_POOL)
        with self.assertRaises(ValueError):
            D.Pool("ugalabugala", sccache=True, **(PILOT_POOL | {"trust": {"repos": {}, "users": []}}))
        # Review probe F1b: an org member's push is refused, and so is the schedule it registers.
        self.assertEqual({}, self.org_round({"trigger_user": {"id": 555, "login": "org-member"}}))
        self.assertIn("push user not in the trust allowlist", self.logs.getvalue())
        self.assertEqual({}, self.org_round(self.SCHEDULE))
        self.assertIn("untrusted: run #7 (schedule trust not enabled for this repository)", self.logs.getvalue())
        self.assertFalse(any(path.endswith("/branch_protections") for path in self.lookups()))
        # Opted in, a schedule still needs the branch protection precondition.
        outsider = protection(push_whitelist_usernames=["manjo", "org-member"])
        self.assertEqual({}, self.org_round(self.SCHEDULE, schedules=True, protections=[outsider]))
        self.assertIn("default branch protection allows a user outside trust.users", self.logs.getvalue())
        self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.org_round(self.SCHEDULE, schedules=True)))
        self.assertIn("trusted: run #7 (schedule)", self.logs.getvalue())

    def test_default_branch_protection_must_confine_writers_to_trust_users(self):
        team = protection(merge_whitelist_teams=["Owners"])
        for reason, rules in (
            ("default branch has no single branch protection rule of its own", []),
            ("default branch has no single branch protection rule of its own", [protection("feature")]),
            ("default branch has no single branch protection rule of its own", [protection(rule_name="mast*", branch_name="")]),
            ("default branch has no single branch protection rule of its own", [protection(rule_name="*", branch_name="")]),
            ("default branch has no single branch protection rule of its own", [protection(), protection("Master")]),
            ("default branch protection lets every writer push", [protection(enable_push_whitelist=False)]),
            ("default branch protection lets every writer merge", [protection(enable_merge_whitelist=False)]),
            ("default branch protection has unprotected file patterns", [protection(unprotected_file_patterns=".forgejo/**")]),
            ("default branch protection allows a team", [protection(push_whitelist_teams=["writers"])]),
            ("default branch protection allows a team", [team]),
            ("default branch protection allows a user outside trust.users", [protection(merge_whitelist_usernames=["hermes"])]),
        ):
            with self.subTest(reason=reason, rules=rules):
                self.build()
                self.forge.protections = rules
                self.boot()
                self.pick_up()
                self.assertEqual({}, self.delivered())
                self.assertIn(f"untrusted: run #7 ({reason})", self.logs.getvalue())
        for rules in (
            [protection("Master")],  # Exact names match case-insensitively, as in Forgejo.
            [protection(enable_push=False, push_whitelist_usernames=["hermes"])],  # Pushes are off; merges are confined.
            [protection(push_whitelist_usernames=[], merge_whitelist_usernames=["Manjo"])],
            [protection(rule_name="*", branch_name="", enable_push_whitelist=False), protection()],
        ):
            with self.subTest(rules=rules):
                self.build()
                self.forge.protections = rules
                self.boot()
                self.pick_up()
                self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))

    def test_unreadable_branch_protection_fails_closed_after_the_deadline(self):
        for reply in ((403, {"message": "forbidden"}), (200, {"rules": []}), (200, [protection(enable_push="yes")]),
                      (200, [{"branch_name": "master"}])):
            with self.subTest(reply=reply):
                self.build()
                self.boot()
                for _ in range(2):
                    self.forge.reply_once("GET", PROTECTIONS, *reply)
                self.pick_up()
                self.assertIn("trust lookup pending: Forgejo branch protections", self.logs.getvalue())
                self.assertEqual({}, self.delivered())
                self.forge.protections = None if reply[0] == 403 else self.forge.protections
                self.tick(D.TRUST_DEADLINE)
                self.assertIn("untrusted: trust lookup gave up after 10 min", self.logs.getvalue())
                self.assertEqual({}, self.delivered())

    def test_pull_mirrors_are_never_trusted(self):
        self.forge.repository["mirror"] = True
        self.boot()
        self.pick_up()
        self.assertEqual({}, self.delivered())
        self.assertIn("untrusted: run #7 (repository is a pull mirror)", self.logs.getvalue())
        self.build()
        self.forge.repository["mirror"] = None
        self.boot()
        self.pick_up()
        self.assertIn("trust lookup pending: Forgejo repository: unexpected repository metadata", self.logs.getvalue())

    def test_only_pinned_collaborators_may_have_write_or_admin(self):
        for permission in ("read", "write", "admin"):
            with self.subTest(permission=permission):
                self.build()
                self.forge.page_size = 1
                self.forge.collaborators = [{"id": OWNER, "login": "manjo"}, {"id": HERMES, "login": "Hermes"}]
                self.forge.permissions = {"manjo": "write", "hermes": permission}
                self.boot()
                self.pick_up()
                if permission == "read":
                    self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))
                else:
                    self.assertEqual({}, self.delivered())
                    self.assertIn("repository has a write or admin collaborator outside trust.users", self.logs.getvalue())

    def test_org_team_members_must_match_pins_even_when_protection_lists_no_team(self):
        for member in ({"id": HERMES, "login": "hermes"}, {"id": HERMES, "login": "manjo"}):
            with self.subTest(member=member):
                self.build(pool=D.Pool("monolith-softworks", **ORG_POOL), scope=ORG, repo_name="inanna")
                self.forge.teams += [{"id": 124, "permission": "read"}]
                self.forge.members[124] = [member]
                self.forge.runs = [run(repository=self.forge.repository | {"default_branch": "master"})]
                waiting = job(owner_id=ORG_ID)
                self.forge.jobs = [waiting]
                self.tick()
                self.system.set(active="active")
                self.forge.jobs = [waiting | {"status": "running", "task_id": 71}]
                self.tick(D.POLL)
                self.assertEqual({}, self.delivered())
                self.assertIn("repository team has a member outside trust.users", self.logs.getvalue())

    def test_org_team_member_api_error_fails_closed(self):
        self.build(pool=D.Pool("monolith-softworks", **ORG_POOL), scope=ORG, repo_name="inanna")
        self.forge.reply_once("GET", "/api/v1/teams/123/members?page=1&limit=50", 403)
        self.forge.runs = [run(repository=self.forge.repository | {"default_branch": "master"})]
        waiting = job(owner_id=ORG_ID)
        self.forge.jobs = [waiting]
        self.tick()
        self.system.set(active="active")
        self.forge.jobs = [waiting | {"status": "running", "task_id": 71}]
        self.tick(D.POLL)
        self.assertIn("trust lookup pending: Forgejo team members: HTTP 403", self.logs.getvalue())
        self.tick(D.TRUST_DEADLINE)
        self.assertIn("untrusted: trust lookup gave up after 10 min", self.logs.getvalue())
        self.assertEqual({}, self.delivered())

    def test_idle_startup_pins_every_login_and_restart_prunes_removed_users(self):
        pool = D.Pool("ugalabugala", **(PILOT_POOL | {"trust": PILOT_POOL["trust"] | {"users": ["manjo", "Hermes"]}}))
        self.build(pool=pool)
        self.forge.users = {"hermes": {"id": HERMES, "login": "Hermes"}}
        self.pause.touch()
        self.tick()
        state = self.state_dir / pool.state_file
        self.assertEqual({"manjo": OWNER, "hermes": HERMES}, json.loads(state.read_text())["trust_ids"])
        self.assertIn("/api/v1/users/hermes", self.forge.paths("GET"))
        self.assertEqual([], self.forge.paths("POST"))
        self.pool = D.Pool("ugalabugala", **PILOT_POOL)
        self.restart()
        self.assertEqual({"manjo": OWNER}, json.loads(state.read_text())["trust_ids"])

    def test_trust_users_are_pinned_by_account_id(self):
        # The idle poll pins manjo before any trigger, even when the PAT belongs to another account.
        identity = {"login": "noosphere-ci", "id": 4242}
        self.build(pool=D.Pool("monolith-softworks", **(ORG_POOL | {"login": "noosphere-ci"})), scope=ORG, repo_name="inanna")
        self.forge.identity = identity
        self.forge.users = {"manjo": {"id": OWNER, "login": "Manjo"}}
        repository = {"id": REPO, "name": "inanna", "default_branch": "master", "owner": {"id": ORG_ID, "login": ORG}}
        self.forge.runs = [run(repository=repository)]
        waiting = job(owner_id=ORG_ID)
        self.forge.jobs = [waiting]
        self.tick()
        self.system.set(active="active")
        self.forge.jobs = [waiting | {"status": "running", "task_id": 71}]
        self.tick(D.POLL)
        self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))
        self.assertIn(f"pinned trust user manjo to account {OWNER}", self.logs.getvalue())
        state = json.loads((self.state_dir / self.pool.state_file).read_text())
        self.assertEqual({"manjo": OWNER}, state["trust_ids"])
        self.assertEqual(1, self.forge.paths("GET").count("/api/v1/users/manjo"))
        # manjo is renamed and someone registers the free name: same login, new ID. Fails closed with no new lookup.
        for case in ("renamed", "restart"):
            with self.subTest(case=case):
                self.forge.users = {"manjo": {"id": 999999, "login": "manjo"}}
                if case == "restart":
                    self.restart()
                self.system.set()
                self.forge.jobs = []
                self.tick(D.POLL)
                self.forge.runs = [run(repository=repository, trigger_user={"id": 999999, "login": "manjo"})]
                self.forge.jobs = [waiting | {"handle": f"next-{case}"}]
                self.tick(D.POLL)
                self.system.set(active="active")
                self.forge.jobs = [waiting | {"handle": f"next-{case}", "status": "running", "task_id": 71}]
                self.tick(D.POLL)
                self.assertEqual({}, self.delivered())
                self.assertIn("(push user ID differs from the pinned trust user; reconcile the account", self.logs.getvalue())
                self.assertEqual(1, self.forge.paths("GET").count("/api/v1/users/manjo"))

    def test_trust_user_pins_are_shared_with_peer_slots(self):
        pool = D.Pool("monolith-softworks", **(ORG_POOL | {"login": "noosphere-ci"}))
        repository = {"id": REPO, "name": "inanna", "default_branch": "master", "owner": {"id": ORG_ID, "login": ORG}}
        for peers, expected in (
            ({"ryza-eph-2": OWNER}, {"ncps-netrc", "ci-signing-key"}),  # Adopted without a lookup, ignoring the impostor.
            ({"ryza-eph-2": OWNER, "ryza-eph-3": 999999}, set()),
        ):
            with self.subTest(peers=peers):
                self.build(pool=pool, scope=ORG, repo_name="inanna")
                self.forge.identity = {"login": "noosphere-ci", "id": 4242}
                self.forge.users = {"manjo": {"id": 999999, "login": "manjo"}}
                states = {D.SLOT: self.state_dir}
                for slot, account in peers.items():
                    directory = self.state_dir.parent / slot
                    directory.mkdir()
                    (directory / pool.state_file).write_text(json.dumps({
                        "version": 2, "slot": slot, "owner_id": ORG_ID, "active": None, "ambiguous": {},
                        "retired": [], "refusals": {}, "trust_ids": {"manjo": account},
                    }))
                    states[slot] = directory
                slot, slotctl = command_slot(self.config, self.system.run)
                self.slotctls.append(slotctl)
                queue = make_queue(pool, self.forge, slot, states, self.state_dir.parent, self.clock, self.pat_file,
                                   trust=D.Trust(self.sources))
                self.dispatcher = D.Dispatcher([queue], self.clock.monotonic, pause=self.pause)
                self.forge.runs = [run(repository=repository)]
                waiting = job(owner_id=ORG_ID)
                self.forge.jobs = [waiting]
                self.tick()
                self.system.set(active="active")
                self.forge.jobs = [waiting | {"status": "running", "task_id": 71}]
                self.tick(D.POLL)
                self.assertEqual(expected, set(self.delivered()))
                self.assertNotIn("/api/v1/users/manjo", self.forge.paths("GET"))
                if not expected:
                    self.assertIn("slots pinned trust user manjo to different accounts", self.logs.getvalue())

    def test_pat_account_is_checked_by_id_and_unresolvable_users_fail_closed(self):
        # Review probe F2 control: the PAT login with another ID is refused.
        self.assertEqual({}, self.org_round({"trigger_user": {"id": 999999, "login": "manjo"}}))
        self.assertIn("push user ID differs from the pinned trust user", self.logs.getvalue())
        self.assertNotIn("/api/v1/users/manjo", self.forge.paths("GET"))
        # A trust user whose account cannot be resolved (deleted, renamed: 404 or 307) is never trusted.
        identity = {"login": "noosphere-ci", "id": 4242}
        self.assertEqual({}, self.org_round({}, login="noosphere-ci", identity=identity))
        self.assertIn("trust lookup pending: Forgejo trust user: HTTP 404", self.logs.getvalue())
        # Becoming visible mid-job must not turn that job into the pin's first use.
        self.forge.users["manjo"] = {"id": OWNER, "login": "manjo"}
        self.tick(D.POLL)
        self.assertEqual({}, self.delivered())
        self.tick(D.TRUST_DEADLINE)
        self.assertIn("untrusted: trust lookup gave up after 10 min", self.logs.getvalue())
        self.assertEqual({}, self.delivered())
        state = json.loads((self.state_dir / self.pool.state_file).read_text())
        self.assertNotIn("trust_ids", state)
        self.assertEqual(1, self.forge.paths("GET").count("/api/v1/users/manjo"))

    # HOM-32 PR 8: trusted egress, the slot host's second SNAT source.

    def verbs(self):
        """Every slotctl verb this test's dispatchers called, in order (argv: BINARY --slot SLOT VERB ...)."""
        return [call[3] for slotctl in self.slotctls for call in slotctl.calls]

    def test_trusted_egress_starts_only_after_a_successful_delivery(self):
        self.build(egress=True)
        self.boot()
        self.tick(D.POLL)  # Booted, not picked up: untrusted.
        self.trust_dir.chmod(0o755)
        self.pick_up()
        self.assertIn("delivery pending: trust directory has unexpected ownership or mode", self.logs.getvalue())
        self.assertEqual({}, self.delivered())
        self.assertNotIn("egress", self.verbs())
        self.assertEqual([], self.system.egress_calls("start"))
        self.trust_dir.chmod(0o700)
        self.tick(D.POLL)
        self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))
        verbs = self.verbs()
        self.assertEqual(["deliver", "egress"], [verb for verb in verbs if verb in ("deliver", "egress")][-2:])
        self.assertEqual(1, verbs.count("egress"))
        self.assertTrue(self.system.egress_active)
        self.assertIn("trusted egress: the run now leaves from the slot host's trusted source", self.logs.getvalue())
        self.tick(D.POLL)
        self.tick(D.BUSY_POLL)
        self.assertEqual(1, self.verbs().count("egress"))  # Open for this run: never started again.
        self.assertEqual(1, len(self.system.egress_calls("start")))
        # The VM's own stop ends it on the host (BindsTo); the idle scrub runs the cleanup unit.
        self.system.set()
        self.system.egress_active = False
        cleanups = len(self.system.cleanups())
        self.tick(D.POLL)
        self.assertFalse(self.trust_dir.exists())
        self.assertEqual(cleanups + 1, len(self.system.cleanups()))
        self.assertIsNone(self.dispatcher.local_queue.egress)

    def test_a_failed_egress_cleanup_keeps_the_slot_from_booting_again(self):
        """ExecStop failed and left a rule or flow the cleanup can't remove: no next job on this slot."""
        self.build(egress=True)
        self.boot()
        self.pick_up()
        self.assertTrue(self.system.egress_active)
        self.system.egress_cleanup_fails = True
        self.system.set()  # The trusted run ends.
        self.tick(D.POLL)
        self.assertIn(
            "trusted egress left a NAT rule or flow the cleanup could not remove; refusing slot reuse", self.logs.getvalue(),
        )
        self.forge.jobs = [job(2, "opaque/attempt-2")]
        for _ in range(3):
            self.tick(D.POLL)
        self.assertEqual([], [argv for argv in self.system.mutations("start") if argv[-1] == VM][1:])  # Only the first boot.
        self.assertEqual(1, len([verb for verb in self.verbs() if verb == "stage"]))
        self.assertGreaterEqual(len(self.system.cleanups()), 2)  # Retried every idle pass.
        marker = self.credential_dir.parent / "ryza-eph-1.run"
        first = marker.read_text()  # The first run's marker stays.
        self.system.egress_cleanup_fails = False
        self.tick(D.POLL)  # Clean again: the scrub finishes and the waiting job gets the slot.
        self.assertEqual(2, len([verb for verb in self.verbs() if verb == "stage"]))
        self.assertNotEqual(first, marker.read_text())

    def test_trusted_egress_is_never_used_with_trusted_jobs_off(self):
        self.build(trusted=False, egress=True)
        self.boot()
        self.pick_up()
        self.tick(D.POLL)
        self.tick(UNTRUSTED_LIMIT)
        self.assertIn("untrusted job reached its 90 min limit", self.logs.getvalue())
        self.system.set()
        self.tick(D.POLL)
        self.restart()
        self.dispatcher.withdraw()
        self.assertNotIn("egress", self.verbs())
        self.assertEqual([], self.system.egress_calls("start"))
        self.assertFalse(self.system.egress_active)
        # Withdraw (startup) and scrub still stop the unit: cleanup does not depend on trust.
        self.assertIn("withdraw", self.verbs())
        self.assertNotEqual([], self.system.cleanups())

    def test_untrusted_runs_never_get_trusted_egress(self):
        self.build(egress=True)
        self.forge.runs = [run(is_fork_pull_request=True)]
        self.boot()
        self.pick_up()
        self.tick(D.POLL)
        self.assertIn("untrusted: run #7 (fork or AGit pull request)", self.logs.getvalue())
        self.assertEqual({}, self.delivered())
        self.assertNotIn("egress", self.verbs())
        self.assertEqual([], self.system.egress_calls("start"))

    def test_withdraw_and_dispatcher_startup_stop_trusted_egress(self):
        self.build(egress=True)
        self.boot()
        self.pick_up()
        self.assertTrue(self.system.egress_active)
        self.dispatcher.withdraw()  # What main() does before a new dispatcher runs.
        self.assertFalse(self.system.egress_active)
        self.assertEqual({}, self.delivered())
        self.restart()
        self.tick(D.POLL)  # Revalidates the recorded run, delivers again, then moves it back.
        self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))
        self.assertTrue(self.system.egress_active)
        self.assertEqual(2, len(self.system.egress_calls("start")))
        verbs = self.verbs()
        first = verbs.index("egress")
        withdrawn = verbs.index("withdraw", first)
        self.assertEqual(["deliver", "egress"], [verb for verb in verbs[withdrawn:] if verb in ("deliver", "egress")])

    def test_an_address_conflict_is_refused_for_the_whole_run(self):
        self.build(egress=True)
        self.system.egress_exit = "10"
        self.boot()
        self.pick_up()
        self.assertEqual({"ncps-netrc", "ci-signing-key"}, set(self.delivered()))
        self.assertFalse(self.system.egress_active)
        self.assertIn(
            "trusted egress refused for this run: another host answers ARP for the trusted egress address; "
            "the slot host won't take it; it stays on the untrusted source", self.logs.getvalue(),
        )
        self.system.egress_exit = "0"
        self.tick(D.POLL)
        self.tick(D.BUSY_POLL)
        self.assertEqual(1, self.verbs().count("egress"))
        self.assertFalse(self.system.egress_active)
        self.assertEqual([], [argv for argv in self.system.mutations("stop") if argv[-1] == VM])  # The job keeps running.

    def test_other_egress_failures_are_retried_and_logged_once(self):
        self.build(egress=True)
        self.system.egress_exit = "1"
        self.boot()
        self.pick_up()
        self.tick(D.POLL)
        self.tick(D.BUSY_POLL)
        message = "trusted egress pending: cannot start trusted egress; check the slot host's egress unit"
        self.assertEqual(1, self.logs.getvalue().count(message))
        self.assertGreaterEqual(self.verbs().count("egress"), 3)
        self.system.egress_exit = "0"
        self.tick(D.BUSY_POLL)
        self.assertTrue(self.system.egress_active)
        self.assertIn("trusted egress: the run now leaves", self.logs.getvalue())


class SlotConfigurationTests(unittest.TestCase):
    """The slot identity is configured and independent of its pools."""

    PILOT = ("ryza-eph-1", "ryza")
    INACTIVE = b"LoadState=loaded\nActiveState=inactive\nJob=\nResult=success\n"

    def setUp(self):
        self.addCleanup(D.configure, *self.PILOT)
        self.logs = io.StringIO()
        self.enterContext(contextlib.redirect_stderr(self.logs))

    def arguments(self, **changes):
        values = {
            "slot": "terra-eph-1", "machine": "terra", "slotctl": "/nix/store/x-forgejo-slotctl",
            "pools": "/pools.json", "state-dir": "/state", "vm-deadline": str(LARGE_DEADLINE),
            "untrusted-limit": str(UNTRUSTED_LIMIT), "claim-states": "/claim-states.json",
        } | changes
        argv = []
        for key, value in values.items():
            if value is not None:
                argv += [f"--{key}", value]
        return argv

    def assert_pilot(self):
        self.assertEqual(self.PILOT, (D.SLOT, D.MACHINE))
        self.assertEqual("microvm@ryza-eph-1.service", D.VM)
        self.assertEqual(VM, D.VM)
        self.assertEqual(
            tuple(f"microvm-{unit}@ryza-eph-1.service" for unit in ("tap-interfaces", "macvtap-interfaces", "pci-devices", "virtiofsd", "set-booted")),
            D.SUPPORT,
        )
        self.assertTrue(D.matches(D.NAME, f"eph-{'0' * 12}-ryza-{'f' * 32}"))

    def test_arguments_configure_one_slot(self):
        args = D.parse_arguments(self.arguments())
        self.assertEqual(Path("/nix/store/x-forgejo-slotctl"), args.slotctl)
        self.assertFalse(args.trusted_egress or args.trusted_jobs)
        self.assertTrue(D.parse_arguments([*self.arguments(), "--trusted-egress"]).trusted_egress)
        self.assertEqual(LARGE_DEADLINE, args.vm_deadline)
        self.assertEqual(("terra-eph-1", "terra"), (D.SLOT, D.MACHINE))
        self.assertEqual("microvm@terra-eph-1.service", D.VM)
        self.assertIn("microvm-virtiofsd@terra-eph-1.service", D.SUPPORT)
        self.assertFalse(any("ryza" in unit for unit in D.SUPPORT))
        name = f"eph-{'a' * 12}-terra-eph-1-{'b' * 32}"
        self.assertTrue(D.matches(D.NAME, name))
        self.assertFalse(D.matches(D.NAME, name.replace("eph-1", "eph-2")))
        with tempfile.TemporaryDirectory() as directory:
            self.assertEqual("terra-eph-1", D.Store(Path(directory), "state.json").data["slot"])

    def test_dispatch_names_units_and_runner_after_the_slot(self):
        D.configure("terra-eph-1", "terra")
        forge = FakeForge()
        self.addCleanup(forge.close)
        forge.jobs = [job(14)]
        calls = []

        def run(argv):
            calls.append(argv)
            return subprocess.CompletedProcess(argv, 0, stdout=self.INACTIVE if "show" in argv else b"")

        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        for directory in ("state", "vm", "credentials"):
            (root / directory).mkdir(mode=0o700)
        pat = root / "forgejo-pat"
        pat.write_text(PAT + "\n")
        config = write_slotctl_config(root / "slotctl.json", "terra-eph-1", root / "vm", root / "credentials" / "terra-eph-1")
        slot, slotctl = command_slot(config, run)
        clock = FakeClock()
        queue = make_queue(D.Pool("ugalabugala", **PILOT_POOL), forge, slot, {D.SLOT: root / "state"}, root, clock, pat)
        dispatcher = D.Dispatcher([queue], clock.monotonic, pause=root / "pause")
        dispatcher.tick()
        state = json.loads((root / "state" / "state.json").read_text())
        self.assertEqual("terra-eph-1", state["slot"])
        self.assertRegex(state["active"]["name"], r"^eph-[0-9a-f]{12}-terra-eph-1-[0-9a-f]{32}$")
        self.assertEqual({"name": state["active"]["name"], "ephemeral": True}, forge.calls[-1][3])
        started = [argv for argv in calls if "start" in argv]
        self.assertEqual([(SYSTEMCTL, "--system", "--no-pager", "--no-block", "--job-mode=fail", "start", "microvm@terra-eph-1.service")], started)
        shown = {argv[-1] for argv in calls if "show" in argv}
        self.assertEqual({"microvm@terra-eph-1.service", *D.SUPPORT}, shown)
        self.assertIn("terra-eph-1: [ugalabugala] queued VM start", self.logs.getvalue())
        self.assertTrue(all(argv[argv.index("--slot") + 1] == "terra-eph-1" for argv in slotctl.calls))
        self.assertEqual(TOKEN, (root / "credentials" / "terra-eph-1" / "runner-token").read_text())

    def test_rejects_separators_and_missing_settings(self):
        for changes in (
            {"slot": "ryza/eph-1"}, {"slot": "Ryza-eph-1"}, {"slot": "eph@1"}, {"machine": "ry za"},
            {"pools": "relative/pools.json"}, {"pools": None}, {"slotctl": "relative/slotctl"},
            {"slot": None}, {"machine": None}, {"slotctl": None}, {"vm-dir": "/vm"},
            {"vm-deadline": None}, {"vm-deadline": "0"}, {"vm-deadline": "370min"},
            {"untrusted-limit": None}, {"untrusted-limit": "-1"},
        ):
            with self.subTest(changes), self.assertRaises(SystemExit):
                D.parse_arguments(self.arguments(**changes))
            # A refused command line leaves the process as it was.
            self.assert_pilot()

    def test_rejects_duplicate_queues_and_cross_owner_trust_repos(self):
        trusted = PILOT_POOL["trust"]["repos"][str(REPO)]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "pools.json"
            for entries in (
                {"first": PILOT_POOL, "second": PILOT_POOL | {"scope": {"user": "Manjo"}}},
                {"org": ORG_POOL | {"trust": PILOT_POOL["trust"]}},
                # Review L2 and M1: dead trust entries, an empty dispatch list, trust without users, no schedule flag.
                {"pilot": PILOT_POOL | {"dispatch": [REPO + 1]}},
                {"pilot": PILOT_POOL | {"dispatch": []}},
                {"pilot": PILOT_POOL | {"trust": PILOT_POOL["trust"] | {"users": []}}},
                {"pilot": PILOT_POOL | {"trust": {"repos": {str(REPO): trusted | {"schedules": 1}}, "users": ["manjo"]}}},
                {"pilot": PILOT_POOL | {"trust": {"repos": {str(REPO): {"owner": "manjo", "name": REPO_NAME}}, "users": ["manjo"]}}},
            ):
                with self.subTest(entries=entries):
                    path.write_text(json.dumps(entries))
                    with self.assertRaisesRegex(D.StateError, "invalid dispatcher pool"):
                        D.load_pools(path)


class CommandSlotTests(unittest.TestCase):
    """HOM-32: the dispatcher's side of slotctl. Answers are checked as strictly as Forgejo's."""

    def call(self, code=0, stdout=b"", stderr=b"", error=None):
        calls = []

        def run(argv, **options):
            calls.append((argv, options))
            if error is not None:
                raise error
            return subprocess.CompletedProcess(argv, code, stdout, stderr)

        return D.CommandSlot(("/nix/store/x-slotctl",), run, lock_fd=9), calls

    def snapshot(self, **changes):
        answer = {
            "vm": [True, "success"], "support": [[unit, True] for unit in D.SUPPORT],
            "again": [False, "timeout"], "run": SLOT_RUN,
        } | changes
        return json.dumps(answer).encode()

    def test_observe_and_its_argv(self):
        slot, calls = self.call(stdout=self.snapshot())
        snapshot = slot.observe()
        self.assertEqual((True, "success", False, "timeout", []), (
            snapshot.vm_idle, snapshot.vm_result, snapshot.again_idle, snapshot.again_result, snapshot.residual,
        ))
        self.assertEqual(SLOT_RUN, snapshot.run)
        argv, options = calls[0]
        self.assertEqual(("/nix/store/x-slotctl", "--slot", D.SLOT, "--hold-fd", "9", "observe"), argv)
        self.assertEqual((9,), options["pass_fds"])
        self.assertEqual(b"", options["input"])
        self.assertFalse(options["check"])

    def test_unexpected_observe_answers_refuse_slot_reuse(self):
        support = [[unit, True] for unit in D.SUPPORT]
        for stdout in (
            b"", b"[]", b"{", b"x" * (D.MAX_RESPONSE + 1),
            self.snapshot(extra=1),
            self.snapshot(vm=[True]),
            self.snapshot(vm=["yes", "success"]),
            self.snapshot(again=[True, "rebooted"]),
            self.snapshot(run="eph-not-a-run"),
            self.snapshot(support=support[::-1]),
            self.snapshot(support=support[:-1]),
            self.snapshot(support=[[unit, 1] for unit in D.SUPPORT]),
            self.snapshot(support=[[unit, True, 0] for unit in D.SUPPORT]),
        ):
            with self.subTest(stdout=stdout[:60]):
                slot, _ = self.call(stdout=stdout)
                with self.assertRaisesRegex(D.SlotError, "answered unexpectedly"):
                    slot.observe()

    def test_refusal_codes_are_logged_in_the_dispatchers_own_words(self):
        support = f"microvm-virtiofsd@{D.SLOT}.service"
        for act, code, message in (
            (lambda slot: slot.scrub(None), "vm-not-stopped", "VM state changed during reconciliation; waiting before slot cleanup"),
            (lambda slot: slot.start(SLOT_RUN), "systemctl-failed", f"systemctl start failed or timed out for {D.SLOT}; reconciling unit state"),
            (lambda slot: slot.observe(), "systemctl-failed", f"systemctl show failed or timed out for {D.SLOT}; reconciling unit state"),
            (lambda slot: slot.stop_support([support]), "systemctl-failed", f"systemctl stop failed or timed out for {D.SLOT}; reconciling unit state"),
            (lambda slot: slot.observe(), "unknown-state-vm", f"unknown systemd state for {D.VM}; refusing slot reuse"),
            (lambda slot: slot.observe(), "unknown-state-virtiofsd", f"unknown systemd state for {support}; refusing slot reuse"),
            (lambda slot: slot.deliver(SLOT_RUN, {"ci-signing-key": SIGNING_KEY, "ncps-netrc": NETRC}), "trust-dir-unsafe",
             "trust directory has unexpected ownership or mode; refusing to deliver"),
        ):
            with self.subTest(code=code):
                slot, _ = self.call(code=1, stderr=code.encode() + b"\n")
                with self.assertRaises(D.SlotError) as raised:
                    act(slot)
                self.assertEqual(message, str(raised.exception))

    def test_anything_else_is_generic(self):
        refused = f"slotctl scrub refused for {D.SLOT}; reconciling unit state"
        for code, stderr in (
            (1, b""), (1, b"vm-on-fire\n"), (1, b"unknown-state-bogus\n"),
            (1, b"trusted: run #12 (push); delivered CI upload credentials\n"),
            (1, b"vm-not-stopped\nextra\n"), (1, b"vm-not-stopped" + b" " * 64),
            (1, "vm-not-stoppéd".encode()), (1, TOKEN.encode()),
            (2, b"vm-not-stopped\n"), (3, b"unexpected-failure\n"), (-9, b""),
        ):
            with self.subTest(code=code, stderr=stderr[:20]):
                slot, _ = self.call(code=code, stderr=stderr)
                with self.assertRaises(D.SlotError) as raised:
                    slot.scrub(None)
                message = refused if code == 1 else f"slotctl scrub failed (exit {code}) for {D.SLOT}; reconciling unit state"
                self.assertEqual(message, str(raised.exception))
        for error in (subprocess.TimeoutExpired("slotctl", 30), OSError("exec failed")):
            slot, _ = self.call(error=error)
            with self.assertRaisesRegex(D.SlotError, "slotctl start failed or timed out"):
                slot.start(SLOT_RUN)

    def test_ssh_exit_255_is_a_slot_error_without_stderr_or_local_fd(self):
        calls = []

        def run(argv, **options):
            calls.append((argv, options["pass_fds"]))
            return subprocess.CompletedProcess(argv, 255, stderr=TOKEN.encode())

        slot = D.CommandSlot(("/nix/store/x-ssh-slotctl",), run, lock_fd=9, remote=True)
        with self.assertRaisesRegex(D.SlotError, "^SSH transport failed") as error:
            slot.start(SLOT_RUN)
        self.assertNotIn(TOKEN, str(error.exception))
        self.assertEqual([(("/nix/store/x-ssh-slotctl", f"--slot {D.SLOT} start {SLOT_RUN}"), ())], calls)

    def test_ssh_caps_both_output_streams_before_logging_anything(self):
        for fd in (1, 2):
            with self.subTest(fd=fd):
                producer = f"import os; os.write({fd}, {TOKEN.encode()!r} * (256 * 1024))"
                slot = D.CommandSlot((sys.executable, "-I", "-B", "-c", producer), remote=True)
                with self.assertRaisesRegex(D.SlotError, "output exceeded its limit") as error:
                    slot.observe()
                self.assertNotIn(TOKEN, str(error.exception))

    def test_ssh_pipe_pump_handles_payload_and_opposite_stream_without_deadlock(self):
        code = "import os, sys; os.write(2, b'warning'); os.write(1, sys.stdin.buffer.read()[-4:])"
        result = D.run_ssh((sys.executable, "-I", "-B", "-c", code), input=b"x" * 32768 + b"done", timeout=10)
        self.assertEqual((0, b"done", b"warning"), (result.returncode, result.stdout, result.stderr))

    def test_ssh_pipe_pump_deadline_includes_a_client_that_never_exits(self):
        argv = (sys.executable, "-I", "-B", "-c", "import time; time.sleep(60)")
        with self.assertRaises(subprocess.TimeoutExpired):
            D.run_ssh(argv, input=b"x" * 32768, timeout=0.2)

    def test_secrets_go_on_stdin_only(self):
        slot, calls = self.call()
        slot.stage(SLOT_RUN, uuid_for(100), TOKEN, "opaque/attempt-1", PILOT_URL, LABEL)
        slot.deliver(SLOT_RUN, {"ci-signing-key": SIGNING_KEY, "ncps-netrc": NETRC})
        (stage_argv, stage), (deliver_argv, deliver) = calls
        self.assertEqual(("stage", SLOT_RUN), stage_argv[-2:])
        self.assertEqual(("deliver", SLOT_RUN), deliver_argv[-2:])
        self.assertNotIn(TOKEN, repr(stage_argv) + repr(deliver_argv))
        self.assertEqual({
            "uuid": uuid_for(100), "token": TOKEN, "handle": "opaque/attempt-1", "url": PILOT_URL, "label": LABEL,
        }, json.loads(stage["input"]))
        self.assertEqual(NETRC, base64.b64decode(json.loads(deliver["input"])["ncps-netrc"]))
        slot, calls = self.call()
        with self.assertRaisesRegex(D.ApiError, "invalid runner token"):
            slot.stage(SLOT_RUN, uuid_for(100), "bad token", "opaque/attempt-1", PILOT_URL, LABEL)
        self.assertEqual([], calls)

    def test_egress_argv_and_its_refusals(self):
        slot, calls = self.call()
        slot.egress_trusted(SLOT_RUN)
        argv, options = calls[0]
        self.assertEqual(("/nix/store/x-slotctl", "--slot", D.SLOT, "--hold-fd", "9", "egress", "trusted", SLOT_RUN), argv)
        self.assertEqual(b"", options["input"])
        for code, message in (
            ("egress-address-conflict", "another host answers ARP for the trusted egress address; the slot host won't take it"),
            ("egress-address-missing", "the trusted egress address is not on the slot host's uplink (dropped on a conflict?)"),
        ):
            with self.subTest(code=code):
                slot, _ = self.call(code=1, stderr=code.encode() + b"\n")
                with self.assertRaises(D.EgressRefused) as raised:
                    slot.egress_trusted(SLOT_RUN)
                self.assertEqual(message, str(raised.exception))
        for code in ("egress-failed", "egress-not-delivered", "vm-not-running", "systemctl-failed", "no-trusted-egress"):
            with self.subTest(code=code):
                slot, _ = self.call(code=1, stderr=code.encode() + b"\n")
                with self.assertRaises(D.SlotError) as raised:
                    slot.egress_trusted(SLOT_RUN)
                self.assertNotIsInstance(raised.exception, D.EgressRefused)
        remote = []
        D.CommandSlot(
            ("/nix/store/x-ssh-slotctl",), lambda argv, **_: remote.append(argv) or subprocess.CompletedProcess(argv, 0, b"", b""),
            lock_fd=9, remote=True,
        ).egress_trusted(SLOT_RUN)
        self.assertEqual([("/nix/store/x-ssh-slotctl", f"--slot {D.SLOT} egress trusted {SLOT_RUN}")], remote)


def dump_slotctl_constants():
    """Provide the dispatcher side of the contract to the Go package check."""
    slot = D.CommandSlot(("slotctl",))
    codes = sorted({
        *slot.REFUSALS, "systemctl-failed",
        *(f"unknown-state-{kind}" for kind in ("vm", *D.SUPPORT_UNITS)),
    })
    for code in codes:
        if not slot._refusal("scrub", code.encode() + b"\n"):
            raise AssertionError(f"unmapped slotctl refusal: {code}")
    json.dump({
        "regexes": {
            **{name: getattr(D, name).pattern for name in ("TOKEN", "UUID", "SLOT_NAME", "LABEL_NAME")},
            "RUN_PILOT": D.runner_pattern("ryza-eph-1").pattern,
            "RUN_PEER": D.runner_pattern("terra-eph-1").pattern,
        },
        "codes": codes,
        "support_units": D.SUPPORT_UNITS,
        "forge_urls": sorted(f"https://{host}" for host in D.FORGES.values()),
        "trust_shapes": {name: pattern.pattern.decode("ascii") for name, pattern in D.TRUST_SHAPES.items()},
        "results": D.RESULTS,
        "trust_files": D.TRUST_FILES,
        "actions": sorted(slot.ACTIONS),
        "handle_cases": [
            {"value": value, "ok": D.handle_ok(value)}
            for value in ("opaque/attempt-1", "", "x" * 1024, "x" * 1025, "line\nbreak", "\ud800", 7, None)
        ],
    }, sys.stdout)
    sys.stdout.write("\n")


class SlotctlProcessTests(unittest.TestCase):
    """Real CommandSlot round trip with the dispatcher's state-lock descriptor."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.system = FakeSystemctl()
        self.vm_dir, self.credential_dir = root / "vm", root / "credentials" / D.SLOT
        for directory in (self.vm_dir, self.credential_dir.parent):
            directory.mkdir(mode=0o700)
        self.config = write_slotctl_config(root / "slotctl.json", D.SLOT, self.vm_dir, self.credential_dir)
        self.lock = os.open(root / "lock", os.O_CREAT | os.O_RDWR, 0o600)
        self.addCleanup(os.close, self.lock)
        self.slot, self.slotctl = command_slot(self.config, self.system.run, lock_fd=self.lock)

    def test_round_trip(self):
        snapshot = self.slot.observe()
        self.assertTrue(snapshot.vm_idle and snapshot.again_idle)
        self.assertEqual([], snapshot.residual)
        self.slot.stage(SLOT_RUN, uuid_for(100), TOKEN, "opaque/attempt-1", NOOSPHERE_URL, "nix-machines")
        self.assertEqual(SLOT_RUN, self.slot.observe().run)
        self.slot.start(SLOT_RUN)
        self.slot.withdraw(SLOT_RUN)
        self.assertEqual(TOKEN, (self.credential_dir / "runner-token").read_text())
        self.assertEqual(NOOSPHERE_URL, (self.credential_dir / "forgejo-url").read_text())
        self.assertEqual("nix-machines", (self.credential_dir / "runner-label").read_text())
        self.system.set()
        (self.vm_dir / "var.img").touch()
        self.slot.scrub(SLOT_RUN)
        self.assertFalse(self.credential_dir.exists())
        self.assertFalse((self.vm_dir / "var.img").exists())
        self.assertIsNone(self.slot.observe().run)

    def test_a_refusal_and_a_forged_command_line(self):
        self.slot.stage(SLOT_RUN, uuid_for(100), TOKEN, "opaque/attempt-1", PILOT_URL, LABEL)
        with self.assertRaisesRegex(D.SlotError, "^this slot does not deliver CI credentials"):
            self.slot.deliver(SLOT_RUN, {"ci-signing-key": SIGNING_KEY, "ncps-netrc": NETRC})
        forged = subprocess.run(
            (SLOTCTL_BINARY, "--config", str(self.config), "--slot", D.SLOT, "observe"),
            env=self.slotctl.env, stdin=subprocess.DEVNULL, capture_output=True, timeout=30, check=False,
        )
        self.assertEqual((2, b"", b"invalid-request\n"), (forged.returncode, forged.stdout, forged.stderr))

    def test_an_unconfigured_slotctl_never_runs(self):
        env = {name: value for name, value in self.slotctl.env.items() if name not in ("SLOTCTL_CONFIG", "SLOTCTL_SELF")}
        unconfigured = D.CommandSlot((SLOTCTL_BINARY,), lambda argv, **options: subprocess.run(argv, env=env, **options))
        with self.assertRaisesRegex(D.SlotError, "^slotctl observe failed \\(exit 2\\)"):
            unconfigured.observe()


if __name__ == "__main__":
    if sys.argv[1:] == ["--dump-slotctl-constants"]:
        dump_slotctl_constants()
    else:
        unittest.main()
