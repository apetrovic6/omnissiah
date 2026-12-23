# Off-site backups of Cerberus's PostgreSQL dumps, Vaultwarden data and Forgejo
# repositories through the HOM-24 Borg -> NAS -> Koofr pipeline (HOM-249,
# docs/manual.md "Backups").
#
# Failure-domain note: both /mnt/nas/postgres_backup/manjo and /mnt/nas/git
# already sit on manjaca (192.168.1.61), where borg-nas also keeps its
# repositories. Archiving them into borg-nas adds encryption and append-only
# history, but protects against NAS or house loss ONLY through the nightly
# 06:00 koofr-sync leg (koofr:borg/cerberus).
#
# manjaca exports postgres_backup and git without root squashing
# (`root_squash = "root"` in _tofunix/nas.nix is Synology's "no mapping"), so
# borgbackup-job-nas (root) reads both shares directly without a staging copy.
# Never create anything inside /mnt/nas/postgres_backup/manjo: the nightly
# postgresqlBackup-* units traverse it with `find` as `postgres` and fail on
# root-owned subdirectories; ProtectSystem=strict keeps it read-only to borg.
{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  databases = self.lib.backup.cerberusDatabases;
  dumpDir = config.services.imperium.postgresql.backup.location;
  dumpRel = lib.removePrefix "/" dumpDir;
  forgejoDir = config.services.imperium.forgejo.stateDir;
  refsStaging = "/var/lib/forgejo-refs-staging";
  pg_restore = "${config.services.postgresql.package}/bin/pg_restore";
  textfileDir = config.services.imperium.nodeExporter.textfileDirectory;
  promFile = "${textfileDir}/postgresql-backup.prom";
in
{
  systemd.tmpfiles.rules = [ "d ${refsStaging} 0700 root root -" ];

  clan.core.state = {
    postgresql-dumps.folders = [ dumpDir ];
    vaultwarden.folders = [ "/var/lib/vaultwarden" ];

    # Git packs and loose objects are append-only, whereas refs can move when a
    # push lands mid-archive. Borg walks `<repo>.git/objects` before `refs/`, so
    # a push completing in that window can advance a ref to a commit whose pack
    # Borg missed. Capturing each bare repository's HEAD, packed-refs and refs/
    # (< 1 MiB total, without entering objects/) before borg starts guarantees
    # every staged ref resolves against the archived objects. Touching
    # ${forgejoDir}/repositories also triggers the x-systemd.automount and
    # fails the run if the NFS export did not mount.
    forgejo = {
      folders = [
        forgejoDir
        refsStaging
      ];
      preBackupScript = ''
        set -euo pipefail
        umask 077
        if [ ! -d ${lib.escapeShellArg "${forgejoDir}/repositories"} ]; then
          echo "forgejo backup: ${forgejoDir}/repositories does not exist (NFS unmounted?)" >&2
          exit 1
        fi
        ${pkgs.coreutils}/bin/install -d -m 0700 ${lib.escapeShellArg refsStaging}
        ${pkgs.findutils}/bin/find ${lib.escapeShellArg refsStaging} -mindepth 1 -maxdepth 1 \
          -exec ${pkgs.coreutils}/bin/rm -rf -- {} +
        shopt -s nullglob
        for repo in ${lib.escapeShellArg forgejoDir}/repositories/*/*.git; do
          [ -d "$repo" ] || continue
          rel=''${repo#"${forgejoDir}/repositories/"}
          dest="${refsStaging}/$rel"
          ${pkgs.coreutils}/bin/install -d -m 0700 "$dest"
          for f in HEAD packed-refs; do
            if [ -f "$repo/$f" ]; then
              ${pkgs.coreutils}/bin/cp -p -- "$repo/$f" "$dest/$f"
            fi
          done
          if [ -d "$repo/refs" ]; then
            ${pkgs.coreutils}/bin/cp -a -- "$repo/refs" "$dest/"
          fi
        done
        ${pkgs.findutils}/bin/find ${lib.escapeShellArg refsStaging} -name '*.lock' -delete
      '';
    };
  };

  # `--patterns-from` uses `sh:` by default and matches archived paths (no
  # leading `/`). Include only the active stateful database dumps in manjo/;
  # exclude blocky (14-day DNS query logs) and leftover retired dumps
  # (davical, kaneo, memos).
  services.borgbackup.jobs.nas = {
    patterns = map (db: "+ ${dumpRel}/${db}-*.dump") databases ++ [
      "- ${dumpRel}/*"
    ];

    exclude = [
      "/var/lib/vaultwarden/icon_cache"
      "/var/lib/vaultwarden/tmp"
      # Forgejo's rebuildable Bleve search indexes, live LevelDB worker queues,
      # web sessions, upload scratch and logs.
      "${forgejoDir}/data/indexers"
      "${forgejoDir}/data/queues"
      "${forgejoDir}/data/sessions"
      "${forgejoDir}/data/tmp"
      "${forgejoDir}/data/home/.cache"
      "${forgejoDir}/log"
      # In-flight Git temp objects/packs and ref lockfiles during a live push.
      "sh:${forgejoDir}/repositories/*/*.git/objects/**/tmp_*"
      "sh:${forgejoDir}/repositories/*/*.git/**/*.lock"
    ];

    preHook = lib.mkAfter ''
      # Check each database independently: a bad dump must not stop Borg from
      # archiving the other databases and services.
      pg_now=$(${pkgs.coreutils}/bin/date +%s)
      pg_ok_lines=""
      pg_ts_lines=""
      pg_sz_lines=""

      check_pg_dump() {
        local db=$1 newest_file dump_stat dump_epoch dump_size age
        if ! newest_file=$(${pkgs.findutils}/bin/find ${lib.escapeShellArg dumpDir} -maxdepth 1 -type f \
          -name "$db-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].dump" \
          | LC_ALL=C ${pkgs.coreutils}/bin/sort | ${pkgs.coreutils}/bin/tail -n 1); then
          echo "postgresql backup pre-check: could not find dumps for $db in ${dumpDir}" >&2
          return 1
        fi
        if [ -z "$newest_file" ]; then
          echo "postgresql backup pre-check: no scheduled dump for $db in ${dumpDir}" >&2
          return 1
        fi
        dump_stat=$(${pkgs.coreutils}/bin/stat -c '%Y %s' "$newest_file") || return 1
        read -r dump_epoch dump_size <<< "$dump_stat"
        age=$(( pg_now - dump_epoch ))
        if [ "$age" -ge $((26 * 3600)) ]; then
          echo "postgresql backup pre-check: newest dump $newest_file is $((age / 3600)) h old (>= 26 h)" >&2
          return 1
        fi
        if [ "$dump_size" -le 0 ] || ! ${pg_restore} --list "$newest_file" >/dev/null 2>&1; then
          echo "postgresql backup pre-check: ${pg_restore} --list failed on $newest_file" >&2
          return 1
        fi
        pg_ts_lines="''${pg_ts_lines}postgresql_backup_newest_timestamp_seconds{database=\"$db\"} $dump_epoch"$'\n'
        pg_sz_lines="''${pg_sz_lines}postgresql_backup_newest_size_bytes{database=\"$db\"} $dump_size"$'\n'
      }

      for db in ${lib.escapeShellArgs databases}; do
        if check_pg_dump "$db"; then ok=1; else ok=0; fi
        pg_ok_lines="''${pg_ok_lines}postgresql_backup_dump_ok{database=\"$db\"} $ok"$'\n'
      done
    '';

    postHook = lib.mkAfter ''
      # Only the last successful archive counts: keep the previous metrics after
      # a failed run. Publish the outcome even if no dump passed its check.
      if [ "$exitStatus" -eq 0 ]; then
        {
          echo '# HELP postgresql_backup_dump_ok Whether the newest scheduled pg_dump passed the pre-check for the last successful borg archive.'
          echo '# TYPE postgresql_backup_dump_ok gauge'
          printf '%s' "$pg_ok_lines"
          echo '# HELP postgresql_backup_newest_timestamp_seconds Modification time (Unix seconds) of the newest verified pg_dump in the last successful borg archive.'
          echo '# TYPE postgresql_backup_newest_timestamp_seconds gauge'
          printf '%s' "$pg_ts_lines"
          echo '# HELP postgresql_backup_newest_size_bytes Size in bytes of the newest verified pg_dump in the last successful borg archive.'
          echo '# TYPE postgresql_backup_newest_size_bytes gauge'
          printf '%s' "$pg_sz_lines"
        } > "${promFile}.tmp" && mv "${promFile}.tmp" "${promFile}" || echo "could not write ${promFile}" >&2
      fi
    '';
  };
}
