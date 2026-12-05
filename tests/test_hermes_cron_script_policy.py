"""Offline build-time tests against the installed Hermes cron tool and scheduler."""

import json
import logging
import tempfile
import unittest
from contextlib import contextmanager
from pathlib import Path

from cron import scheduler
from cron.jobs import create_job, get_job, list_jobs
from hermes_constants import get_hermes_home, reset_hermes_home_override, set_hermes_home_override
from tools.cronjob_tools import _cronjob_handler


def tool(action, **args):
    return json.loads(_cronjob_handler(dict(action=action, **args)))


class CronScriptPolicyTest(unittest.TestCase):
    @contextmanager
    def profile(self, allow_scripts):
        # Exercise the same home override used by multiplexed turns and cron workers.
        with tempfile.TemporaryDirectory(dir=get_hermes_home().parent) as directory:
            home = Path(directory)
            if allow_scripts is not None:
                value = "true" if allow_scripts else "false"
                (home / "config.yaml").write_text(f"cron:\n  allow_scripts: {value}\n")
            (home / "scripts").mkdir()
            (home / "scripts" / "probe.sh").write_text('printf ran > "$0.ran"\nprintf "test output\\n"\n')
            token = set_hermes_home_override(home)
            try:
                yield home / "scripts" / "probe.sh.ran"
            finally:
                reset_hermes_home_override(token)

    def create_prompt_job(self, **args):
        return tool("create", prompt="Summarize yesterday's notes.", schedule="0 6 * * *",
                    deliver="local", paused=True, **args)

    def assert_refused(self, result):
        self.assertFalse(result["success"], result)
        self.assertIn("cron.allow_scripts=false", result["error"])

    def test_create_refuses_script_and_monitor_script(self):
        with self.profile(False):
            for args in ({"script": "probe.sh"}, {"script": "probe.sh", "no_agent": True},
                         {"monitor": "probe.sh"}, {"monitor_script": "probe.sh"}):
                with self.subTest(args=args):
                    self.assert_refused(self.create_prompt_job(**args))
            self.assertEqual(list_jobs(include_disabled=True), [])

    def test_update_refuses_adding_or_retaining_scripts_but_allows_removal(self):
        with self.profile(False):
            job_id = self.create_prompt_job()["job_id"]
            for args in ({"script": "probe.sh"}, {"monitor": "probe.sh"}):
                with self.subTest(args=args):
                    self.assert_refused(tool("update", job_id=job_id, **args))
                    stored = get_job(job_id)
                    self.assertFalse(stored.get("script") or stored.get("monitor_script"), stored)

            for field in ("script", "monitor_script"):
                with self.subTest(field=field):
                    # Stand in for a job written outside the tool before the policy was applied.
                    job = create_job(prompt="Read the notes.", schedule="0 6 * * *", **{field: "probe.sh"})
                    self.assert_refused(tool("update", job_id=job["id"], prompt="Change the prompt."))
                    self.assertEqual(get_job(job["id"])["prompt"], "Read the notes.")
                    cleared = tool("update", job_id=job["id"], **{field: ""})
                    self.assertTrue(cleared["success"], cleared)
                    self.assertFalse(get_job(job["id"]).get(field))

    def test_scheduler_refuses_all_persisted_script_modes(self):
        with self.profile(False) as marker:
            for args in ({"script": "probe.sh", "no_agent": True}, {"script": "probe.sh"},
                         {"monitor_script": "probe.sh"}):
                with self.subTest(args=args):
                    job = create_job(prompt="Read the notes.", schedule="0 6 * * *", **args)
                    with self.assertLogs("cron.scheduler", level=logging.WARNING) as logs:
                        if args.get("no_agent"):
                            outcome = scheduler.run_job(job)
                        else:
                            # This is the scheduler's last gate before model setup; no API calls.
                            outcome, prompt = scheduler._prepare_job_prompt(job, job["id"], job["name"], None, None)
                            self.assertIsNone(prompt)
                    success, _, response, error = outcome
                    self.assertFalse(success, outcome)
                    self.assertEqual(response, "")
                    self.assertIn("cron.allow_scripts=false", error)
                    self.assertTrue(any(job["id"] in line and error in line for line in logs.output), logs.output)
                    self.assertFalse(marker.exists())

    def test_prompt_job_can_be_created_updated_and_prepared_to_run(self):
        with self.profile(False):
            created = self.create_prompt_job(script="")
            self.assertTrue(created["success"], created)
            job_id = created["job_id"]
            updated = tool("update", job_id=job_id, prompt="Summarize today's notes.")
            self.assertTrue(updated["success"], updated)
            job = get_job(job_id)
            outcome, prompt = scheduler._prepare_job_prompt(job, job_id, job["name"], None, None)
            self.assertIsNone(outcome)
            self.assertIn("Summarize today's notes.", prompt)

    def test_default_and_explicit_true_allow_script_creation_update_and_execution(self):
        for allow_scripts in (None, True):
            with self.subTest(allow_scripts=allow_scripts), self.profile(allow_scripts) as marker:
                created = self.create_prompt_job(no_agent=True, script="probe.sh")
                self.assertTrue(created["success"], created)
                job_id = created["job_id"]
                updated = tool("update", job_id=job_id, script="probe.sh", name="Run the probe")
                self.assertTrue(updated["success"], updated)
                outcome = scheduler.run_job(get_job(job_id))
                self.assertTrue(outcome[0], outcome)
                self.assertEqual(outcome[2].strip(), "test output")
                self.assertEqual(marker.read_text(), "ran")


if __name__ == "__main__":
    unittest.main()
