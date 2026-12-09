#!/usr/bin/env python3
"""Minimal stdlib helper for VictoriaMetrics backup CronJobs (HOM-137).

Weekly server-side copy and retention are handled natively by
`victoriametrics/vmbackup -origin` across two rotating weekly slots
(`weekly/current` and `weekly/previous`); this helper intentionally contains no
S3 CopyObject, ListObjectsV2, XML parsing, or pruning logic.

Two subcommands:
  1. `gc-snapshots`:
     Runs as an initContainer BEFORE nightly `vmbackup` while CronJob
     `concurrencyPolicy: Forbid` guarantees no other backup job is active.
     Lists snapshots on VMSingle (`/snapshot/list`) and deletes any stale
     snapshots older than STALE_SNAPSHOT_MAX_AGE_SECONDS (default 7200s) left
     behind by a previously aborted/OOM-killed backup pod.

  2. `bootstrap-weekly`:
     Runs as an initContainer BEFORE weekly `vmbackup -origin` rotation.
     Performs a single SigV4 HEAD on `weekly/current/backup_metadata.ignore`.
     If it already exists (200), exits cleanly. Only on Week 1 (404) does it
     PUT a minimal placeholder `backup_metadata.ignore` so `vmbackup -origin`
     rotating `weekly/current -> weekly/previous` succeeds cleanly before the
     next container copies `latest -> weekly/current`.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import hmac
import json
import os
import re
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

_SNAP_TS_RE = re.compile(r"^(\d{14})-[0-9A-Fa-f]+$")
_SEED_METADATA = (
    b'{"created_at":"1970-01-01T00:00:00Z","completed_at":"1970-01-01T00:00:00Z"}'
)


def _hmac_sha256(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def _signing_key(secret_key: str, date_stamp: str, region: str, service: str) -> bytes:
    k_date = _hmac_sha256(("AWS4" + secret_key).encode("utf-8"), date_stamp)
    k_region = _hmac_sha256(k_date, region)
    k_service = _hmac_sha256(k_region, service)
    return _hmac_sha256(k_service, "aws4_request")


def s3_signed_request(
    endpoint: str,
    bucket: str,
    key: str,
    region: str,
    access_key: str,
    secret_key: str,
    method: str,
    body: bytes = b"",
    timeout: float = 15.0,
) -> int:
    """Execute one path-style SigV4 S3 request and return its HTTP status code."""
    parsed = urllib.parse.urlsplit(endpoint.rstrip("/"))
    now = dt.datetime.now(dt.timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    date_stamp = now.strftime("%Y%m%d")

    quoted_key = urllib.parse.quote(key.lstrip("/"), safe="/-_.~")
    canonical_uri = f"/{bucket}/{quoted_key}"
    payload_hash = hashlib.sha256(body).hexdigest()

    headers = {
        "host": parsed.netloc,
        "x-amz-content-sha256": payload_hash,
        "x-amz-date": amz_date,
    }
    signed_keys = sorted(headers.keys())
    canonical_headers = "".join(f"{k}:{headers[k].strip()}\n" for k in signed_keys)
    signed_headers = ";".join(signed_keys)

    canonical_request = "\n".join(
        [method, canonical_uri, "", canonical_headers, signed_headers, payload_hash]
    )
    scope = f"{date_stamp}/{region}/s3/aws4_request"
    string_to_sign = "\n".join(
        [
            "AWS4-HMAC-SHA256",
            amz_date,
            scope,
            hashlib.sha256(canonical_request.encode("utf-8")).hexdigest(),
        ]
    )
    signature = hmac.new(
        _signing_key(secret_key, date_stamp, region, "s3"),
        string_to_sign.encode("utf-8"),
        hashlib.sha256,
    ).hexdigest()
    headers["authorization"] = (
        f"AWS4-HMAC-SHA256 Credential={access_key}/{scope}, "
        f"SignedHeaders={signed_headers}, Signature={signature}"
    )

    url = f"{endpoint.rstrip('/')}{canonical_uri}"
    req = urllib.request.Request(
        url, data=body if body else None, headers=headers, method=method
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status
    except urllib.error.HTTPError as exc:
        code = exc.code
        exc.close()
        return code


def bootstrap_weekly_slot(
    endpoint: str,
    bucket: str,
    region: str,
    access_key: str,
    secret_key: str,
    key: str = "weekly/current/backup_metadata.ignore",
) -> dict[str, Any]:
    """Ensure weekly/current has metadata on Week 1 so vmbackup -origin can rotate."""
    status = s3_signed_request(
        endpoint, bucket, key, region, access_key, secret_key, "HEAD"
    )
    if status == 200:
        return {"action": "exists", "key": key}
    if status != 404:
        raise RuntimeError(f"Unexpected HTTP {status} on HEAD {bucket}/{key}")
    put_status = s3_signed_request(
        endpoint,
        bucket,
        key,
        region,
        access_key,
        secret_key,
        "PUT",
        body=_SEED_METADATA,
    )
    if put_status not in (200, 201):
        raise RuntimeError(f"Failed seeding {bucket}/{key}: HTTP {put_status}")
    return {"action": "seeded", "key": key}


def read_snapshot_auth_key(path: str) -> str:
    if not path:
        raise RuntimeError("SNAPSHOT_AUTH_KEY_FILE must be set")
    key = Path(path).read_text(encoding="utf-8").strip()
    if not key:
        raise RuntimeError(f"Snapshot auth key file {path} is empty")
    return key


def gc_stale_snapshots(
    vm_url: str,
    auth_key: str,
    max_age_seconds: int,
    now: dt.datetime | None = None,
    timeout: float = 15.0,
) -> dict[str, Any]:
    """Delete VMSingle snapshots older than max_age_seconds."""
    cur = now or dt.datetime.now(dt.timezone.utc)
    base = vm_url.rstrip("/")
    list_url = f"{base}/snapshot/list?{urllib.parse.urlencode({'authKey': auth_key})}"
    with urllib.request.urlopen(list_url, timeout=timeout) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    if data.get("status") != "ok":
        raise RuntimeError(f"Unexpected /snapshot/list response: {data!r}")

    snapshots = data.get("snapshots") or []
    deleted: list[str] = []
    kept: list[str] = []

    for snap in snapshots:
        m = _SNAP_TS_RE.match(snap)
        if not m:
            kept.append(snap)
            continue
        snap_dt = dt.datetime.strptime(m.group(1), "%Y%m%d%H%M%S").replace(
            tzinfo=dt.timezone.utc
        )
        age = (cur - snap_dt).total_seconds()
        if age >= max_age_seconds:
            params = urllib.parse.urlencode({"snapshot": snap, "authKey": auth_key})
            req = urllib.request.Request(f"{base}/snapshot/delete?{params}", method="POST")
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                if resp.status != 200:
                    raise RuntimeError(
                        f"Failed deleting stale snapshot {snap}: HTTP {resp.status}"
                    )
            deleted.append(snap)
        else:
            kept.append(snap)

    return {"found": len(snapshots), "deleted": deleted, "kept": kept}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["gc-snapshots", "bootstrap-weekly"])
    args = parser.parse_args()

    if args.command == "gc-snapshots":
        vm_url = os.environ.get(
            "VM_URL",
            "http://vmsingle-victoria-metrics.observability.svc.cluster.local:8428",
        )
        auth_key = read_snapshot_auth_key(
            os.environ.get("SNAPSHOT_AUTH_KEY_FILE", "/etc/vm/snapshot-auth/key")
        )
        max_age = int(os.environ.get("STALE_SNAPSHOT_MAX_AGE_SECONDS", "7200"))
        summary = gc_stale_snapshots(vm_url, auth_key, max_age)
        print(json.dumps({"event": "gc_snapshots", **summary}, sort_keys=True))
        return 0

    summary = bootstrap_weekly_slot(
        endpoint=os.environ.get(
            "S3_ENDPOINT",
            "http://garage-backup.garage-operator.svc.cluster.local:3900",
        ),
        bucket=os.environ.get("S3_BUCKET", "victoria-metrics-backup"),
        region=os.environ.get("AWS_REGION", "backup"),
        access_key=os.environ["AWS_ACCESS_KEY_ID"],
        secret_key=os.environ["AWS_SECRET_ACCESS_KEY"],
    )
    print(json.dumps({"event": "bootstrap_weekly", **summary}, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
