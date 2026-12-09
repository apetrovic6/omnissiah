# The OpenRig guest (_openrig/guest.nix, without the microVM, network and
# credentials) on the store package, with no kernel rig (OPENRIG_NO_KERNEL=1)
# and the lingering rig user's daemon:
#
#   - Two daemon starts: the second re-vendors over the first's copies from
#     the read-only store. No file under ~/.openrig may lack the owner's
#     write bit (except the builtin policy references, 0444 by contract), and
#     the journal has no vendor/skill setup warning and no "conflicting" skill
#     projection: the mode patch works, and leaves the skill catalog alone.
#     Also exempt: the Codex activity relay that OpenRig stages under
#     runtime/assets (stageCodexActivityRelay). It keeps the store's mode on
#     purpose and replaces a copy by rename, so the mode never blocks a
#     rewrite; the test changes a read-only copy and sees it replaced.
#   - `rig doctor` finds the daemon and UI dist; `rig` and the recorded
#     rigCommand are the store package's.
#   - The version gate: a home without a record (the npm install's) is backed
#     up once; an older package is refused and touches nothing; with
#     allowDowngradeFrom it starts after a backup; back on the current package
#     it is backed up again, and old backups are pruned to the newest per
#     from-version, five from-versions.
#   - rig-secrets: /run/rig and the Forgejo token file are rig's alone
#     (0700/0600); no credential, an empty one and a valid one each end in a
#     working unit, a malformed one fails it and leaves the file empty.
#   - `rig config`: the declared keys read back with source `file`, a value
#     changed in the guest is put back at the next start, a key set by hand
#     is left alone, junk lines in the state file are skipped, and a key
#     dropped from the declaration (the `changed` specialisation) is reset
#     to its default. A set config.json makes fail (`badpair`) doesn't keep
#     the daemon down: it is logged, config-failed is written and
#     openrig-reconcile fails, until a start applies it.
#   - People: a declared person is added by the run the daemon's start
#     pulls in, again is a no-op, a changed one gets `human set` (display
#     name, delivery class) and keeps its availability, a new default is
#     chosen, and a person added by hand is left alone.
#   - Git excludes: the declared lines are merged once each, and a line that
#     was in ~/.config/git/ignore before stays.
#   - tmux: a server started as rig has OpenRig's mouse and history-limit,
#     and neither a login shell nor the daemon has TMUX_TMPDIR, so both use
#     /tmp/tmux-1000.
#   - The rules (phase 4): the guest runs the overlay copy, whose culture
#     file is the pristine text plus the rules once (a stale pin fails the
#     overlay's build); just, typos, jq and fj are on rig's PATH; rig-fj-login
#     skips without a token, logs fj in against a stub forge (`fj whoami`),
#     replaces a rotated token, and never prints one; Claude Code's managed
#     settings are a root-owned file that `claude doctor` reads (one rule
#     made wrong on purpose is flagged, nothing else), and `claude -p` against
#     a stub Messages API is refused `gh` and runs `git add`/`git commit`
#     without asking, but not `touch`; the git excludes hide OpenRig's files
#     in a checkout; a `stub`-runtime seat gets the rules inside its managed
#     culture block, again after a relaunch; the `mcp` specialisation's copy
#     carries only the declared MCP servers and denies exa.
#
# The older package is the same build with a lower version attribute: the
# gate reads the version from Nix, so nothing needs rebuilding.
{
  self,
  pkgs,
  lib,
}:
let
  package = self.packages.${pkgs.stdenv.hostPlatform.system}.openrig;
  current = package.version;
  older = "0.7.29";
  olderPackage = package // {
    version = older;
  };
  home = "/home/rig/.openrig";
  relay = "runtime/assets/plugins/openrig-core/hooks/scripts";
  backups = "${home}/backups/nix";
  node = lib.getExe package.nodejs;
  # Opens a backup (a copy of it, so no -wal/-shm lands next to it) and
  # requires the daemon's schema in it.
  checkBackup = pkgs.writeShellScript "openrig-check-backup" ''
    set -eu
    tmp=$(mktemp -d)
    cp "$1" "$tmp/db.sqlite"
    ${node} -e '
      const Database = require(process.argv[1]);
      const db = new Database(process.argv[2], { fileMustExist: true });
      const n = db.prepare("select count(*) as n from sqlite_master where type = ?").get("table").n;
      db.close();
      if (n < 10) throw new Error("only " + n + " tables");
      console.log(n + " tables");
    ' ${package.betterSqlite3} "$tmp/db.sqlite"
    rm -rf "$tmp"
  '';

  # Phase 4 (README "OpenRig", rules).
  overlay = import ./_openrig/overlay.nix { inherit lib pkgs; };
  # The forge the guest's `fj` logs in to: the stub below, over http.
  forgePort = 18099;
  forgeHost = "http://127.0.0.1:${toString forgePort}";
  account = "rig-test";
  # A pin that no longer matches the shipped culture file fails the build.
  stalePin = pkgs.testers.testBuildFailure (overlay {
    inherit package;
    name = "stale-pin";
    culture = "## Probe\n";
    pins = lib.importJSON ./_openrig/pins.json // {
      "daemon/assets/guidance/CULTURE-default.md" = lib.fixedWidthString 64 "0" "";
    };
  });
  stalePinCheck = pkgs.runCommand "openrig-overlay-stale-pin" { } ''
    grep -F "is not the file pinned in pins.json" ${stalePin}/testBuildFailure.log
    touch $out
  '';
  # Forgejo's GET /api/v1/user for one token (what `fj whoami` asks), and
  # the repository search fj makes first; 401 for any other token.
  forgeStub = pkgs.writeText "forge-stub.py" ''
    import http.server, json, sys

    token, port = sys.argv[1], int(sys.argv[2])

    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            ok = self.headers.get("Authorization") == "token " + token
            body = {"id": 7, "login": "${account}", "username": "${account}", "email": "", "full_name": ""}
            if self.path.startswith("/api/v1/repos/search"):
                body = {"ok": True, "data": []}
            self.send_response(200 if ok else 401)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(body if ok else {"message": "token is required"}).encode())

    http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
  '';
  # Just enough of the Anthropic Messages API for `claude -p "RUN: <cmd>"`:
  # the first turn asks for one Bash call, the next ends. Each tool result
  # Claude Code sends back (the command's output, or why it was refused) is
  # appended to the log, one JSON line each.
  apiPort = 18555;
  fakeAnthropic = pkgs.writeText "fake-anthropic.py" ''
    import http.server, json, sys

    port, log = int(sys.argv[1]), sys.argv[2]

    def text_of(c):
        if isinstance(c, str):
            return c
        return " ".join(b.get("text", "") for b in c if isinstance(b, dict))

    class H(http.server.BaseHTTPRequestHandler):
        def reply(self, ctype, data):
            self.send_response(200)
            self.send_header("content-type", ctype)
            self.end_headers()
            self.wfile.write(data)

        def do_HEAD(self):
            self.send_response(200)
            self.end_headers()

        def do_GET(self):
            self.reply("application/json", b"{}")

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
            if not self.path.startswith("/v1/messages") or "count_tokens" in self.path:
                return self.reply("application/json", b'{"input_tokens": 1}')
            msgs = body.get("messages", [])
            results = [b for m in msgs if isinstance(m.get("content"), list) for b in m["content"]
                       if isinstance(b, dict) and b.get("type") == "tool_result"]
            prompt = " ".join(text_of(m.get("content")) for m in msgs if m.get("role") == "user")
            if results:
                with open(log, "a") as f:
                    for r in results:
                        f.write(json.dumps({"is_error": r.get("is_error", False),
                                            "content": text_of(r.get("content"))}) + "\n")
                block, delta, stop = {"type": "text", "text": ""}, {"type": "text_delta", "text": "done"}, "end_turn"
            elif "RUN:" in prompt:
                cmd = prompt.split("RUN:", 1)[1].strip().splitlines()[0]
                block = {"type": "tool_use", "id": "toolu_01", "name": "Bash", "input": {}}
                delta = {"type": "input_json_delta", "partial_json": json.dumps({"command": cmd, "description": "probe"})}
                stop = "tool_use"
            elif "WRITE:" in prompt:
                path = prompt.split("WRITE:", 1)[1].strip().splitlines()[0]
                block = {"type": "tool_use", "id": "toolu_01", "name": "Write", "input": {}}
                delta = {"type": "input_json_delta", "partial_json": json.dumps({"file_path": path, "content": "{}\n"})}
                stop = "tool_use"
            else:
                block, delta, stop = {"type": "text", "text": ""}, {"type": "text_delta", "text": "ok"}, "end_turn"
            usage = {"input_tokens": 1, "output_tokens": 1}
            start = {"id": "msg_01", "type": "message", "role": "assistant", "model": body.get("model", "x"),
                     "content": [], "stop_reason": None, "stop_sequence": None, "usage": usage}
            if not body.get("stream"):
                content = dict(block)
                if block["type"] == "tool_use":
                    content["input"] = json.loads(delta["partial_json"])
                else:
                    content["text"] = delta["text"]
                return self.reply("application/json", json.dumps(dict(start, content=[content], stop_reason=stop)).encode())
            events = [
                {"type": "message_start", "message": start},
                {"type": "content_block_start", "index": 0, "content_block": block},
                {"type": "content_block_delta", "index": 0, "delta": delta},
                {"type": "content_block_stop", "index": 0},
                {"type": "message_delta", "delta": {"stop_reason": stop, "stop_sequence": None}, "usage": {"output_tokens": 1}},
                {"type": "message_stop"},
            ]
            self.reply("text/event-stream", "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events).encode())

        def log_message(self, *a):
            pass

    http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
  '';
in
assert lib.assertMsg (
  builtins.compareVersions older current < 0
) "openrig-guest: the fake older version must be lower than ${current}";
pkgs.testers.runNixOSTest {
  name = "openrig-guest";
  nodes.machine = {
    imports = [
      (import ./_openrig/guest.nix {
        inherit self;
        claudeEnv = "/run/rig/claude.env";
      })
    ];
    virtualisation.memorySize = 3072;
    virtualisation.diskSize = 4096;
    environment.systemPackages = [
      pkgs.curl
      pkgs.jq
      # The forge and Anthropic API stubs.
      pkgs.python3
    ];
    services.imperium.openrigGuest = {
      inherit package;
      identity = {
        inherit account forgeHost;
      };
      # A rule `claude doctor` flags on purpose, so its report shows that it
      # read the managed settings, and that it flags nothing else.
      allowances.extra = [
        "Bash(just --list)"
        "Bash(typos)"
        "Bash(typos *)"
        "Write(//tmp/openrig-canary/**)"
      ];
      settings."snapshots.periodic.retention_keep" = 20;
      # As rig-personal: the serialised order must read back "claude,codex".
      providers = [
        "claude"
        "codex"
      ];
      humans.manjo = {
        displayName = "manjo";
        default = true;
      };
    };
    # No kernel rig: it would launch Claude seats.
    systemd.user.services.openrig-daemon.environment.OPENRIG_NO_KERNEL = "1";

    specialisation = {
      # retention_keep no longer declared; manjo changed; a second person,
      # now the default.
      changed.configuration.services.imperium.openrigGuest = {
        settings = lib.mkForce { };
        humans = lib.mkForce {
          manjo = {
            displayName = "Manjo P";
            deliveryClass = "A";
          };
          ops = {
            displayName = "Ops";
            default = true;
          };
        };
      };
      # A declared key the guest's config.json makes `rig config set` refuse
      # (the test writes criticalPercent 40; 50 >= 40 breaks the pair rule).
      badpair.configuration.services.imperium.openrigGuest.settings = {
        "health.context_pressure.warning_percent" = 50;
      };
      older.configuration.services.imperium.openrigGuest.package = lib.mkForce olderPackage;
      allowed.configuration.services.imperium.openrigGuest = {
        package = lib.mkForce olderPackage;
        allowDowngradeFrom = current;
      };
      # The MCP overlay: only its files are checked (never switched to).
      mcp.configuration.services.imperium.openrigGuest.mcpServers = {
        context7 = "https://mcp.context7.com/mcp";
        local = "http://127.0.0.1:9/mcp";
      };
    };
  };

  testScript =
    { nodes, ... }:
    let
      toplevel = nodes.machine.system.build.toplevel;
      guest = nodes.machine.services.imperium.openrigGuest;
      # What the guest runs: the package with the rules (overlay.nix).
      final = guest.finalPackage;
      mcp = nodes.machine.specialisation.mcp.configuration;
      # One seat on OpenRig's `stub` runtime (its deterministic test harness:
      # the normal launch, projection and startup-file path, no model), so
      # the culture block lands in the seat's AGENTS.md as it would in a
      # Claude seat's CLAUDE.md. JSON is YAML.
      probeSpec = pkgs.writeText "probe-rig.yaml" (
        builtins.toJSON {
          version = "0.2";
          name = "probe";
          pods = [
            {
              id = "dev";
              label = "Probe";
              members = [
                {
                  id = "seat";
                  agent_ref = "path:${final.cliRoot}/daemon/specs/agents/development/implementer";
                  runtime = "stub";
                  profile = "default";
                  cwd = "/home/rig/probe-seat";
                }
              ];
              edges = [ ];
            }
          ];
          edges = [ ];
        }
      );
    in
    ''
      import shlex

      H = "${home}"
      B = "${backups}"

      def rig(cmd):
          return machine.succeed(
              "runuser -l rig -c "
              + shlex.quote("export XDG_RUNTIME_DIR=/run/user/1000; " + cmd)
          )

      def rig_fail(cmd):
          machine.fail(
              "runuser -l rig -c "
              + shlex.quote("export XDG_RUNTIME_DIR=/run/user/1000; " + cmd)
          )

      def ready():
          machine.wait_until_succeeds("curl -sf http://127.0.0.1:7433/healthz", timeout=180)

      def journal():
          return machine.succeed("journalctl _SYSTEMD_USER_UNIT=openrig-daemon.service --no-pager -o cat")

      def record():
          return machine.succeed(f"cat {H}/nix-version").strip()

      def modes_ok(label):
          bad = machine.succeed(
              f"find {H} \\( -path '{H}/reference/policies/builtin/*' -o -path '{H}/${relay}/*' \\) -prune"
              + " -o ! -type l ! -perm -u+w -print"
          )
          assert bad.strip() == "", f"{label}: files without u+w:\n{bad}"

      def switch(path):
          machine.succeed(f"{path}/bin/switch-to-configuration test")
          rig("systemctl --user daemon-reload")

      def backups():
          return sorted(machine.succeed(f"ls {B} 2>/dev/null || true").split())

      machine.wait_for_unit("multi-user.target")
      machine.wait_for_unit("openrig-daemon.service", user="rig")

      with subtest("first start: the store package, copies keep the owner's write bit"):
          ready()
          assert record() == "${current}", record()
          # A fresh home: nothing to back up.
          machine.succeed(f"test ! -e {B}")
          machine.succeed(f"test -d {H}/plugins")
          # The exclusion is real: the builtin references are 0444.
          machine.succeed(
              f"find {H}/reference/policies/builtin -type f ! -perm -u+w | grep -q ."
          )
          modes_ok("first start")

      with subtest("second start re-vendors over the first's copies"):
          rig("systemctl --user stop openrig-daemon")
          # A stale, read-only relay copy: OpenRig must replace it anyway.
          machine.succeed(
              f"stat -c %a {H}/${relay}/activity-relay.cjs | grep -qv '^[67]'"
          )
          rig(
              f"chmod u+w {H}/${relay}/activity-relay.cjs"
              + f" && echo stale > {H}/${relay}/activity-relay.cjs"
              + f" && chmod a-w {H}/${relay}/activity-relay.cjs"
          )
          rig("systemctl --user start openrig-daemon")
          ready()
          machine.succeed(
              f"cmp {H}/${relay}/activity-relay.cjs"
              + " ${final.cliRoot}/daemon/assets/plugins/openrig-core/hooks/scripts/activity-relay.cjs"
          )
          modes_ok("second start")
          j = journal()
          assert j.count("OpenRig daemon listening") == 2, j
          assert "setup warning" not in j, j
          assert "conflicting" not in j.lower(), j
          assert backups() == [], backups()

      with subtest("rig and the recorded rigCommand are the store package's"):
          assert rig("command -v rig").strip() == "/etc/profiles/per-user/rig/bin/rig"
          assert rig("echo $OPENRIG_RIG_BIN").strip() == "/etc/profiles/per-user/rig/bin/rig"
          machine.succeed(
              f"jq -e --arg c ${final.cliRoot} '.rigCommand | tostring | contains($c)' {H}/activity-endpoint.json"
          )
          rig("rig doctor --json > /tmp/doctor.json || true")
          print(machine.succeed("jq -r '.checks[] | \"\\(.status)\\t\\(.name)\"' /tmp/doctor.json"))
          machine.succeed(
              "jq -e '[.checks[] | select(.name == \"daemon_dist\" or .name == \"ui_dist\") | .status]"
              + " | length == 2 and all(. == \"pass\")' /tmp/doctor.json"
          )

      with subtest("a home without a record (the npm install's) is backed up once; the belt"):
          rig("systemctl --user stop openrig-daemon")
          machine.succeed(f"rm {H}/nix-version")
          # A copy left without the write bit (as by an unpatched release):
          # the belt gives it back before the daemon starts.
          stale = machine.succeed(f"find {H}/plugins -type f -name '*.md' | head -n1").strip()
          assert stale, "no vendored plugin file"
          rig(f"chmod a-w {stale}")
          rig("systemctl --user start openrig-daemon")
          ready()
          machine.succeed(f"test -w {stale} || stat -c %a {stale} | grep -q '^[67]'")
          assert stale in journal(), "the belt did not log its fix"
          assert record() == "${current}", record()
          [b] = backups()
          assert b.startswith("unrecorded-to-${current}-"), b
          print(machine.succeed(f"${checkBackup} {B}/{b}"))

      with subtest("an older package is refused and touches nothing"):
          rig("systemctl --user stop openrig-daemon")
          before = backups()
          db = machine.succeed(f"sha256sum {H}/openrig.sqlite")
          switch("${toplevel}/specialisation/older")
          rig_fail("systemctl --user start openrig-daemon")
          machine.wait_until_succeeds(
              "systemctl --user -M rig@ show -P ActiveState openrig-daemon | grep -qx failed"
          )
          j = journal()
          assert "refusing to start OpenRig ${older}" in j, j
          # Retried up to the start limit, each time refused.
          assert "recorded OpenRig ${older}" not in j, j
          assert record() == "${current}", record()
          assert backups() == before, backups()
          assert machine.succeed(f"sha256sum {H}/openrig.sqlite") == db

      with subtest("allowDowngradeFrom: started after a backup"):
          # Old backups, for the retention below: two of one from-version,
          # and more from-versions than are kept.
          for name in [
              "0.6.0-to-0.7.0-20200101T000000Z",
              "0.6.0-to-0.7.0-20200102T000000Z",
              "0.1.0-to-0.2.0-20190101T000000Z",
              "0.2.0-to-0.3.0-20190102T000000Z",
              "0.3.0-to-0.4.0-20190103T000000Z",
              "0.4.0-to-0.5.0-20190104T000000Z",
          ]:
              rig(f"cp {B}/{before[0]} {B}/{name}.sqlite")
          switch("${toplevel}/specialisation/allowed")
          rig("systemctl --user reset-failed openrig-daemon")
          rig("systemctl --user start openrig-daemon")
          ready()
          assert record() == "${older}", record()
          down = [b for b in backups() if b.startswith("${current}-to-${older}-")]
          assert len(down) == 1, backups()
          print(machine.succeed(f"${checkBackup} {B}/{down[0]}"))

      with subtest("back on the current package: backed up, old backups pruned"):
          rig("systemctl --user stop openrig-daemon")
          switch("${toplevel}")
          rig("systemctl --user start openrig-daemon")
          ready()
          assert record() == "${current}", record()
          names = backups()
          froms = sorted(n.split("-to-")[0] for n in names)
          assert froms == sorted(["${older}", "${current}", "unrecorded", "0.6.0", "0.4.0"]), names
          assert "0.6.0-to-0.7.0-20200102T000000Z.sqlite" in names, names
          up = [b for b in names if b.startswith("${older}-to-${current}-")]
          assert len(up) == 1, names
          print(machine.succeed(f"${checkBackup} {B}/{up[0]}"))
          modes_ok("after the round trip")

      # Phase 3 (README "OpenRig"): secrets, settings, people, excludes, tmux.
      import json

      T = "/run/rig/forgejo-token"
      STATE = "/home/rig/.local/state/openrig-nix/config-keys"
      FAILED = "/home/rig/.local/state/openrig-nix/config-failed"
      IGNORE = "/home/rig/.config/git/ignore"
      EXCLUDES = json.loads('${builtins.toJSON nodes.machine.services.imperium.openrigGuest.gitExcludes}')

      def config(key):
          return json.loads(rig(f"rig config get {key} --json"))

      def people():
          return {h["entityId"]: h for h in json.loads(rig("rig gateway human list --json"))["humans"]}

      def default_person():
          return json.loads(rig("rig gateway default"))

      def reconcile_log():
          return machine.succeed(
              "journalctl _SYSTEMD_USER_UNIT=openrig-reconcile.service --no-pager -o cat"
          )

      def restart():
          rig("systemctl --user restart openrig-daemon")
          ready()
          # Already pulled in by the start; this waits for that run (or
          # makes one more, which must change nothing).
          rig("systemctl --user start openrig-reconcile")

      def secret(content):
          machine.succeed("mkdir -p /run/credstore")
          if content is None:
              machine.succeed("rm -f /run/credstore/forgejo-token")
          else:
              machine.succeed(
                  f"printf %s {shlex.quote(content)} > /run/credstore/forgejo-token"
                  + " && chmod 0600 /run/credstore/forgejo-token"
              )

      def token_file():
          assert machine.succeed(f"stat -c '%a %U %G' {T}").strip() == "600 rig users"
          return machine.succeed(f"cat {T}")

      with subtest("the daemon's start pulled in openrig-reconcile"):
          # Nothing has started it by hand yet.
          machine.wait_until_succeeds(
              "journalctl _SYSTEMD_USER_UNIT=openrig-reconcile.service --no-pager -o cat"
              + " | grep -q 'openrig-reconcile: adding manjo'"
          )
          assert "manjo" in people()

      with subtest("rig-secrets: rig's alone; none, empty and valid work; malformed fails"):
          machine.succeed("systemctl is-active rig-secrets")
          assert machine.succeed("stat -c '%a %U %G' /run/rig").strip() == "700 rig users"
          # Booted without a credential.
          assert token_file() == ""
          token = "a" * 40
          secret(token + "\n")
          machine.succeed("systemctl restart rig-secrets")
          assert token_file() == token
          rig(f"test -r {T}")
          secret("")
          machine.succeed("systemctl restart rig-secrets")
          assert token_file() == ""
          secret(token)
          machine.succeed("systemctl restart rig-secrets")
          secret("not-a-token")
          machine.fail("systemctl restart rig-secrets")
          assert token_file() == ""
          assert "not a Forgejo token" in machine.succeed("journalctl -u rig-secrets --no-pager -o cat")
          secret(None)
          machine.succeed("systemctl restart rig-secrets")
          assert token_file() == ""

      with subtest("rig config: declared keys from the file, re-applied, others left alone"):
          for key, value in [("provider.selected", "claude,codex"), ("snapshots.periodic.retention_keep", 20)]:
              c = config(key)
              assert c["source"] == "file" and c["value"] == value, (key, c)
          print(rig("rig config --with-source"))
          assert machine.succeed(f"cat {STATE}").split() == [
              "provider.selected", "snapshots.periodic.retention_keep"
          ], machine.succeed(f"cat {STATE}")
          rig("rig config set snapshots.periodic.retention_keep 7")
          rig("rig config set output.compact true")
          # Junk in the state file: never handed to `rig config reset`.
          rig(f"printf '%s\\n' 'Bad Key' -- '--all' >> {STATE}")
          restart()
          assert config("snapshots.periodic.retention_keep")["value"] == 20
          c = config("output.compact")
          assert c["source"] == "file" and c["value"] is True, c
          assert machine.succeed(f"cat {STATE}").split() == [
              "provider.selected", "snapshots.periodic.retention_keep"
          ], machine.succeed(f"cat {STATE}")
          j = journal()
          assert "skipping 'Bad Key'" in j and "skipping '--all'" in j, j
          machine.succeed(f"test ! -e {FAILED}")

      with subtest("people: added once after a start, then a no-op; others left alone"):
          p = people()
          assert p["manjo"]["displayName"] == "manjo" and p["manjo"]["deliveryClass"] == "B", p
          # The only person: the default without a recorded choice.
          assert default_person()["default"] == "manjo", default_person()
          rig("rig gateway human add guest --display-name Guest --delivery-class C")
          restart()
          log = reconcile_log()
          assert log.count("openrig-reconcile: adding manjo") == 1, log
          assert "display-name" not in log and "delivery-class" not in log, log
          p = people()
          assert p["guest"]["displayName"] == "Guest", p
          # Two people now; manjo was made the default on purpose.
          assert default_person()["default"] == "manjo", default_person()

      with subtest("git excludes: merged once each, a line already there stays"):
          before = machine.succeed(f"cat {IGNORE}")
          for line in EXCLUDES:
              assert before.splitlines().count(line) == 1, (line, before)
          rig(f"printf 'mine.log' > {IGNORE}")
          restart()
          lines = machine.succeed(f"cat {IGNORE}").splitlines()
          assert lines == ["mine.log"] + EXCLUDES, lines
          same = machine.succeed(f"sha256sum {IGNORE}")
          restart()
          assert machine.succeed(f"sha256sum {IGNORE}") == same
          assert rig("cd /tmp && git config --get core.excludesFile || echo unset").strip() == "unset"

      with subtest("tmux: OpenRig's mouse and history-limit"):
          rig("tmux -L phase3 new-session -d")
          assert rig("tmux -L phase3 show -gv mouse").strip() == "on"
          assert rig("tmux -L phase3 show -gv history-limit").strip() == "10000"
          assert rig("tmux -L phase3 show -gv default-terminal").strip() == "tmux-256color"
          rig("tmux -L phase3 kill-server")
          # The daemon starts its server on the default socket of an
          # environment without TMUX_TMPDIR; a login shell must look there.
          assert rig("echo ''${TMUX_TMPDIR:-unset}").strip() == "unset"
          pid = machine.succeed(
              "systemctl --user -M rig@ show -P MainPID openrig-daemon"
          ).strip()
          machine.fail(f"tr '\\0' '\\n' < /proc/{pid}/environ | grep -q '^TMUX_TMPDIR='")
          rig("tmux new-session -d -s probe")
          machine.succeed("test -S /tmp/tmux-1000/default")
          rig("tmux kill-session -t probe")

      with subtest("a dropped key is reset; a changed person gets human set; a new default"):
          # Set in the guest, not declared: human set must keep it.
          rig("rig gateway human set manjo availability focus")
          rig("systemctl --user stop openrig-daemon")
          switch("${toplevel}/specialisation/changed")
          restart()
          c = config("snapshots.periodic.retention_keep")
          assert c["source"] == "default", c
          assert config("provider.selected")["source"] == "file"
          assert config("output.compact")["source"] == "file"
          assert machine.succeed(f"cat {STATE}").split() == ["provider.selected"]
          p = people()
          assert p["manjo"]["displayName"] == "Manjo P" and p["manjo"]["deliveryClass"] == "A", p
          assert p["ops"]["displayName"] == "Ops", p
          assert p["guest"]["displayName"] == "Guest", p
          assert default_person()["default"] == "ops", default_person()
          log = reconcile_log()
          assert "manjo display-name 'manjo' -> 'Manjo P'" in log, log
          assert "manjo delivery-class B -> A" in log, log
          assert p["manjo"]["availability"] == "focus", p

      with subtest("back: the key is set again, manjo restored and the default"):
          rig("systemctl --user stop openrig-daemon")
          switch("${toplevel}")
          restart()
          c = config("snapshots.periodic.retention_keep")
          assert c["source"] == "file" and c["value"] == 20, c
          p = people()
          assert p["manjo"]["displayName"] == "manjo" and p["manjo"]["deliveryClass"] == "B", p
          # No longer declared, but never removed.
          assert "ops" in p, p
          assert default_person()["default"] == "manjo", default_person()
          assert p["manjo"]["availability"] == "focus", p

      with subtest("a set config.json refuses doesn't keep the daemon down"):
          rig("systemctl --user stop openrig-daemon")
          cfgfile = "${home}/config.json"
          rig(
              f"jq '.health.contextPressure.criticalPercent = 40' {cfgfile} > {cfgfile}.new"
              + f" && mv {cfgfile}.new {cfgfile}"
          )
          switch("${toplevel}/specialisation/badpair")
          rig("systemctl --user start openrig-daemon")
          ready()
          machine.succeed("systemctl --user -M rig@ is-active openrig-daemon")
          assert "1 setting(s) not applied" in journal(), journal()
          failed = machine.succeed(f"cat {FAILED}")
          assert "set health.context_pressure.warning_percent" in failed, failed
          # Shows as a failed unit (after doing the people).
          rig_fail("systemctl --user start openrig-reconcile")
          assert "health.context_pressure.warning_percent" in machine.succeed(f"cat {STATE}")
          # Fixed in the guest: the next start applies it and clears the marker.
          rig(
              f"jq 'del(.health.contextPressure.criticalPercent)' {cfgfile} > {cfgfile}.new"
              + f" && mv {cfgfile}.new {cfgfile}"
          )
          restart()
          c = config("health.context_pressure.warning_percent")
          assert c["source"] == "file" and c["value"] == 50, c
          machine.succeed(f"test ! -e {FAILED}")

      with subtest("back again: the pair key is reset"):
          rig("systemctl --user stop openrig-daemon")
          switch("${toplevel}")
          restart()
          assert config("health.context_pressure.warning_percent")["source"] == "default"
          assert machine.succeed(f"cat {STATE}").split() == [
              "provider.selected", "snapshots.periodic.retention_keep"
          ]
          modes_ok("after phase 3")

      # Phase 4 (README "OpenRig", rules): the rules in the package, fj,
      # Claude Code's managed settings, the seats' tools.
      FJKEYS = "/home/rig/.local/share/forgejo-cli/keys.json"
      MS = "/etc/claude-code/managed-settings.json"
      CULTURE = "daemon/assets/guidance/CULTURE-default.md"
      RULES_HEAD = "## Forge: Forgejo, not GitHub"
      FORGE_KEY = "127.0.0.1:${toString forgePort}"
      REPO = "/home/rig/probe-repo"
      SEAT = "/home/rig/probe-seat"
      API_LOG = "/tmp/fake-anthropic.log"

      def fj_login_log():
          return machine.succeed("journalctl -u rig-fj-login --no-pager -o cat")

      def fj_keys():
          return json.loads(machine.succeed(f"cat {FJKEYS}"))["hosts"]

      with subtest("the rules: appended once to the pinned culture file; rig runs the copy"):
          # Built with the test: a stale pin fails the overlay's build.
          machine.succeed("test -e ${stalePinCheck}")
          culture = machine.succeed("cat ${final.cliRoot}/" + CULTURE)
          pristine = machine.succeed("cat ${package.cliRoot}/" + CULTURE)
          assert culture.startswith(pristine + "\n" + RULES_HEAD + "\n"), culture
          assert culture.count(RULES_HEAD) == 1, culture
          for part in [
              "You are `${account}`",
              "git push origin HEAD:refs/for/master -o topic=<topic> -o title=",
              '-o description="{base64}',
              "fj pr edit <n> title",
              "Stage explicit paths only",
              "never use `gh`",
              "`claude auth status`",
              "Never type `exit`",
          ]:
              assert part in culture, part
          assert rig("readlink -f $(command -v rig)").strip() == "${final}/bin/rig"
          pid = machine.succeed("systemctl --user -M rig@ show -P MainPID openrig-daemon").strip()
          assert "${final.daemonEntry}" in machine.succeed(f"tr '\\0' ' ' < /proc/{pid}/cmdline")

      with subtest("seat tools on PATH, fj's version"):
          for tool in ["just", "typos", "jq", "fj"]:
              assert rig(f"command -v {tool}").strip() == f"/etc/profiles/per-user/rig/bin/{tool}", tool
          rig_fail("command -v devenv")
          rig("just --version && typos --version")
          assert rig("fj version").strip() == "fj v${pkgs.forgejo-cli.version}", rig("fj version")

      with subtest("rig-fj-login without a token: skipped, nothing written"):
          machine.succeed("systemctl is-active rig-fj-login")
          assert "no Forgejo token" in fj_login_log(), fj_login_log()
          machine.succeed(f"test ! -e {FJKEYS}")

      with subtest("rig-fj-login: a token logs fj in, a new one replaces it, neither printed"):
          token = "d" * 40
          machine.succeed(
              f"systemd-run --unit=forge-stub python3 ${forgeStub} {token} ${toString forgePort}"
          )
          machine.wait_for_open_port(${toString forgePort})
          secret(token)
          machine.succeed("systemctl restart rig-secrets")
          machine.succeed("systemctl restart rig-fj-login")
          assert machine.succeed(f"stat -c '%a %U' {FJKEYS}").strip() == "600 rig"
          assert fj_keys() == {FORGE_KEY: {"type": "Application", "token": token}}, fj_keys()
          who = rig("fj -H ${forgeHost} whoami")
          assert "${account}@" + FORGE_KEY in who, who
          # Rotated: the stub knows only the first token, so whoami now fails.
          token2 = "e" * 40
          secret(token2)
          machine.succeed("systemctl restart rig-secrets")
          machine.succeed("systemctl restart rig-fj-login")
          assert fj_keys() == {FORGE_KEY: {"type": "Application", "token": token2}}, fj_keys()
          rig_fail("fj -H ${forgeHost} whoami")
          # Again: still one login, the same.
          machine.succeed("systemctl restart rig-fj-login")
          assert fj_keys() == {FORGE_KEY: {"type": "Application", "token": token2}}, fj_keys()
          log = fj_login_log()
          assert token not in log and token2 not in log, log
          assert "fj logged in to " + FORGE_KEY + " as ${account}" in log, log
          # No token any more: the login is left as it is.
          secret(None)
          machine.succeed("systemctl restart rig-secrets")
          machine.succeed("systemctl restart rig-fj-login")
          assert fj_keys() == {FORGE_KEY: {"type": "Application", "token": token2}}, fj_keys()
          assert fj_login_log().count("no Forgejo token") == 2, fj_login_log()

      with subtest("managed settings: a root-owned file Claude Code reads, gh denied"):
          assert machine.succeed(f"stat -c '%a %U %F' {MS}").strip() == "444 root regular file"
          ms = json.loads(machine.succeed(f"cat {MS}"))
          assert ms["permissions"]["deny"] == ["Bash(gh)", "Bash(gh *)"], ms
          allow = ms["permissions"]["allow"]
          for rule in [
              "Edit(//home/rig/.openrig/workspace/rosters/**)",
              "Bash(git switch *)",
              "Bash(git add *)",
              "Bash(git commit *)",
              "Bash(git push origin HEAD:refs/for/master*)",
              "Bash(just --list)",
              "Bash(typos *)",
          ]:
              assert rule in allow, (rule, allow)
          # AGit only.
          assert [r for r in allow if r.startswith("Bash(git push")] == [
              "Bash(git push origin HEAD:refs/for/master*)"
          ], allow
          assert "deniedMcpServers" not in ms, ms
          doctor = rig("cd /tmp && timeout 120 claude doctor < /dev/null 2>&1 || true")
          print(doctor)
          # It read the file: the one rule the test made wrong on purpose is
          # flagged, as managed policy, and nothing else is.
          section = doctor.split("Permission rules that may not work as written", 1)[1].split("\n\n", 1)[0]
          flagged = [l for l in section.splitlines() if l.startswith("- ")]
          assert len(flagged) == 1, section
          assert "(managed policy settings): Write(//tmp/openrig-canary/**)" in flagged[0], section
          assert "leads outside /etc/claude-code" not in doctor, doctor

      with subtest("managed rules take effect in claude -p: gh denied, the Forgejo set allowed"):
          machine.succeed(
              f"systemd-run --unit=fake-anthropic python3 ${fakeAnthropic} ${toString apiPort} {API_LOG}"
          )
          machine.wait_for_open_port(${toString apiPort})
          rig(
              f"mkdir -p {REPO} && cd {REPO} && git init -q -b master"
              + " && git config user.name probe && git config user.email probe@localhost"
              + " && echo hi > probe.txt"
          )

          def claude_run(cmd, verb="RUN"):
              before = machine.succeed(f"cat {API_LOG} 2>/dev/null || true").splitlines()
              out = rig(
                  f"cd {REPO} && ANTHROPIC_BASE_URL=http://127.0.0.1:${toString apiPort}"
                  + " ANTHROPIC_API_KEY=sk-ant-probe CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"
                  + f" timeout 180 claude -p {shlex.quote(verb + ': ' + cmd)} < /dev/null 2>&1"
              )
              lines = machine.succeed(f"cat {API_LOG}").splitlines()
              assert len(lines) == len(before) + 1, (cmd, out, lines)
              result = json.loads(lines[-1])
              print(cmd, "->", result)
              return result

          r = claude_run("gh pr list")
          assert r["is_error"] and "denied" in r["content"], r
          r = claude_run("git add probe.txt")
          assert not r["is_error"], r
          assert rig(f"cd {REPO} && git diff --cached --name-only").strip() == "probe.txt"
          r = claude_run("git commit -m probe")
          assert not r["is_error"], r
          assert rig(f"cd {REPO} && git log --format=%s").strip() == "probe"
          # Not in the list: refused without a person to ask.
          r = claude_run("touch unlisted.txt")
          assert r["is_error"], r
          machine.fail(f"test -e {REPO}/unlisted.txt")
          # The rosters allowance (an absolute `//` Edit rule) covers a new
          # file there, outside the session's directory; a sibling isn't.
          rosters = "${home}/workspace/rosters"
          rig(f"mkdir -p {rosters}")
          r = claude_run(f"{rosters}/probe.json", verb="WRITE")
          assert not r["is_error"], r
          machine.succeed(f"test -s {rosters}/probe.json")
          r = claude_run("${home}/workspace/probe.json", verb="WRITE")
          assert r["is_error"], r
          machine.fail("test -e ${home}/workspace/probe.json")

      with subtest("git excludes hold in a checkout; the line that was there before stays"):
          rig(
              f"cd {REPO} && mkdir -p .openrig .claude/plugins .codex sub/.claude"
              + " && echo '{}' > .mcp.json"
              + " && touch .openrig/x .claude/settings.local.json .claude/plugins/x .codex/x"
              + " sub/.claude/settings.local.json mine.log visible.txt"
          )
          status = rig(f"cd {REPO} && git status --porcelain --untracked-files=all")
          assert [l[3:] for l in status.splitlines()] == ["visible.txt"], status
          assert machine.succeed(f"cat {IGNORE}").splitlines()[0] == "mine.log"

      with subtest("a seat's managed culture block carries the rules, again after a relaunch"):
          begin = "<!-- BEGIN OpenRig MANAGED BLOCK: CULTURE-default.md -->"
          end = "<!-- END OpenRig MANAGED BLOCK: CULTURE-default.md -->"

          def seat_block():
              machine.wait_until_succeeds(f"grep -qF '{RULES_HEAD}' {SEAT}/AGENTS.md", timeout=180)
              text = machine.succeed(f"cat {SEAT}/AGENTS.md")
              assert text.count(begin) == 1 and text.count(RULES_HEAD) == 1, text
              inner = text.split(begin, 1)[1].split(end, 1)[0]
              assert RULES_HEAD in inner and "You are `${account}`" in inner, inner

          rig(f"mkdir -p {SEAT} /home/rig/probe-spec && cp ${probeSpec} /home/rig/probe-spec/rig.yaml")
          print(rig("rig up /home/rig/probe-spec/rig.yaml 2>&1 || true"))
          seat_block()
          print(rig("rig ps --nodes -A 2>&1 || true"))
          rig(f"printf 'stale\\n' > {SEAT}/AGENTS.md")
          print(rig("rig seat launch dev-seat@probe --fresh --stop --reason phase4-test 2>&1 || true"))
          seat_block()
          print(rig("rig down probe --delete 2>&1 || true"))

      with subtest("the MCP overlay (mcp specialisation): fragments and the managed deny"):
          cli = "${mcp.services.imperium.openrigGuest.finalPackage.cliRoot}"
          runtime = cli + "/daemon/specs/agents/shared/runtime"
          frag = json.loads(machine.succeed(f"cat {runtime}/claude-mcp.fragment.json"))
          assert frag == {"mcpServers": {
              "context7": {"type": "http", "url": "https://mcp.context7.com/mcp"},
              "local": {"type": "http", "url": "http://127.0.0.1:9/mcp"},
          }}, frag
          toml = machine.succeed(f"cat {runtime}/codex-config.fragment.toml")
          assert "[mcp_servers.local]" in toml and "exa" not in toml, toml
          ms = json.loads(machine.succeed(
              "cat ${mcp.environment.etc."claude-code/managed-settings.json".source}"
          ))
          assert ms["deniedMcpServers"] == [{"serverName": "exa"}], ms
          assert machine.succeed(f"cat {cli}/" + CULTURE).count(RULES_HEAD) == 1
          # Without mcpServers the shipped fragments stay.
          assert "[mcp_servers.exa]" in machine.succeed(
              "cat ${final.cliRoot}/daemon/specs/agents/shared/runtime/codex-config.fragment.toml"
          )
          modes_ok("after phase 4")
    '';
}
