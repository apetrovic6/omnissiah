#!/usr/bin/env python3
"""Unit and contract tests for _prober.py and _backup-helper.py (HOM-137),
and the heading anchors of _runbook-check.py (HOM-85).

Uses Python stdlib only so it runs cleanly inside `nix flake check`
(`checks.<system>.victoria-metrics-shadow`) as well as directly via `python3`.
When `VMBACKUP_BIN` is set, also exercises the real `vmbackup` binary against a
loopback snapshot auth server and `-origin` copy target.
"""

from __future__ import annotations

import datetime as dt
import http.server
import importlib.util
import json
import os
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent


def _load_module(name: str, filename: str) -> Any:
    spec = importlib.util.spec_from_file_location(name, HERE / filename)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    # Register before exec so @dataclass resolves __module__ annotations cleanly.
    import sys

    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


prober_mod = _load_module("vm_prober", "_prober.py")
backup_mod = _load_module("vm_backup_helper", "_backup-helper.py")
runbook_mod = _load_module("vm_runbook_check", "_runbook-check.py")


class _MockState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.am_status = 200
        self.am_posts: list[list[dict[str, Any]]] = []
        self.k8s_status = 200
        self.k8s_node_ready = "True"
        self.vm_health_status = 200
        self.vl_health_status = 200
        self.vm_up_ts: float = 1_700_000_000.0
        self.vm_empty_result = False
        self.exporter_status = 200
        self.exporter_body = ""


def _start_mock_prober_server(
    state: _MockState,
) -> tuple[http.server.ThreadingHTTPServer, str]:
    class Handler(http.server.BaseHTTPRequestHandler):
        def _send(self, code: int, body: bytes, content_type: str) -> None:
            self.send_response(code)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self) -> None:  # noqa: N802
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length)
            if self.path == "/api/v2/alerts":
                with state.lock:
                    code = state.am_status
                    if code == 200:
                        state.am_posts.append(json.loads(raw.decode("utf-8")))
                self._send(code, b"{}", "application/json")
                return
            self._send(404, b"not found", "text/plain")

        def do_GET(self) -> None:  # noqa: N802
            parsed = urllib.parse.urlsplit(self.path)
            if parsed.path == "/api/v1/nodes/lucius":
                with state.lock:
                    code = state.k8s_status
                    ready = state.k8s_node_ready
                if code != 200:
                    self._send(code, b'{"message":"err"}', "application/json")
                    return
                body = json.dumps(
                    {
                        "metadata": {"name": "lucius"},
                        "status": {
                            "conditions": [
                                {"type": "Ready", "status": ready, "reason": "KubeletReady"}
                            ]
                        },
                    }
                ).encode("utf-8")
                self._send(200, body, "application/json")
                return

            if parsed.path == "/health":
                with state.lock:
                    code = state.vm_health_status
                self._send(code, b"OK" if code == 200 else b"ERR", "text/plain")
                return

            if parsed.path == "/vl/health":
                with state.lock:
                    code = state.vl_health_status
                self._send(code, b"OK" if code == 200 else b"ERR", "text/plain")
                return

            if parsed.path == "/api/v1/query":
                with state.lock:
                    empty = state.vm_empty_result
                    ts = state.vm_up_ts
                result = [] if empty else [{"metric": {}, "value": [ts, str(ts)]}]
                body = json.dumps(
                    {"status": "success", "data": {"resultType": "vector", "result": result}}
                ).encode("utf-8")
                self._send(200, body, "application/json")
                return

            if parsed.path == "/node-metrics":
                with state.lock:
                    code = state.exporter_status
                    text = state.exporter_body
                self._send(code, text.encode("utf-8"), "text/plain")
                return

            self._send(404, b"not found", "text/plain")

        def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
            return

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, f"http://127.0.0.1:{srv.server_address[1]}"


class TestProber(unittest.TestCase):
    def setUp(self) -> None:
        self.state = _MockState()
        self.now = 1_700_000_000.0
        self.state.vm_up_ts = self.now - 10.0
        self.state.exporter_body = "\n".join(
            [
                "# HELP node_filesystem_avail_bytes avail",
                'node_filesystem_avail_bytes{device="/dev/sdb",fstype="ext4",mountpoint="/mnt/victoria-metrics"} 40000000000',
                'node_filesystem_size_bytes{device="/dev/sdb",fstype="ext4",mountpoint="/mnt/victoria-metrics"} 60000000000',
                'node_filesystem_readonly{device="/dev/sdb",fstype="ext4",mountpoint="/mnt/victoria-metrics"} 0',
                'node_filesystem_avail_bytes{device="/dev/sda",fstype="ext4",mountpoint="/"} 10000000000',
            ]
        )
        self.srv, self.base_url = _start_mock_prober_server(self.state)

    def tearDown(self) -> None:
        self.srv.shutdown()
        self.srv.server_close()

    def _make_prober(self, **overrides: str) -> Any:
        env = {
            "ALERTMANAGER_URL": self.base_url,
            "VM_URL": self.base_url,
            "K8S_API_URL": self.base_url,
            "LUCIUS_NODE_EXPORTER_URL": f"{self.base_url}/node-metrics",
            "K8S_TOKEN_PATH": "/nonexistent-token",
            "K8S_CA_PATH": "/nonexistent-ca",
            "TARGET_NODE": "lucius",
            "HTTP_TIMEOUT_SECONDS": "2.0",
            "HEARTBEAT_INTERVAL_SECONDS": "30",
            "PROBE_INTERVAL_SECONDS": "10",
            "ALERT_LEASE_SECONDS": "180",
            "FAIL_THRESHOLD": "3",
            "VM_CLEAR_THRESHOLD": "2",
            "FRESHNESS_MAX_AGE_SECONDS": "180",
            "METRICS_DISK_MIN_FREE_BYTES": str(5 * 1024**3),
            "METRICS_DISK_MAX_USED_RATIO": "0.90",
            "METRICS_MOUNTPOINT": "/mnt/victoria-metrics",
        }
        env.update(overrides)
        return prober_mod.Prober(env=env)

    def test_parse_node_fs_metrics(self) -> None:
        parsed = prober_mod.parse_node_fs_metrics(
            self.state.exporter_body, {"/mnt/victoria-metrics"}
        )
        self.assertEqual(set(parsed.keys()), {"/mnt/victoria-metrics"})
        self.assertEqual(
            parsed["/mnt/victoria-metrics"]["node_filesystem_avail_bytes"], 4e10
        )
        self.assertEqual(
            parsed["/mnt/victoria-metrics"]["node_filesystem_readonly"], 0.0
        )

    def test_watchdog_finite_lease_and_failure_counter(self) -> None:
        p = self._make_prober()
        self.assertTrue(p.send_watchdog(now=self.now))
        self.assertEqual(len(self.state.am_posts), 1)
        alert = self.state.am_posts[0][0]
        self.assertEqual(alert["labels"]["alertname"], "Watchdog")
        self.assertEqual(alert["labels"]["alert_source"], "prober")
        self.assertEqual(alert["endsAt"], prober_mod.iso_utc(self.now + 180))
        self.assertEqual(p.heartbeat_failures, 0)

        self.state.am_status = 500
        self.assertFalse(p.send_watchdog(now=self.now + 30))
        self.assertEqual(p.heartbeat_failures, 1)

    def test_k8s_api_500_isolated_from_lucius_and_watchdog(self) -> None:
        p = self._make_prober()
        self.state.k8s_status = 500
        for i in range(3):
            sent = p.run_probe_cycle(now=self.now + i * 10)
            if i < 2:
                self.assertEqual(sent, [])
            else:
                names = [a["labels"]["alertname"] for a in sent]
                self.assertEqual(names, ["ControlPlaneAPIUnavailable"])
                self.assertEqual(sent[0]["labels"]["alert_source"], "prober")

        self.assertFalse(p.alerts["LuciusNotReady"].active)
        self.assertTrue(p.send_watchdog(now=self.now + 30))

        # Recovery emits explicit resolve with endsAt == now.
        self.state.k8s_status = 200
        resolved = p.run_probe_cycle(now=self.now + 40)
        self.assertEqual(len(resolved), 1)
        self.assertEqual(resolved[0]["labels"]["alertname"], "ControlPlaneAPIUnavailable")
        self.assertEqual(resolved[0]["endsAt"], prober_mod.iso_utc(self.now + 40))

    def test_lucius_not_ready_and_404(self) -> None:
        p = self._make_prober()
        self.state.k8s_node_ready = "False"
        for i in range(3):
            sent = p.run_probe_cycle(now=self.now + i * 10)
        self.assertEqual([a["labels"]["alertname"] for a in sent], ["LuciusNotReady"])
        self.assertFalse(p.alerts["ControlPlaneAPIUnavailable"].active)

        self.state.k8s_node_ready = "True"
        resolved = p.run_probe_cycle(now=self.now + 30)
        self.assertEqual(resolved[0]["labels"]["alertname"], "LuciusNotReady")
        self.assertEqual(resolved[0]["endsAt"], prober_mod.iso_utc(self.now + 30))

        # 404 is treated as LuciusNotReady (API answered authoritatively).
        self.state.k8s_status = 404
        for i in range(3):
            sent = p.run_probe_cycle(now=self.now + 40 + i * 10)
        self.assertEqual([a["labels"]["alertname"] for a in sent], ["LuciusNotReady"])
        self.assertFalse(p.alerts["ControlPlaneAPIUnavailable"].active)

    def test_vm_stale_and_two_cycle_clear_threshold(self) -> None:
        p = self._make_prober()
        self.state.vm_up_ts = self.now - 300.0
        for i in range(3):
            sent = p.run_probe_cycle(now=self.now + i * 10)
        self.assertEqual(
            [a["labels"]["alertname"] for a in sent], ["VictoriaMetricsUnavailable"]
        )

        # First healthy cycle keeps VictoriaMetricsUnavailable active (clear_threshold=2).
        self.state.vm_up_ts = self.now + 25.0
        first_ok = p.run_probe_cycle(now=self.now + 30)
        self.assertEqual(len(first_ok), 1)
        self.assertEqual(
            first_ok[0]["endsAt"], prober_mod.iso_utc(self.now + 30 + 180)
        )
        self.assertTrue(p.alerts["VictoriaMetricsUnavailable"].active)

        # Second consecutive healthy cycle resolves it explicitly.
        second_ok = p.run_probe_cycle(now=self.now + 40)
        self.assertEqual(len(second_ok), 1)
        self.assertEqual(second_ok[0]["endsAt"], prober_mod.iso_utc(self.now + 40))
        self.assertFalse(p.alerts["VictoriaMetricsUnavailable"].active)

    def test_lucius_disk_missing_readonly_and_low_space(self) -> None:
        p = self._make_prober()

        # Missing mount.
        self.state.exporter_body = (
            'node_filesystem_avail_bytes{mountpoint="/"} 10000000000\n'
        )
        for i in range(3):
            sent = p.run_probe_cycle(now=self.now + i * 10)
        self.assertEqual(
            [a["labels"]["alertname"] for a in sent], ["LuciusDataDiskMissing"]
        )

        # Read-only + low space.
        self.state.exporter_body = "\n".join(
            [
                'node_filesystem_avail_bytes{mountpoint="/mnt/victoria-metrics"} 1000000000',
                'node_filesystem_size_bytes{mountpoint="/mnt/victoria-metrics"} 60000000000',
                'node_filesystem_readonly{mountpoint="/mnt/victoria-metrics"} 1',
            ]
        )
        for i in range(3):
            sent = p.run_probe_cycle(now=self.now + 30 + i * 10)
        names = sorted(a["labels"]["alertname"] for a in sent)
        self.assertEqual(names, ["LuciusDataDiskLowSpace", "LuciusDataDiskReadOnly"])

    def test_logs_health_and_mount_alerts_clear_independently(self) -> None:
        p = self._make_prober(
            VL_URL=f"{self.base_url}/vl", CHECK_LOGS_MOUNT="true"
        )
        self.state.vl_health_status = 503
        for step in range(3):
            sent = p.run_probe_cycle(now=self.now + step * 10)
        firing = {a["labels"]["alertname"]: a for a in sent}
        self.assertEqual(
            set(firing), {"LuciusDataDiskMissing", "VictoriaLogsUnavailable"}
        )
        self.assertIn(
            "/mnt/victoria-logs",
            firing["LuciusDataDiskMissing"]["annotations"]["description"],
        )

        self.state.vl_health_status = 200
        now = self.now + 30
        sent = p.run_probe_cycle(now=now)
        ends = {a["labels"]["alertname"]: a["endsAt"] for a in sent}
        self.assertEqual(
            ends,
            {
                "LuciusDataDiskMissing": prober_mod.iso_utc(now + 180),
                "VictoriaLogsUnavailable": prober_mod.iso_utc(now),
            },
        )

        self.state.exporter_body += (
            '\nnode_filesystem_avail_bytes{mountpoint="/mnt/victoria-logs"} 40000000000'
            '\nnode_filesystem_size_bytes{mountpoint="/mnt/victoria-logs"} 40000000000'
            '\nnode_filesystem_readonly{mountpoint="/mnt/victoria-logs"} 0'
        )
        now += 10
        sent = p.run_probe_cycle(now=now)
        self.assertEqual(
            [(a["labels"]["alertname"], a["endsAt"]) for a in sent],
            [("LuciusDataDiskMissing", prober_mod.iso_utc(now))],
        )

    def test_healthz_detects_stall_and_dead_threads(self) -> None:
        p = self._make_prober(
            HEARTBEAT_INTERVAL_SECONDS="10", PROBE_INTERVAL_SECONDS="5"
        )
        # Immediately after startup (within 3 intervals) -> healthy.
        ok, detail = p.check_health(now_mono=p.start_mono + 2.0)
        self.assertTrue(ok, detail)

        # No cycles after > 3 * probe_interval -> unhealthy.
        ok, detail = p.check_health(now_mono=p.start_mono + 20.0)
        self.assertFalse(ok)
        self.assertTrue(any("health-prober" in m for m in detail["problems"]))

        # Record completed cycles -> healthy.
        p.send_watchdog(now=self.now)
        p.run_probe_cycle(now=self.now)
        now_m = time.monotonic()
        ok, detail = p.check_health(now_mono=now_m + 1.0)
        self.assertTrue(ok, detail)

        # Stalled heartbeat past 3 * 10s = 30s -> unhealthy.
        ok, detail = p.check_health(now_mono=now_m + 35.0)
        self.assertFalse(ok)
        self.assertTrue(any("watchdog-heartbeat stalled" in m for m in detail["problems"]))

        # Dead thread -> unhealthy even if timestamps are fresh.
        dead = threading.Thread(target=lambda: None)
        dead.start()
        dead.join()
        p._hb_thread = dead
        ok, detail = p.check_health(now_mono=now_m + 1.0)
        self.assertFalse(ok)
        self.assertIn("watchdog-heartbeat thread is not alive", detail["problems"])

    def test_http_healthz_and_metrics_endpoints(self) -> None:
        p = self._make_prober(
            HEARTBEAT_INTERVAL_SECONDS="0.2",
            PROBE_INTERVAL_SECONDS="0.2",
            METRICS_PORT="0",
        )
        # Exercise the real production /healthz + /metrics HTTP handler.
        p.send_watchdog(now=self.now)
        p.run_probe_cycle(now=self.now)

        srv = p.make_http_server(host="127.0.0.1", port=0)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            url = f"http://127.0.0.1:{srv.server_address[1]}"
            with urllib.request.urlopen(f"{url}/healthz", timeout=2) as resp:
                self.assertEqual(resp.status, 200)
                self.assertTrue(json.loads(resp.read().decode("utf-8"))["ok"])
            with urllib.request.urlopen(f"{url}/metrics", timeout=2) as resp:
                self.assertEqual(resp.status, 200)
                text = resp.read().decode("utf-8")
                self.assertIn('victoria_metrics_prober_check_ok{check="k8s_api"} 1', text)
                self.assertIn("victoria_metrics_prober_heartbeat_failures_total 0", text)

            # Simulate a stalled probe loop -> /healthz must return HTTP 503.
            p.last_probe_cycle_mono = time.monotonic() - 10.0
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                urllib.request.urlopen(f"{url}/healthz", timeout=2)
            self.assertEqual(ctx.exception.code, 503)
        finally:
            srv.shutdown()
            srv.server_close()


class TestBackupHelper(unittest.TestCase):
    def test_read_snapshot_auth_key_fails_closed(self) -> None:
        with self.assertRaises(RuntimeError):
            backup_mod.read_snapshot_auth_key("")
        with tempfile.TemporaryDirectory() as tmp:
            empty_path = Path(tmp) / "empty"
            empty_path.write_text("   \n", encoding="utf-8")
            with self.assertRaises(RuntimeError):
                backup_mod.read_snapshot_auth_key(str(empty_path))

            valid_path = Path(tmp) / "key"
            valid_path.write_text("  supersecret123 \n", encoding="utf-8")
            self.assertEqual(
                backup_mod.read_snapshot_auth_key(str(valid_path)), "supersecret123"
            )

    def test_gc_stale_snapshots_enforces_auth_and_age(self) -> None:
        expected_key = "test-auth-key-01"
        deleted: list[str] = []
        snapshots = [
            "20261209010000-00000001",  # 3h old -> delete
            "20261209033000-00000002",  # 30m old -> keep
            "manual-keep-me",           # non-timestamp -> keep
        ]

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                parsed = urllib.parse.urlsplit(self.path)
                qs = urllib.parse.parse_qs(parsed.query)
                if qs.get("authKey") != [expected_key]:
                    self.send_response(401)
                    self.end_headers()
                    return
                if parsed.path == "/snapshot/list":
                    body = json.dumps(
                        {"status": "ok", "snapshots": snapshots}
                    ).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                self.send_response(404)
                self.end_headers()

            def do_POST(self) -> None:  # noqa: N802
                parsed = urllib.parse.urlsplit(self.path)
                qs = urllib.parse.parse_qs(parsed.query)
                if qs.get("authKey") != [expected_key]:
                    self.send_response(401)
                    self.end_headers()
                    return
                if parsed.path == "/snapshot/delete":
                    snap = qs["snapshot"][0]
                    deleted.append(snap)
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(b'{"status":"ok"}')
                    return
                self.send_response(404)
                self.end_headers()

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            url = f"http://127.0.0.1:{srv.server_address[1]}"
            now = dt.datetime(2026, 12, 9, 4, 0, 0, tzinfo=dt.timezone.utc)
            res = backup_mod.gc_stale_snapshots(url, expected_key, 7200, now=now)
            self.assertEqual(res["deleted"], ["20261209010000-00000001"])
            self.assertEqual(
                res["kept"], ["20261209033000-00000002", "manual-keep-me"]
            )
            self.assertEqual(deleted, ["20261209010000-00000001"])

            # Wrong auth key must fail loudly.
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                backup_mod.gc_stale_snapshots(url, "wrong-key", 7200, now=now)
            self.assertEqual(ctx.exception.code, 401)
        finally:
            srv.shutdown()
            srv.server_close()

    def test_bootstrap_weekly_slot_seeds_once_then_noops(self) -> None:
        objects: dict[str, bytes] = {}
        requests_seen: list[tuple[str, str, str]] = []

        class S3Handler(http.server.BaseHTTPRequestHandler):
            def do_HEAD(self) -> None:  # noqa: N802
                auth = self.headers.get("Authorization", "")
                requests_seen.append(("HEAD", self.path, auth))
                if self.path in objects:
                    self.send_response(200)
                else:
                    self.send_response(404)
                self.end_headers()

            def do_PUT(self) -> None:  # noqa: N802
                auth = self.headers.get("Authorization", "")
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length)
                requests_seen.append(("PUT", self.path, auth))
                objects[self.path] = body
                self.send_response(200)
                self.end_headers()

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), S3Handler)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            endpoint = f"http://127.0.0.1:{srv.server_address[1]}"
            first = backup_mod.bootstrap_weekly_slot(
                endpoint,
                "victoria-metrics-backup",
                "backup",
                "GKTESTACCESS",
                "TESTSECRETKEY",
            )
            self.assertEqual(first["action"], "seeded")
            key_path = "/victoria-metrics-backup/weekly/current/backup_metadata.ignore"
            self.assertIn(key_path, objects)
            meta = json.loads(objects[key_path].decode("utf-8"))
            self.assertIn("created_at", meta)
            self.assertIn("completed_at", meta)
            self.assertTrue(
                requests_seen[1][2].startswith(
                    "AWS4-HMAC-SHA256 Credential=GKTESTACCESS/"
                )
            )
            self.assertIn("/backup/s3/aws4_request", requests_seen[1][2])

            second = backup_mod.bootstrap_weekly_slot(
                endpoint,
                "victoria-metrics-backup",
                "backup",
                "GKTESTACCESS",
                "TESTSECRETKEY",
            )
            self.assertEqual(second["action"], "exists")
            self.assertEqual([r[0] for r in requests_seen], ["HEAD", "PUT", "HEAD"])
        finally:
            srv.shutdown()
            srv.server_close()

    def test_vmbackup_real_binary_auth_and_origin_copy(self) -> None:
        vmbackup_bin = os.environ.get("VMBACKUP_BIN")
        if not vmbackup_bin:
            self.skipTest("VMBACKUP_BIN not set")

        expected_key = "vmbackup-e2e-auth-key"
        snap_name = "20261209033000-000000AB"
        calls: list[tuple[str, str, str]] = []

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            storage_dir = root / "storage"
            snap_part = storage_dir / "snapshots" / snap_name / "data" / "small" / "2026_12" / "part1"
            snap_part.mkdir(parents=True)
            (snap_part / "metadata.json").write_text('{"RowsCount":1}', encoding="utf-8")
            (snap_part / "values.bin").write_bytes(b"\x01\x02\x03\x04" * 64)

            dst_latest = root / "latest"
            dst_weekly = root / "weekly-current"

            class SnapHandler(http.server.BaseHTTPRequestHandler):
                def _handle(self) -> None:
                    parsed = urllib.parse.urlsplit(self.path)
                    qs = urllib.parse.parse_qs(parsed.query)
                    length = int(self.headers.get("Content-Length", "0"))
                    body = self.rfile.read(length).decode("utf-8", errors="replace")
                    if qs.get("authKey") != [expected_key]:
                        self.send_response(401)
                        self.end_headers()
                        return
                    # Small pause lets vmbackup's internal metrics listener bind cleanly.
                    time.sleep(0.05)
                    calls.append((self.command, parsed.path, body))
                    if parsed.path == "/snapshot/create":
                        payload = json.dumps(
                            {"status": "ok", "snapshot": snap_name}
                        ).encode("utf-8")
                        self.send_response(200)
                        self.send_header("Content-Type", "application/json")
                        self.send_header("Content-Length", str(len(payload)))
                        self.end_headers()
                        self.wfile.write(payload)
                        return
                    if parsed.path == "/snapshot/delete":
                        form = urllib.parse.parse_qs(body)
                        snap = form.get("snapshot", qs.get("snapshot", [""]))[0]
                        assert snap == snap_name, f"unexpected snapshot={snap!r}"
                        self.send_response(200)
                        self.send_header("Content-Type", "application/json")
                        self.end_headers()
                        self.wfile.write(b'{"status":"ok"}')
                        return
                    self.send_response(404)
                    self.end_headers()

                def do_GET(self) -> None:  # noqa: N802
                    self._handle()

                def do_POST(self) -> None:  # noqa: N802
                    self._handle()

                def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                    return

            srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), SnapHandler)
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            try:
                base = f"http://127.0.0.1:{srv.server_address[1]}"
                # 1. Authenticated snapshot backup succeeds.
                proc = subprocess.run(
                    [
                        vmbackup_bin,
                        f"-storageDataPath={storage_dir}",
                        f"-snapshot.createURL={base}/snapshot/create?authKey={expected_key}",
                        f"-snapshot.deleteURL={base}/snapshot/delete?authKey={expected_key}",
                        f"-dst=fs://{dst_latest}",
                        "-httpListenAddr=127.0.0.1:0",
                    ],
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                self.assertEqual(
                    proc.returncode,
                    0,
                    f"vmbackup failed:\nstdout={proc.stdout}\nstderr={proc.stderr}",
                )
                self.assertEqual([c[1] for c in calls], ["/snapshot/create", "/snapshot/delete"])
                self.assertTrue((dst_latest / "backup_metadata.ignore").exists())

                # 2. Wrong authKey fails closed.
                bad = subprocess.run(
                    [
                        vmbackup_bin,
                        f"-storageDataPath={storage_dir}",
                        f"-snapshot.createURL={base}/snapshot/create?authKey=wrong",
                        f"-snapshot.deleteURL={base}/snapshot/delete?authKey=wrong",
                        f"-dst=fs://{root / 'should-fail'}",
                        "-httpListenAddr=127.0.0.1:0",
                    ],
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                self.assertNotEqual(bad.returncode, 0)

                # 3. Server-side style -origin -> -dst copy writes completion metadata.
                copy = subprocess.run(
                    [
                        vmbackup_bin,
                        f"-origin=fs://{dst_latest}",
                        f"-dst=fs://{dst_weekly}",
                        "-httpListenAddr=127.0.0.1:0",
                    ],
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                self.assertEqual(
                    copy.returncode,
                    0,
                    f"vmbackup -origin failed:\nstdout={copy.stdout}\nstderr={copy.stderr}",
                )
                self.assertTrue((dst_weekly / "backup_metadata.ignore").exists())
                self.assertTrue(
                    (dst_weekly / "data" / "small" / "2026_12" / "part1" / "values.bin").exists()
                )
            finally:
                srv.shutdown()
                srv.server_close()


class TestRunbookAnchors(unittest.TestCase):
    """Anchors as forge.ugalabugala.org (Forgejo 17.0.3) renders them."""

    def test_forge_observed_slugs(self) -> None:
        for title, anchor in [
            ("Disk health (SMART, HOM-70)", "disk-health-smart-hom-70"),
            ("Single instance: surge 1→2→1 (pilot, memos)", "single-instance-surge-1-2-1-pilot-memos"),
            ("Hermes coder profile (ryza → stygies)", "hermes-coder-profile-ryza-stygies"),
            ("Machines workflow (`nix-machines` + `nix-planner`)", "machines-workflow-nix-machines-nix-planner"),
            ("Incus hypervisor (titan) & disk limits", "incus-hypervisor-titan-disk-limits"),
            (
                "Phase 1 — Health, backups and workload quiesce (30–45 min)",
                "phase-1-health-backups-and-workload-quiesce-30-45-min",
            ),
        ]:
            self.assertEqual(runbook_mod.slug(title), anchor)

    def test_repeats_fences_and_parents(self) -> None:
        hs = runbook_mod.headings(
            "# Top\n## Rollback\n```sh\n# not a heading\n```\n### Rollback\n## Next ##\n"
        )
        self.assertEqual(
            [(h.text, h.anchor) for h in hs],
            [("Top", "top"), ("Rollback", "rollback"), ("Rollback", "rollback-1"), ("Next", "next")],
        )
        self.assertEqual(hs[2].parents, ["Top", "Rollback"])
        self.assertEqual(hs[3].parents, ["Top"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
