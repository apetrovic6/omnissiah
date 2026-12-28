"""Invariants and flock-guard tests for rituals/vmrestore-job.yaml (HOM-255)."""

from __future__ import annotations

import fcntl
import os
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
JOB_FILE = REPO_ROOT / "rituals" / "vmrestore-job.yaml"
BACKUP_CRON = (
    REPO_ROOT
    / "modules/noosphere/taghmata/nixidy/manifests/prod/victoria-metrics/CronJob-victoria-metrics-backup.yaml"
)
VMSINGLE = (
    REPO_ROOT
    / "modules/noosphere/taghmata/nixidy/manifests/prod/victoria-metrics/VMSingle-victoria-metrics.yaml"
)


def extract_guard_script(yaml_text: str) -> str:
    """Extract the python3 -c guard block from rituals/vmrestore-job.yaml."""
    lines = yaml_text.splitlines()
    for i, line in enumerate(lines):
        if line.strip() == "- |":
            indent = len(line) - len(line.lstrip())
            body: list[str] = []
            for raw in lines[i + 1 :]:
                if raw.strip() == "":
                    body.append("")
                    continue
                cur_indent = len(raw) - len(raw.lstrip())
                if cur_indent <= indent:
                    break
                body.append(raw)
            return textwrap.dedent("\n".join(body)).strip() + "\n"
    raise AssertionError("assert-vmsingle-stopped python script block not found")


class VMRestoreJobTests(unittest.TestCase):
    def setUp(self) -> None:
        self.job_text = JOB_FILE.read_text(encoding="utf-8")
        self.backup_text = BACKUP_CRON.read_text(encoding="utf-8")
        self.vmsingle_text = VMSINGLE.read_text(encoding="utf-8")

    def test_job_matches_backup_and_vmsingle_settings(self) -> None:
        # Must live outside manifests/prod so Argo CD never auto-runs it.
        self.assertNotIn("manifests/prod", str(JOB_FILE))

        # Must match VMSingle's PVC, node, UID/GID, and backup S3 settings.
        self.assertIn("claimName: vmsingle-victoria-metrics", self.job_text)
        self.assertIn("name: victoria-metrics-backup-s3-secret-key", self.job_text)
        self.assertIn("value: backup", self.job_text)
        self.assertIn(
            "-customS3Endpoint=http://garage-backup.garage-operator.svc.cluster.local:3900",
            self.job_text,
        )
        self.assertIn("-s3ForcePathStyle=true", self.job_text)
        self.assertIn("-src=s3://victoria-metrics-backup/latest", self.job_text)
        self.assertIn("-storageDataPath=/victoria-metrics-data", self.job_text)
        self.assertIn("kubernetes.io/hostname: lucius", self.job_text)
        self.assertIn("backoffLimit: 0", self.job_text)
        self.assertIn("runAsNonRoot: true", self.job_text)
        self.assertIn("runAsUser: 1000", self.job_text)
        self.assertIn("runAsGroup: 1000", self.job_text)
        self.assertIn("fsGroup: 1000", self.job_text)

        # Keep version aligned with CronJob-victoria-metrics-backup.yaml.
        m_backup = re.search(r"victoriametrics/vmbackup:(v[0-9.]+)", self.backup_text)
        self.assertIsNotNone(m_backup)
        vm_ver = m_backup.group(1)
        self.assertIn(f"victoriametrics/vmrestore:{vm_ver}@sha256:", self.job_text)

        # Every image in the Job must be pinned by sha256 digest, never :latest.
        images = re.findall(r"^\s*image:\s*(\S+)\s*$", self.job_text, flags=re.M)
        self.assertEqual(len(images), 2)
        for img in images:
            self.assertRegex(img, r"@sha256:[0-9a-f]{64}$", f"unpinned image: {img}")
            self.assertNotIn(":latest", img)

        # Confirm VMSingle also uses UID 1000 and the same storage path.
        self.assertIn("runAsUser: 1000", self.vmsingle_text)
        self.assertIn("volumeName: victoria-metrics-data", self.vmsingle_text)

    def test_flock_guard_blocks_when_locked_and_passes_when_unlocked(self) -> None:
        script = extract_guard_script(self.job_text)
        with tempfile.TemporaryDirectory() as tmp:
            data_dir = Path(tmp) / "data"
            sub_dir = data_dir / "data"
            sub_dir.mkdir(parents=True)
            patched = script.replace("/victoria-metrics-data", str(data_dir))

            # Empty / fresh directory (no flock.lock yet): must pass.
            res = subprocess.run(
                [sys.executable, "-c", patched],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("checked 0 flock.lock", res.stdout)

            # Unlocked leftover flock.lock (vmsingle cleanly stopped): must pass.
            lock_file = sub_dir / "flock.lock"
            lock_file.write_text("", encoding="utf-8")
            res = subprocess.run(
                [sys.executable, "-c", patched],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("checked 1 flock.lock", res.stdout)

            # Actively locked flock.lock (simulating running vmsingle): must refuse.
            fd = os.open(lock_file, os.O_RDWR | os.O_CREAT, 0o600)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                res = subprocess.run(
                    [sys.executable, "-c", patched],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertNotEqual(res.returncode, 0, "guard allowed restore while flock.lock was held")
                self.assertIn("REFUSING TO RESTORE", res.stderr)
            finally:
                fcntl.flock(fd, fcntl.LOCK_UN)
                os.close(fd)


if __name__ == "__main__":
    unittest.main()
