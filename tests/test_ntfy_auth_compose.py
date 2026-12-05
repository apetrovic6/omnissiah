"""modules/taghmata/reliquary/ntfy/_ntfy-auth-compose.py with dummy var files (HOM-64)."""

import importlib.util
import os
import stat
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

SCRIPT = Path(__file__).resolve().parents[1] / "modules/taghmata/reliquary/ntfy/_ntfy-auth-compose.py"
spec = importlib.util.spec_from_file_location("ntfy_auth_compose", SCRIPT)
compose = importlib.util.module_from_spec(spec)
spec.loader.exec_module(compose)

ACCESS = """NTFY_AUTH_USERS='alertmanager:$2b$10$aa:user,apetrovic:$2b$10$bb:user'
NTFY_AUTH_ACCESS='alertmanager:homelab-alerts:wo,apetrovic:homelab-alerts:ro'
NTFY_AUTH_TOKENS='alertmanager:tk_a:Alertmanager write token,apetrovic:tk_b:Read token'
"""
REVIEW = """NTFY_AUTH_USERS='hermes-review:$2b$10$cc:user'
NTFY_AUTH_ACCESS='hermes-review:hermes-review-approvals:wo,apetrovic:hermes-review-approvals:ro'
NTFY_AUTH_TOKENS='hermes-review:tk_c:Hermes review approval notices'
"""


class Compose(unittest.TestCase):
    def setUp(self):
        self.dir = Path(self.enterContext(TemporaryDirectory()))
        (self.dir / "access.env").write_text(ACCESS)
        (self.dir / "review.env").write_text(REVIEW)
        self.out = self.dir / "ntfy.env"

    def lines(self):
        return dict(line.split("=", 1) for line in self.out.read_text().splitlines())

    def test_both_vars_add_up_and_keep_every_old_entry(self):
        compose.main(str(self.out), str(self.dir / "access.env"), str(self.dir / "review.env"))
        lines = self.lines()
        self.assertEqual(lines["NTFY_AUTH_ACCESS"], "'alertmanager:homelab-alerts:wo,apetrovic:homelab-alerts:ro,"
                                                    "hermes-review:hermes-review-approvals:wo,"
                                                    "apetrovic:hermes-review-approvals:ro'")
        self.assertIn("alertmanager:tk_a", lines["NTFY_AUTH_TOKENS"])
        self.assertIn("hermes-review:tk_c", lines["NTFY_AUTH_TOKENS"])
        self.assertEqual(stat.S_IMODE(os.stat(self.out).st_mode), 0o400)
        # The publisher can never read, nor touch homelab-alerts.
        self.assertNotIn("hermes-review:homelab-alerts", lines["NTFY_AUTH_ACCESS"])
        self.assertNotIn("hermes-review:hermes-review-approvals:ro", lines["NTFY_AUTH_ACCESS"])

    def test_fallback_and_rollback_with_one_input_equals_the_old_file(self):
        compose.main(str(self.out), str(self.dir / "access.env"))
        self.assertEqual(self.out.read_text(), ACCESS)

    def test_refuses_shell_or_unknown_lines_and_duplicate_users_keeping_the_old_file(self):
        compose.main(str(self.out), str(self.dir / "access.env"))
        before = self.out.read_text()
        for bad in ("NTFY_AUTH_USERS=$(id)\n", "export NTFY_AUTH_USERS='a:b:user'\n", "OTHER='x'\n",
                    "NTFY_AUTH_USERS='apetrovic:$2b$10$zz:user'\n"):
            (self.dir / "bad.env").write_text(bad)
            with self.assertRaises(SystemExit, msg=bad):
                compose.main(str(self.out), str(self.dir / "access.env"), str(self.dir / "bad.env"))
            self.assertEqual(self.out.read_text(), before)


if __name__ == "__main__":
    unittest.main()
