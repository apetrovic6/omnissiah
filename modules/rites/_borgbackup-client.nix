# What every client of the `borgbackup` clan instance (modules/stc/borgbackup.nix) adds to clan-core's
# service, which hard-codes or leaves these out. Applied through
# `roles.client.extraModules`, so only on clients. docs/manual.md "Backups".
# (Underscore prefix: import-tree would otherwise load it as a flake module.)
#
# clan-core's client role (clanServices/borgbackup) gives every client one job per
# destination, here `nas`: `services.borgbackup.jobs.nas`, unit
# `borgbackup-job-nas`, backing up the union of the machine's `clan.core.state`
# folders, repokey-encrypted with the `borgbackup` clan var.
#
# The NAS end is `borg serve --append-only` (modules/rites/borg-nas.nix), which
# shapes three settings below:
#   - Retention. Prune still works under append-only: it commits a manifest without
#     the old archives, so `borg list` stays readable, but no space is freed (borg
#     1.4.5 repository.py: `if compact and not self.append_only`), and the
#     `borg compact` the NixOS job runs after it is a successful no-op. The repo
#     logs every transaction, so a prune can be rolled back on the NAS until the
#     NAS compacts (keyless, later; docs/manual.md "Backups" > "Growth and compaction").
#     The retention here is the policy that compaction will eventually apply.
#   - `borg init --append-only`. `borg init` through `serve --append-only` creates a
#     repo whose own config is NOT append-only (remote.py: "borg init on borg serve
#     --append-only does not create an append only repo"), so local access on the
#     NAS (the Koofr sync's `with-lock`, a later compact) could rewrite history.
#     The flag puts `append_only = 1` into the repo config as well.
#   - `--lock-wait`: the Koofr sync holds each repo's lock while it uploads it, so
#     a job that starts meanwhile waits instead of failing.
#
# Every run is bounded, so a stalled NAS ends in a failed unit (and an alert)
# instead of a job that runs on unseen: ssh gives up on a dead connection, and
# systemd stops the pre-backup commands after 30 min, borg after 3 h and the
# post-backup commands after 15 min (clan-core sets both timeouts to infinity).
#
# Warnings don't fail the job: borg exits 1 when a file changed while it read it
# (a heartbeat, a session log), and the archive is complete apart from that one
# file. The journal says "ignoring warning return value". borg treats a backup
# path that does not exist the same way (a warning), so the job counts the
# missing state folders itself: `borgbackup_missing_paths`, alerted on its own.
{
  self,
  config,
  lib,
  ...
}:
let
  job = "nas";
  inherit (self.lib.backup) nas;
  textfileDir = config.services.imperium.nodeExporter.textfileDirectory;
  promFile = "${textfileDir}/borgbackup-${job}.prom";
  paths = lib.optionals (
    config.services.borgbackup.jobs.${job}.paths != null
  ) config.services.borgbackup.jobs.${job}.paths;
  sshKey = config.clan.core.vars.generators.borgbackup.files."borgbackup.ssh".path;
  knownHostsName = "[${nas.host}]:${toString nas.port}";
  pinned = nas.hostKey != null;
  # As clan-core's default rsh, plus BatchMode, and the host key: pinned once
  # `backup.nas.hostKey` is set (modules/cartographa/_chart.nix), trust on first use
  # until then. ProtectSystem=strict makes /root read-only for the job, so the
  # first-use file needs its own writable path (below).
  rsh = lib.concatStringsSep " " (
    [
      "ssh -i ${sshKey}"
      "-o IdentitiesOnly=yes -o PasswordAuthentication=no -o BatchMode=yes"
      "-o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=4"
    ]
    ++ (
      if pinned then
        [ "-o StrictHostKeyChecking=yes" ]
      else
        [ "-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/root/.ssh/known_hosts" ]
    )
  );
in
lib.mkIf (config.clan.core.state != { }) {
  assertions = [
    {
      assertion = config.services.imperium.nodeExporter.enable || config.services.rke2.enable or false;
      message = "borgbackup client ${config.networking.hostName}: the job reports through node_exporter's textfile collector, so the machine needs services.imperium.nodeExporter (the `base` tag), or to be an RKE2 node whose cluster node-exporter DaemonSet reads the textfile directory.";
    }
  ];

  programs.ssh.knownHosts = lib.mkIf pinned {
    borg-nas = {
      hostNames = [ knownHostsName ];
      publicKey = nas.hostKey;
    };
  };

  systemd.tmpfiles.rules = lib.optional (!pinned) "d /root/.ssh 0700 root root -";

  # The NixOS job runs with the `idle` CPU and I/O classes: it gets nothing at all
  # while anything else wants the CPU or the disk. In the VM test (./_borgbackup-test.nix)
  # one busy loop held a backup back indefinitely, and ryza's CI slots can keep
  # every core and the disk busy for hours. Lowest priority that still progresses.
  systemd.services."borgbackup-job-${job}".serviceConfig = {
    CPUSchedulingPolicy = lib.mkForce "batch";
    Nice = 19;
    IOSchedulingClass = lib.mkForce "best-effort";
    IOSchedulingPriority = 7;
    # For Type=simple, TimeoutStartSec bounds the ExecStartPre commands,
    # RuntimeMaxSec the main process (borg), TimeoutStopSec the ExecStopPost ones.
    TimeoutStartSec = lib.mkForce "30min";
    RuntimeMaxSec = "3h";
    TimeoutStopSec = lib.mkForce "15min";
  };

  services.borgbackup.jobs.${job} = {
    prune.keep = lib.mkForce {
      within = "1d";
      daily = 14;
      weekly = 8;
      monthly = 12;
    };
    extraArgs = [
      "--lock-wait"
      "900"
    ];
    extraInitArgs = [ "--append-only" ];
    # nixpkgs defaults to true (see the header).
    failOnWarnings = false;
    environment.BORG_RSH = lib.mkForce rsh;
    readWritePaths = [ textfileDir ] ++ lib.optional (!pinned) "/root/.ssh";

    # bash runs the EXIT trap (postHook below) on a signal only if the signal is
    # trapped: without this, a run stopped by RuntimeMaxSec would leave no metrics.
    preHook = ''
      trap 'exit 143' TERM INT
      borgStart=$(date +%s)
      missingPaths=0
      for p in ${lib.escapeShellArgs paths}; do
        if [ ! -e "$p" ]; then
          echo "state folder $p does not exist" >&2
          missingPaths=$((missingPaths + 1))
        fi
      done
    '';
    # In the script's EXIT trap, with $exitStatus (0 also when borg only warned,
    # through failOnWarnings above; 143 when RuntimeMaxSec stopped it).
    # The last success survives a failed run, so `BorgBackupStale` measures from
    # the last good archive. Label `borg_job`, not `job`: that is the scrape's.
    postHook = ''
      now=$(date +%s)
      prom=${promFile}
      lastSuccess=$(sed -n 's/^borgbackup_last_success_timestamp_seconds{[^}]*} //p' "$prom" 2>/dev/null || true)
      if [ "$exitStatus" -eq 0 ]; then lastSuccess=$now; fi
      {
        echo '# HELP borgbackup_last_run_timestamp_seconds When the borg job last finished.'
        echo '# TYPE borgbackup_last_run_timestamp_seconds gauge'
        echo "borgbackup_last_run_timestamp_seconds{borg_job=\"${job}\"} $now"
        echo '# HELP borgbackup_last_exit_status Exit status of the last borg job run (0 = success).'
        echo '# TYPE borgbackup_last_exit_status gauge'
        echo "borgbackup_last_exit_status{borg_job=\"${job}\"} $exitStatus"
        echo '# HELP borgbackup_last_duration_seconds How long the last run took, pre-backup commands excluded.'
        echo '# TYPE borgbackup_last_duration_seconds gauge'
        echo "borgbackup_last_duration_seconds{borg_job=\"${job}\"} $(( now - ''${borgStart:-$now} ))"
        echo '# HELP borgbackup_missing_paths State folders (clan.core.state) that did not exist at the last run.'
        echo '# TYPE borgbackup_missing_paths gauge'
        echo "borgbackup_missing_paths{borg_job=\"${job}\"} ''${missingPaths:-0}"
        if [ -n "$lastSuccess" ]; then
          echo '# HELP borgbackup_last_success_timestamp_seconds When the borg job last succeeded.'
          echo '# TYPE borgbackup_last_success_timestamp_seconds gauge'
          echo "borgbackup_last_success_timestamp_seconds{borg_job=\"${job}\"} $lastSuccess"
        fi
      } > "$prom.tmp" && mv "$prom.tmp" "$prom" || echo "could not write $prom" >&2
    '';
  };
}
