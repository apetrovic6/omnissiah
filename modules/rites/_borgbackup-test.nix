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
#   - a missing, stale or corrupt PostgreSQL dump does not fail the job, and
#     only dumps that passed the check get timestamp and size metrics;
#   - the forced command confines the key to its own repository;
#   - koofr-sync: copies the repository without lock files, writes valid metrics,
#     purges borg-old by the displacement date in the directory name (a displaced
#     file with a 90-day-old mtime survives), refuses a second concurrent run, and
#     does not mirror a repository that fails `borg check`;
#   - the fabricator module (nixosModules.etcd-snapshot-backup, ../taghmata/rke2/etcd-snapshot-backup.nix): a
#     single-node etcd takes real snapshots, the job archives a valid newest
#     snapshot, keeps a manual snapshot, excludes the in-progress *.part, rejects
#     a stale / corrupt / tiny newest snapshot with a non-zero exit and the
#     metrics kept, and the archived snapshot restores through etcdutl.
{ flake }:
let
  pkgs = flake.inputs.nixpkgs.legacyPackages.x86_64-linux;
  inherit (pkgs) lib;
  inherit (flake.lib.backup) nas cerberusDatabases koofrStatus;
  keys = import ./_borg-nas-keys.nix { inherit lib; };
  sqliteStage = import ./_sqlite-stage.nix { inherit pkgs; };
  stoppedCopy = import ./_stopped-copy.nix { inherit pkgs; };
  koofrSync = import ./_koofr-sync.nix { inherit pkgs nas koofrStatus; };
  validPgDump =
    pkgs.runCommand "valid-pg.dump"
      {
        nativeBuildInputs = [ pkgs.postgresql_17 ];
      }
      ''
        initdb -D "$TMPDIR/pg" --no-locale --encoding=UTF8 -U postgres >/dev/null
        pg_ctl -D "$TMPDIR/pg" -l "$TMPDIR/pg.log" -o "-F -c listen_addresses= -k $TMPDIR" start >/dev/null
        psql -h "$TMPDIR" -U postgres -d postgres -c "CREATE TABLE t (n int); INSERT INTO t VALUES (42);" >/dev/null
        pg_dump -h "$TMPDIR" -U postgres -Fc postgres > "$out"
        pg_ctl -D "$TMPDIR/pg" -m immediate stop >/dev/null
      '';
  pgDumpDir = "/mnt/nas/postgres_backup/manjo";
  forgejoDir = "/mnt/nas/git";
  refsStaging = "/var/lib/forgejo-refs-staging";
  pgProm = "/var/lib/node-exporter-textfile/postgresql-backup.prom";
  clientKey = pkgs.runCommand "borg-test-key" { nativeBuildInputs = [ pkgs.openssh ]; } ''
    mkdir $out
    ssh-keygen -q -t ed25519 -N "" -C "" -f $out/key
  '';
  fabricatorKey =
    pkgs.runCommand "borg-test-fabricator-key" { nativeBuildInputs = [ pkgs.openssh ]; }
      ''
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
  repoProm = "/var/lib/node-exporter-textfile/borgbackup-repo-nas.prom";
  fabricatorProm = "/var/lib/node-exporter-textfile/etcd-snapshot-backup.prom";
  fabricatorBorgProm = "/var/lib/node-exporter-textfile/borgbackup-nas.prom";
  snapdir = "/var/lib/rancher/rke2/server/db/snapshots";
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
          (keys.line {
            borg = "${pkgs.borgbackup}/bin/borg";
            inherit (nas) base;
            machine = "fabricator";
            publicKey = builtins.readFile "${fabricatorKey}/key.pub";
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
        ../../machines/cerberus/backup.nix
      ];
      # Stand-in for clan-core's vars and cerberus's imperium options.
      options = {
        clan.core.vars.generators = lib.mkOption {
          default = { };
          type = lib.types.attrsOf (
            lib.types.submodule {
              freeformType = lib.types.attrsOf lib.types.anything;
            }
          );
        };
        services.imperium.postgresql.backup.location = lib.mkOption {
          type = lib.types.str;
          default = pgDumpDir;
        };
        services.imperium.forgejo.stateDir = lib.mkOption {
          type = lib.types.str;
          default = forgejoDir;
        };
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
        services.postgresql.package = pkgs.postgresql_17;
        environment.systemPackages = with pkgs; [
          git
          postgresql_17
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

        systemd.tmpfiles.rules = [
          "d ${extra} 0755 root root -"
          "d ${pgDumpDir} 0750 root root -"
          "d ${forgejoDir}/repositories 0755 root root -"
          "d /var/lib/vaultwarden 0750 root root -"
        ];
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

  nodes.fabricator =
    {
      config,
      lib,
      ...
    }:
    let
      runAll =
        kind:
        pkgs.writeShellScript "fabricator-${kind}-backup-commands" ''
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
        flake.nixosModules.etcd-snapshot-backup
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
        _module.args.self = lib.recursiveUpdate flake {
          lib.backup.nas.hostKey = null;
          lib.backup.clients.fabricator = "*-*-* 00:00:00";
        };
        virtualisation.cores = 2;
        networking.hostName = "fabricator";

        # ssh refuses a world-readable private key, as a store path would be.
        environment.etc."borg-test-fabricator-key" = {
          source = "${fabricatorKey}/key";
          mode = "0600";
        };
        clan.core.vars.generators.borgbackup.files."borgbackup.ssh".path = "/etc/borg-test-fabricator-key";

        environment.systemPackages = with pkgs; [
          etcd
          prometheus.cli
        ];

        systemd.tmpfiles.rules = [
          "d ${snapdir} 0755 root root -"
          "d /var/lib/etcd-test 0700 root root -"
        ];

        # As clan-core's client role declares it (see the header); the fabricator
        # module then adds the state, exclude, retention and the pre/post hooks.
        services.borgbackup.jobs.nas = {
          paths = lib.flatten (map (s: s.folders) (lib.attrValues config.clan.core.state));
          repo = "ssh://${nas.user}@nas${nas.base}/fabricator";
          environment.BORG_RSH = "overridden by _borgbackup-client.nix";
          compression = "auto,zstd";
          startAt = "*-*-* 00:00:00";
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
        };
        systemd.services.borgbackup-job-nas.serviceConfig = {
          ExecStartPre = [ "+${runAll "pre"}" ];
          ExecStopPost = [ "+${runAll "post"}" ];
          TimeoutStartSec = "infinity";
          TimeoutStopSec = "infinity";
        };

        # Single-node etcd so the test can take real snapshots with
        # `etcdctl snapshot save` (the plan's wording).
        systemd.services.etcd-test = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            ExecStart = "${lib.getExe pkgs.etcd} --name fabricator --data-dir /var/lib/etcd-test --listen-client-urls http://127.0.0.1:2379 --advertise-client-urls http://127.0.0.1:2379 --listen-peer-urls http://127.0.0.1:2380 --initial-advertise-peer-urls http://127.0.0.1:2380 --initial-cluster fabricator=http://127.0.0.1:2380 --initial-cluster-state new";
          };
        };
      };
    };

  testScript =
    { nodes, ... }:
    let
      job = nodes.client.systemd.services.borgbackup-job-nas.serviceConfig;
      fabricatorJob = nodes.fabricator.systemd.services.borgbackup-job-nas.serviceConfig;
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
          # HOM-249 fixtures: real pg_dump -Fc archives for the six active cerberus
          # databases, excluded/retired dumps beside them, Vaultwarden files and a
          # bare Forgejo repository with mutable dirs and in-flight lock/tmp files.
          for db in ${builtins.toJSON cerberusDatabases}:
              client.succeed(f"cp ${validPgDump} ${pgDumpDir}/{db}-20261223-011500.dump")
          for skipped in ["blocky", "davical", "kaneo", "memos"]:
              client.succeed(f"cp ${validPgDump} ${pgDumpDir}/{skipped}-20261223-011500.dump")
          client.succeed("mkdir -p /var/lib/vaultwarden/attachments /var/lib/vaultwarden/icon_cache /var/lib/vaultwarden/tmp")
          client.succeed("echo attachment > /var/lib/vaultwarden/attachments/a1 && echo icon > /var/lib/vaultwarden/icon_cache/i1 && echo scratch > /var/lib/vaultwarden/tmp/t1")
          client.succeed("git init --bare ${forgejoDir}/repositories/manjo/omnissiah.git")
          client.succeed("git clone ${forgejoDir}/repositories/manjo/omnissiah.git /tmp/work && git -C /tmp/work -c user.name=t -c user.email=t@t commit --allow-empty -m init && git -C /tmp/work push origin HEAD:refs/heads/master && rm -rf /tmp/work")
          client.succeed("touch ${forgejoDir}/repositories/manjo/omnissiah.git/objects/pack/tmp_pack_123 ${forgejoDir}/repositories/manjo/omnissiah.git/refs/heads/master.lock")
          client.succeed("mkdir -p ${forgejoDir}/data/lfs ${forgejoDir}/data/indexers ${forgejoDir}/data/queues ${forgejoDir}/log")
          client.succeed("echo lfsblob > ${forgejoDir}/data/lfs/b1 && echo idx > ${forgejoDir}/data/indexers/x && echo q > ${forgejoDir}/data/queues/x && echo log > ${forgejoDir}/log/x")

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
          # HOM-304: the repository stats collected on the client after the backup.
          repo_metrics = client.succeed("cat ${repoProm}")
          client.succeed("promtool check metrics < ${repoProm}")
          assert 'borgbackup_repo_archives{borg_job="nas"} 2' in repo_metrics, repo_metrics
          dedup = int(client.succeed("sed -n 's/^borgbackup_repo_deduplicated_size_bytes{[^}]*} //p' ${repoProm}").strip())
          assert dedup > 0, repo_metrics
          last_archive = client.succeed("sed -n 's/^borgbackup_repo_last_archive_timestamp_seconds{[^}]*} //p' ${repoProm}").strip()
          assert last_archive.isdigit(), repo_metrics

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
          # HOM-249: only the six active databases were archived, nothing was created
          # inside manjo/, Vaultwarden attachments and Forgejo bare repo + LFS
          # survived, exclusions were honoured, and postgresql-backup.prom is valid.
          assert client.succeed("find ${pgDumpDir} -mindepth 1 -type d").strip() == ""
          for db in ${builtins.toJSON cerberusDatabases}:
              client.succeed(f"pg_restore --list /tmp/restore${pgDumpDir}/{db}-20261223-011500.dump >/dev/null")
          for skipped in ["blocky", "davical", "kaneo", "memos"]:
              client.succeed(f"test ! -e /tmp/restore${pgDumpDir}/{skipped}-20261223-011500.dump")
          client.succeed("grep -q attachment /tmp/restore/var/lib/vaultwarden/attachments/a1")
          client.succeed("test ! -e /tmp/restore/var/lib/vaultwarden/icon_cache && test ! -e /tmp/restore/var/lib/vaultwarden/tmp")
          client.succeed("git -C /tmp/restore${forgejoDir}/repositories/manjo/omnissiah.git fsck --full")
          client.succeed("test -f /tmp/restore${refsStaging}/manjo/omnissiah.git/HEAD")
          client.succeed("test ! -e /tmp/restore${forgejoDir}/repositories/manjo/omnissiah.git/objects/pack/tmp_pack_123")
          client.succeed("test ! -e /tmp/restore${forgejoDir}/repositories/manjo/omnissiah.git/refs/heads/master.lock")
          client.succeed("test ! -e /tmp/restore${refsStaging}/manjo/omnissiah.git/refs/heads/master.lock")
          client.succeed("grep -q lfsblob /tmp/restore${forgejoDir}/data/lfs/b1")
          client.succeed("test ! -e /tmp/restore${forgejoDir}/data/indexers && test ! -e /tmp/restore${forgejoDir}/data/queues && test ! -e /tmp/restore${forgejoDir}/log")
          pg_metrics = client.succeed("cat ${pgProm}").splitlines()
          for db in ${builtins.toJSON cerberusDatabases}:
              assert f'postgresql_backup_dump_ok{{database="{db}"}} 1' in pg_metrics, pg_metrics
          client.succeed("promtool check metrics < ${pgProm}")

      with subtest("a failing or broken borg info leaves the job result and job metrics intact"):
          # A `borg` wrapper that sabotages only `info` (delegating everything else to
          # the real borg), prepended to the job's PATH. Two modes: `info` exits 1,
          # and `info` prints broken JSON but exits 0 (a timeout could leave partial
          # output). In both, the backup must still succeed and write
          # borgbackup-nas.prom; only the repo stats are skipped (previous file kept)
          # and the exit status is untouched. Placed after the restore subtest, whose
          # archive-count assertion must not see these extra runs.
          real_borg = "${pkgs.borgbackup}/bin/borg"
          wrapper = (
              "#!/bin/sh\n"
              'for a in "$@"; do\n'
              '  if [ "$a" = info ]; then\n'
              '    if [ "$(cat /run/borg-sabotage/mode 2>/dev/null)" = broken ]; then\n'
              "      printf 'not json'\n"
              "      exit 0\n"
              "    fi\n"
              "    exit 1\n"
              "  fi\n"
              "done\n"
              "exec " + real_borg + ' "$@"\n'
          )
          client.succeed("mkdir -p /run/borg-sabotage")
          client.succeed("cat > /run/borg-sabotage/borg <<'EOF'\n" + wrapper + "EOF")
          client.succeed("chmod +x /run/borg-sabotage/borg")
          set_drop_in("Environment=PATH=/run/borg-sabotage:/run/current-system/sw/bin:${pkgs.borgbackup}/bin:${pkgs.openssh}/bin")
          before_repo = client.succeed("cat ${repoProm}")
          for mode in ["fail", "broken"]:
              client.succeed(f"printf %s {mode} > /run/borg-sabotage/mode")
              client.succeed("systemctl start --wait borgbackup-job-nas")
              metrics = client.succeed("cat ${prom}")
              assert 'borgbackup_last_exit_status{borg_job="nas"} 0' in metrics, (mode, metrics)
              client.succeed("promtool check metrics < ${prom}")
              assert client.succeed("cat ${repoProm}") == before_repo, f"repo stats changed although borg info was {mode}"
              assert "borg repo stats" in client.succeed("journalctl -u borgbackup-job-nas --since -2min")
          set_drop_in("")
          client.succeed("rm -rf /run/borg-sabotage")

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

      vaultwarden_dump = "${pgDumpDir}/vaultwarden-20261223-011500.dump"

      with subtest("a failed run keeps the last success time and database metrics"):
          success = client.succeed("sed -n 's/^borgbackup_last_success_timestamp_seconds{[^}]*} //p' ${prom}").strip()
          pg_before = client.succeed("cat ${pgProm}")
          client.succeed(f"mv {vaultwarden_dump} {vaultwarden_dump}.saved")
          nas.succeed("systemctl stop sshd.service")
          client.fail("systemctl start --wait borgbackup-job-nas")
          metrics = client.succeed("cat ${prom}")
          assert 'borgbackup_last_exit_status{borg_job="nas"} 0' not in metrics, metrics
          assert f'borgbackup_last_success_timestamp_seconds{{borg_job="nas"}} {success}' in metrics, metrics
          assert client.succeed("cat ${pgProm}") == pg_before
          client.succeed(f"mv {vaultwarden_dump}.saved {vaultwarden_dump}")
          client.succeed("systemctl is-active stopped-svc.service")
          nas.systemctl("start sshd.service")
          nas.wait_for_unit("sshd.service")

      for problem, setup, diagnostic in [
          ("stale", f"touch -d '27 hours ago' {vaultwarden_dump}", ">= 26 h"),
          ("corrupt", f"echo corrupt > {vaultwarden_dump}", "pg_restore --list failed"),
          ("missing", f"rm {vaultwarden_dump}", "no scheduled dump for vaultwarden"),
      ]:
          with subtest(f"postgresql pre-check: a {problem} dump does not fail the archive"):
              client.succeed(setup)
              client.succeed("systemctl start --wait borgbackup-job-nas")
              assert 'borgbackup_last_exit_status{borg_job="nas"} 0' in client.succeed("cat ${prom}")
              pg_metrics = client.succeed("cat ${pgProm}").splitlines()
              for db in ${builtins.toJSON cerberusDatabases}:
                  ok = int(db != "vaultwarden")
                  assert f'postgresql_backup_dump_ok{{database="{db}"}} {ok}' in pg_metrics, pg_metrics
                  for metric in ("newest_timestamp_seconds", "newest_size_bytes"):
                      prefix = f'postgresql_backup_{metric}{{database="{db}"}} '
                      assert any(line.startswith(prefix) for line in pg_metrics) == bool(ok), pg_metrics
              client.succeed("promtool check metrics < ${pgProm}")
              journal = client.succeed("journalctl -u borgbackup-job-nas -I --no-pager")
              assert diagnostic in journal, journal
              client.succeed(f"cp ${validPgDump} {vaultwarden_dump}")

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

      with subtest("fabricator: retention override, exclude, state and I/O caps"):
          keep = json.loads('${builtins.toJSON nodes.fabricator.services.borgbackup.jobs.nas.prune.keep}')
          assert keep == {"within": "2d", "daily": 14, "weekly": 4, "monthly": 0}, keep
          exclude = json.loads('${builtins.toJSON nodes.fabricator.services.borgbackup.jobs.nas.exclude}')
          assert exclude == ["sh:${snapdir}/*.part"], exclude
          assert "${toString nodes.fabricator.services.borgbackup.jobs.nas.paths}" == "${snapdir}"
          assert "${fabricatorJob.IOReadBandwidthMax}" == "${snapdir} 50M"
          assert "${fabricatorJob.IOWriteBandwidthMax}" == "/root/.cache/borg 50M"

      with subtest("fabricator: a valid newest snapshot is archived, *.part excluded, manual kept"):
          fabricator.wait_for_unit("etcd-test.service")
          fabricator.wait_until_succeeds("etcdctl --endpoints=http://127.0.0.1:2379 endpoint health")
          # Make the DB big enough that a real snapshot passes the > 1 MiB check.
          # 64 KiB per value keeps each argument under MAX_ARG_STRLEN (128 KiB);
          # 40 of them is ~2.5 MiB in the DB.
          fabricator.succeed('for i in $(seq 1 40); do etcdctl --endpoints=http://127.0.0.1:2379 put key$i "$(head -c 65536 /dev/urandom | base64 -w0)"; done')
          valid_epoch = fabricator.succeed("date +%s").strip()
          fabricator.succeed(f"etcdctl --endpoints=http://127.0.0.1:2379 snapshot save ${snapdir}/etcd-snapshot-fabricator-{valid_epoch}")
          # A manual snapshot (RKE2 never rotates these; the whole dir is archived).
          fabricator.succeed(f"etcdctl --endpoints=http://127.0.0.1:2379 snapshot save ${snapdir}/pre-argocd-10-9-6-fabricator-{valid_epoch}")
          # An in-progress snapshot that must not reach the archive.
          fabricator.succeed(f"head -c 2097152 /dev/urandom > ${snapdir}/etcd-snapshot-fabricator-{valid_epoch}.part")
          fabricator.succeed("systemctl start --wait borgbackup-job-nas")
          archives = json.loads(fabricator.succeed("borg-job-nas list --json"))["archives"]
          last = archives[-1]["name"]
          fabricator.succeed(f"mkdir -p /tmp/etcd-restore && cd /tmp/etcd-restore && borg-job-nas extract ::{last}")
          fabricator.succeed(f"test -f /tmp/etcd-restore${snapdir}/etcd-snapshot-fabricator-{valid_epoch}")
          fabricator.succeed(f"test -f /tmp/etcd-restore${snapdir}/pre-argocd-10-9-6-fabricator-{valid_epoch}")
          fabricator.succeed(f"test ! -e /tmp/etcd-restore${snapdir}/etcd-snapshot-fabricator-{valid_epoch}.part")
          metrics = fabricator.succeed("cat ${fabricatorProm}")
          assert f'etcd_snapshot_backup_newest_timestamp_seconds{{node="fabricator"}} {valid_epoch}' in metrics, metrics
          size = fabricator.succeed(f"stat -c %s ${snapdir}/etcd-snapshot-fabricator-{valid_epoch}").strip()
          assert f'etcd_snapshot_backup_newest_size_bytes{{node="fabricator"}} {size}' in metrics, metrics
          fabricator.succeed("promtool check metrics < ${fabricatorProm}")

      with subtest("fabricator: extract and etcdutl snapshot restore round-trip"):
          fabricator.succeed(f"rm -rf /tmp/etcd-restored && etcdutl snapshot restore /tmp/etcd-restore${snapdir}/etcd-snapshot-fabricator-{valid_epoch} --data-dir /tmp/etcd-restored")
          fabricator.succeed("test -f /tmp/etcd-restored/member/snap/db")

      with subtest("fabricator: a stale newest snapshot fails the pre-check, metrics kept"):
          fabricator.succeed("rm -rf ${snapdir} && mkdir -p ${snapdir}")
          stale_epoch = str(int(fabricator.succeed("date +%s").strip()) - 14 * 3600)
          fabricator.succeed(f"head -c 2097152 /dev/urandom > ${snapdir}/etcd-snapshot-fabricator-{stale_epoch}")
          fabricator.fail("systemctl start --wait borgbackup-job-nas")
          assert 'borgbackup_last_exit_status{borg_job="nas"} 1' in fabricator.succeed("cat ${fabricatorBorgProm}")
          assert f'etcd_snapshot_backup_newest_timestamp_seconds{{node="fabricator"}} {valid_epoch}' in fabricator.succeed("cat ${fabricatorProm}")
          fabricator.succeed("journalctl -u borgbackup-job-nas | grep -q '> 13 h'")

      with subtest("fabricator: a corrupt newest snapshot fails the pre-check"):
          fabricator.succeed("rm -rf ${snapdir} && mkdir -p ${snapdir}")
          corrupt_epoch = fabricator.succeed("date +%s").strip()
          fabricator.succeed(f"head -c 2097152 /dev/urandom > ${snapdir}/etcd-snapshot-fabricator-{corrupt_epoch}")
          fabricator.fail("systemctl start --wait borgbackup-job-nas")
          assert 'borgbackup_last_exit_status{borg_job="nas"} 1' in fabricator.succeed("cat ${fabricatorBorgProm}")
          assert f'etcd_snapshot_backup_newest_timestamp_seconds{{node="fabricator"}} {valid_epoch}' in fabricator.succeed("cat ${fabricatorProm}")
          fabricator.succeed("journalctl -u borgbackup-job-nas | grep -q 'snapshot status failed'")

      with subtest("fabricator: a tiny newest snapshot fails the pre-check"):
          fabricator.succeed("rm -rf ${snapdir} && mkdir -p ${snapdir}")
          tiny_epoch = fabricator.succeed("date +%s").strip()
          fabricator.succeed(f"head -c 1024 /dev/urandom > ${snapdir}/etcd-snapshot-fabricator-{tiny_epoch}")
          fabricator.fail("systemctl start --wait borgbackup-job-nas")
          assert 'borgbackup_last_exit_status{borg_job="nas"} 1' in fabricator.succeed("cat ${fabricatorBorgProm}")
          assert f'etcd_snapshot_backup_newest_timestamp_seconds{{node="fabricator"}} {valid_epoch}' in fabricator.succeed("cat ${fabricatorProm}")
          fabricator.succeed("journalctl -u borgbackup-job-nas | grep -q 'too small'")
    '';
}
