"""modules/taghmata/reliquary/ntfy/_ntfy-auth-compose.py with dummy var files (HOM-64)."""

import contextlib
import importlib.util
import io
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

    def test_an_unusable_review_var_falls_back_to_ntfy_access_unchanged_and_says_so(self):
        cases = {"missing": None, "shell": "NTFY_AUTH_USERS=$(id)\n",
                 "export": "export NTFY_AUTH_USERS='a:b:user'\n", "unknown key": "OTHER='x'\n",
                 "duplicate user": "NTFY_AUTH_USERS='apetrovic:$2b$10$zz:user'\n", "binary": b"\xff\xfe"}
        for why, content in cases.items():
            review = self.dir / f"review-{why}.env"
            if isinstance(content, bytes):
                review.write_bytes(content)
            elif content is not None:
                review.write_text(content)
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                compose.main(str(self.out), str(self.dir / "access.env"), str(review))
            self.assertEqual(self.out.read_text(), ACCESS, why)  # alerts and phone keep working
            self.assertIn("WARNING", err.getvalue(), why)
            self.assertIn("extra accounts are OFF", err.getvalue(), why)
            self.assertEqual(stat.S_IMODE(os.stat(self.out).st_mode), 0o400)

    def test_a_raw_ntfy_access_file_passes_through_even_if_it_does_not_parse(self):
        odd = "# minted by an older generator\n" + ACCESS
        (self.dir / "access.env").write_text(odd)
        with contextlib.redirect_stderr(io.StringIO()):
            compose.main(str(self.out), str(self.dir / "access.env"), str(self.dir / "review.env"))
        self.assertEqual(self.out.read_text(), odd)
        compose.main(str(self.out), str(self.dir / "access.env"))
        self.assertEqual(self.out.read_text(), odd)

    def test_only_a_missing_mandatory_input_fails(self):
        with self.assertRaises(FileNotFoundError):
            compose.main(str(self.out), str(self.dir / "nope.env"), str(self.dir / "review.env"))

if __name__ == "__main__":
    unittest.main()
