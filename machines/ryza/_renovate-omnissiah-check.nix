{
  pkgs,
  lib,
  source,
  renovate,
  phaseSettings,
}:
let
  config = pkgs.writeText "renovate-omnissiah-phases.json" (builtins.toJSON phaseSettings);
in
pkgs.runCommand "renovate-omnissiah-managers"
  {
    # Match the runtime of the pinned Renovate package (including its native RE2 addon).
    nativeBuildInputs = [
      pkgs.jq
      pkgs.nodejs_26
    ];
  }
  ''
    export HOME="$TMPDIR"
    for phase in pilot images tofu; do
      jq --arg phase "$phase" '.[$phase]' ${config} > "$phase.json"
    done
    ${lib.getExe' renovate "renovate-config-validator"} pilot.json images.json tofu.json

    # The flake's immutable source already represents the Git snapshot. Include
    # all of it (not just known match paths) to catch accidental scope expansion.
    cd ${source}
    LC_ALL=C find . -path './.git' -prune -o \( -type f -o -type l \) -printf '%P\0' \
      | LC_ALL=C sort -z > "$TMPDIR/files"
    node ${./_renovate-omnissiah-check.mjs} ${config} \
      ${renovate}/lib/node_modules/renovate "$TMPDIR/files"
    touch "$out"
  ''
