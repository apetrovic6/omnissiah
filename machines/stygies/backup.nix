# stygies's state in the nightly borg backup (modules/stc/borgbackup.nix, docs/manual.md "Backups").
#
# What (owner, 2026-12-12): what can't be re-cloned or rebuilt.
# - /home/hermes/personal: the personal projects and Hermes's plans (.plans), without
#   build output and without the agent git worktrees (.worktrees, re-creatable from
#   the repositories).
# - /home/hermes/.hermes: Hermes's config on this host, including its credentials
#   (the repository is encrypted on this machine, as on ryza).
# - /srv/obsidian: the agent vaults and their git history (HOM-53).
# Not here, on purpose: /home/hermes/work (DevZero code, lives on GitHub), the
# OpenRig microVM's disk images (a live image is not a consistent backup), caches.
#
# /home is persistent on stygies (no impermanence), so nothing extra is persisted.
{ ... }:
let
  personal = "/home/hermes/personal";
in
{
  clan.core.state.stygies = {
    folders = [
      personal
      "/home/hermes/.hermes"
      "/srv/obsidian"
    ];
  };

  # One list per machine (clan-core's `settings.exclude` feeds this option).
  # `sh:` patterns, `**` crosses directories.
  services.borgbackup.jobs.nas.exclude = [
    "${personal}/.worktrees"
    "${personal}/.task-lock"
    # Build output and tool state, rebuilt from the sources.
    "sh:${personal}/**/target"
    "sh:${personal}/**/node_modules"
    "sh:${personal}/**/.direnv"
    "sh:${personal}/**/.devenv"
    "sh:${personal}/**/result"
    "sh:${personal}/**/result-*"
    "sh:${personal}/**/dist-newstyle"
    "sh:${personal}/**/.stack-work"
    "/home/hermes/.hermes/cache"
  ];
}
