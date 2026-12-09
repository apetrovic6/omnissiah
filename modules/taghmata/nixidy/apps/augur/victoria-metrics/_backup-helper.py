#!/usr/bin/env python3
"""Helper for the nightly VictoriaMetrics backup CronJob (stdlib Python only).

Two subcommands:
  1. `gc-snapshots`:
     Runs as an initContainer BEFORE `vmbackup` while CronJob
     `concurrencyPolicy: Forbid` guarantees no other backup job is active.
     Lists snapshots on VMSingle (`/snapshot/list`) and deletes any stale
     snapshots older than STALE_SNAPSHOT_MAX_AGE_SECONDS (default 7200s) left
     behind by a previously aborted/OOM-killed backup pod.

  2. `post-backup`:
     Runs AFTER `vmbackup` has incrementally updated `s3://<bucket>/latest`.
     Using AWS Signature Version 4 against Garage (path-style, region `backup`),
     it:
       - Verifies `latest/backup_complete.ignore` exists.
       - On Sundays (or whenever no verified weekly copy exists yet for the
         current ISO week), performs a server-side S3 CopyObject pass from
         `latest/` into `weekly/<YYYY-Www>/`, writing `backup_complete.ignore`
         last, and verifies object count and total bytes match `latest/`.
       - Prunes old weekly copies ONLY after confirming at least
         WEEKLY_KEEP_COUNT (default 2) verified weekly copies exist. Never
         expires or deletes objects under `latest/`.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import hmac
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any

_SNAP_TS_RE = re.compile(r"^(\d{14})-[0-9A-Fa-f]+$")
_WEEK_PREFIX_RE = re.compile(r"^weekly/(\d{4}-W\d{2})/$")


def _hmac_sha256(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def _signing_key(secret_key: str, date_stamp: str, region: str, service: str) -> bytes:
    k_date = _hmac_sha256(("AWS4" + secret_key).encode("utf-8"), date_stamp)
    k_region = _hmac_sha256(k_date, region)
    k_service = _hmac_sha256(k_region, service)
    return _hmac_sha256(k_service, "aws4_request")


class SigV4S3Client:
    """Minimal path-style SigV4 S3 client using Python stdlib only."""

    def __init__(
        self,
        endpoint: str,
        bucket: str,
        region: str,
        access_key: str,
        secret_key: str,
        timeout: float = 30.0,
    ) -> None:
        self.endpoint = endpoint.rstrip("/")
        self.parsed = urllib.parse.urlsplit(self.endpoint)
        self.bucket = bucket
        self.region = region
        self.access_key = access_key
        self.secret_key = secret_key
        self.timeout = timeout

    def _request(
        self,
        method: str,
        key: str = "",
        query: dict[str, str] | None = None,
        extra_headers: dict[str, str] | None = None,
        body: bytes = b"",
    ) -> tuple[int, bytes]:
        now = dt.datetime.now(dt.timezone.utc)
        amz_date = now.strftime("%Y%m%dT%H%M%SZ")
        date_stamp = now.strftime("%Y%m%d")

        if key:
            quoted_key = urllib.parse.quote(key, safe="/-_.~")
            canonical_uri = f"/{self.bucket}/{quoted_key}"
        else:
            canonical_uri = f"/{self.bucket}"

        query_items = sorted((query or {}).items())
        canonical_query = "&".join(
            f"{urllib.parse.quote(k, safe='-_.~')}={urllib.parse.quote(v, safe='-_.~')}"
            for k, v in query_items
        )
        payload_hash = hashlib.sha256(body).hexdigest()

        headers: dict[str, str] = {
            "host": self.parsed.netloc,
            "x-amz-content-sha256": payload_hash,
            "x-amz-date": amz_date,
        }
        for k, v in (extra_headers or {}).items():
            headers[k.lower()] = v

        signed_keys = sorted(headers.keys())
        canonical_headers = "".join(f"{k}:{headers[k].strip()}\n" for k in signed_keys)
        signed_headers = ";".join(signed_keys)

        canonical_request = "\n".join(
            [
                method,
                canonical_uri,
                canonical_query,
                canonical_headers,
                signed_headers,
                payload_hash,
            ]
        )
        scope = f"{date_stamp}/{self.region}/s3/aws4_request"
        string_to_sign = "\n".join(
            [
                "AWS4-HMAC-SHA256",
                amz_date,
                scope,
                hashlib.sha256(canonical_request.encode("utf-8")).hexdigest(),
            ]
        )
        signature = hmac.new(
            _signing_key(self.secret_key, date_stamp, self.region, "s3"),
            string_to_sign.encode("utf-8"),
            hashlib.sha256,
        ).hexdigest()

        headers["authorization"] = (
            f"AWS4-HMAC-SHA256 Credential={self.access_key}/{scope}, "
            f"SignedHeaders={signed_headers}, Signature={signature}"
        )

        url = f"{self.endpoint}{canonical_uri}"
        if canonical_query:
            url = f"{url}?{canonical_query}"
        req = urllib.request.Request(
            url,
            data=body if body else None,
            headers=headers,
            method=method,
        )
        with urllib.request.urlopen(req, timeout=self.timeout) as resp:
            return resp.status, resp.read()

    def list_objects(self, prefix: str) -> list[tuple[str, int]]:
        """Return list of (key, size_bytes) under prefix using ListObjectsV2."""
        results: list[tuple[str, int]] = []
        token: str | None = None
        while True:
            q = {"list-type": "2", "prefix": prefix}
            if token:
                q["continuation-token"] = token
            _, raw = self._request("GET", query=q)
            root = ET.fromstring(raw)
            ns = ""
            if root.tag.startswith("{"):
                ns = root.tag.split("}", 1)[0] + "}"
            for item in root.findall(f"{ns}Contents"):
                key_el = item.find(f"{ns}Key")
                size_el = item.find(f"{ns}Size")
                if key_el is not None and key_el.text:
                    size = int(size_el.text) if size_el is not None and size_el.text else 0
                    results.append((key_el.text, size))
            trunc = root.find(f"{ns}IsTruncated")
            if trunc is not None and trunc.text == "true":
                tok_el = root.find(f"{ns}NextContinuationToken")
                token = tok_el.text if tok_el is not None else None
                if not token:
                    break
            else:
                break
        return results

    def copy_object(self, src_key: str, dst_key: str) -> None:
        copy_source = f"/{self.bucket}/{urllib.parse.quote(src_key, safe='/-_.~')}"
        self._request(
            "PUT",
            key=dst_key,
            extra_headers={"x-amz-copy-source": copy_source},
        )

    def delete_object(self, key: str) -> None:
        self._request("DELETE", key=key)


def read_snapshot_auth_key(path: str) -> str:
    if not path:
        return ""
    p = Path(path)
    if not p.exists():
        return ""
    return p.read_text(encoding="utf-8").strip()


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
    list_q = urllib.parse.urlencode({"authKey": auth_key}) if auth_key else ""
    list_url = f"{base}/snapshot/list" + (f"?{list_q}" if list_q else "")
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
            params: dict[str, str] = {"snapshot": snap}
            if auth_key:
                params["authKey"] = auth_key
            del_url = f"{base}/snapshot/delete?{urllib.parse.urlencode(params)}"
            req = urllib.request.Request(del_url, method="POST")
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                if resp.status != 200:
                    raise RuntimeError(f"Failed deleting stale snapshot {snap}: HTTP {resp.status}")
            deleted.append(snap)
        else:
            kept.append(snap)

    return {"found": len(snapshots), "deleted": deleted, "kept": kept}


def post_backup(
    s3: SigV4S3Client,
    keep_weekly: int = 2,
    force_weekly: bool = False,
    now: dt.datetime | None = None,
) -> dict[str, Any]:
    """Verify `latest/`, maintain verified weekly copies via CopyObject, and prune."""
    cur = now or dt.datetime.now(dt.timezone.utc)
    latest_prefix = "latest/"
    marker = "backup_complete.ignore"

    latest_objs = s3.list_objects(latest_prefix)
    latest_map = {
        k[len(latest_prefix) :]: sz for k, sz in latest_objs if k.startswith(latest_prefix)
    }
    if marker not in latest_map:
        raise RuntimeError(
            f"Incremental backup incomplete: {latest_prefix}{marker} not found in bucket {s3.bucket}"
        )

    existing_weekly_objs = s3.list_objects("weekly/")
    weeks: dict[str, dict[str, int]] = {}
    for k, sz in existing_weekly_objs:
        parts = k.split("/", 2)
        if len(parts) < 3:
            continue
        week_prefix = f"{parts[0]}/{parts[1]}/"
        if not _WEEK_PREFIX_RE.match(week_prefix):
            continue
        weeks.setdefault(parts[1], {})[parts[2]] = sz

    complete_weeks = sorted(w for w, objs in weeks.items() if marker in objs)
    iso_year, iso_week, iso_weekday = cur.isocalendar()
    this_week = f"{iso_year}-W{iso_week:02d}"

    # Create a weekly copy on Sunday (weekday == 7), when forced, or when no
    # verified weekly copy exists yet (so the initial shadow window verifies
    # Garage CopyObject immediately).
    need_weekly = (
        force_weekly
        or (iso_weekday == 7 and this_week not in complete_weeks)
        or len(complete_weeks) == 0
    )

    copied_week: str | None = None
    if need_weekly:
        target_prefix = f"weekly/{this_week}/"
        # Clean any stale leftover objects in this week's prefix before copying
        # (e.g. from a previously interrupted weekly copy).
        stale_keys = set(weeks.get(this_week, {}).keys()) - set(latest_map.keys())
        for rel in sorted(stale_keys):
            s3.delete_object(f"{target_prefix}{rel}")
        # Copy data objects first, then backup_complete.ignore last as commit marker.
        rel_keys = sorted(k for k in latest_map.keys() if k != marker)
        for rel in rel_keys:
            s3.copy_object(f"{latest_prefix}{rel}", f"{target_prefix}{rel}")
        s3.copy_object(f"{latest_prefix}{marker}", f"{target_prefix}{marker}")

        # Verify copied weekly prefix matches latest object count and byte total.
        verify_objs = s3.list_objects(target_prefix)
        verify_map = {
            k[len(target_prefix) :]: sz
            for k, sz in verify_objs
            if k.startswith(target_prefix)
        }
        if marker not in verify_map:
            raise RuntimeError(f"Weekly copy verification failed: {target_prefix}{marker} missing")
        if len(verify_map) != len(latest_map) or sum(verify_map.values()) != sum(
            latest_map.values()
        ):
            raise RuntimeError(
                f"Weekly copy {this_week} mismatch: "
                f"got {len(verify_map)} objs / {sum(verify_map.values())} bytes, "
                f"expected {len(latest_map)} objs / {sum(latest_map.values())} bytes"
            )
        weeks[this_week] = verify_map
        complete_weeks = sorted(set(complete_weeks) | {this_week})
        copied_week = this_week

    # Prune stale incomplete weekly prefixes (except any just-copied week) and
    # old complete weekly prefixes beyond the newest `keep_weekly`.
    pruned_weeks: list[str] = []
    keep_set = set(complete_weeks[-keep_weekly:]) if keep_weekly > 0 else set()
    for week_id in sorted(weeks.keys()):
        if week_id in keep_set:
            continue
        # Only prune older complete weeks if we have at least `keep_weekly`
        # verified complete weeks retained.
        is_complete = week_id in complete_weeks
        if is_complete and len(complete_weeks) <= keep_weekly:
            continue
        prefix = f"weekly/{week_id}/"
        for rel in sorted(weeks[week_id].keys()):
            s3.delete_object(f"{prefix}{rel}")
        pruned_weeks.append(week_id)

    return {
        "latest_objects": len(latest_map),
        "latest_bytes": sum(latest_map.values()),
        "copied_week": copied_week,
        "retained_weeks": sorted(keep_set),
        "pruned_weeks": pruned_weeks,
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["gc-snapshots", "post-backup"])
    args = parser.parse_args()

    if args.command == "gc-snapshots":
        vm_url = os.environ.get(
            "VM_URL",
            "http://vmsingle-victoria-metrics.observability.svc.cluster.local:8428",
        )
        auth_key = read_snapshot_auth_key(
            os.environ.get("SNAPSHOT_AUTH_KEY_FILE", "")
        )
        max_age = int(os.environ.get("STALE_SNAPSHOT_MAX_AGE_SECONDS", "7200"))
        summary = gc_stale_snapshots(vm_url, auth_key, max_age)
        print(json.dumps({"event": "gc_snapshots", **summary}, sort_keys=True))
        return 0

    s3 = SigV4S3Client(
        endpoint=os.environ.get(
            "S3_ENDPOINT",
            "http://garage-backup.garage-operator.svc.cluster.local:3900",
        ),
        bucket=os.environ.get("S3_BUCKET", "victoria-metrics-backup"),
        region=os.environ.get("AWS_REGION", "backup"),
        access_key=os.environ["AWS_ACCESS_KEY_ID"],
        secret_key=os.environ["AWS_SECRET_ACCESS_KEY"],
    )
    keep_weekly = int(os.environ.get("WEEKLY_KEEP_COUNT", "2"))
    force_weekly = os.environ.get("FORCE_WEEKLY_COPY", "false").lower() == "true"
    summary = post_backup(s3, keep_weekly=keep_weekly, force_weekly=force_weekly)
    print(json.dumps({"event": "post_backup", **summary}, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
