# `nix run .#orca-app`: the Orca desktop app (HOM-216), started with a home of its
# own. It writes hooks into ~/.claude, ~/.codex and ~/.gemini, and would change your
# own agents. Here it only connects to the server on stygies.
# docs/manual.md "Orca (HOM-216)".
{ self, ... }:
{
  perSystem =
    {
      lib,
      pkgs,
      system,
      ...
    }:
    lib.optionalAttrs (system == "x86_64-linux") {
      packages.orca-app = pkgs.writeShellApplication {
        name = "orca-app";
        text = ''
          home="''${XDG_DATA_HOME:-$HOME/.local/share}/orca-app"
          mkdir -p "$home"
          chmod 0700 "$home"
          unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME CLAUDE_CONFIG_DIR CODEX_HOME
          export HOME="$home" DO_NOT_TRACK=1 ORCA_TELEMETRY_DISABLED=1
          exec ${lib.getExe' self.inputs.magos.inputs.llm-agents.packages.${system}.orca "orca-ide"} "$@"
        '';
      };
    };
}
