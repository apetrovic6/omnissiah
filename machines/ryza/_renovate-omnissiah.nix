{
  bot,
  mirror,
  mirrorArgs,
  mirrorArgsFor,
}:
{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  cfg = config.services.renovate;
  omnissiah = config.services.imperium.renovateOmnissiah;
  fork = "${bot}/omnissiah";
  artifactCommand = lib.getExe omnissiah.artifactClient;
  omnissiahMirrorArgs = mirrorArgsFor "manjo/omnissiah" fork;
  timeouts = import ./_renovate-artifacts-timeouts.nix;
  settingsFor =
    phase:
    {
      inherit (cfg.settings)
        platform
        endpoint
        gitAuthor
        forkProcessing
        onboarding
        binarySource
        exitCodeForErrors
        timezone
        schedule
        baseDir
        cacheDir
        ;
      repositories = [ fork ];
      inherit (timeouts) executionTimeout;
      requireConfig = "ignored";
      allowedCommands = [
        "^${lib.escapeRegex artifactCommand} render$"
        "^${lib.escapeRegex artifactCommand} tofu$"
      ];
      allowShellExecutorForPostUpgradeCommands = false;
    }
    // import ./_renovate-omnissiah-config.nix {
      inherit artifactCommand phase;
    };
  configFile =
    pkgs.runCommand "renovate-omnissiah-config.json"
      {
        text = builtins.toJSON (settingsFor omnissiah.phase);
        passAsFile = [ "text" ];
        nativeBuildInputs = [ pkgs.jq ];
      }
      ''
        jq . "$textPath" > "$out"
        ${lib.getExe' cfg.package "renovate-config-validator"} "$out"
      '';
in
{
  imports = [ ./_renovate-omnissiah-worker.nix ];

  options.services.imperium.renovateOmnissiah = {
    enable = lib.mkEnableOption "Renovate updates for the bot's omnissiah fork";
    phase = lib.mkOption {
      type = lib.types.enum [
        "pilot"
        "images"
        "tofu"
      ];
      default = "pilot";
      description = ''
        Start with the SearXNG and low-risk Helm image pilot. The images phase
        adds the remaining allowed images and workflow pins; the tofu phase
        also proposes OpenTofu provider updates on Dashboard approval.
      '';
    };
    configFile = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      internal = true;
      default = configFile;
      description = "The validated admin config for the omnissiah fork.";
    };
    managerTest = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      internal = true;
      default = import ./_renovate-omnissiah-check.nix {
        inherit pkgs lib;
        source = self.outPath;
        renovate = cfg.package;
        phaseSettings = lib.genAttrs [ "pilot" "images" "tofu" ] settingsFor;
      };
      description = "The Renovate configuration validator and manager fixture check.";
    };
    boundaryTest = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      internal = true;
      default = import ./_renovate-artifacts-test.nix { inherit pkgs lib; };
      description = "The Renovate artifact worker isolation check.";
    };
  };

  config = lib.mkIf omnissiah.enable {
    systemd.services.renovate = {
      # The disabled case keeps renovate.nix's original script (mkForce).
      script = lib.mkOverride 40 ''
        set -euo pipefail
        token_file="$RUNTIME_DIRECTORY/token"

        run_renovate() {
          local admin_config="$1"
          shift
          RENOVATE_CONFIG_FILE="$admin_config" \
            RENOVATE_TOKEN="$(< "$token_file")" \
            RENOVATE_GITHUB_COM_TOKEN="$(< "$CREDENTIALS_DIRECTORY/github-com-token")" \
            ${lib.getExe cfg.package} "$@"
        }

        # Renovate's dryRun does not apply to the mirror binary. Do not
        # prepare, mirror, or process the template in any dry-run mode.
        if [[ -n "''${RENOVATE_DRY_RUN:-}" ]]; then
          if [[ "$RENOVATE_DRY_RUN" != full ]]; then
            echo 'Use RENOVATE_DRY_RUN=full for the omnissiah dry run' >&2
            exit 2
          fi
          run_renovate ${configFile} --dry-run=full
          exit
        fi

        run_pair() {
          local admin_config="$1" renovate_status=0 mirror_status=0
          shift
          ${lib.getExe mirror} "$@" -token-file "$token_file" prepare || return "$?"
          run_renovate "$admin_config" || renovate_status=$?
          ${lib.getExe mirror} "$@" -token-file "$token_file" mirror || mirror_status=$?
          if ((renovate_status != 0)); then
            echo "renovate exited with status $renovate_status ($admin_config)" >&2
            return "$renovate_status"
          fi
          return "$mirror_status"
        }

        status=0
        run_pair "$RENOVATE_CONFIG_FILE" ${mirrorArgs} || status=$?
        run_pair ${configFile} ${omnissiahMirrorArgs} || status=$?
        exit "$status"
      '';
    };
  };
}
