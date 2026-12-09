#!/usr/bin/env python3
"""Independent alerting watchdog and health prober for VictoriaMetrics.

Runs on a stock Python 3.14 Alpine image (stdlib only) on the control plane,
independent of VMSingle and lucius. Note: resolving the VMAlertmanager Service
name still depends on cluster DNS (CoreDNS), the same dependency vmalert has.

Responsibilities (HOM-137):
  1. Independent 30s heartbeat thread posting finite-lease `Watchdog` directly
     to VMAlertmanager (never gated on VMSingle or the Kubernetes API).
  2. Probe loop every 10s (2s per-call timeout, 3 consecutive failures to fire,
     explicit recovery on clear), posting `alert_source="prober"` alerts:
       - Kubernetes API GET /api/v1/nodes/lucius (least-privilege RBAC):
           * Transport/5xx/non-200(except 404) -> `ControlPlaneAPIUnavailable`
             (never misattributed to `LuciusNotReady`; heartbeat continues).
           * Node Ready != True (or 404) -> `LuciusNotReady`.
       - VMSingle /health + scrape freshness query (`max(timestamp(up))`):
           * Unhealthy or stale > FRESHNESS_MAX_AGE_SECONDS ->
             `VictoriaMetricsUnavailable` (stays active through query/ingestion
             recovery so Alertmanager inhibition protects firing vmalert alerts).
       - Direct lucius node-exporter scrape (`LUCIUS_NODE_EXPORTER_URL`):
           * Missing `/mnt/victoria-metrics` mount -> `LuciusDataDiskMissing`
           * `node_filesystem_readonly == 1` -> `LuciusDataDiskReadOnly`
           * Free bytes < MIN_FREE_BYTES or usage > 90% -> `LuciusDataDiskLowSpace`
       - Optional VictoriaLogs health check when `VL_URL` is configured (PR 8) ->
         `VictoriaLogsUnavailable` (inactive while `VL_URL` is unset).
  3. HTTP server on METRICS_PORT (default 9102) exposing `/metrics` for VMAgent
     (`up`/absent alerts) and `/healthz` returning 503 if either worker loop
     exits or has not completed a cycle within 3 intervals.
"""

from __future__ import annotations

import json
import os
import re
import signal
import ssl
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

_PROM_LINE_RE = re.compile(
    r'^(node_filesystem_(?:readonly|avail_bytes|size_bytes))\{([^}]*)\}\s+([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)'
)
_LABEL_RE = re.compile(r'([a-zA-Z_][a-zA-Z0-9_]*)="((?:\\.|[^"\\])*)"')


def iso_utc(ts: float) -> str:
    return (
        datetime.fromtimestamp(ts, tz=timezone.utc)
        .isoformat(timespec="seconds")
        .replace("+00:00", "Z")
    )


def parse_node_fs_metrics(
    body: str, mountpoints: set[str]
) -> dict[str, dict[str, float]]:
    """Extract readonly, avail_bytes, and size_bytes for tracked mountpoints."""
    out: dict[str, dict[str, float]] = {}
    for line in body.splitlines():
        if not line or line.startswith("#"):
            continue
        m = _PROM_LINE_RE.match(line)
        if not m:
            continue
        metric, raw_labels, raw_val = m.group(1), m.group(2), m.group(3)
        labels = dict(_LABEL_RE.findall(raw_labels))
        mp = labels.get("mountpoint")
        if mp not in mountpoints:
            continue
        try:
            val = float(raw_val)
        except ValueError:
            continue
        out.setdefault(mp, {})[metric] = val
    return out


@dataclass
class AlertState:
    name: str
    severity: str
    summary: str
    fail_threshold: int = 3
    clear_threshold: int = 1
    fail_streak: int = 0
    ok_streak: int = 0
    active: bool = False
    starts_at: float | None = None
    last_detail: str = ""
    extra_labels: dict[str, str] = field(default_factory=dict)

    def record_failure(self, detail: str, now: float) -> tuple[bool, bool]:
        """Return (is_active, changed_to_resolved=False)."""
        self.ok_streak = 0
        self.fail_streak += 1
        self.last_detail = detail
        if not self.active and self.fail_streak >= self.fail_threshold:
            self.active = True
            self.starts_at = now
        return self.active, False

    def record_success(self, detail: str = "") -> tuple[bool, bool]:
        """Return (is_active, just_resolved)."""
        self.fail_streak = 0
        self.ok_streak += 1
        if detail:
            self.last_detail = detail
        if self.active and self.ok_streak >= self.clear_threshold:
            self.active = False
            return False, True
        return self.active, False

    def to_alertmanager_payload(
        self, now: float, lease_seconds: int, resolved: bool = False
    ) -> dict[str, Any]:
        labels = {
            "alertname": self.name,
            "severity": self.severity,
            "alert_source": "prober",
            **self.extra_labels,
        }
        starts = self.starts_at if self.starts_at is not None else now
        ends = now if resolved else now + lease_seconds
        return {
            "labels": labels,
            "annotations": {
                "summary": self.summary,
                "description": self.last_detail or self.summary,
            },
            "startsAt": iso_utc(starts),
            "endsAt": iso_utc(ends),
        }


class Prober:
    def __init__(self, env: dict[str, str] | None = None) -> None:
        cfg = env if env is not None else dict(os.environ)
        self.alertmanager_url = cfg.get(
            "ALERTMANAGER_URL",
            "http://vmalertmanager-victoria-metrics.observability.svc.cluster.local:9093",
        ).rstrip("/")
        self.vm_url = cfg.get(
            "VM_URL",
            "http://vmsingle-victoria-metrics.observability.svc.cluster.local:8428",
        ).rstrip("/")
        self.vl_url = cfg.get("VL_URL", "").strip().rstrip("/")
        self.k8s_api_url = cfg.get(
            "K8S_API_URL", "https://kubernetes.default.svc"
        ).rstrip("/")
        self.target_node = cfg.get("TARGET_NODE", "lucius")
        self.lucius_exporter_url = cfg.get(
            "LUCIUS_NODE_EXPORTER_URL", ""
        ).strip()
        self.k8s_token_path = Path(
            cfg.get(
                "K8S_TOKEN_PATH",
                "/var/run/secrets/kubernetes.io/serviceaccount/token",
            )
        )
        self.k8s_ca_path = Path(
            cfg.get(
                "K8S_CA_PATH",
                "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt",
            )
        )
        self.http_timeout = float(cfg.get("HTTP_TIMEOUT_SECONDS", "2.0"))
        self.heartbeat_interval = float(
            cfg.get("HEARTBEAT_INTERVAL_SECONDS", "30")
        )
        self.probe_interval = float(cfg.get("PROBE_INTERVAL_SECONDS", "10"))
        self.alert_lease_seconds = int(cfg.get("ALERT_LEASE_SECONDS", "180"))
        self.fail_threshold = int(cfg.get("FAIL_THRESHOLD", "3"))
        self.vm_clear_threshold = int(cfg.get("VM_CLEAR_THRESHOLD", "2"))
        self.freshness_max_age = float(
            cfg.get("FRESHNESS_MAX_AGE_SECONDS", "180")
        )
        self.min_free_bytes = int(
            cfg.get("METRICS_DISK_MIN_FREE_BYTES", str(5 * 1024**3))
        )
        self.max_used_ratio = float(cfg.get("METRICS_DISK_MAX_USED_RATIO", "0.90"))
        self.metrics_mount = cfg.get("METRICS_MOUNTPOINT", "/mnt/victoria-metrics")
        self.logs_mount = cfg.get("LOGS_MOUNTPOINT", "/mnt/victoria-logs")
        self.check_logs_mount = cfg.get("CHECK_LOGS_MOUNT", "false").lower() == "true"
        self.metrics_port = int(cfg.get("METRICS_PORT", "9102"))

        self.start_time = time.time()
        self.start_mono = time.monotonic()
        self.stop_event = threading.Event()
        self.lock = threading.Lock()

        # Loop liveness timestamps (monotonic seconds) checked by /healthz.
        self.last_heartbeat_cycle_mono: float | None = None
        self.last_probe_cycle_mono: float | None = None
        self._hb_thread: threading.Thread | None = None
        self._probe_thread: threading.Thread | None = None

        self.heartbeat_last_success: float = 0.0
        self.heartbeat_failures: int = 0
        self.check_ok: dict[str, int] = {
            "k8s_api": 1,
            "lucius_node": 1,
            "victoria_metrics": 1,
            "lucius_disk": 1,
        }
        if self.vl_url:
            self.check_ok["victoria_logs"] = 1
        self.disk_avail: dict[str, float] = {}
        self.disk_readonly: dict[str, float] = {}

        self.alerts: dict[str, AlertState] = {
            "ControlPlaneAPIUnavailable": AlertState(
                name="ControlPlaneAPIUnavailable",
                severity="critical",
                summary="Kubernetes API server is unreachable from victoria-metrics-prober",
                fail_threshold=self.fail_threshold,
            ),
            "LuciusNotReady": AlertState(
                name="LuciusNotReady",
                severity="critical",
                summary=f"Node {self.target_node} is NotReady",
                fail_threshold=self.fail_threshold,
                extra_labels={"node": self.target_node},
            ),
            "VictoriaMetricsUnavailable": AlertState(
                name="VictoriaMetricsUnavailable",
                severity="critical",
                summary="VMSingle is unhealthy or scrape ingestion is stale",
                fail_threshold=self.fail_threshold,
                clear_threshold=self.vm_clear_threshold,
            ),
            "LuciusDataDiskMissing": AlertState(
                name="LuciusDataDiskMissing",
                severity="critical",
                summary=f"Dedicated data mount {self.metrics_mount} is missing on {self.target_node}",
                fail_threshold=self.fail_threshold,
                extra_labels={"node": self.target_node},
            ),
            "LuciusDataDiskReadOnly": AlertState(
                name="LuciusDataDiskReadOnly",
                severity="critical",
                summary=f"Dedicated data disk on {self.target_node} is mounted read-only",
                fail_threshold=self.fail_threshold,
                extra_labels={"node": self.target_node},
            ),
            "LuciusDataDiskLowSpace": AlertState(
                name="LuciusDataDiskLowSpace",
                severity="critical",
                summary=f"Dedicated metrics disk {self.metrics_mount} on {self.target_node} is critically low on space",
                fail_threshold=self.fail_threshold,
                extra_labels={"node": self.target_node},
            ),
        }
        if self.vl_url:
            self.alerts["VictoriaLogsUnavailable"] = AlertState(
                name="VictoriaLogsUnavailable",
                severity="critical",
                summary="VLSingle is unhealthy",
                fail_threshold=self.fail_threshold,
            )

    def _http_get(
        self,
        url: str,
        headers: dict[str, str] | None = None,
        ssl_context: ssl.SSLContext | None = None,
    ) -> tuple[int, str]:
        req = urllib.request.Request(url, headers=headers or {}, method="GET")
        with urllib.request.urlopen(
            req, timeout=self.http_timeout, context=ssl_context
        ) as resp:
            return resp.status, resp.read().decode("utf-8", errors="replace")

    def post_alerts(self, payload: list[dict[str, Any]]) -> bool:
        if not payload:
            return True
        data = json.dumps(payload).encode("utf-8")
        req = urllib.request.Request(
            f"{self.alertmanager_url}/api/v2/alerts",
            data=data,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=self.http_timeout) as resp:
                return 200 <= resp.status < 300
        except Exception as exc:
            self._log("alertmanager_post_error", error=str(exc), count=len(payload))
            return False

    def _log(self, event: str, **fields: Any) -> None:
        record = {"ts": iso_utc(time.time()), "event": event, **fields}
        print(json.dumps(record, sort_keys=True), flush=True)

    def check_health(self, now_mono: float | None = None) -> tuple[bool, dict[str, Any]]:
        """Fail if either worker thread died or stalled past 3 loop intervals."""
        now = now_mono if now_mono is not None else time.monotonic()
        problems: list[str] = []

        with self.lock:
            hb_last = self.last_heartbeat_cycle_mono
            probe_last = self.last_probe_cycle_mono
            hb_thread = self._hb_thread
            probe_thread = self._probe_thread

        if hb_thread is not None and not hb_thread.is_alive():
            problems.append("watchdog-heartbeat thread is not alive")
        if probe_thread is not None and not probe_thread.is_alive():
            problems.append("health-prober thread is not alive")

        hb_limit = 3.0 * self.heartbeat_interval
        if hb_last is None:
            if (now - self.start_mono) > hb_limit:
                problems.append(
                    f"watchdog-heartbeat has not completed a cycle in {now - self.start_mono:.1f}s"
                )
        elif (now - hb_last) > hb_limit:
            problems.append(
                f"watchdog-heartbeat stalled ({now - hb_last:.1f}s > {hb_limit:.1f}s)"
            )

        probe_limit = 3.0 * self.probe_interval
        if probe_last is None:
            if (now - self.start_mono) > probe_limit:
                problems.append(
                    f"health-prober has not completed a cycle in {now - self.start_mono:.1f}s"
                )
        elif (now - probe_last) > probe_limit:
            problems.append(
                f"health-prober stalled ({now - probe_last:.1f}s > {probe_limit:.1f}s)"
            )

        detail: dict[str, Any] = {
            "ok": len(problems) == 0,
            "problems": problems,
            "heartbeat_age_s": None if hb_last is None else round(now - hb_last, 2),
            "probe_age_s": None if probe_last is None else round(now - probe_last, 2),
        }
        return len(problems) == 0, detail

    def send_watchdog(self, now: float | None = None) -> bool:
        ts = now if now is not None else time.time()
        payload = [
            {
                "labels": {
                    "alertname": "Watchdog",
                    "severity": "none",
                    "alert_source": "prober",
                },
                "annotations": {
                    "summary": "Alerting pipeline heartbeat from victoria-metrics-prober",
                    "description": (
                        "Posted every 30s directly to VMAlertmanager with a finite "
                        f"{self.alert_lease_seconds}s lease, independent of VMSingle "
                        "and the Kubernetes API."
                    ),
                },
                "startsAt": iso_utc(self.start_time),
                "endsAt": iso_utc(ts + self.alert_lease_seconds),
            }
        ]
        ok = self.post_alerts(payload)
        with self.lock:
            self.last_heartbeat_cycle_mono = time.monotonic()
            if ok:
                self.heartbeat_last_success = ts
            else:
                self.heartbeat_failures += 1
        return ok

    def check_k8s_and_lucius(self) -> tuple[tuple[bool, str], tuple[bool | None, str]]:
        """Return ((api_ok, api_detail), (lucius_ok_or_None, lucius_detail))."""
        headers: dict[str, str] = {"Accept": "application/json"}
        if self.k8s_token_path.exists():
            token = self.k8s_token_path.read_text(encoding="utf-8").strip()
            headers["Authorization"] = f"Bearer {token}"
        ssl_ctx: ssl.SSLContext | None = None
        if self.k8s_api_url.startswith("https://"):
            if self.k8s_ca_path.exists():
                ssl_ctx = ssl.create_default_context(cafile=str(self.k8s_ca_path))
            else:
                ssl_ctx = ssl.create_default_context()

        url = f"{self.k8s_api_url}/api/v1/nodes/{urllib.parse.quote(self.target_node)}"
        try:
            status, body = self._http_get(url, headers=headers, ssl_context=ssl_ctx)
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                return (True, "API reachable"), (
                    False,
                    f"Node {self.target_node} returned 404 Not Found from Kubernetes API",
                )
            return (
                False,
                f"Kubernetes API returned HTTP {exc.code} for /api/v1/nodes/{self.target_node}",
            ), (None, "skipped while API unavailable")
        except Exception as exc:
            return (
                False,
                f"Kubernetes API request failed: {exc}",
            ), (None, "skipped while API unavailable")

        if status != 200:
            return (False, f"Kubernetes API returned HTTP {status}"), (
                None,
                "skipped while API unavailable",
            )

        try:
            node = json.loads(body)
            conditions = node.get("status", {}).get("conditions", [])
        except Exception as exc:
            return (False, f"Invalid Node JSON from Kubernetes API: {exc}"), (
                None,
                "skipped while API unavailable",
            )

        ready = next((c for c in conditions if c.get("type") == "Ready"), None)
        if ready and ready.get("status") == "True":
            return (True, "API reachable"), (
                True,
                f"Node {self.target_node} Ready=True",
            )
        reason = ready.get("reason", "Unknown") if ready else "MissingReadyCondition"
        status_str = ready.get("status", "Unknown") if ready else "Missing"
        return (True, "API reachable"), (
            False,
            f"Node {self.target_node} Ready={status_str} (reason: {reason})",
        )

    def check_victoria_metrics(self, now: float) -> tuple[bool, str]:
        try:
            status, body = self._http_get(f"{self.vm_url}/health")
            if status != 200:
                return False, f"VMSingle /health returned HTTP {status}"
        except Exception as exc:
            return False, f"VMSingle /health unreachable: {exc}"

        query = urllib.parse.urlencode({"query": "max(timestamp(up))"})
        try:
            status, body = self._http_get(f"{self.vm_url}/api/v1/query?{query}")
            if status != 200:
                return False, f"VMSingle /api/v1/query returned HTTP {status}"
            parsed = json.loads(body)
            if parsed.get("status") != "success":
                return False, f"VMSingle query status={parsed.get('status')!r}"
            results = parsed.get("data", {}).get("result", [])
            if not results:
                return False, "VMSingle returned no `up` samples (scrape ingestion empty)"
            sample_ts = float(results[0]["value"][1])
            age = now - sample_ts
            if age > self.freshness_max_age:
                return (
                    False,
                    f"VMSingle newest `up` sample is {age:.0f}s old (limit {self.freshness_max_age:.0f}s)",
                )
            return True, f"VMSingle healthy; newest `up` sample {age:.0f}s old"
        except Exception as exc:
            return False, f"VMSingle freshness query failed: {exc}"

    def check_victoria_logs(self) -> tuple[bool, str]:
        try:
            status, _ = self._http_get(f"{self.vl_url}/health")
            if status != 200:
                return False, f"VLSingle /health returned HTTP {status}"
            return True, "VLSingle healthy"
        except Exception as exc:
            return False, f"VLSingle /health unreachable: {exc}"

    def check_lucius_disks(
        self,
    ) -> dict[str, tuple[bool | None, str]]:
        """Directly scrape lucius node-exporter for mount presence, ro, and space."""
        if not self.lucius_exporter_url:
            return {
                "LuciusDataDiskMissing": (None, "disabled"),
                "LuciusDataDiskReadOnly": (None, "disabled"),
                "LuciusDataDiskLowSpace": (None, "disabled"),
            }

        tracked = {self.metrics_mount}
        if self.check_logs_mount:
            tracked.add(self.logs_mount)

        try:
            status, body = self._http_get(self.lucius_exporter_url)
            if status != 200:
                return {
                    "LuciusDataDiskMissing": (None, f"node-exporter HTTP {status}"),
                    "LuciusDataDiskReadOnly": (None, f"node-exporter HTTP {status}"),
                    "LuciusDataDiskLowSpace": (None, f"node-exporter HTTP {status}"),
                }
        except Exception as exc:
            return {
                "LuciusDataDiskMissing": (None, f"node-exporter unreachable: {exc}"),
                "LuciusDataDiskReadOnly": (None, f"node-exporter unreachable: {exc}"),
                "LuciusDataDiskLowSpace": (None, f"node-exporter unreachable: {exc}"),
            }

        fs = parse_node_fs_metrics(body, tracked)
        with self.lock:
            for mp, vals in fs.items():
                if "node_filesystem_avail_bytes" in vals:
                    self.disk_avail[mp] = vals["node_filesystem_avail_bytes"]
                if "node_filesystem_readonly" in vals:
                    self.disk_readonly[mp] = vals["node_filesystem_readonly"]

        missing = sorted(mp for mp in tracked if mp not in fs)
        ro_mounts = sorted(
            mp
            for mp, vals in fs.items()
            if vals.get("node_filesystem_readonly", 0.0) >= 1.0
        )

        low_details: list[str] = []
        mvals = fs.get(self.metrics_mount)
        if mvals:
            avail = mvals.get("node_filesystem_avail_bytes", 0.0)
            size = mvals.get("node_filesystem_size_bytes", 0.0)
            used_ratio = (1.0 - avail / size) if size > 0 else 1.0
            if avail < self.min_free_bytes or used_ratio > self.max_used_ratio:
                low_details.append(
                    f"{self.metrics_mount}: {avail / (1024**3):.2f} GiB free "
                    f"({used_ratio * 100:.1f}% used)"
                )

        return {
            "LuciusDataDiskMissing": (
                len(missing) == 0,
                f"Missing data mounts on {self.target_node}: {', '.join(missing)}"
                if missing
                else "All tracked data mounts present",
            ),
            "LuciusDataDiskReadOnly": (
                len(ro_mounts) == 0,
                f"Read-only data mounts on {self.target_node}: {', '.join(ro_mounts)}"
                if ro_mounts
                else "All tracked data mounts read-write",
            ),
            "LuciusDataDiskLowSpace": (
                len(low_details) == 0,
                "; ".join(low_details) if low_details else "Metrics disk headroom OK",
            ),
        }

    def run_probe_cycle(self, now: float | None = None) -> list[dict[str, Any]]:
        ts = now if now is not None else time.time()
        to_send: list[dict[str, Any]] = []

        def apply(alert_name: str, ok: bool | None, detail: str) -> None:
            state = self.alerts[alert_name]
            if ok is None:
                if state.active:
                    to_send.append(
                        state.to_alertmanager_payload(ts, self.alert_lease_seconds)
                    )
                return
            if ok:
                active, resolved = state.record_success(detail)
                if resolved:
                    self._log("alert_resolved", alert=alert_name, detail=detail)
                    to_send.append(
                        state.to_alertmanager_payload(
                            ts, self.alert_lease_seconds, resolved=True
                        )
                    )
                elif active:
                    to_send.append(
                        state.to_alertmanager_payload(ts, self.alert_lease_seconds)
                    )
            else:
                was_active = state.active
                active, _ = state.record_failure(detail, ts)
                if active:
                    if not was_active:
                        self._log("alert_firing", alert=alert_name, detail=detail)
                    to_send.append(
                        state.to_alertmanager_payload(ts, self.alert_lease_seconds)
                    )

        (api_ok, api_detail), (lucius_ok, lucius_detail) = self.check_k8s_and_lucius()
        vm_ok, vm_detail = self.check_victoria_metrics(ts)
        disk_results = self.check_lucius_disks()
        vl_result = self.check_victoria_logs() if self.vl_url else None

        with self.lock:
            self.check_ok["k8s_api"] = 1 if api_ok else 0
            if lucius_ok is not None:
                self.check_ok["lucius_node"] = 1 if lucius_ok else 0
            self.check_ok["victoria_metrics"] = 1 if vm_ok else 0
            disk_all_ok = all(r[0] is not False for r in disk_results.values())
            self.check_ok["lucius_disk"] = 1 if disk_all_ok else 0
            if vl_result is not None:
                self.check_ok["victoria_logs"] = 1 if vl_result[0] else 0

            apply("ControlPlaneAPIUnavailable", api_ok, api_detail)
            apply("LuciusNotReady", lucius_ok, lucius_detail)
            apply("VictoriaMetricsUnavailable", vm_ok, vm_detail)
            for name, (ok, detail) in disk_results.items():
                apply(name, ok, detail)
            if vl_result is not None:
                apply("VictoriaLogsUnavailable", vl_result[0], vl_result[1])
            self.last_probe_cycle_mono = time.monotonic()

        if to_send:
            self.post_alerts(to_send)
        return to_send

    def render_metrics(self) -> str:
        lines: list[str] = [
            "# HELP victoria_metrics_prober_check_ok 1 if the last probe succeeded, 0 otherwise.",
            "# TYPE victoria_metrics_prober_check_ok gauge",
        ]
        with self.lock:
            for check, val in sorted(self.check_ok.items()):
                lines.append(
                    f'victoria_metrics_prober_check_ok{{check="{check}"}} {val}'
                )
            lines.extend(
                [
                    "# HELP victoria_metrics_prober_alert_active 1 if the prober alert is currently active.",
                    "# TYPE victoria_metrics_prober_alert_active gauge",
                ]
            )
            for name, state in sorted(self.alerts.items()):
                lines.append(
                    f'victoria_metrics_prober_alert_active{{alertname="{name}"}} '
                    f"{1 if state.active else 0}"
                )
            lines.extend(
                [
                    "# HELP victoria_metrics_prober_heartbeat_last_success_timestamp_seconds Unix timestamp of last successful Watchdog POST.",
                    "# TYPE victoria_metrics_prober_heartbeat_last_success_timestamp_seconds gauge",
                    f"victoria_metrics_prober_heartbeat_last_success_timestamp_seconds {self.heartbeat_last_success:.3f}",
                    "# HELP victoria_metrics_prober_heartbeat_failures_total Failed Watchdog POSTs to VMAlertmanager.",
                    "# TYPE victoria_metrics_prober_heartbeat_failures_total counter",
                    f"victoria_metrics_prober_heartbeat_failures_total {self.heartbeat_failures}",
                ]
            )
            if self.disk_avail:
                lines.extend(
                    [
                        "# HELP victoria_metrics_prober_lucius_disk_avail_bytes Available bytes seen directly on lucius data mounts.",
                        "# TYPE victoria_metrics_prober_lucius_disk_avail_bytes gauge",
                    ]
                )
                for mp, val in sorted(self.disk_avail.items()):
                    lines.append(
                        f'victoria_metrics_prober_lucius_disk_avail_bytes{{mountpoint="{mp}"}} {val:.0f}'
                    )
            if self.disk_readonly:
                lines.extend(
                    [
                        "# HELP victoria_metrics_prober_lucius_disk_readonly 1 if lucius data mount is read-only.",
                        "# TYPE victoria_metrics_prober_lucius_disk_readonly gauge",
                    ]
                )
                for mp, val in sorted(self.disk_readonly.items()):
                    lines.append(
                        f'victoria_metrics_prober_lucius_disk_readonly{{mountpoint="{mp}"}} {val:.0f}'
                    )
        return "\n".join(lines) + "\n"

    def _heartbeat_loop(self) -> None:
        while not self.stop_event.is_set():
            try:
                self.send_watchdog()
            except Exception as exc:
                self._log("heartbeat_cycle_error", error=str(exc))
            self.stop_event.wait(self.heartbeat_interval)

    def _probe_loop(self) -> None:
        while not self.stop_event.is_set():
            try:
                self.run_probe_cycle()
            except Exception as exc:
                self._log("probe_cycle_error", error=str(exc))
            self.stop_event.wait(self.probe_interval)

    def make_http_server(
        self, host: str = "0.0.0.0", port: int | None = None
    ) -> ThreadingHTTPServer:
        prober = self

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                if self.path == "/healthz":
                    healthy, detail = prober.check_health()
                    body = (json.dumps(detail, sort_keys=True) + "\n").encode("utf-8")
                    self.send_response(200 if healthy else 503)
                    self.send_header("Content-Type", "application/json; charset=utf-8")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                elif self.path == "/metrics":
                    body = prober.render_metrics().encode("utf-8")
                    self.send_response(200)
                    self.send_header(
                        "Content-Type", "text/plain; version=0.0.4; charset=utf-8"
                    )
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(404)
                    self.end_headers()

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

        bind_port = self.metrics_port if port is None else port
        return ThreadingHTTPServer((host, bind_port), Handler)

    def serve(self) -> None:
        server = self.make_http_server()
        self._hb_thread = threading.Thread(
            target=self._heartbeat_loop, name="watchdog-heartbeat", daemon=True
        )
        self._probe_thread = threading.Thread(
            target=self._probe_loop, name="health-prober", daemon=True
        )
        self._hb_thread.start()
        self._probe_thread.start()

        def handle_signal(signum: int, _frame: Any) -> None:
            self._log("shutdown_signal", signum=signum)
            self.stop_event.set()
            threading.Thread(target=server.shutdown, daemon=True).start()

        signal.signal(signal.SIGTERM, handle_signal)
        signal.signal(signal.SIGINT, handle_signal)

        self._log(
            "prober_started",
            port=self.metrics_port,
            alertmanager_url=self.alertmanager_url,
            vm_url=self.vm_url,
            vl_enabled=bool(self.vl_url),
            lucius_exporter_enabled=bool(self.lucius_exporter_url),
        )
        try:
            server.serve_forever()
        finally:
            self.stop_event.set()
            server.server_close()


def main() -> int:
    Prober().serve()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
