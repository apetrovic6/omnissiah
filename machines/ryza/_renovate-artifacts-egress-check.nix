{ pkgs, environment }:
let
  # Only metadata belongs in this check's closure, never the Helm pull tools,
  # chart outputs or rendered environment mentioned by that metadata.
  inventory = builtins.unsafeDiscardStringContext (builtins.toJSON environment.renderSources);
in
pkgs.runCommand "renovate-chart-egress"
  {
    passAsFile = [ "inventory" ];
    inherit inventory;
  }
  ''
    ln -s ${./_renovate-artifacts-egress.py} egress.py
    ln -s ${./_renovate-artifacts-common.py} common.py
    export PYTHONPATH="$PWD"
    ${pkgs.python3}/bin/python3 -B ${./_renovate-artifacts-egress-check.py} "$inventoryPath" > "$out"
  ''
