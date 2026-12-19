# Hermes's state in the nightly borg backup (modules/stc/borgbackup.nix, docs/manual.md "Backups").
#
# What: everything Hermes learns or would need a login for: ~/.hermes (every
# profile: memories, skills, SOUL, config, cron, kanban, sessions), the Matrix crypto
# store, ~/.claude and .claude.json, the projects. Login tokens are included on
# purpose: the repository is encrypted on this machine, and the alternative is a
# device-code login per provider after a restore.
#
# How: the gateway keeps running. Its SQLite databases are copied with the online
# backup API into /var/lib/hermes-backup-staging first (modules/rites/_sqlite-stage.nix),
# and the live database files are excluded. A restore puts both trees back
# (docs/manual.md "Backups" > "Restore drill").
#
# The staging directory is on the ephemeral root on purpose: rebuilt every run,
# gone at reboot. Not under /tmp, because the borg job has PrivateTmp and the
# pre-backup command (which runs outside it, `+`) would write the host's /tmp.
# borg's own state (/root/.cache/borg, /root/.config/borg) is under /root, which
# the impermanence module keeps on every machine.
{
  config,
  pkgs,
  ...
}:
let
  home = "/var/lib/hermes";
  staging = "/var/lib/hermes-backup-staging";
  sqliteStage = import ../../modules/rites/_sqlite-stage.nix { inherit pkgs; };
in
{
  clan.core.state.hermes = {
    folders = [
      home
      staging
    ];
    preBackupScript = ''
      ${sqliteStage}/bin/sqlite-stage hermes ${home} ${staging}
    '';
  };

  # One list per machine (clan-core's `settings.exclude` feeds this option), so it
  # sits with the state it belongs to. `sh:` patterns, `**` crosses directories.
  services.borgbackup.jobs.nas.exclude = [
    # Taken from the staging copy instead.
    "sh:${home}/**/*.db"
    "sh:${home}/**/*.db-wal"
    "sh:${home}/**/*.db-shm"
    "sh:${home}/**/*.db-journal"
    # Rebuilt or re-fetched by Hermes and Claude Code.
    "sh:${home}/**/logs"
    "sh:${home}/**/cache"
    "sh:${home}/**/image_cache"
    "sh:${home}/**/audio_cache"
    "sh:${home}/**/runtime"
    "sh:${home}/**/models_dev_cache.json*"
    "sh:${home}/**/provider_models_cache.json*"
    "sh:${home}/**/*.lock"
    "sh:${home}/**/*.pid"
    "sh:${home}/**/gateway_state.json"
    "sh:${home}/**/processes.json"
    # Rewritten every minute while the gateway runs; meaningless once restored.
    "sh:${home}/**/ticker_heartbeat"
    "sh:${home}/**/ticker_last_success"
    "sh:${home}/**/*.heartbeat"
    "${home}/.claude/cache"
  ];

  # The job's last-success timestamps (modules/rites/_borgbackup-client.nix): without
  # this, a reboot drops them and `BorgBackupMissing` fires until the next run.
  services.imperium.impermanence.directories = [
    config.services.imperium.nodeExporter.textfileDirectory
  ];
}
