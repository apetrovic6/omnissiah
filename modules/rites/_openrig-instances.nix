# The OpenRig instances on stygies (docs/manual.md "OpenRig"), as plain data, so code
# outside the NixOS module can read the names:
# - machines/stygies/configuration.nix applies them
#   (services.imperium.openrig.instances);
# - tofunix makes each one a forge account, `rig-<name>`, with its SSH key
#   and a Forgejo token (taghmata/_tofunix/scriptorium/forge-cerberus.nix);
# - the reliquary generates that account's password
#   (taghmata/reliquary/tofunix/forgejo-nix-secret.nix).
# Adding an instance here is all it takes.
{
  personal = {
    index = 1;
    # pilot's own checks run in devenv.
    openrig.devenv = true;
    # Trial (HOM-216): phalanx only. The phone comes later, over Pangolin.
    orca = {
      enable = true;
      clients = [ (import ../cartographa/_chart.nix).hosts.phalanx.ip ];
      repos.pilot = "ssh://forgejo@forge.ugalabugala.org:2222/manjo/pilot.git";
      bots.Coder = {
        agent = "claude";
        soul = ./_openrig/orca-bots/coder.md;
      };
      bots.Reviewer = {
        agent = "codex";
        soul = ./_openrig/orca-bots/reviewer.md;
      };
    };
    # As set in the trial (read live 2026-12-09), so the first boot changes
    # nothing: provider.selected "claude,codex"; manjo, class B, the
    # chosen default.
    openrig.providers = [
      "claude"
      "codex"
    ];
    openrig.humans.manjo = {
      displayName = "manjo";
      default = true;
    };
    # The trial's `starter` team as a Nix spec (docs/manual.md "OpenRig", teams):
    # both seats on Claude Code, in the pilot checkout, as the hand-adapted
    # spec it replaces (~/.openrig/workspace/adapted/starter). Not started
    # by Nix: the live `starter` moves over by the migration runbook, and
    # autoUp stays off (the owner starts and stops this team).
    openrig.teams.starter = {
      from = "starter";
      cwd = "/home/rig/pilot";
      spec.summary = "A Claude Code builder and a Claude Code reviewer in your repository. Give the builder one bounded change; follow the durable result and continue at the same address. See docs/reference/getting-started.md.";
    };
  };
}
