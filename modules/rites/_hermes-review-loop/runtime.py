"""HOM-64 review loop: the Hermes 1.0 side (installed as ``gateway/nixos_review_runtime.py``).

The ledger and state machine are in ``gateway/nixos_review_loop.py``; this module connects them to:

* the managed webhook listener (``prepare_managed_listener``, ``queue_only_response``), called by the
  narrow patch of ``gateway/platforms/webhook.py`` in modules/rites/hermes.nix;
* one owner-loop worker started after the gateway's adapters (``start_worker``/``stop_worker``, patched
  into ``gateway/run_bootstrap.py`` and ``gateway/run_shutdown.py``), with the ports below: ssh to
  stygies (stateless findings and origin probes), the Matrix adapter, the coder's `review` auxiliary
  model (no tools), ntfy, and plugin message injection;
* the coder plugin (``share/hermes/plugins/review-loop``): the trusted ``go`` hook and the
  ``register_review_pr`` / ``claim_review_round`` tools, which take identity only from the bound
  session context, never from tool arguments.

Inert unless ``HERMES_REVIEW_LOOP_CONFIG`` names the store config Nix renders.
"""

from __future__ import annotations

import asyncio
import contextlib
import contextvars
import json
import logging
import os
import sqlite3
import ssl
import subprocess
import threading
import time
import urllib.request
from pathlib import Path
from typing import Any, Optional

from gateway import nixos_review_loop as loop

logger = logging.getLogger("nixos_review_loop")

CONFIG_ENV = "HERMES_REVIEW_LOOP_CONFIG"
MIN_SECRET_CHARS = 32
SSH_TIMEOUT = 60
SSH_OUTPUT_CAP = 2 * 1024 * 1024
INTAKE_TIMEOUT = 4.0  # Forgejo's delivery timeout is 5 s
ROUTE_PROMPT = "Review-loop delivery (queue only). There is nothing to do in this conversation."

_config_lock = threading.Lock()
_config: Optional[loop.Config] = None
_config_error: Optional[str] = None
_intake_lock = threading.Lock()
_intake_ledger: Optional[loop.Ledger] = None
_plugin_contexts: dict[str, Any] = {}
_wake: Optional[asyncio.Event] = None
_wake_loop: Optional[asyncio.AbstractEventLoop] = None


def config() -> Optional[loop.Config]:
    """The review-loop config, or None when the loop is off. A broken config logs once and is off."""
    global _config, _config_error
    path = os.environ.get(CONFIG_ENV)
    if not path:
        return None
    with _config_lock:
        if _config is None and _config_error is None:
            try:
                _config = loop.load_config(path)
            except (OSError, ValueError, KeyError, loop.LoopError) as error:
                _config_error = str(error)
                logger.error("review loop: config %s unusable: %s", path, error)
        return _config


def wake_worker() -> None:
    """Thread-safe nudge for the worker (a new delivery or an approval)."""
    event, owner = _wake, _wake_loop
    if event is None or owner is None or owner.is_closed():
        return
    try:
        running = asyncio.get_running_loop()
    except RuntimeError:
        running = None
    if running is owner:
        event.set()
    else:
        owner.call_soon_threadsafe(event.set)


# --- managed webhook listener -----------------------------------------------------------------


def _read_secret(path: Any) -> str:
    if not isinstance(path, str) or not os.path.isabs(path):
        raise ValueError("secret_file must be an absolute path")
    try:
        raw = Path(path).read_text(encoding="utf-8")
    except OSError as error:
        raise ValueError(f"secret_file unreadable ({type(error).__name__})") from None
    secret = raw.strip()
    if len(secret) < MIN_SECRET_CHARS or any(ch.isspace() for ch in secret) or "${" in secret:
        raise ValueError("secret_file does not hold a usable random secret")
    return secret


def prepare_managed_listener(adapter) -> None:
    """Fail-closed guard for the NixOS-managed review listener, run at the start of connect().

    Every static route must be a review-loop queue-only route bound to the loop's profile, whose
    secret comes from its own credential file (never a literal or ``${VAR}`` in config.yaml); the two
    secrets must differ; no global secret; an explicit IPv4 bind. Raises ValueError, which keeps the
    listener down."""
    cfg = config()
    if cfg is None:
        raise ValueError(f"[webhook] managed review listener needs {CONFIG_ENV}")
    host = adapter._host
    if not isinstance(host, str) or host in ("0.0.0.0", "::", "") or ":" in host:
        raise ValueError("[webhook] managed review listener needs an explicit IPv4 host")
    if adapter._global_secret or adapter.config.extra.get("secret"):
        raise ValueError("[webhook] managed review listener must not set a global secret")
    routes = adapter._static_routes
    if set(routes) != set(cfg.routes):
        raise ValueError("[webhook] managed review listener routes differ from the review-loop config")
    seen: dict[str, str] = {}
    for name, route in routes.items():
        if not isinstance(route, dict) or route.get("queue_only") != loop.QUEUE_ONLY:
            raise ValueError(f"[webhook] route {name} on the managed listener is not queue-only")
        if not name.startswith(loop.ROUTE_PREFIX) or route.get("profile") != cfg.profile:
            raise ValueError(f"[webhook] route {name} is not a review-loop route for {cfg.profile}")
        if "secret" in route:
            raise ValueError(f"[webhook] route {name}: use secret_file, never a secret in config")
        for key in ("script", "cron_job", "deliver_only", "coalesce", "skills", "toolsets", "mcp_event"):
            if route.get(key):
                raise ValueError(f"[webhook] route {name}: {key} is not allowed on a queue-only route")
        try:
            secret = _read_secret(route.get("secret_file"))
        except ValueError as error:
            raise ValueError(f"[webhook] route {name}: {error}") from None
        if secret in seen.values():
            raise ValueError(f"[webhook] routes {seen and next(iter(seen))} and {name} share a secret")
        seen[name] = secret
    # Copies only: the config's own route dicts (reused by the reconnect watcher) never hold a
    # secret, so a second connect() passes this guard again. The prompt is never rendered for an
    # agent, and stays harmless if this guard were ever bypassed.
    adapter._dynamic_routes = {}
    adapter._routes = {name: {**route, "secret": seen[name], "prompt": ROUTE_PROMPT, "deliver": "log"}
                       for name, route in routes.items()}
    logger.info("review loop: managed webhook listener on %s:%s with routes %s", host, adapter._port,
                ", ".join(sorted(routes)))


def _intake_sync(cfg: loop.Config, route: str, delivery_id: Any, event: str, payload: Any) -> tuple[int, dict]:
    global _intake_ledger
    with _intake_lock:
        if _intake_ledger is None:
            _intake_ledger = loop.Ledger(cfg.db_path, busy_timeout_ms=2000)
        return loop.intake(cfg, _intake_ledger, route, delivery_id, event, payload, time.time())


async def queue_only_response(adapter, route_name: str, route_config: dict, profile: Any, payload: Any,
                              event_type: str, delivery_id: Any):
    """The managed route's answer: 2xx only once the delivery is recorded (or deliberately ignored),
    else 503. Never an agent turn, never network I/O before the ack."""
    from aiohttp import web
    cfg = config()
    if (cfg is None or not getattr(adapter, "_nixos_review_managed", False)
            or route_config.get("queue_only") != loop.QUEUE_ONLY or profile != cfg.profile):
        logger.error("review loop: queue-only route %s outside the managed listener; refusing", route_name)
        return web.json_response({"error": "Webhook route unavailable"}, status=503)
    try:
        status, body = await asyncio.wait_for(
            asyncio.to_thread(_intake_sync, cfg, route_name, delivery_id, event_type, payload), INTAKE_TIMEOUT)
    except Exception:
        logger.exception("review loop: intake failed for delivery %s on %s", delivery_id, route_name)
        return web.json_response({"error": "Review intake unavailable; redeliver later"}, status=503)
    if body.get("status") in ("queued", "coalesced"):
        wake_worker()
    logger.info("review loop: delivery %s on %s: %s", delivery_id, route_name,
                body.get("status") or body.get("error"))
    return web.json_response(body, status=status)


# --- inbound relation snapshot for the go hook ----------------------------------------------------

_relation: contextvars.ContextVar[Optional[dict]] = contextvars.ContextVar("nixos_review_relation", default=None)


@contextlib.contextmanager
def inbound_relation(event: Any):
    """Set around ``post_gateway_admission`` (patched run_inbound_consumer): the native Matrix reply
    relation and provenance the hook payload lacks."""
    raw = getattr(event, "raw_message", None)
    relates = raw.get("m.relates_to") if isinstance(raw, dict) else None
    relates = relates if isinstance(relates, dict) else {}
    snapshot = {
        "reply_to": getattr(event, "reply_to_message_id", None),
        "fallback": relates.get("rel_type") == "m.thread" and relates.get("is_falling_back") is True,
        "internal": bool(getattr(event, "internal", False)),
    }
    token = _relation.set(snapshot)
    try:
        yield
    finally:
        _relation.reset(token)


async def on_post_admission(session_key: str = "", platform: str = "", source: Any = None,
                            message_id: str = "", text: str = "", **_: Any) -> Optional[dict]:
    """The trusted `go` consumer (coder plugin hook). Anything not an exact approval of this thread's
    pending plan returns None and reaches the agent unchanged."""
    cfg = config()
    relation = _relation.get()
    if cfg is None or relation is None or not isinstance(source, dict) or not isinstance(text, str):
        return None
    user, room, thread = (str(source.get(key) or "") for key in ("user_id", "chat_id", "thread_id"))
    if relation["internal"] or platform != "matrix" or not thread or user != cfg.approver_mxid:
        return None
    try:
        ledger = loop.Ledger(cfg.db_path, busy_timeout_ms=1000)
        try:
            reply = None
            if loop.is_go(text):
                reply = loop.approve_go(
                    cfg, ledger, time.time(), platform=platform, user_id=user, room=room, thread=thread,
                    session_key=session_key, message_id=str(message_id or ""), text=text,
                    reply_to=relation["reply_to"], reply_is_fallback=relation["fallback"], internal=False)
            if reply is None:
                # It reaches the coder: thread activity (a waiting or later plan becomes reply-only).
                loop.note_thread_activity(cfg, ledger, time.time(), platform=platform, user_id=user, room=room,
                                          thread=thread, internal=False)
                return None
        finally:
            ledger.close()
    except (OSError, sqlite3.Error) as error:
        logger.error("review loop: ledger unavailable for a message in %s: %s", thread, error)
        if not loop.is_go(text):
            return None
        # Consume it rather than hand a bare `go` to the coder: approval state is unknown.
        return {"action": "handled", "reply": "The review loop couldn't record this go (ledger busy). Say go "
                                              "again in a moment."}
    wake_worker()
    return {"action": "handled", "reply": reply}


# --- ports ------------------------------------------------------------------------------------------


def _ssh_argv(cfg: loop.Config, command: str) -> list[str]:
    s = cfg.stygies
    return [s["ssh"], "-i", s["key_file"], "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=10", "-l", s["user"], s["host"], command]


def _ssh_env() -> dict[str, str]:
    # Nothing of the gateway's environment (keys, tokens) reaches ssh.
    return {"HOME": os.environ.get("HOME", "/var/lib/hermes"), "PATH": "/run/current-system/sw/bin"}


def _decode(stdout: bytes, returncode: int, stderr: bytes) -> dict:
    if returncode != 0:
        first = stderr.decode("utf-8", "replace").strip().splitlines()[:1]
        raise loop.TransientError(f"stygies helper exited {returncode}: {first[0][:200] if first else ''}")
    if len(stdout) > SSH_OUTPUT_CAP:
        raise loop.TransientError("stygies helper answer too large")
    try:
        data = json.loads(stdout)
    except ValueError:
        raise loop.TransientError("stygies helper answer is not JSON") from None
    if not isinstance(data, dict) or data.get("version") != 1:
        raise loop.TransientError("stygies helper answer has the wrong version")
    if data.get("error"):
        raise loop.TransientError(f"stygies helper: {str(data['error'])[:200]}")
    return data


def _pump(stream, cap: int, box: dict, proc: subprocess.Popen) -> None:
    data = bytearray()
    try:
        while chunk := stream.read1(65536):
            data += chunk
            if len(data) > cap:
                box["over"] = True
                proc.kill()
                break
    except (OSError, ValueError):
        box["over"] = True
    box["data"] = bytes(data)


def ssh_call_sync(cfg: loop.Config, command: str, request: dict) -> dict:
    """The registration tool's ssh call (a worker thread): the same hard caps as the async path (L2)."""
    try:
        proc = subprocess.Popen(_ssh_argv(cfg, command), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=_ssh_env())
    except OSError as error:
        raise loop.TransientError(f"ssh to stygies failed ({type(error).__name__})") from None
    out: dict = {}
    err: dict = {}
    readers = [threading.Thread(target=_pump, args=(proc.stdout, SSH_OUTPUT_CAP, out, proc), daemon=True),
               threading.Thread(target=_pump, args=(proc.stderr, 65536, err, proc), daemon=True)]
    for reader in readers:
        reader.start()
    try:
        with contextlib.suppress(BrokenPipeError):
            proc.stdin.write(json.dumps(request).encode())
        with contextlib.suppress(BrokenPipeError):
            proc.stdin.close()
        proc.wait(timeout=SSH_TIMEOUT)
        deadline = time.monotonic() + 5
        for reader in readers:
            reader.join(max(0.0, deadline - time.monotonic()))
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
        raise loop.TransientError("ssh to stygies failed (TimeoutExpired)") from None
    if out.get("over") or err.get("over") or any(reader.is_alive() for reader in readers):
        proc.kill()
        proc.wait()
        raise loop.TransientError("stygies helper answer too large")
    return _decode(out.get("data", b""), proc.returncode, err.get("data", b""))


def _pr_request(op: str, pr: Any, **extra: Any) -> dict:
    return {"version": 1, "op": op, "forge": pr["forge"], "owner": pr["owner"], "repo": pr["repo"],
            "number": int(pr["number"]), **extra}


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):  # never follow: the URL is fixed
        return None


def post_ntfy_sync(cfg: loop.Config, payload: dict) -> bool:
    url = cfg.ntfy["url"]
    if not url.startswith("https://"):
        raise loop.TransientError("ntfy URL must be https")
    try:
        token = Path(cfg.ntfy["token_file"]).read_text(encoding="utf-8").strip()
    except OSError:
        raise loop.TransientError("ntfy token unreadable") from None
    if not token:
        raise loop.TransientError("ntfy token empty")
    opener = urllib.request.build_opener(_NoRedirect, urllib.request.HTTPSHandler(context=ssl.create_default_context()))
    request = urllib.request.Request(url, data=json.dumps(payload).encode(), method="POST", headers={
        "Authorization": f"Bearer {token}", "Content-Type": "application/json"})
    try:
        with opener.open(request, timeout=15) as response:
            return 200 <= response.status < 300
    except Exception as error:
        raise loop.TransientError(f"ntfy publish failed ({type(error).__name__})") from None


async def _read_capped(stream, cap: int) -> bytes:
    chunks, total = [], 0
    while chunk := await stream.read(65536):
        total += len(chunk)
        if total > cap:
            raise loop.TransientError("stygies helper answer too large")
        chunks.append(chunk)
    return b"".join(chunks)


class GatewayPorts:
    """The live implementations, bound to the running gateway."""

    def __init__(self, cfg: loop.Config, runner: Any):
        self.cfg, self.runner = cfg, runner

    async def _ssh(self, command: str, request: dict) -> dict:
        try:
            proc = await asyncio.create_subprocess_exec(
                *_ssh_argv(self.cfg, command), stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE, env=_ssh_env())
        except OSError as error:
            raise loop.TransientError(f"ssh unavailable ({type(error).__name__})") from None
        async def exchange():
            proc.stdin.write(json.dumps(request).encode())
            await proc.stdin.drain()
            proc.stdin.close()
            # Hard limits while reading: a misbehaving helper can't fill the gateway's memory.
            stdout, stderr = await asyncio.gather(_read_capped(proc.stdout, SSH_OUTPUT_CAP + 1),
                                                  _read_capped(proc.stderr, 65536))
            await proc.wait()
            return stdout, stderr
        try:
            stdout, stderr = await asyncio.wait_for(exchange(), SSH_TIMEOUT)
        except (asyncio.TimeoutError, loop.TransientError, OSError) as error:
            with contextlib.suppress(ProcessLookupError):
                proc.kill()
            await proc.wait()
            raise loop.TransientError(f"ssh to stygies failed ({type(error).__name__})") from None
        return _decode(stdout, proc.returncode, stderr)

    async def reconcile(self, pr) -> dict:
        return await self._ssh(self.cfg.stygies["findings_command"], _pr_request("reconcile", pr))

    async def findings(self, pr, head: str, review_ids: list[int]) -> dict:
        return await self._ssh(self.cfg.stygies["findings_command"],
                               _pr_request("findings", pr, head=head, review_ids=review_ids))

    async def origin_idle(self, room: str, thread: str) -> dict:
        return await self._ssh(self.cfg.stygies["idle_command"], {"version": 1, "room": room, "thread": thread})

    def session_busy(self, session_key: str) -> bool:
        return bool(self.runner._is_session_running(session_key))

    @contextlib.asynccontextmanager
    async def _profile(self):
        from gateway.run import _async_profile_runtime_scope
        from hermes_cli.profiles import get_profile_dir
        async with _async_profile_runtime_scope(get_profile_dir(self.cfg.profile)):
            yield

    async def send_matrix(self, room: str, thread: str, text: str) -> Optional[str]:
        from gateway.config import Platform
        try:
            async with self._profile():
                adapter = self.runner._authorization_adapter(Platform.MATRIX, self.cfg.profile)
                if adapter is None:
                    raise loop.TransientError("Matrix is not connected")
                result = await adapter.send(room, text, metadata={"thread_id": thread})
        except loop.TransientError:
            raise
        except Exception as error:
            raise loop.TransientError(f"Matrix send failed ({type(error).__name__})") from None
        event_id = str(getattr(result, "message_id", "") or "")
        if not getattr(result, "success", False) or not loop.EVENT_RE.fullmatch(event_id):
            raise loop.TransientError("Matrix send not confirmed")
        return event_id

    async def plan_llm(self, messages: list[dict]) -> str:
        from agent.auxiliary_client import async_call_llm
        try:
            async with self._profile():
                # The coder's `review` slot, text only: no tools, transcript, MCP or delegation.
                response = await asyncio.wait_for(
                    async_call_llm(task="review", messages=messages, max_tokens=4000, timeout=180), 240)
            content = response.choices[0].message.content
        except Exception as error:
            raise loop.TransientError(f"planner call failed ({type(error).__name__})") from None
        if not isinstance(content, str) or not content.strip():
            raise loop.TransientError("planner returned empty output")
        return content

    async def notify(self, payload: dict) -> bool:
        return await asyncio.to_thread(post_ntfy_sync, self.cfg, payload)

    async def inject(self, session_key: str, room: str, thread: str, text: str) -> bool:
        ctx = _plugin_contexts.get(self.cfg.profile)
        if ctx is None:
            raise loop.TransientError("review-loop plugin not loaded for the coder profile")
        store = getattr(self.runner, "async_session_store", None)
        entry = await store.lookup_by_session_key(session_key) if store is not None else None
        origin = getattr(entry, "origin", None)
        # The saved session must still be the exact coder Matrix thread the plan was posted in.
        from session_keys import profile_from_session_key
        platform = getattr(getattr(origin, "platform", None), "value", None)
        if (origin is None or platform != "matrix" or getattr(origin, "chat_id", None) != room
                or getattr(origin, "thread_id", None) != thread
                or profile_from_session_key(session_key) != self.cfg.profile):
            logger.warning("review loop: session %s no longer is the plan's thread; not resuming", session_key)
            return False
        return bool(ctx.inject_message(text, role="review-loop", session_key=session_key))


async def _run(engine: loop.Engine, event: asyncio.Event) -> None:
    while True:
        try:
            await engine.tick()
        except asyncio.CancelledError:
            raise
        except Exception:
            logger.exception("review loop: worker tick failed")
        timeout = 60.0
        deadline = engine.next_wakeup()
        if deadline is not None:
            timeout = max(5.0, min(60.0, deadline - time.time() + 1))
        try:
            await asyncio.wait_for(event.wait(), timeout)
        except asyncio.TimeoutError:
            pass
        event.clear()


def start_worker(runner: Any) -> Optional[asyncio.Task]:
    """Start the owner-loop worker (after the adapters). None when the loop is off."""
    global _wake, _wake_loop
    cfg = config()
    if cfg is None:
        return None
    try:
        engine = loop.Engine(cfg, loop.Ledger(cfg.db_path, busy_timeout_ms=1000), GatewayPorts(cfg, runner))
    except Exception:
        logger.exception("review loop: worker did not start")
        return None
    _wake, _wake_loop = asyncio.Event(), asyncio.get_running_loop()
    logger.info("review loop: worker started (state %s)", cfg.db_path)
    return asyncio.get_running_loop().create_task(_run(engine, _wake), name="nixos-review-loop")


async def stop_worker(task: Optional[asyncio.Task]) -> None:
    global _wake, _wake_loop
    if task is None:
        return
    task.cancel()
    with contextlib.suppress(asyncio.CancelledError, Exception):
        await task
    _wake = _wake_loop = None


# --- coder plugin: tools from the bound session context ----------------------------------------------


def bound_origin(cfg: loop.Config) -> dict:
    """The calling turn's Matrix origin, from the gateway's ContextVars only (no os.environ fallback,
    no tool arguments). Raises LoopError outside a coder Matrix thread turn."""
    from gateway import session_context as sc
    from agent.delegation_context import is_delegated_child_context
    if is_delegated_child_context():
        raise loop.LoopError("not available to subagents")
    values = {}
    for name, var in (("platform", sc._SESSION_PLATFORM), ("room", sc._SESSION_CHAT_ID),
                      ("thread", sc._SESSION_THREAD_ID), ("session_key", sc._SESSION_KEY)):
        value = var.get()
        values[name] = value if isinstance(value, str) else ""
    if values["platform"] != "matrix" or not values["session_key"]:
        raise loop.LoopError("only available in a coder Matrix thread")
    if not loop.ROOM_RE.fullmatch(values["room"]) or not loop.EVENT_RE.fullmatch(values["thread"]):
        raise loop.LoopError("this conversation is not a Matrix thread")
    from session_keys import profile_from_session_key
    if profile_from_session_key(values["session_key"]) != cfg.profile:
        raise loop.LoopError("only available to the coder profile")
    return values


def _result(**data: Any) -> str:
    return json.dumps(data, ensure_ascii=False)


def handle_register(args: dict, **_: Any) -> str:
    cfg = config()
    if cfg is None:
        return _result(ok=False, error="the review loop is off")
    try:
        origin = bound_origin(cfg)
        repo, number = args.get("repo"), args.get("number")
        if not isinstance(repo, str) or not loop.REPO_RE.fullmatch(repo):
            raise loop.LoopError("repo must be the repository basename")
        if type(number) is not int or number <= 0:
            raise loop.LoopError("number must be the PR number")
        project = cfg.project_for_room(origin["room"], repo)
        if project is None:
            raise loop.LoopError("this room is not the Matrix room of that project")
        forge, owner = project
        pr = {"forge": forge, "owner": owner, "repo": repo, "number": number}
        ident = ssh_call_sync(cfg, cfg.stygies["findings_command"], _pr_request("identity", pr))["pr"]
        branch = ident.get("head_ref")
        if not isinstance(branch, str) or not loop.BRANCH_RE.fullmatch(branch):
            raise loop.LoopError("the PR branch is not a hermes/ task branch")
        binding = dict(pr, branch=branch, room=origin["room"], thread=origin["thread"],
                       session_key=origin["session_key"])
        problem = loop.binding_problem(cfg, binding, ident)
        if problem or ident.get("state") != "open":
            raise loop.LoopError(problem or "the PR is not open")
        key = loop.pr_key(forge, owner, repo, number)
        ledger = loop.Ledger(cfg.db_path, busy_timeout_ms=2000)
        try:
            known = ledger.pr(key)
        finally:
            ledger.close()
        if known is None:
            age = ident.get("age_seconds")
            if not isinstance(age, int) or age > cfg.new_pr_max_age_seconds:
                raise loop.LoopError("only a PR this task just opened can be registered; existing PRs need "
                                     "manjo's enrollment (not part of v1)")
        task = ssh_call_sync(cfg, cfg.stygies["idle_command"],
                             {"version": 1, "room": origin["room"], "thread": origin["thread"]})
        if task.get("result") != "active" or task.get("project") != repo or task.get("branch") != branch:
            raise loop.LoopError("this thread's live task is not on that PR's branch")
        ledger = loop.Ledger(cfg.db_path, busy_timeout_ms=2000)
        try:
            outcome = ledger.register(key, binding, time.time())
        finally:
            ledger.close()
    except loop.TransientError as error:
        return _result(ok=False, error=f"could not verify the PR right now ({error}); retry once")
    except loop.LoopError as error:
        return _result(ok=False, error=str(error))
    wake_worker()
    return _result(ok=True, result=outcome, pr=cfg.pr_url(forge, owner, repo, number))


def handle_claim(args: dict, **_: Any) -> str:
    cfg = config()
    if cfg is None:
        return _result(ok=False, error="the review loop is off")
    try:
        origin = bound_origin(cfg)
        handle = args.get("handle")
        if not isinstance(handle, str) or not loop.HANDLE_RE.fullmatch(handle):
            raise loop.LoopError("not a round handle")
        if cfg.paused():
            raise loop.LoopError("the review loop is paused; do not start the round")
        ledger = loop.Ledger(cfg.db_path, busy_timeout_ms=2000)
        try:
            row = ledger.claim(handle, origin["session_key"], time.time())
        finally:
            ledger.close()
        if row is None or row["room"] != origin["room"] or row["thread"] != origin["thread"]:
            raise loop.LoopError("no approved round with this handle for this thread (already claimed, "
                                 "invalidated, or not this thread's)")
    except loop.LoopError as error:
        return _result(ok=False, error=str(error))
    return _result(ok=True, pr=cfg.pr_url(row["forge"], row["owner"], row["repo"], row["number"]),
                   repo=f"{row['owner']}/{row['repo']}", fork=f"{cfg.author_login}/{row['repo']}",
                   branch=row["branch"], reviewed_head=row["head"], round=row["round"],
                   max_rounds=cfg.max_rounds, approved_fixes=json.loads(row["fixes"]))


REGISTER_SCHEMA = {
    "name": "register_review_pr",
    "description": ("Register the PR this Matrix task just opened for the review loop (SOUL step 6). Call it "
                    "once, right after `fj pr create` and before task-done. Identity comes from this thread."),
    "parameters": {"type": "object", "additionalProperties": False, "required": ["repo", "number"],
                   "properties": {"repo": {"type": "string", "description": "Repository basename, e.g. auspex"},
                                  "number": {"type": "integer", "description": "The PR number"}}},
}
CLAIM_SCHEMA = {
    "name": "claim_review_round",
    "description": ("Claim an approved review round named by a [review-loop] message in this thread. Proceed "
                    "with the round only when it returns ok; it works once per handle."),
    "parameters": {"type": "object", "additionalProperties": False, "required": ["handle"],
                   "properties": {"handle": {"type": "string", "description": "The round handle"}}},
}


def register_plugin(ctx: Any) -> None:
    """Called by the coder plugin's register(): tools and the go hook, in the loop's profile only."""
    cfg = config()
    if cfg is None or ctx.profile_name != cfg.profile:
        logger.info("review loop: plugin inactive for profile %s", getattr(ctx, "profile_name", "?"))
        return
    ctx.register_tool(name="register_review_pr", toolset="review_loop", schema=REGISTER_SCHEMA,
                      handler=handle_register, emoji="🔁")
    ctx.register_tool(name="claim_review_round", toolset="review_loop", schema=CLAIM_SCHEMA,
                      handler=handle_claim, emoji="🔁")
    ctx.register_hook("post_gateway_admission", on_post_admission)
    _plugin_contexts[cfg.profile] = ctx
    ctx.on_unload(lambda: _plugin_contexts.pop(cfg.profile, None))
