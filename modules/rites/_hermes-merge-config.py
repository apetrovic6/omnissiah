"""Apply the Nix settings without taking ownership of Hermes's other settings."""

import codecs
import copy
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
from collections.abc import MutableMapping
from contextlib import contextmanager
from pathlib import Path
from shutil import copyfileobj
from tempfile import NamedTemporaryFile

from ruamel.yaml import YAML


yaml = YAML()
yaml.preserve_quotes = True


def read_config(path, *, missing_ok=False):
    try:
        with path.open(encoding="utf-8") as stream:
            config = yaml.load(stream)
    except FileNotFoundError:
        if missing_ok:
            return {}
        raise
    if config is None:
        return {}
    if not isinstance(config, MutableMapping):
        raise ValueError(f"{path} must contain a YAML mapping")
    return config


def merge(config, settings):
    """Deep-merge mappings; replace everything else. An empty mapping from Nix means "exactly empty" and
    replaces the current one (delegation.request_overrides = {} must clear a stale value)."""
    changed = False
    for key, value in settings.items():
        current = config.get(key)
        if isinstance(current, MutableMapping) and isinstance(value, MutableMapping) and value:
            changed = merge(current, value) or changed
        elif key not in config or current != value:
            config[key] = value
            changed = True
    return changed


def gateway_state(path, config):
    gateway = config.get("gateway", {})
    if not isinstance(gateway, MutableMapping):
        raise ValueError(f"{path}: gateway must be a mapping")
    routes = gateway.get("profile_routes")
    if routes is not None and not isinstance(routes, list):
        raise ValueError(f"{path}: gateway.profile_routes must be a list")
    return gateway, routes or []


def route_name(route):
    return str(route.get("name", "")) if isinstance(route, MutableMapping) else ""


# Plugins Nix enables per profile (`_nixos_plugins` in the overlay): only these names are added to or
# dropped from plugins.enabled; anything else there (enabled by hand) is kept.
MANAGED_PLUGINS = frozenset({"review-loop"})
# The HOM-64 review listener (`_nixos_review_webhook` in the default overlay): Nix owns the routes with
# this prefix and, while marked nixos_review_loop, the listener's host/port/enabled.
REVIEW_ROUTE_PREFIX = "nixos-review-"


def apply_managed_plugins(path, config, desired):
    plugins = config.get("plugins")
    if plugins is not None and not isinstance(plugins, MutableMapping):
        raise ValueError(f"{path}: plugins must be a mapping")
    current = (plugins or {}).get("enabled")
    if current is not None and not isinstance(current, list):
        raise ValueError(f"{path}: plugins.enabled must be a list")
    kept = [name for name in current or [] if name not in MANAGED_PLUGINS]
    result = kept + [name for name in desired if name not in kept]
    if (current is None and not result) or result == current:
        return False
    if plugins is None:
        config["plugins"] = plugins = {}
    plugins["enabled"] = result
    return True


def apply_review_webhook(path, config, desired):
    """Install, update or retire the managed review listener; other platforms are untouched. Routes
    configured by hand on the same listener are kept, and the listener's guard refuses to start with
    them (docs/manual.md "Hermes review loop")."""
    platforms = config.get("platforms")
    if platforms is not None and not isinstance(platforms, MutableMapping):
        raise ValueError(f"{path}: platforms must be a mapping")
    webhook = (platforms or {}).get("webhook")
    if webhook is not None and not isinstance(webhook, MutableMapping):
        raise ValueError(f"{path}: platforms.webhook must be a mapping")
    extra = (webhook or {}).get("extra")
    if extra is not None and not isinstance(extra, MutableMapping):
        raise ValueError(f"{path}: platforms.webhook.extra must be a mapping")
    routes = (extra or {}).get("routes")
    if routes is not None and not isinstance(routes, MutableMapping):
        raise ValueError(f"{path}: platforms.webhook.extra.routes must be a mapping")
    before = copy.deepcopy(webhook)
    if desired is None:
        if not (extra or {}).get("nixos_review_loop"):
            return False
        for name in [name for name in routes or {} if str(name).startswith(REVIEW_ROUTE_PREFIX)]:
            del routes[name]
        del extra["nixos_review_loop"]
        webhook["enabled"] = False
        return True
    if platforms is None:
        config["platforms"] = platforms = {}
    if webhook is None:
        platforms["webhook"] = webhook = {}
    if extra is None:
        webhook["extra"] = extra = {}
    if routes is None:
        extra["routes"] = routes = {}
    for name in [name for name in routes if str(name).startswith(REVIEW_ROUTE_PREFIX)]:
        if name not in desired["extra"]["routes"]:
            del routes[name]
    for name, route in desired["extra"]["routes"].items():
        routes[name] = route
    for key, value in desired["extra"].items():
        if key != "routes":
            extra[key] = value
    webhook["enabled"] = desired["enabled"]
    return webhook != before


def update_config(path, settings, *, default_profile=False):
    config = read_config(path, missing_ok=True)
    managed_plugins = settings.pop("_nixos_plugins", None)
    review_webhook = settings.pop("_nixos_review_webhook", None)
    if default_profile:
        # Keep routes configured outside Nix, and drop stale Nix room routes on switch.
        gateway, routes = gateway_state(path, config)
        unmanaged = [route for route in routes if not route_name(route).startswith("nixos-matrix-")]
        desired = settings["gateway"].pop("profile_routes") + unmanaged
        if desired or "profile_routes" in gateway:
            settings["gateway"]["profile_routes"] = desired

    changed = merge(config, settings)
    if managed_plugins is not None:
        changed = apply_managed_plugins(path, config, managed_plugins) or changed
    if default_profile:
        changed = apply_review_webhook(path, config, review_webhook) or changed
    if changed or not path.exists():
        write_config(path, config)


@contextmanager
def atomic_write(path, **kwargs):
    path.parent.mkdir(parents=True, exist_ok=True)
    with NamedTemporaryFile(dir=path.parent, delete=False, **kwargs) as stream:
        tmp = Path(stream.name)
        try:
            yield stream
            stream.close()
            tmp.replace(path)
        finally:
            tmp.unlink(missing_ok=True)


def write_config(path, config):
    with atomic_write(path, mode="w", encoding="utf-8") as stream:
        yaml.dump(config, stream)


CLAUDE_TOKEN_ASSIGNMENT = re.compile(rb"^[ \t]*(?:export[ \t]+)?CLAUDE_CODE_OAUTH_TOKEN[ \t]*=")
# Anthropic pool sources in the root auth.json that a work profile may inherit
# without borrowing a personal login. Hermes' read_credential_pool gives a named
# profile with no Anthropic rows of its own the root's rows, and a root manual
# row outranks the profile's env token (agent/credential_pool.py), so anything
# else would bill the personal account instead of the work token.
SAFE_ROOT_POOL_SOURCES = re.compile(r"claude_code|env:.+")


# The root profile is never a named profile (a reserved name in Hermes), and its dotenv is the
# home's own: a token spec named `default` lands in ~/.hermes/.env.
ROOT_PROFILE = "default"


def dotenv_path(home, name):
    return home / ".env" if name == ROOT_PROFILE else home / "profiles" / name / ".env"


def warn(message):
    print(f"hermes: {message}", file=sys.stderr, flush=True)


def read_claude_token(path):
    """Return (state, token_or_reason), state ok/missing/invalid. Never raises, never echoes the token."""
    try:
        raw = Path(path).read_bytes()
    except FileNotFoundError:
        return "missing", f"token file {path} does not exist"
    except OSError as error:
        return "invalid", f"cannot read token file {path} ({type(error).__name__})"
    token = raw.removeprefix(codecs.BOM_UTF8).strip()
    if not token:
        return "invalid", f"token file {path} is empty"
    if not re.fullmatch(rb"[A-Za-z0-9._-]+", token):
        return "invalid", f"token file {path} does not look like a setup token"
    # `claude setup-token` prints sk-ant-oat01-…. Hermes sends anything that isn't
    # sk-ant-*/eyJ/cc- (or is a console sk-ant-api/usr/svc/admin key) as x-api-key
    # (agent/anthropic_credentials.py _is_oauth_token), which Anthropic rejects with
    # "401 invalid x-api-key". A paste that lost the prefix (2026-11-24) looked valid
    # to the check above and failed only at the first turn, without an alert.
    if not token.startswith(b"sk-ant-oat"):
        return "invalid", (
            f"token file {path} does not start with sk-ant-oat (not a `claude setup-token` "
            "OAuth token; a partial or wrong paste)"
        )
    return "ok", token


def root_pool_problem(home):
    """Why a profile with no Anthropic rows of its own would borrow a personal credential, or None."""
    path = home / "auth.json"
    try:
        # utf-8-sig like Hermes (hermes_cli/auth.py): a BOM'd store is valid.
        store = json.loads(path.read_text(encoding="utf-8-sig"))
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as error:
        return f"cannot read {path} to check its Anthropic credential pool ({type(error).__name__})"
    pool = store.get("credential_pool") if isinstance(store, dict) else None
    entries = pool.get("anthropic") if isinstance(pool, dict) else None
    if not entries:
        return None
    if not isinstance(entries, list):
        return f"{path}: credential_pool.anthropic is not a list"
    sources = sorted({str(entry.get("source")) if isinstance(entry, dict) else "?" for entry in entries})
    unsafe = [source for source in sources if not SAFE_ROOT_POOL_SOURCES.fullmatch(source)]
    if unsafe:
        # Detect only: a profile with no rows of its own borrows these, and a manual row outranks
        # its token, so the work rooms keep answering, billed to that personal credential.
        return (
            "work is BILLING A PERSONAL CREDENTIAL right now, a new token does not help: "
            f"{path} holds Anthropic sources {', '.join(unsafe)}; remove that row "
            "(`hermes -p default auth list anthropic`, then `hermes -p default auth remove anthropic <id>`) "
            "or stop the work rooms"
        )
    return None


def update_claude_token(path, token):
    """Set the key in a profile .env, or drop it when token is None. Raises OSError/ValueError."""
    path.parent.mkdir(parents=True, exist_ok=True)
    # Share Hermes's writer lock so a dashboard/CLI save cannot lose this update.
    with path.with_name(".env.lock").open("ab") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if path.is_symlink():
            raise ValueError(f"refusing a symlink for the Hermes profile environment: {path}")
        try:
            original = path.read_bytes()
        except FileNotFoundError:
            if token is None:
                return
            original = b""

        # A BOM makes Hermes's unlocked .env sanitizer rewrite the file on the next
        # standalone start (hermes_cli/env_loader.py), which can drop this update.
        body = original.removeprefix(codecs.BOM_UTF8)
        assignment = b"" if token is None else b"CLAUDE_CODE_OAUTH_TOKEN=" + token + b"\n"
        lines = []
        replaced = False
        for line in body.splitlines(keepends=True):
            if CLAUDE_TOKEN_ASSIGNMENT.match(line):
                if not replaced and assignment:
                    lines.append(assignment)
                replaced = True
            else:
                lines.append(line)
        if not replaced and assignment:
            if lines and not lines[-1].endswith((b"\n", b"\r")):
                lines.append(b"\n")
            lines.append(assignment)
        updated = b"".join(lines)
        if updated != original or (path.exists() and (path.stat().st_mode & 0o777) != 0o600):
            with atomic_write(path, mode="wb") as stream:
                stream.write(updated)


def resolve_tokens(home, specs):
    """name -> (action, token, problems) for each name=path spec; action is write, remove or keep.

    A missing file is deliberate de-provisioning (var removed or never generated): drop the token
    from the profile's .env so the profile cannot keep billing a credential nobody provisions. Any
    other problem with the file (empty, malformed, unreadable) keeps the last good token: a bad
    paste during a renewal must not also take down the working one. A valid token is always
    written, even with a root pool problem (root_pool_problem, reported once by the callers): a
    rotation must still land.
    """
    resolved = {}
    for spec in specs:
        name, path = spec.split("=", 1)
        state, value = read_claude_token(path)
        problems = []
        if state == "missing":
            problems.append(f"its Claude turns fail with an auth error: {value}")
            resolved[name] = ("remove", None, problems)
        elif state == "invalid":
            problems.append(f"its Claude turns fail with an auth error: {value}")
            resolved[name] = ("keep", None, problems)
        else:
            resolved[name] = ("write", value, problems)
    return resolved


def apply_claude_token(home, name, action, token, problems):
    for problem in problems:
        # Reasons name a path or a source, never the token.
        warn(f"profile {name}: {problem}")
    if action == "keep":
        return
    path = dotenv_path(home, name)
    try:
        update_claude_token(path, token)
    except (OSError, ValueError) as error:
        warn(f"profile {name}: cannot update {path}: {error}")


def dotenv_problem(home, name, token):
    """Why the profile's .env does not carry exactly this token, or None. Prints neither value."""
    path = dotenv_path(home, name)
    if path.is_symlink() or not path.is_file():
        return f"its Claude turns fail with an auth error: {path} is not a regular file, so it cannot hold the token"
    try:
        lines = path.read_bytes().removeprefix(codecs.BOM_UTF8).splitlines()
    except OSError as error:
        return f"its Claude turns fail with an auth error: cannot read {path} ({type(error).__name__})"
    values = [
        line.split(b"=", 1)[1].strip()
        for line in lines
        if CLAUDE_TOKEN_ASSIGNMENT.match(line)
    ]
    if values != [token]:
        return (
            f"its Claude turns fail with an auth error: {path} does not hold the provisioned token "
            "(the write failed; the apply warning is in the hermes-gateway journal)"
        )
    return None


def check(home, overlay, *claude_token_files):
    """Exit non-zero for any token problem apply tolerates (the hermes-work-token unit)."""
    problems = []
    for name, (action, token, found) in resolve_tokens(home, claude_token_files).items():
        problems += [f"profile {name}: {problem}" for problem in found]
        if action == "write":
            problem = dotenv_problem(home, name, token)
            if problem:
                problems.append(f"profile {name}: {problem}")
    pool = root_pool_problem(home) if claude_token_files else None
    if pool:
        problems.append(pool)
    for problem in problems:
        warn(f"token problem: {problem}")
    if problems:
        warn("see docs/manual.md: Hermes Claude tokens (renewal and root credential pool)")
        sys.exit(1)


def apply(home, overlay, *claude_token_files):
    # Never fail for a token: the gateway also serves default and coder. Without a usable
    # token work keeps its config (auth.adopt_external_logins: false) and its routes, so
    # its rooms error instead of falling back to default, which Hermes does for a room
    # without a route (gateway/run.py).
    claude_tokens = resolve_tokens(home, claude_token_files)
    pool = root_pool_problem(home) if claude_token_files else None
    if pool:
        warn(pool)
    tombstones = home / "profiles/.deleted"
    provisioned = home / "profiles/.nixos-managed"
    provisioned.mkdir(parents=True, exist_ok=True)
    for source in sorted(overlay.glob("profiles/*/config.yaml")):
        name = source.parent.name
        update_config(home / source.relative_to(overlay), read_config(source))
        # Publish the opt-out in config before the dotenv, itself a profile identity marker.
        if name in claude_tokens:
            apply_claude_token(home, name, *claude_tokens[name])
        soul = source.with_name("SOUL.md")
        if soul.is_file():
            # Fail closed rather than start the gateway without the managed prompt.
            with soul.open("rb") as src, atomic_write(home / soul.relative_to(overlay), mode="wb") as dst:
                copyfileobj(src, dst)
        # Only after SOUL.md is in place: a refresh recorded earlier could rebuild from the old one.
        mark_prompt_refresh(provisioned, name, prompt_fingerprint(overlay, source))
        (provisioned / name).touch(exist_ok=True)
        marker = tombstones / name
        try:
            if marker.read_bytes() == DISABLED_BY_NIX:
                marker.unlink()
        except FileNotFoundError:
            pass
    update_config(home / "config.yaml", read_config(overlay / "config.yaml"), default_profile=True)
    if ROOT_PROFILE in claude_tokens:
        apply_claude_token(home, ROOT_PROFILE, *claude_tokens[ROOT_PROFILE])


DISABLED_BY_NIX = b"disabled by NixOS\n"

# Optional overlay file whose bytes join every profile's fingerprint (hermes.nix, refreshOnPackageChange).
PROMPT_EXTRA = "prompt-sources-extra"
# Per call; the unit's TimeoutStartSec covers every profile (hermes.nix).
REFRESH_TIMEOUT = 90


def prompt_fingerprint(overlay, config):
    """sha256 of the Nix inputs that reach a profile's system prompt: its SOUL.md and declared settings.

    The overlay copies, not the live files: Hermes rewrites config.yaml, which must not re-trigger.
    """
    digest = hashlib.sha256()
    for path in (config.with_name("SOUL.md"), config, overlay / PROMPT_EXTRA):
        digest.update(path.name.encode() + b"\0")
        try:
            data = path.read_bytes()
        except FileNotFoundError:
            data = b""
        digest.update(len(data).to_bytes(8, "big") + data)
    return digest.hexdigest()


def mark_prompt_refresh(provisioned, name, fingerprint):
    """Leave a pending refresh for `name` when its prompt inputs differ from the last applied ones.

    Profile ids cannot contain '.', so these files never collide with the .nixos-managed/<name> markers.
    The pending marker holds the fingerprint it was raised for (see refresh); it is written before the
    applied fingerprint, so a crash between the two re-marks on the next apply.
    """
    applied = provisioned / f"{name}.prompt-sources"
    try:
        if applied.read_text(encoding="ascii").strip() == fingerprint:
            return
    except (FileNotFoundError, UnicodeDecodeError):
        pass
    for path in (provisioned / f"{name}.refresh-prompts", applied):
        with atomic_write(path, mode="w", encoding="ascii") as stream:
            stream.write(fingerprint + "\n")


def read_marker(path):
    try:
        return path.read_bytes()
    except FileNotFoundError:
        return None


def refresh_profile(home, hermes, name):
    """Run `hermes -p <name> sessions refresh-prompts` for a pending marker. Never raises."""
    pending = home / "profiles/.nixos-managed" / f"{name}.refresh-prompts"
    token = read_marker(pending)
    if token is None:
        return
    retry = "kept pending; retried on the next activation or gateway start"
    try:
        result = subprocess.run(
            [hermes, "-p", name, "sessions", "refresh-prompts", "--json"],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=REFRESH_TIMEOUT,
        )
    except subprocess.TimeoutExpired:
        warn(f"profile {name}: refresh-prompts timed out after {REFRESH_TIMEOUT}s; {retry}")
        return
    except OSError as error:
        warn(f"profile {name}: cannot run refresh-prompts ({error}); {retry}")
        return
    if result.returncode != 0:
        output = (result.stderr.strip() or result.stdout.strip()).splitlines()[-5:]
        warn(f"profile {name}: refresh-prompts exited {result.returncode}; {retry}")
        for line in output:
            warn(f"profile {name}:   {line}")
        return
    try:
        info = json.loads(result.stdout.strip().splitlines()[-1])
        detail = f"epoch {info['epoch']}, {info['sessions']} session(s) with a stored prompt"
    except (IndexError, KeyError, TypeError, ValueError):
        detail = "no JSON summary"
    print(f"hermes: profile {name}: requested a system prompt refresh ({detail})", flush=True)
    # An apply that raised a newer marker meanwhile may have changed SOUL.md after this epoch: keep it.
    if read_marker(pending) == token:
        pending.unlink(missing_ok=True)


def refresh(home, overlay, hermes, *profiles):
    """The hermes-refresh-prompts unit: one refresh per pending profile. Problems go to the journal only;
    the unit must never fail (a failed unit fails the switch, and the gateway never waits on it)."""
    for name in profiles:
        try:
            refresh_profile(home, hermes, name)
        except Exception as error:  # noqa: BLE001 - report and carry on with the next profile
            warn(f"profile {name}: refresh-prompts failed ({type(error).__name__}: {error})")


def retire(home, overlay, *disabled_profiles):
    provisioned = home / "profiles/.nixos-managed"
    retired = [name for name in disabled_profiles if (provisioned / name).is_file()]
    if not retired:
        return

    # Hermes uses these marks for both profile selection and gateway discovery.
    # Do not hide a profile that Nix never provisioned or overwrite a Hermes tombstone.
    tombstones = home / "profiles/.deleted"
    tombstones.mkdir(parents=True, exist_ok=True)
    for name in retired:
        try:
            with (tombstones / name).open("xb") as marker:
                marker.write(DISABLED_BY_NIX)
        except FileExistsError:
            pass

    path = home / "config.yaml"
    config = read_config(path, missing_ok=True)
    gateway, routes = gateway_state(path, config)
    # Managed routes are named nixos-matrix-<profile>-<room>; match the profile
    # field, so a profile's routes go however many rooms it had.
    remaining = [
        route
        for route in routes
        if not (route_name(route).startswith("nixos-matrix-") and route.get("profile") in retired)
    ]
    changed = remaining != routes
    if changed:
        if remaining:
            gateway["profile_routes"] = remaining
        else:
            del gateway["profile_routes"]
    if not read_config(overlay / "config.yaml") and "multiplex_profiles" in gateway:
        # With no managed profiles, leave mode selection to Hermes's single-profile guard.
        del gateway["multiplex_profiles"]
        changed = True
    if changed:
        if not gateway:
            del config["gateway"]
        write_config(path, config)
    for name in retired:
        (provisioned / name).unlink()


if __name__ == "__main__":
    action, home, overlay, *profiles = sys.argv[1:]
    os.umask(0o077)
    {"apply": apply, "retire": retire, "check": check, "refresh": refresh}[action](Path(home), Path(overlay), *profiles)
