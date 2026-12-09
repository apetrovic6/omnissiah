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
    ];
    services.imperium.openrigGuest = {
      inherit package;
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
    };
  };

  testScript =
    { nodes, ... }:
    let
      toplevel = nodes.machine.system.build.toplevel;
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
              + " ${package.cliRoot}/daemon/assets/plugins/openrig-core/hooks/scripts/activity-relay.cjs"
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
              f"jq -e --arg c ${package.cliRoot} '.rigCommand | tostring | contains($c)' {H}/activity-endpoint.json"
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
    '';
}
