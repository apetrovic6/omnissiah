"""Build-time test for _hermes-resume-skip-subagent.patch.

Hermes' resolve_resume_session_id walks parent_session_id to the deepest child with messages, skipping
delegate children only by the `_delegate_from` marker. Children spawned from a TUI/CLI turn carry
source='subagent' and no marker, so the dashboard/desktop showed a delegated review instead of the
session that spawned it (2026-12-06: every one of the coder profile's 56 subagent sessions)."""
import tempfile
import unittest
from pathlib import Path

from hermes_state import SessionDB


class ResumeSkipsSubagentChildren(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.db = SessionDB(Path(self.tmp.name) / "state.db")

    def tearDown(self):
        self.db.close() if hasattr(self.db, "close") else None
        self.tmp.cleanup()

    def session(self, sid, source, parent=None, messages=1):
        self.db.create_session(sid, source, parent_session_id=parent)
        for i in range(messages):
            self.db.append_message(sid, "user" if i % 2 == 0 else "assistant", f"{sid} message {i}")

    def test_a_subagent_child_never_takes_over_its_parent(self):
        self.session("parent", "local", messages=4)
        self.session("review", "subagent", parent="parent", messages=2)
        self.assertEqual(self.db.resolve_resume_session_id("parent"), "parent")

    def test_a_subagent_child_under_a_gateway_session_does_not_either(self):
        self.session("matrix-turn", "matrix", messages=2)
        self.session("implement", "subagent", parent="matrix-turn", messages=3)
        self.assertEqual(self.db.resolve_resume_session_id("matrix-turn"), "matrix-turn")

    def test_a_compression_continuation_is_still_followed(self):
        self.session("old", "local", messages=2)
        self.db.end_session("old", "compression")
        self.session("continued", "local", parent="old", messages=2)
        self.session("review", "subagent", parent="continued", messages=2)
        self.assertEqual(self.db.resolve_resume_session_id("old"), "continued")


if __name__ == "__main__":
    unittest.main()
