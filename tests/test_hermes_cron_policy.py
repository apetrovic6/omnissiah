"""Offline build-time tests against the installed Hermes cron tool and scheduler."""

import json
import logging
import os
import tempfile
import unittest
from contextlib import contextmanager
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

from cron import bot_chat_legacy, nixos_cron_policy, scheduler, scheduler_delivery
from cron.jobs import create_job, get_job, list_jobs
from gateway import session_cron
from gateway.session_context import clear_session_vars, set_session_vars
from gateway.session_cron import bind_execution
from hermes_constants import get_hermes_home, reset_hermes_home_override, set_hermes_home_override
from persistence.core.errors import AuthorityRefusal
from tools.cronjob_tools import _cronjob_handler


SCHEDULE = "0 6 * * *"
OWN_ROOM = "!coder:example.invalid"
OTHER_ROOM = "!work:example.invalid"
MONITOR_URL = "https://monitor.example.invalid/status"
DELIVERY_CASES = ("bot-chat:default", "bot-chat", f"matrix:{OTHER_ROOM}", "room:other", "all",
                  f"origin, matrix:{OTHER_ROOM}", ["local", "bot-chat:other"])


def tool(action, **args):
    return json.loads(_cronjob_handler(dict(action=action, **args)))


class CronPolicyTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(dir=get_hermes_home().parent)))
        for name in ("coder", "default"):
            scripts = self.root / name / "scripts"
            scripts.mkdir(parents=True)
            (scripts / "probe.sh").write_text('printf ran > "$0.ran"\nprintf "test output\\n"\n')
        self.store = self.root / "cron-policy.json"
        self.store.write_text(json.dumps({str(self.root / "coder"): [OWN_ROOM]}))
        self.enterContext(patch.object(nixos_cron_policy, "STORE_POLICY_PATH", self.store))

    @contextmanager
    def profile(self, name="coder"):
        home = self.root / name
        token = set_hermes_home_override(home)
        try:
            yield home / "scripts" / "probe.sh.ran"
        finally:
            reset_hermes_home_override(token)

    def create_prompt_job(self, **args):
        return tool("create", prompt="Summarize yesterday's notes.", schedule=SCHEDULE, paused=True, **args)

    def assert_refused(self, result, field):
        self.assertFalse(result["success"], result)
        self.assertIn(f"Cron restriction: {field} ", result["error"])

    def assert_fire_refused(self, job, field):
        # An agent job must be refused before going to a gateway owner. Do not let
        # a regression contact one, or fetch even a fixture URL.
        with (
            patch("cron.scheduler_authority.run_canonical_job", side_effect=AssertionError("admitted a blocked job")),
            patch("cron.monitor._fetch_monitor_url", side_effect=AssertionError("fetched a blocked URL")),
            self.assertLogs("cron.scheduler", level=logging.WARNING) as logs,
        ):
            success, _, response, error = scheduler.run_job(job)
        self.assertFalse(success)
        self.assertEqual(response, "")
        self.assertIn(f"Cron restriction: {field} ", error)
        self.assertTrue(any(job["id"] in line and error in line for line in logs.output), logs.output)

    def test_create_and_update_refuse_gateway_local_fields(self):
        with self.profile():
            cases = (
                ("script", {"script": "probe.sh"}),
                ("script", {"script": "probe.sh", "no_agent": True}),
                ("monitor_script", {"monitor": "probe.sh"}),
                ("monitor_script", {"monitor_script": "probe.sh"}),
                ("monitor_url", {"monitor": MONITOR_URL}),
                ("monitor_url", {"monitor_url": MONITOR_URL}),
                ("workdir", {"workdir": str(self.root / "missing")}),
            )
            for field, args in cases:
                with self.subTest(action="create", args=args):
                    self.assert_refused(self.create_prompt_job(**args), field)
            self.assertEqual(list_jobs(include_disabled=True), [])

            job_id = self.create_prompt_job()["job_id"]
            for field, args in cases:
                with self.subTest(action="update", args=args):
                    self.assert_refused(tool("update", job_id=job_id, **args), field)
                    self.assertFalse(get_job(job_id).get(field))

    def test_old_local_fields_refused_at_fire_and_clearable(self):
        with self.profile() as marker:
            for field, value in (("script", "probe.sh"), ("monitor_script", "probe.sh"),
                                 ("monitor_url", MONITOR_URL), ("workdir", str(self.root))):
                with self.subTest(field=field):
                    job = create_job(prompt="Read the notes.", schedule=SCHEDULE, **{field: value})
                    self.assert_fire_refused(job, field)
                    self.assertFalse(marker.exists())
                    self.assert_refused(tool("update", job_id=job["id"], prompt="Change the prompt."), field)
                    self.assertEqual(get_job(job["id"])["prompt"], "Read the notes.")
                    cleared = tool("update", job_id=job["id"], **{field: ""})
                    self.assertTrue(cleared["success"], cleared)
                    self.assertFalse(get_job(job["id"]).get(field))

    def test_owner_refuses_restricted_workdir_before_loading_config(self):
        authority = SimpleNamespace(profile_id="coder", persistence=SimpleNamespace(sessions={}))
        actor = SimpleNamespace(subject="test-owner")
        with self.profile():
            job = create_job(prompt="Read the notes.", schedule=SCHEDULE, workdir=str(self.root))
            params = {"job_id": job["id"], "request_id": "test-fire", "extra_prompt": None}
            with (
                patch("gateway.run._load_gateway_config",
                      side_effect=AssertionError("loaded config before refusing the restricted job")),
                self.assertRaises(AuthorityRefusal) as refusal,
            ):
                session_cron._create(authority, actor, params)
        self.assertEqual(refusal.exception.reason, "permission_denied")
        self.assertIn("Cron restriction: workdir ", refusal.exception.detail)

    def test_restricted_worktree_maintenance_skips_job_workdirs(self):
        registered = self.root / "registered"
        (registered / ".worktrees").mkdir(parents=True)
        with self.profile():
            create_job(prompt="Read the notes.", schedule=SCHEDULE, workdir=str(self.root))
            with (
                patch("hermes_cli.worktree_registry.registered_repos", return_value=[str(registered)]),
                patch.object(scheduler, "project_root_str", return_value=str(self.root)),
                patch("hermes_platform.resolver.git.resolve_usable_git", return_value="git"),
                patch("subprocess.run", side_effect=AssertionError("probed a restricted job workdir")) as probe,
            ):
                self.assertEqual(scheduler._worktree_maintenance_repos(), [str(registered)])
            # The discovery loop catches probe exceptions, so also check that it never attempted one.
            probe.assert_not_called()

    def test_gui_inbox_default_is_only_for_unrestricted_profiles(self):
        with patch("gateway.session_policy.active_policy", return_value=SimpleNamespace(source="gui")):
            for name, platform, chat_id, expected in (
                ("coder", "", "", "local"),
                ("coder", "matrix", OWN_ROOM, "origin"),
                ("default", "", "", "inbox"),
                ("default", "matrix", OWN_ROOM, "inbox"),
            ):
                with self.subTest(profile=name, platform=platform), self.profile(name):
                    tokens = set_session_vars(platform=platform, chat_id=chat_id)
                    try:
                        created = self.create_prompt_job()
                    finally:
                        clear_session_vars(tokens)
                    self.assertTrue(created["success"], created)
                    self.assertEqual(get_job(created["job_id"])["deliver"], expected)

    def test_two_profiles_and_mutable_opt_in(self):
        with self.profile() as restricted_marker, self.profile("default") as permitted_marker:
            allowed = self.create_prompt_job(no_agent=True, script="probe.sh")
            self.assertTrue(allowed["success"], allowed)
            job_id = allowed["job_id"]
            updated = tool("update", job_id=job_id, script="probe.sh", name="Run the probe")
            self.assertTrue(updated["success"], updated)
            outcome = scheduler.run_job(get_job(job_id))
            self.assertTrue(outcome[0], outcome)
            self.assertEqual(outcome[2].strip(), "test output")
            self.assertEqual(permitted_marker.read_text(), "ran")
            config = self.root / "default" / "config.yaml"
            config.write_text("cron:\n  restricted: true\n")
            self.assert_refused(self.create_prompt_job(script="probe.sh"), "script")
            config.write_text("cron:\n  restricted: false\n")
            self.assertTrue(self.create_prompt_job(script="probe.sh")["success"])
        with self.profile():
            self.assert_refused(self.create_prompt_job(script="probe.sh"), "script")
            self.assertFalse(restricted_marker.exists())

    def test_pinned_profile_fails_closed_independently_of_yaml(self):
        with self.profile() as marker:
            job = create_job(prompt="Read the notes.", schedule=SCHEDULE, no_agent=True, script="probe.sh")
            config = self.root / "coder" / "config.yaml"
            cases = (
                (None, ""),
                ("cron:\n  restricted: [\n", ""),
                ("cron:\n  restricted: 'true'\n", ""),
                ("cron:\n  restricted: false\n", ""),
                ("cron:\n  restricted: true\n", "1"),
            )
            for content, ignore in cases:
                with self.subTest(content=content, ignore=ignore), patch.dict(os.environ, HERMES_IGNORE_USER_CONFIG=ignore):
                    if content is not None:
                        config.write_text(content)
                    self.assert_refused(self.create_prompt_job(script="probe.sh"), "script")
                    self.assert_fire_refused(job, "script")
                    self.assertFalse(marker.exists())

    def test_unavailable_or_malformed_policy_fails_closed(self):
        with self.profile("default"):
            self.store.unlink()
            for content in (None, "not JSON", "[]", json.dumps({str(self.root / "default"): False})):
                with self.subTest(content=content):
                    if content is not None:
                        self.store.write_text(content)
                    with self.assertLogs("cron.nixos_cron_policy", level=logging.WARNING):
                        self.assert_refused(self.create_prompt_job(script="probe.sh"), "script")

    def test_forbidden_delivery_targets_refused_in_both_lanes(self):
        with self.profile():
            safe_job = self.create_prompt_job(deliver="local", failure_deliver="local")["job_id"]
            for field in ("deliver", "failure_deliver"):
                for target in DELIVERY_CASES:
                    with self.subTest(field=field, target=target):
                        args = {field: target}
                        self.assert_refused(self.create_prompt_job(**args), field)
                        self.assert_refused(tool("update", job_id=safe_job, **args), field)
                        self.assertEqual(get_job(safe_job)[field], "local")
                        job = create_job(prompt="Read the notes.", schedule=SCHEDULE, **args)
                        self.assert_fire_refused(job, field)
                        self.assert_refused(tool("update", job_id=job["id"], prompt="Change the prompt."), field)
                        cleared = tool("update", job_id=job["id"], **{field: "local"})
                        self.assertTrue(cleared["success"], cleared)
                        # Results and failure notices can also be replayed independently of run_job.
                        with (
                            patch.object(scheduler_delivery, "_resolve_single_delivery_target",
                                         side_effect=AssertionError("resolved a blocked target")),
                            self.assertLogs("cron.scheduler", level=logging.WARNING),
                        ):
                            self.assertIn(f"Cron restriction: {field} ", scheduler_delivery._deliver_result(
                                job, "report", for_failure=field == "failure_deliver"))

    def test_origin_targets_are_profile_scoped_without_a_home_fallback(self):
        with self.profile():
            for platform, chat_id in (("matrix", OWN_ROOM), ("local", "test-chat")):
                with self.subTest(platform=platform):
                    tokens = set_session_vars(platform=platform, chat_id=chat_id)
                    try:
                        created = self.create_prompt_job(failure_deliver=["local", "origin"])
                    finally:
                        clear_session_vars(tokens)
                    self.assertTrue(created["success"], created)
                    job = get_job(created["job_id"])
                    self.assertEqual(job["deliver"], "origin")
                    for failure in (False, True):
                        targets = scheduler_delivery._resolve_delivery_targets(job, for_failure=failure)
                        self.assertEqual([(t["platform"], t["chat_id"]) for t in targets], [(platform, chat_id)])

            tokens = set_session_vars(platform="matrix", chat_id=OTHER_ROOM)
            try:
                self.assert_refused(self.create_prompt_job(), "deliver")
            finally:
                clear_session_vars(tokens)
            job = create_job(prompt="Read the notes.", schedule=SCHEDULE, deliver="origin",
                             origin={"platform": "matrix", "chat_id": OTHER_ROOM})
            self.assert_fire_refused(job, "deliver")
            with self.assertLogs("cron.scheduler", level=logging.WARNING):
                self.assertEqual(scheduler_delivery._resolve_delivery_targets(job), [])

            originless = get_job(self.create_prompt_job(deliver="origin")["job_id"])
            with patch.object(scheduler_delivery, "_iter_home_target_platforms",
                              side_effect=AssertionError("guessed a home channel")):
                self.assertEqual(scheduler_delivery._resolve_delivery_targets(originless), [])
                self.assertIsNone(scheduler_delivery._deliver_result(originless, "report"))

    def test_legacy_bot_chat_replay_is_suppressed(self):
        with self.profile():
            bot_chat_legacy.defer("past-delivery", {"id": "past-job"}, "old report",
                                 self.root / "default", for_failure=False)
            bot_chat_legacy.drain_legacy_pending()
            record = json.loads((get_hermes_home() / "cron/bot_chat_pending/past-delivery.json").read_text())
            self.assertEqual(record["status"], "suppressed")
            self.assertIn("Cron restriction:", record["error"])

    def test_allowed_prompt_job_reaches_agent_setup(self):
        with self.profile():
            (get_hermes_home() / "config.yaml").write_text("model: test-model\n")
            created = self.create_prompt_job(script="", deliver="local")
            self.assertTrue(created["success"], created)
            job_id = created["job_id"]
            updated = tool("update", job_id=job_id, prompt="Summarize today's notes.")
            self.assertTrue(updated["success"], updated)
            job = get_job(job_id)
            prepare_job_prompt = scheduler._prepare_job_prompt

            def prepare(*args, **kwargs):
                outcome, prompt = prepare_job_prompt(*args, **kwargs)
                self.assertIsNone(outcome)
                self.assertIn("Summarize today's notes.", prompt)
                return outcome, prompt

            # Bind the in-process owner like gateway.session_cron.execute. Stop at
            # provider setup, after run_job has checked policy and built the prompt.
            authority = SimpleNamespace(persistence=MagicMock())
            token = bind_execution(authority, "test-session", job_id, "test-fire")
            stop = (False, "", "", "no provider in the build sandbox")
            setup = scheduler._CronAgentSetup(blocked=stop)
            try:
                with (
                    patch.object(scheduler, "_prepare_job_prompt", side_effect=prepare),
                    patch.object(scheduler, "_resolve_cron_agent_setup", return_value=setup),
                ):
                    self.assertEqual(scheduler.run_job(job, execution_id="test-fire"), stop)
            finally:
                token.var.reset(token)


if __name__ == "__main__":
    unittest.main()
