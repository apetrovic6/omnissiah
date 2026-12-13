"""The ssh host-path guard patched into Hermes (modules/rites/_hermes-ssh-host-cwd.py), without Hermes."""

import contextvars
import importlib.util
import os
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

HELPER = Path(__file__).resolve().parents[1] / "modules/rites/_hermes-ssh-host-cwd.py"


def load_helper():
    spec = importlib.util.spec_from_file_location("nixos_ssh_host_cwd", HELPER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class HostOnlyFallback(unittest.TestCase):
    def setUp(self):
        self.guard = load_helper()
        self.scoped = "~/personal"
        runtime_cwd = types.ModuleType("agent.runtime_cwd")
        runtime_cwd.scope_terminal_cwd = lambda: self.scoped() if callable(self.scoped) else self.scoped
        agent = types.ModuleType("agent")
        agent.runtime_cwd = runtime_cwd
        # A bound profile terminal scope, as inside a turn.
        self.scope_var = contextvars.ContextVar("scope", default=None)
        self.scope_var.set({"TERMINAL_CWD": "unused: the stub above answers"})
        terminal_scope = types.ModuleType("terminal_backends.terminal_scope")
        terminal_scope.get_terminal_scope = self.scope_var.get
        terminal_backends = types.ModuleType("terminal_backends")
        terminal_backends.terminal_scope = terminal_scope
        self.enterContext(mock.patch.dict(sys.modules, {
            "agent": agent, "agent.runtime_cwd": runtime_cwd, "terminal_backends": terminal_backends,
            "terminal_backends.terminal_scope": terminal_scope}))
        self.enterContext(mock.patch.dict(os.environ, {self.guard.ENV: "/var/lib/hermes"}))

    def test_host_paths_fall_back_to_scoped_cwd(self):
        for cwd in ("/var/lib/hermes", "/var/lib/hermes/projects/rat",
                    "/var/lib/hermes/.hermes/profiles/coder/projects-rust-app-template", "/var/lib/hermes/a/../b"):
            with self.subTest(cwd=cwd), self.assertLogs("tools.terminal_tool", "WARNING") as logs:
                self.assertEqual(self.guard.host_only_fallback(cwd), "~/personal")
            self.assertIn(cwd, logs.output[0])

    def test_remote_paths_pass_through(self):
        for cwd in ("/home/hermes/personal/rat", "/var/lib/hermes2/x", "/var/lib", "/tmp/x", "~/personal", "~", "relative",
                    "/var/lib/hermes/../other"):
            with self.subTest(cwd=cwd):
                self.assertIsNone(self.guard.host_only_fallback(cwd))

    def test_unset_or_unusable_prefixes_disable_the_guard(self):
        for value in ("", "relative/path", "/", " : "):
            with self.subTest(value=value), mock.patch.dict(os.environ, {self.guard.ENV: value}):
                self.assertIsNone(self.guard.host_only_fallback("/var/lib/hermes/x"))
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertIsNone(self.guard.host_only_fallback("/var/lib/hermes/x"))

    def test_several_prefixes(self):
        with mock.patch.dict(os.environ, {self.guard.ENV: "/srv/a/:/var/lib/hermes"}), \
                self.assertLogs("tools.terminal_tool", "WARNING"):
            self.assertEqual(self.guard.host_only_fallback("/srv/a/b"), "~/personal")
            self.assertEqual(self.guard.host_only_fallback("/var/lib/hermes/c"), "~/personal")

    def test_fallback_when_scoped_cwd_is_unusable(self):
        for scoped, expected in (("", "~"), (".", "~"), ("/var/lib/hermes/w", "~"), ("/home/hermes/work",
                                                                                      "/home/hermes/work"),
                                 ("~/work", "~/work")):
            self.scoped = scoped
            with self.subTest(scoped=scoped), self.assertLogs("tools.terminal_tool", "WARNING"):
                self.assertEqual(self.guard.host_only_fallback(f"/var/lib/hermes/{scoped or 'x'}-p"), expected)

    def test_scope_error_falls_back_to_home(self):
        def refuse():
            raise RuntimeError("terminal policy unavailable")
        self.scoped = refuse
        with self.assertLogs("tools.terminal_tool", "WARNING"):
            self.assertEqual(self.guard.host_only_fallback("/var/lib/hermes/x"), "~")

    def test_unbound_scope_falls_back_to_home_not_the_process_cwd(self):
        # Outside a turn the process-global TERMINAL_CWD may be another profile's: never use it.
        self.scope_var.set(None)
        with self.assertLogs("tools.terminal_tool", "WARNING") as logs:
            self.assertEqual(self.guard.host_only_fallback("/var/lib/hermes/projects/rat"), "~")
        self.assertIn("using ~ on the remote", logs.output[0])

    def test_missing_scope_module_falls_back_to_home(self):
        with mock.patch.dict(sys.modules, {"terminal_backends.terminal_scope": None}), \
                self.assertLogs("tools.terminal_tool", "WARNING"):
            self.assertEqual(self.guard.host_only_fallback("/var/lib/hermes/x"), "~")

    def test_warns_once_per_path(self):
        with self.assertLogs("tools.terminal_tool", "WARNING") as logs:
            for _ in range(3):
                self.guard.host_only_fallback("/var/lib/hermes/x")
            self.guard.host_only_fallback("/var/lib/hermes/y")
        self.assertEqual(len(logs.output), 2)


if __name__ == "__main__":
    unittest.main()
