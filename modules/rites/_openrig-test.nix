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
    services.imperium.openrigGuest = { inherit package; };
    # No kernel rig: it would launch Claude seats.
    systemd.user.services.openrig-daemon.environment.OPENRIG_NO_KERNEL = "1";

    specialisation = {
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
    '';
}
