# The OpenRig options an instance (openrig.nix, `instances.<name>.openrig`)
# and the guest module (guest.nix, `services.imperium.openrigGuest`) share;
# openrig.nix hands them through unchanged. docs/manual.md "OpenRig", settings and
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
  teams = mkOption {
    type = types.attrsOf (
      types.submodule {
        options = {
          from = mkOption {
            type = types.nullOr (types.strMatching "[a-z][a-z0-9-]*");
            default = null;
            example = "starter";
            description = ''
              A team OpenRig ships (daemon/specs/rigs/launch/<from>), copied
              with its culture and guidance files. Its rig.yaml must match
              the sha256 in _openrig/pins.json, so a release that changes it
              fails the build until it is re-read. null: `spec` is the whole
              spec.
            '';
          };
          spec = mkOption {
            type = (pkgs.formats.yaml { }).type;
            default = { };
            example = {
              summary = "Two Claude Code seats in the pilot repository";
            };
            description = ''
              Rig spec keys laid over `from`'s rig.yaml (maps merge, a list
              such as `pods` replaces the shipped one whole), or the whole
              spec without `from`. `name` is the team's name.
            '';
          };
          runtime = mkOption {
            type = types.enum [
              "claude-code"
              "codex"
            ];
            default = "claude-code";
            description = ''
              The runtime of every agent seat that `seats` doesn't name, also
              where the shipped spec says otherwise (the shipped starter's
              reviewer is Codex). A seat moved off its shipped runtime loses
              the shipped model. Terminal members keep theirs.
            '';
          };
          seats = mkOption {
            type = types.attrsOf (
              types.attrsOf (
                types.submodule {
                  options = {
                    runtime = mkOption {
                      type = types.nullOr (
                        types.enum [
                          "claude-code"
                          "codex"
                        ]
                      );
                      default = null;
                      description = "This seat's runtime instead of the team's.";
                    };
                    model = mkOption {
                      type = types.nullOr types.str;
                      default = null;
                    };
                    keepAlive = mkOption {
                      type = types.nullOr types.bool;
                      default = null;
                      description = "This seat's keep_alive instead of the team's.";
                    };
                    claudeAllow = mkOption {
                      type = types.listOf types.str;
                      default = [ ];
                      description = ''
                        More Claude Code allow rules for this seat alone
                        (claude-code seats only). The seat then records rules
                        of its own, so OpenRig no longer gives it the team
                        default; its rules start with that default's allow
                        and ask lists, but its PreToolUse lifecycle hook is
                        lost. Without it the seat records none.
                      '';
                    };
                  };
                }
              )
            );
            default = { };
            example = {
              dev.review.runtime = "codex";
            };
            description = "Per seat, by pod id and member id: `seats.<pod>.<member>`. Must name a member of the spec.";
          };
          cwd = mkOption {
            type = types.nullOr (types.strMatching "/.*");
            default = null;
            example = "/home/rig/pilot";
            description = ''
              The folder the members whose cwd is "." (or unset) work in.
              Every member must end up with an absolute cwd (the build
              fails otherwise): "." would be the team's spec folder,
              ~/.openrig/specs/<team>, which is replaced at every daemon
              start.
            '';
          };
          files = mkOption {
            type = types.attrsOf types.path;
            default = { };
            description = "More files in the team's folder, by relative path (guidance a member's startup names, say).";
          };
          culture = mkOption {
            type = types.lines;
            default = "";
            description = ''
              Appended to the team's culture file (`culture_file`; a new
              CULTURE.md when the spec has none). The Forgejo rules reach
              every seat already, through CULTURE-default.md.
            '';
          };
          permissionPolicy = mkOption {
            type = types.nullOr (
              types.enum [
                "builtin:locked"
                "builtin:standard"
                "builtin:open"
                "builtin:auto"
                "builtin:yolo"
                "none"
              ]
            );
            default = "builtin:standard";
            description = ''
              The rig's `permission_policy`, one of OpenRig's built-ins (or
              `none`, the floor). `builtin:standard` and `builtin:open` keep
              OpenRig's team default for Claude seats without rules of their
              own. null leaves the spec's (the escape hatch for a custom
              policy file: `spec.permission_policy = "policies/x.md"`).
              `builtin:yolo`, here or in `spec`, needs `allowYolo`.
            '';
          };
          allowYolo = mkOption {
            type = types.bool;
            default = false;
            description = "Let this team (or one of its members) use `builtin:yolo`: no permission prompts at all.";
          };
          keepAlive = mkOption {
            type = types.bool;
            default = true;
            description = ''
              keep_alive on every member: OpenRig relaunches a seat that
              fell (its session gone without a stop request; a VM restart
              counts), never one stopped with `rig seat stop` or `rig down`.
            '';
          };
          autoUp = mkOption {
            type = types.bool;
            default = false;
            description = ''
              After each daemon start, `rig up` the team from its Nix spec
              when no rig of that name exists. A rig that exists, stopped
              included, is left as it is: `rig down` is deliberate.
            '';
          };
        };
      }
    );
    default = { };
    description = ''
      Teams (rigs) declared in Nix (docs/manual.md "OpenRig", teams). Each is
      rendered at build time into ~/.openrig/specs/<team>/ (a real copy,
      replaced before every daemon start where it carries Nix's
      `.nix-owned` marker), with its agents referenced through
      /etc/openrig/package (the running package). Claude Code seats keep
      OpenRig's team default permissions (the instance's allowances reach
      them through managed settings); only `claudeAllow` or rules in
      `spec` give a seat `claude_permissions`. After each daemon start
      openrig-reconcile reports drift of an existing team and records
      changed rules on those seats (`rig seat set-permissions`). Applying
      a changed spec to a running team stays a manual step.
    '';
  };
  legacyNpmGlobal = mkOption {
    type = types.bool;
    default = true;
    description = ''
      Keep the trial's npm install (~/.npm-global) on rig's PATH, after the
      store package, and as npm's prefix. Turn off once nothing names it
      (docs/manual.md "OpenRig", migration) and `npm rm -g @openrig/cli` is done.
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
