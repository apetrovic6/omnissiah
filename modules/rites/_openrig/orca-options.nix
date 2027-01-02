# What Nix declares for Orca in a guest, shared by the instance (openrig.nix) and the
# guest (guest.nix). orca-apply (orca.nix) sets it up.
{ lib }:
let
  inherit (lib) mkOption types;
  setting =
    description:
    mkOption {
      type = types.nullOr types.str;
      default = null;
      inherit description;
    };
in
{
  repos = mkOption {
    type = types.attrsOf types.str;
    default = { };
    example.pilot = "ssh://forgejo@forge.example.org:2222/me/pilot.git";
    description = "Projects: cloned to /home/orca/<name> when missing, and added to Orca.";
  };
  workers = mkOption {
    type = types.nullOr types.path;
    default = null;
    description = "Text added to every bot's instructions: which models its workers use for what.";
  };
  bots = mkOption {
    default = { };
    description = ''
      Bots by name. Orca lets only its app create one, so create it there once,
      with the same name; the rest comes from here at every start.
    '';
    type = types.attrsOf (
      types.submodule {
        options = {
          soul = mkOption {
            type = types.path;
            description = "Its instructions and permissions: its SOUL.md, replaced at every start.";
          };
          agent = mkOption {
            type = types.enum [
              "claude"
              "codex"
            ];
            description = "The agent it runs on.";
          };
          model = setting "Model id (`orca-ide agent models`). null: as set in the app.";
          effort = setting "Reasoning effort. null: as set in the app.";
          tools = mkOption {
            type = types.attrsOf types.str;
            default = { };
            example.kaneo = "https://kaneo.example.org/api/mcp";
            description = "MCP servers of its own, by URL. One with a login needs it once, by hand.";
          };
          schedules = mkOption {
            default = { };
            description = "Runs on a schedule, each in a new chat.";
            type = types.attrsOf (
              types.submodule {
                options = {
                  cron = mkOption {
                    type = types.str;
                    example = "0 8 * * 1-5";
                    description = "When, as five cron fields in the guest's time zone.";
                  };
                  prompt = mkOption {
                    type = types.str;
                    description = "What it is told.";
                  };
                };
              }
            );
          };
        };
      }
    );
  };
}
