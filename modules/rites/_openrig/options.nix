# The OpenRig options an instance (openrig.nix, `instances.<name>.openrig`)
# and the guest module (guest.nix, `services.imperium.openrigGuest`) share;
# openrig.nix hands them through unchanged. README "OpenRig", settings and
# rules.
{ lib, pkgs }:
let
  inherit (lib) mkOption types;
in
{
  forgejo = {
    rules = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Append the Forgejo rules (_openrig/rules.nix: AGit pull requests with
        title and description on the first push, `fj`, explicit staging, no
        `gh`, two seat traps) to OpenRig's CULTURE-default.md in a copy of
        the package (_openrig/overlay.nix). Every seat, the kernel's
        included, gets it in its CLAUDE.md/AGENTS.md at its next launch.
      '';
    };
    integrationRef = mkOption {
      type = types.strMatching "[A-Za-z0-9._/-]+";
      default = "master";
      description = "The branch pull requests target, as the rules name it (AGit `refs/for/<ref>`, missions' `integration_ref`).";
    };
    cli = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Log `fj` (forgejo-cli) in as the instance's account at every boot
        (rig-fj-login), from the token rig-secrets writes. No token: skipped.
      '';
    };
    denyGh = mkOption {
      type = types.bool;
      default = true;
      description = "Deny `gh` to Claude Code in the guest (managed settings `permissions.deny`).";
    };
  };
  culture.extra = mkOption {
    type = types.lines;
    default = "";
    description = "More text for every seat, appended to CULTURE-default.md after the rules.";
  };
  mcpServers = mkOption {
    type = types.nullOr (types.attrsOf types.str);
    default = null;
    example = {
      context7 = "https://mcp.context7.com/mcp";
    };
    description = ''
      The MCP servers (id = URL) OpenRig's builtin agents project into every
      Claude Code and Codex seat. null keeps OpenRig's own (exa and
      context7). Set, the package copy carries these instead, and Claude
      Code's managed settings deny the ones OpenRig ships that are left out
      (`deniedMcpServers`), also in projections made before.
    '';
  };
  allowances = {
    rosters = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Let Claude Code edit under ~/.openrig/workspace/rosters/ without
        asking: a new team's first start writes its roster there, and
        stalls on the prompt otherwise.
      '';
    };
    forgejoGit = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Let Claude Code run the Forgejo workflow without asking: git switch,
        add and commit, `git fetch [origin [<integrationRef>]]` exactly, the
        rig-pr-open/update/edit helpers (the only way to push: one AGit
        refspec to origin, never forced), and `fj` pull request reads and
        comments (not merge or close). Git's read commands need no rule.
      '';
    };
    extra = mkOption {
      type = types.listOf types.str;
      default = [
        "Bash(just --list)"
        "Bash(typos)"
        "Bash(typos -w)"
      ];
      description = "More Claude Code `permissions.allow` rules for every Claude seat in the guest.";
    };
  };
  seatTools = mkOption {
    type = types.listOf types.package;
    default = [
      pkgs.just
      pkgs.typos
      pkgs.jq
      pkgs.forgejo-cli
    ];
    defaultText = lib.literalExpression "[ pkgs.just pkgs.typos pkgs.jq pkgs.forgejo-cli ]";
    description = "Tools on the seats' PATH (rig's profile), besides the harnesses and basics.";
  };
  devenv = mkOption {
    type = types.bool;
    default = false;
    description = ''
      Put devenv on the seats' PATH too. Off by default: it brings its own
      Nix libraries (about 290 MiB more in the guest's closure), and
      `nix develop` works without it.
    '';
  };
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
