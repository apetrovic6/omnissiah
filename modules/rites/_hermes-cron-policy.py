"""Constrain cron execution and delivery to the owning profile."""

import json
import logging
from pathlib import Path

from hermes_constants import hermes_home_key

# Nix substitutes the store path at build time. Neither dotenv nor an external
# worker's environment can replace or drop the administrator's policy.
STORE_POLICY_PATH = Path("@NIX_CRON_POLICY@")
LOCAL_FIELDS = ("script", "monitor_script", "monitor_url", "workdir")
DELIVERY_FIELDS = ("deliver", "failure_deliver")
logger = logging.getLogger(__name__)


def restricted_origin_rooms() -> list[str] | None:
    """None means unrestricted; a room list (even empty) means restricted."""
    try:
        data = json.loads(STORE_POLICY_PATH.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            raise ValueError("expected a JSON object keyed by profile home")
        here = hermes_home_key()
        for home, rooms in data.items():
            if hermes_home_key(home) == here:
                if not isinstance(rooms, list) or not all(isinstance(room, str) for room in rooms):
                    raise ValueError("expected a list of Matrix room IDs")
                return rooms
    except (OSError, ValueError, RuntimeError) as exc:
        logger.warning("Cannot read Nix cron policy %s; restricting cron: %s", STORE_POLICY_PATH, exc)
        return []

    from hermes_cli.config import cfg_get, load_config_readonly

    # The mutable config can opt in, but cannot undo the store restriction.
    return [] if cfg_get(load_config_readonly(), "cron", "restricted") is True else None


def delivery_policy_error(job: dict, rooms: list[str] | None) -> str | None:
    if rooms is None:
        return None
    for field in DELIVERY_FIELDS:
        value = job.get(field)
        if value is None:
            continue
        values = value if isinstance(value, (list, tuple)) else (value,)
        for item in values:
            if not isinstance(item, str):
                return f"Cron restriction: {field} must use only origin or local."
            for token in item.split(","):
                token = token.strip()
                if token not in ("", "origin", "local"):
                    return f"Cron restriction: {field} must use only origin or local."
                if token != "origin":
                    continue
                origin = job.get("origin")
                # Missing origin behaves like local. A present origin must be a
                # local chat (resolved by this profile's authority) or a pinned room.
                if not isinstance(origin, dict) or not origin.get("platform") or not origin.get("chat_id"):
                    continue
                platform, chat_id = origin["platform"], origin["chat_id"]
                if platform != "local" and not (platform == "matrix" and chat_id in rooms):
                    return f"Cron restriction: {field} origin is not a chat routed to this profile. Use local instead."
    return None


def job_policy_error(job: dict, rooms: list[str] | None) -> str | None:
    if rooms is None:
        return None
    for field in LOCAL_FIELDS:
        if job.get(field):
            return f"Cron restriction: {field} is disabled for this profile; omit or clear it."
    return delivery_policy_error(job, rooms)
