# The OpenRig options an instance (openrig.nix, `instances.<name>.openrig`)
# and the guest module (guest.nix, `services.imperium.openrigGuest`) share;
# openrig.nix hands them through unchanged. README "OpenRig", settings.
{ lib }:
let
  inherit (lib) mkOption types;
in
{
  settings = mkOption {
    type = types.attrsOf (
      types.oneOf [
        types.str
        types.int
        types.bool
      ]
    );
    default = { };
    example = {
      "snapshots.periodic.retention_keep" = 20;
      "terminal.history_limit" = 50000;
    };
    description = ''
      `rig config` settings, by their dotted public names (`rig config
      --help`). Applied with `rig config set` before every daemon start, so
      Nix wins over a change made in the guest; a key dropped from here is
      `rig config reset` once, to OpenRig's default (not to what the guest
      had before Nix set it). Keys not named here stay the guest's. The
      build sets each one in a throwaway home, so an unknown key or a bad
      value fails the build; one the guest's config.json makes fail at a
      start is logged and skipped (the daemon starts; openrig-reconcile
      fails so it shows).
    '';
  };
  providers = mkOption {
    type = types.listOf (
      types.enum [
        "claude"
        "codex"
      ]
    );
    default = [ "claude" ];
    description = ''
      `provider.selected`: the providers a NEW kernel rig boots with (and
      `rig doctor` checks). An existing kernel keeps its seats' runtimes.
    '';
  };
  routerLine = mkOption {
    type = types.nullOr types.bool;
    default = null;
    description = ''
      `skills.router_line.enabled`: OpenRig's seat-skills line in each seat's
      CLAUDE.md/AGENTS.md. null leaves it to the guest (what `rig setup`
      recorded).
    '';
  };
  humans = mkOption {
    type = types.attrsOf (
      types.submodule {
        options = {
          displayName = mkOption { type = types.str; };
          deliveryClass = mkOption {
            type = types.enum [
              "A"
              "B"
              "C"
              "D"
            ];
            default = "B";
            description = "Notification loudness class (`rig gateway human add --delivery-class`).";
          };
          default = mkOption {
            type = types.bool;
            default = false;
            description = "The person escalations and unaddressed needs go to (`rig gateway default`).";
          };
        };
      }
    );
    default = { };
    description = ''
      People in OpenRig's gateway, by id. After each daemon start one that
      is missing is added; one that exists gets only its display name and
      delivery class set, so its bindings, subscriptions and availability
      stay as made in the guest (never `human add --replace`). People not
      named here are left alone.
    '';
  };
  gitExcludes = mkOption {
    type = types.listOf types.str;
    # OpenRig's per-launch projection files (field notes, pilot #11), and the
    # line Claude Code appends itself.
    default = [
      ".mcp.json"
      ".openrig/"
      ".claude/settings.local.json"
      "**/.claude/settings.local.json"
      ".codex/"
      ".claude/plugins/"
    ];
    description = ''
      Lines merged into rig's `~/.config/git/ignore` (git's global excludes
      while `core.excludesFile` is unset) before every daemon start: each
      missing one is appended, nothing is removed, so lines Claude Code or
      the agents add survive.
    '';
  };
}
