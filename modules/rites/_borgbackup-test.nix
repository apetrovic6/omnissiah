# VM test of the backups (docs/manual.md "Backups", HOM-24): the client job overrides in
# ./_borgbackup-client.nix, the staging helpers ./_sqlite-stage.nix and
# ./_stopped-copy.nix, the NAS's forced-command line from ./_borg-nas-keys.nix, and
# the NAS container's Koofr sync ./_koofr-sync.nix, against a NixOS stand-in for the
# NAS container and a local directory standing in for Koofr.
# (Underscore prefix: import-tree would otherwise load it as a flake module.)
# A flake check (`checks.x86_64-linux.borgbackup`, modules/manufactorum/checks.nix);
# on its own:
#   nix build -L --no-link .#checks.x86_64-linux.borgbackup
# `git add` new files first, or the flake's git-tree copy will not see them.
#
# clan-core's borgbackup client role is a clan service, not an importable module, so
# the job is declared here the way that role declares it (clanServices/borgbackup:
# paths from clan.core.state, repokey with a passCommand, every state's pre-backup
# command in a `+` ExecStartPre and post-backup command in a `+` ExecStopPost, both
# timeouts infinity, its prune settings), and the real clan.core.state module is
# imported. What it proves:
#   - a backup runs while a service keeps writing a WAL-mode SQLite database, the
#     copy passes integrity_check, the live files are excluded, nothing root-owned
#     appears in the service's home, and the service keeps writing;
#   - a non-SQLite *.db file is still in the archive (copied into staging);
#   - a service that must be stopped for its copy (Home Assistant's pattern) is
#     restarted every run, its staged copy is in the archive, and it is running
#     again after a pre-backup command killed by the start timeout;
#   - a NAS that accepts connections and then hangs ends the run at RuntimeMaxSec,
#     with a non-zero exit in the metrics;
#   - files changing during a run make borg warn, and the run still succeeds;
#   - the repository is created append-only (`append_only = 1` in its config);
#   - retention is ours (14d/8w/12m), not clan-core's;
#   - the metrics file: exit 0 and a success time after a good run; after a failed
#     run (NAS down) a non-zero exit and the SAME success time; promtool accepts it;
#   - the forced command confines the key to its own repository;
#   - koofr-sync: copies the repository without lock files, writes valid metrics,
#     purges borg-old by the displacement date in the directory name (a displaced
#     file with a 90-day-old mtime survives), refuses a second concurrent run, and
#     does not mirror a repository that fails `borg check`.
{ flake }:
let
  pkgs = flake.inputs.nixpkgs.legacyPackages.x86_64-linux;
  inherit (pkgs) lib;
  inherit (flake.lib.backup) nas koofrStatus;
  keys = import ./_borg-nas-keys.nix { inherit lib; };
  sqliteStage = import ./_sqlite-stage.nix { inherit pkgs; };
  stoppedCopy = import ./_stopped-copy.nix { inherit pkgs; };
  koofrSync = import ./_koofr-sync.nix { inherit pkgs nas koofrStatus; };
  clientKey = pkgs.runCommand "borg-test-key" { nativeBuildInputs = [ pkgs.openssh ]; } ''
    mkdir $out
    ssh-keygen -q -t ed25519 -N "" -C "" -f $out/key
  '';
  passphrase = pkgs.writeText "borg-test-pass" "correct horse battery staple";
  home = "/var/lib/svc";
  staging = "/var/lib/svc-backup-staging";
  stopped = "/var/lib/stopped";
  extra = "/var/lib/svc-extra";
  stoppedStaging = "/var/lib/stopped-backup-staging";
  prom = "/var/lib/node-exporter-textfile/borgbackup-nas.prom";
  dropIn = "/run/systemd/system/borgbackup-job-nas.service.d/test.conf";
in
pkgs.testers.runNixOSTest {
  name = "borgbackup";

  nodes.nas =
    { ... }:
    {
      services.openssh.enable = true;
      users.users.${nas.user} = {
        isNormalUser = true;
        group = nas.user;
        openssh.authorizedKeys.keys = [
          (keys.line {
            borg = "${pkgs.borgbackup}/bin/borg";
            inherit (nas) base;
            machine = "client";
            publicKey = builtins.readFile "${clientKey}/key.pub";
          })
        ];
      };
      users.groups.${nas.user} = { };
      environment.systemPackages = [
        pkgs.borgbackup
        pkgs.prometheus.cli
        koofrSync
      ];
      # The container's volumes, and "Koofr" as an rclone alias to a local directory.
      systemd.tmpfiles.rules = [
        "d ${nas.base} 0700 ${nas.user} ${nas.user} -"
        "d /status 0755 ${nas.user} ${nas.user} -"
        "d /var/log/borg-nas 0755 ${nas.user} ${nas.user} -"
        "d /srv/koofr 0700 ${nas.user} ${nas.user} -"
        "L+ /config/rclone/rclone.conf - - - - ${pkgs.writeText "rclone.conf" ''
          [koofr]
          type = alias
          remote = /srv/koofr
        ''}"
      ];
    };

  nodes.client =
    {
      config,
      lib,
      ...
    }:
    let
      # As clan-core runs them: every state's command, failures collected.
      runAll =
        kind:
        pkgs.writeShellScript "${kind}-backup-commands" ''
          rc=0
          ${lib.concatMapStrings (
            s:
            let
              cmd = s."${kind}BackupCommand";
            in
            lib.optionalString (cmd != null) "/run/current-system/sw/bin/${cmd} || rc=1\n"
          ) (lib.attrValues config.clan.core.state)}
          exit $rc
        '';
    in
    {
      imports = [
        flake.nixosModules.node-exporter
        "${flake.inputs.clan-core}/nixosModules/clanCore/state.nix"
        ./_borgbackup-client.nix
      ];
      # Stand-in for clan-core's vars: the client module reads one file path.
      options.clan.core.vars.generators = lib.mkOption {
        default = { };
        type = lib.types.attrsOf (
          lib.types.submodule {
            freeformType = lib.types.attrsOf lib.types.anything;
          }
        );
      };

      config = {
        # backup.nas.hostKey pins the real NAS container's key, and this VM's NAS
        # makes its own at boot: the client runs the first-use path here.
        _module.args.self = lib.recursiveUpdate flake {
          lib.backup.nas.hostKey = null;
        };
        virtualisation.cores = 2;

        # ssh refuses a world-readable private key, as a store path would be.
        environment.etc."borg-test-key" = {
          source = "${clientKey}/key";
          mode = "0600";
        };
        clan.core.vars.generators.borgbackup.files."borgbackup.ssh".path = "/etc/borg-test-key";

        services.imperium.nodeExporter.enable = true;
        environment.systemPackages = with pkgs; [
          sqlite
          prometheus.cli
        ];

        users.users.svc = {
          isSystemUser = true;
          group = "svc";
          home = home;
          createHome = true;
        };
        users.groups.svc = { };

        systemd.tmpfiles.rules = [ "d ${extra} 0755 root root -" ];
        clan.core.state.svc = {
          folders = [
            home
            staging
            extra
          ];
          preBackupScript = ''
            ${sqliteStage}/bin/sqlite-stage svc ${home} ${staging}
          '';
        };

        # Home Assistant's pattern (machines/cerberus/home-assistant.nix). The test
        # slows the copy down through /run/stopped-rsync-args.
        systemd.services.stopped-svc = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
            StateDirectory = "stopped";
          };
        };
        clan.core.state.stopped = {
          folders = [ stoppedStaging ];
          preBackupScript = ''
            # shellcheck disable=SC2046
            ${stoppedCopy}/bin/stopped-copy stopped-svc.service ${stopped} ${stoppedStaging} \
              --exclude=/cache $(cat /run/stopped-rsync-args 2>/dev/null || true)
          '';
          postBackupScript = ''
            ${pkgs.systemd}/bin/systemctl start stopped-svc.service
          '';
        };

        # As clan-core's client role declares it (see the header).
        services.borgbackup.jobs.nas = {
          paths = lib.flatten (map (s: s.folders) (lib.attrValues config.clan.core.state));
          repo = "ssh://${nas.user}@nas${nas.base}/client";
          environment.BORG_RSH = "overridden by _borgbackup-client.nix";
          compression = "auto,zstd";
          startAt = "*-*-* 04:30:00";
          persistentTimer = true;
          encryption = {
            mode = "repokey";
            passCommand = "cat ${passphrase}";
          };
          prune.keep = {
            within = "1d";
            daily = 7;
            weekly = 4;
            monthly = 0;
          };
          exclude = [
            "sh:${home}/**/*.db"
            "sh:${home}/**/*.db-wal"
            "sh:${home}/**/*.db-shm"
            "sh:${home}/**/*.db-journal"
          ];
        };
        systemd.services.borgbackup-job-nas.serviceConfig = {
          ExecStartPre = [ "+${runAll "pre"}" ];
          ExecStopPost = [ "+${runAll "post"}" ];
          TimeoutStartSec = "infinity";
          TimeoutStopSec = "infinity";
        };

        # Keeps writing to a WAL database while backups run.
        systemd.services.svc-writer = {
          serviceConfig = {
            User = "svc";
            Group = "svc";
          };
          path = [ pkgs.sqlite ];
          script = ''
            sqlite3 -cmd '.timeout 5000' ${home}/app.db 'PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS t(n INTEGER, pad TEXT);'
            i=0
            while true; do
              i=$((i + 1))
              sqlite3 -cmd '.timeout 5000' ${home}/app.db "INSERT INTO t VALUES ($i, hex(randomblob(512)));"
              # Leave CPU for the backup, which runs at the lowest priority (nice 19, batch).
              sleep 0.02
            done
          '';
        };

        # Keeps rewriting a plain file, so borg sees it change while reading it.
        systemd.services.svc-churn = {
          serviceConfig = {
            User = "svc";
            Group = "svc";
          };
          path = [ pkgs.coreutils ];
          script = ''
            mkdir -p ${home}/churn
            dd if=/dev/urandom of=${home}/churn/blob bs=1M count=16 status=none
            i=0
            while true; do
              dd if=/dev/urandom of=${home}/churn/blob bs=1M count=1 seek=$((i % 16)) conv=notrunc status=none
              i=$((i + 1))
              sleep 0.02
            done
          '';
        };
      };
    };

  testScript =
    { nodes, ... }:
    let
      job = nodes.client.systemd.services.borgbackup-job-nas.serviceConfig;
    in
    ''
      import json

      def set_drop_in(text):
          if text:
              client.succeed("mkdir -p $(dirname ${dropIn}) && printf '[Service]\\n%s\\n' " + repr(text) + " > ${dropIn}")
          else:
              client.succeed("rm -f ${dropIn}")
          client.succeed("systemctl daemon-reload")

      def invocation():
          return client.succeed("systemctl show -P InvocationID stopped-svc.service").strip()

      start_all()
      nas.wait_for_unit("sshd.service")
      client.wait_for_unit("multi-user.target")
      client.wait_for_unit("stopped-svc.service")

      with subtest("a service writes a WAL database; other files beside it"):
          client.succeed("echo plain > ${home}/notes.txt && echo 'not sqlite' > ${home}/legacy.db")
          client.succeed("echo quoted > \"${home}/user's notes.md\"")
          client.succeed("chown svc:svc ${home}/notes.txt ${home}/legacy.db \"${home}/user's notes.md\"")
          client.systemctl("start svc-writer")
          client.wait_until_succeeds("runuser -u svc -- sqlite3 ${home}/app.db 'SELECT count(*) FROM t' | grep -qv '^0$'")
          client.succeed("echo '{\"v\": 1}' > ${stopped}/config.json && mkdir -p ${stopped}/cache && echo junk > ${stopped}/cache/x")
          client.succeed("head -c 1M /dev/urandom > ${stopped}/big.bin")

      with subtest("our settings override clan-core's"):
          keep = json.loads('${builtins.toJSON nodes.client.services.borgbackup.jobs.nas.prune.keep}')
          assert keep == {"within": "1d", "daily": 14, "weekly": 8, "monthly": 12}, keep
          assert "--append-only" in "${toString nodes.client.services.borgbackup.jobs.nas.extraInitArgs}"
          assert "${lib.boolToString nodes.client.services.borgbackup.jobs.nas.failOnWarnings}" == "false"
          assert "${job.TimeoutStartSec}" == "30min"
          assert "${job.RuntimeMaxSec}" == "3h"
          assert "${job.TimeoutStopSec}" == "15min"

      with subtest("a backup runs while the database is written"):
          before_inv = invocation()
          client.succeed("systemctl start --wait borgbackup-job-nas")
          client.succeed("systemctl start --wait borgbackup-job-nas")
          assert "append_only = 1" in nas.succeed("cat ${nas.base}/client/config")
          # The copies ran as svc: nothing root-owned appeared (a root-created -wal/-shm
          # would lock the service out of its own database), and the writer goes on.
          assert client.succeed("find ${home} -user root").strip() == "", "root-owned files in ${home}"
          before = int(client.succeed("runuser -u svc -- sqlite3 ${home}/app.db 'SELECT max(n) FROM t'"))
          client.wait_until_succeeds(f"test $(runuser -u svc -- sqlite3 ${home}/app.db 'SELECT max(n) FROM t') -gt {before}")
          client.succeed("systemctl is-active svc-writer")

      with subtest("the stopped service was restarted, its copy staged"):
          client.succeed("systemctl is-active stopped-svc.service")
          assert invocation() != before_inv, "stopped-svc was not stopped and started"
          client.succeed("grep -q '\"v\": 1' ${stoppedStaging}${stopped}/config.json")
          client.succeed("test ! -e ${stoppedStaging}${stopped}/cache")
          assert client.succeed("stat -c %a ${stoppedStaging}").strip() == "700"

      with subtest("metrics after a good run"):
          metrics = client.succeed("cat ${prom}")
          assert 'borgbackup_last_exit_status{borg_job="nas"} 0' in metrics, metrics
          assert 'borgbackup_missing_paths{borg_job="nas"} 0' in metrics, metrics
          client.succeed("promtool check metrics < ${prom}")
          success = client.succeed("sed -n 's/^borgbackup_last_success_timestamp_seconds{[^}]*} //p' ${prom}").strip()
          assert success.isdigit(), metrics

      with subtest("restore: the staged copies are whole, live files are not in them"):
          archives = json.loads(client.succeed("borg-job-nas list --json"))["archives"]
          assert len(archives) == 2, archives
          last = archives[-1]["name"]
          client.succeed(f"mkdir -p /tmp/restore && cd /tmp/restore && borg-job-nas extract ::{last}")
          assert client.succeed("sqlite3 /tmp/restore${staging}${home}/app.db 'PRAGMA integrity_check'").strip() == "ok"
          assert int(client.succeed("sqlite3 /tmp/restore${staging}${home}/app.db 'SELECT count(*) FROM t'")) > 0
          client.succeed("test ! -e /tmp/restore${home}/app.db && test ! -e /tmp/restore${home}/app.db-wal")
          client.succeed("grep -q 'not sqlite' /tmp/restore${staging}${home}/legacy.db")
          client.succeed("grep -q plain /tmp/restore${home}/notes.txt")
          client.succeed("grep -q quoted \"/tmp/restore${home}/user's notes.md\"")
          client.succeed("cmp /tmp/restore${stoppedStaging}${stopped}/big.bin ${stopped}/big.bin")
          client.succeed("test ! -e /tmp/restore${stopped}")

      with subtest("a file changing during the run makes borg warn, not fail"):
          client.systemctl("start svc-churn")
          client.wait_until_succeeds("test -s ${home}/churn/blob")
          warned = False
          for _ in range(5):
              client.succeed("systemctl start --wait borgbackup-job-nas")
              assert 'borgbackup_last_exit_status{borg_job="nas"} 0' in client.succeed("cat ${prom}")
              if "ignoring warning return value" in client.succeed("journalctl -u borgbackup-job-nas --since -2min"):
                  warned = True
                  break
          client.systemctl("stop svc-churn")
          assert warned, "borg never warned about the changing file"

      with subtest("a missing state folder is counted; borg only warns, the run succeeds"):
          client.succeed("rmdir ${extra}")
          client.succeed("systemctl start --wait borgbackup-job-nas")
          metrics = client.succeed("cat ${prom}")
          assert 'borgbackup_last_exit_status{borg_job="nas"} 0' in metrics, metrics
          assert 'borgbackup_missing_paths{borg_job="nas"} 1' in metrics, metrics
          client.succeed("journalctl -u borgbackup-job-nas | grep -q 'state folder ${extra} does not exist'")
          client.succeed("mkdir ${extra}")

      with subtest("a pre-backup command killed by the start timeout restarts the service"):
          client.succeed("echo --bwlimit=50 > /run/stopped-rsync-args")
          set_drop_in("TimeoutStartSec=5s")
          before_inv = invocation()
          client.fail("systemctl start --wait borgbackup-job-nas")
          assert client.succeed("systemctl show -P Result borgbackup-job-nas").strip() == "timeout"
          client.wait_until_succeeds("systemctl is-active stopped-svc.service")
          assert invocation() != before_inv
          client.succeed("rm /run/stopped-rsync-args")
          set_drop_in(None)
          client.succeed("systemctl reset-failed borgbackup-job-nas")

      with subtest("a NAS that hangs ends the run at RuntimeMaxSec"):
          set_drop_in("RuntimeMaxSec=15s")
          nas.succeed("systemctl kill -s STOP sshd.service")
          client.fail("systemctl start --wait borgbackup-job-nas")
          assert client.succeed("systemctl show -P Result borgbackup-job-nas").strip() == "timeout"
          assert 'borgbackup_last_exit_status{borg_job="nas"} 143' in client.succeed("cat ${prom}")
          client.succeed("systemctl is-active stopped-svc.service")
          nas.succeed("systemctl kill -s CONT sshd.service")
          set_drop_in(None)
          client.succeed("systemctl reset-failed borgbackup-job-nas")

      with subtest("a failed run keeps the last success time"):
          success = client.succeed("sed -n 's/^borgbackup_last_success_timestamp_seconds{[^}]*} //p' ${prom}").strip()
          nas.succeed("systemctl stop sshd.service")
          client.fail("systemctl start --wait borgbackup-job-nas")
          metrics = client.succeed("cat ${prom}")
          assert 'borgbackup_last_exit_status{borg_job="nas"} 0' not in metrics, metrics
          assert f'borgbackup_last_success_timestamp_seconds{{borg_job="nas"}} {success}' in metrics, metrics
          client.succeed("systemctl is-active stopped-svc.service")
          nas.systemctl("start sshd.service")
          nas.wait_for_unit("sshd.service")

      with subtest("the key reaches only its own repository, append-only"):
          env = "BORG_DELETE_I_KNOW_WHAT_I_AM_DOING=YES BORG_RSH='ssh -i /etc/borg-test-key -o IdentitiesOnly=yes -o BatchMode=yes -o UserKnownHostsFile=/root/.ssh/known_hosts' BORG_PASSCOMMAND='cat ${passphrase}'"
          client.fail(f"{env} borg list ssh://${nas.user}@nas${nas.base}/other")
          client.fail(f"{env} borg init -e repokey ssh://${nas.user}@nas${nas.base}/client/../other")
          client.fail(f"{env} borg init -e repokey ssh://${nas.user}@nas${nas.base}/client/sub")
          out = client.fail(f"{env} borg delete --force ssh://${nas.user}@nas${nas.base}/client 2>&1")
          assert "append-only" in out, out
          client.succeed("ssh -i /etc/borg-test-key -o IdentitiesOnly=yes -o BatchMode=yes -o UserKnownHostsFile=/root/.ssh/known_hosts -t ${nas.user}@nas 'touch /home/${nas.user}/pwned' || true")
          nas.succeed("test ! -e /home/${nas.user}/pwned")

      with subtest("koofr-sync copies the repository and writes its status"):
          # Segments written long ago: their copies on "Koofr" keep these mtimes.
          nas.succeed("find ${nas.base}/client -type f -exec touch -d '90 days ago' {} +")
          old = nas.succeed("date -u -d '40 days ago' +%F").strip()
          recent = nas.succeed("date -u -d '29 days ago' +%F").strip()
          for d in [old, recent, "notes"]:
              nas.succeed(f"runuser -u ${nas.user} -- sh -c 'mkdir -p /srv/koofr/borg-old/{d}/client && echo x > /srv/koofr/borg-old/{d}/client/f'")
          nas.succeed("koofr-sync")
          nas.succeed("test -f /srv/koofr/borg/client/config")
          nas.succeed("test ! -e /srv/koofr/borg/client/lock.roster && test ! -e /srv/koofr/borg/client/lock.exclusive")
          status = nas.succeed("cat /status/${koofrStatus.file}")
          assert "koofr_sync_last_exit_status 0" in status, status
          assert "koofr_sync_repositories 1" in status, status
          nas.succeed("promtool check metrics < /status/${koofrStatus.file}")
          nas.succeed(f"test ! -e /srv/koofr/borg-old/{old}")
          nas.succeed(f"test -f /srv/koofr/borg-old/{recent}/client/f && test -f /srv/koofr/borg-old/notes/client/f")

      with subtest("koofr-sync keeps files displaced today, whatever their mtime"):
          client.succeed("systemctl start --wait borgbackup-job-nas")
          nas.succeed("koofr-sync")
          today = nas.succeed("date -u +%F").strip()
          displaced = nas.succeed(f"find /srv/koofr/borg-old/{today}/client -type f -mtime +30").strip()
          assert displaced, nas.succeed("find /srv/koofr/borg-old -type f")

      with subtest("koofr-sync runs one at a time"):
          rc, _ = nas.execute("flock -o /run/borg-nas/koofr-sync/lock koofr-sync")
          assert rc == 75, rc

      with subtest("a damaged repository is not mirrored"):
          seg = nas.succeed("ls -S ${nas.base}/client/data/*/* | head -1").strip()
          copy = seg.replace("${nas.base}/client", "/srv/koofr/borg/client")
          good = nas.succeed(f"sha256sum < {copy}")
          nas.succeed(f"printf 'garbage' | dd of={seg} bs=1 seek=100 conv=notrunc status=none")
          nas.fail("koofr-sync")
          assert nas.succeed(f"sha256sum < {copy}") == good, "the damaged segment reached Koofr"
          status = nas.succeed("cat /status/${koofrStatus.file}")
          assert "koofr_sync_last_exit_status 1" in status, status
    '';
}
