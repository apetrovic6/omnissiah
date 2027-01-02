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
    # Trial (HOM-216): phalanx, and the phone over the VPN, which newt on cerberus
    # brings in with cerberus's address (machines/cerberus/newt.nix).
    orca = {
      enable = true;
      clients = with (import ../cartographa/_chart.nix).hosts; [
        phalanx.ip
        cerberus.ip
      ];
      repos.pilot = "ssh://forgejo@forge.ugalabugala.org:2222/manjo/pilot.git";
      workers = ./_openrig/orca-bots/workers.md;
      bots = {
        Planner = {
          agent = "claude";
          model = "claude-fable-5-2";
          soul = ./_openrig/orca-bots/planner.md;
          tools.kaneo = "https://kaneo.noosphere.uk/api/mcp";
        };
        Coder = {
          agent = "claude";
          model = "claude-opus-5-6";
          soul = ./_openrig/orca-bots/coder.md;
        };
        # Another company's model than the Coder's: it misses other things.
        Reviewer = {
          agent = "codex";
          model = "gpt-6.2-sol";
          soul = ./_openrig/orca-bots/reviewer.md;
        };
        Tester = {
          agent = "codex";
          model = "gpt-6.2-sol";
          soul = ./_openrig/orca-bots/tester.md;
        };
        Maintainer = {
          agent = "claude";
          model = "claude-sonnet-5-6";
          soul = ./_openrig/orca-bots/maintainer.md;
          schedules.morning = {
            cron = "0 8 * * 1-5";
            prompt = "Do your round of all projects and report.";
          };
        };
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
