"""Narrow Hermes 1.0 integration of the HOM-64 review loop (run by the package's postPatch).

Usage: python3 patch.py <hermes source root> <this directory>

Every anchor must occur exactly once, like substituteInPlace --replace-fail: a Hermes bump that moves
one fails the build, not the gateway. The changes:

* gateway/platforms/webhook.py: a listener with `extra.nixos_review_loop: true` is "managed": its
  routes go through the review loop's fail-closed guard at connect(), it never loads dynamic
  subscriptions or serves the generic `/p/<profile>/<tail>` ingress, and a queue-only route answers
  from the review-loop intake (2xx only once recorded, else 503) instead of an agent run.
* gateway/run_bootstrap.py and gateway/run_shutdown.py: the owner-loop worker starts after the
  adapters and stops before adapter teardown, including on signal and restart.
* gateway/run_inbound_consumer.py: `post_gateway_admission` callbacks can read the message's native
  Matrix reply relation and provenance (`nixos_review_runtime.inbound_relation`).
* hermes_cli/webhook.py: `hermes webhook subscribe` refuses on the managed listener.
"""

import shutil
import sys
from pathlib import Path


def replace_once(path: Path, old: str, new: str) -> None:
    text = path.read_text(encoding="utf-8")
    count = text.count(old)
    if count != 1:
        raise SystemExit(f"review-loop patch: {path}: anchor found {count} times:\n{old}")
    path.write_text(text.replace(old, new), encoding="utf-8")


def main(root: Path, here: Path) -> None:
    shutil.copyfile(here / "review_loop.py", root / "gateway/nixos_review_loop.py")
    shutil.copyfile(here / "runtime.py", root / "gateway/nixos_review_runtime.py")

    webhook = root / "gateway/platforms/webhook.py"
    replace_once(webhook, '''        self._static_routes: dict[str, dict] = extra.get("routes", {})
''', '''        self._static_routes: dict[str, dict] = extra.get("routes", {})
        # NixOS review loop (HOM-64): this listener only serves queue-only review routes.
        self._nixos_review_managed: bool = extra.get("nixos_review_loop") is True
''')
    replace_once(webhook, '''    async def connect(self, *, is_reconnect: bool = False) -> bool:
        self._reload_dynamic_routes()
''', '''    async def connect(self, *, is_reconnect: bool = False) -> bool:
        if self._nixos_review_managed:
            from gateway.nixos_review_runtime import prepare_managed_listener
            prepare_managed_listener(self)
        self._reload_dynamic_routes()
''')
    replace_once(webhook, '''        from utils import file_cache_version
        subs_path = self._subscriptions_path
''', '''        if getattr(self, "_nixos_review_managed", False):
            return  # static routes only on the managed review listener
        from utils import file_cache_version
        subs_path = self._subscriptions_path
''')
    replace_once(webhook, '''        app.router.add_route("*", "/p/{profile}/{tail:.*}", self._handle_profile_ingress)
''', '''        if not self._nixos_review_managed:
            app.router.add_route("*", "/p/{profile}/{tail:.*}", self._handle_profile_ingress)
''')
    replace_once(webhook, '''        # Script, prompt render and skill lookup read the profile's home (skills/, config); the runner
''', '''        if route_config.get("queue_only") or getattr(self, "_nixos_review_managed", False):
            # NixOS review loop: record and acknowledge; never an agent run on these routes.
            from gateway.nixos_review_runtime import queue_only_response
            return await queue_only_response(self, route_name, route_config, profile, payload, event_type,
                                             headers.get("X-GitHub-Delivery"))
        # Script, prompt render and skill lookup read the profile's home (skills/, config); the runner
''')

    bootstrap = root / "gateway/run_bootstrap.py"
    replace_once(bootstrap, '''        if _early_verdict is not None:
            await await_session_socket_preload(ws_preload)  # never left unawaited on the way out
            return _early_verdict
''', '''        if _early_verdict is not None:
            await await_session_socket_preload(ws_preload)  # never left unawaited on the way out
            return _early_verdict
        # NixOS review loop (HOM-64): one owner-loop worker, after the adapters are up.
        from gateway.nixos_review_runtime import start_worker as _nixos_review_start
        runner._nixos_review_worker = _nixos_review_start(runner)
''')
    shutdown = root / "gateway/run_shutdown.py"
    replace_once(shutdown, '''            await GatewayRunner._stop_begin_teardown(self, ctx)
''', '''            # Signals and restarts can stop the runner before bootstrap returns from its wait.
            if (worker := getattr(self, "_nixos_review_worker", None)) is not None:
                from gateway.nixos_review_runtime import stop_worker as _nixos_review_stop
                await _nixos_review_stop(worker)
            await GatewayRunner._stop_begin_teardown(self, ctx)
''')

    consumer = root / "gateway/run_inbound_consumer.py"
    replace_once(consumer, '''                return False, None
            results = await ainvoke_hook(
                POST_ADMISSION_HOOK, session_key=session_key,
                platform=source.platform.value if source.platform else "",
                source=source.to_dict(), message_id=event.message_id, text=event.text or "",
            )
''', '''                return False, None
            from gateway.nixos_review_runtime import inbound_relation as _nixos_review_relation
            with _nixos_review_relation(event):
                results = await ainvoke_hook(
                    POST_ADMISSION_HOOK, session_key=session_key,
                    platform=source.platform.value if source.platform else "",
                    source=source.to_dict(), message_id=event.message_id, text=event.text or "",
                )
''')

    cli = root / "hermes_cli/webhook.py"
    replace_once(cli, '''def _cmd_subscribe(args):
    name = args.name.strip().lower().replace(" ", "-")
    if error := _subscribe_input_error(name, args.deliver or "log", args):
''', '''def _cmd_subscribe(args):
    if (_get_webhook_config().get("extra") or {}).get("nixos_review_loop") is True:
        print("Error: this webhook listener is managed by NixOS (the review loop); dynamic "
              "subscriptions are disabled on it. Use a separate listener or change the Nix config.")
        return 1
    name = args.name.strip().lower().replace(" ", "-")
    if error := _subscribe_input_error(name, args.deliver or "log", args):
''')


if __name__ == "__main__":
    main(Path(sys.argv[1]), Path(sys.argv[2]))
