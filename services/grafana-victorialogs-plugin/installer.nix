# Copies the plugin into Grafana's plugin directory. Grafana's init container runs it
# from the Nix store through nixkube (docs/manual.md "nixkube (HOM-229)"); Grafana's own
# image is distroless and has no shell, so a static busybox comes along.
#
# A copy, because Grafana's plugin directory is an emptyDir shared with its other data.
{
  runCommand,
  writeScript,
  pkgsStatic,
  grafana-victorialogs-plugin,
}:
let
  sh = "${pkgsStatic.busybox}/bin";
  # Idempotent: the emptyDir survives a container restart within the pod. Store
  # files are read-only, so the copy is made owner-writable, and a leftover copy
  # writable again before removal.
  install = writeScript "install-victorialogs-plugin" ''
    #!${sh}/sh
    set -eu
    PATH=${sh}
    dest=''${1:-/var/lib/grafana/plugins/victoriametrics-logs-datasource}
    if [ -e "$dest" ]; then
      chmod -R u+w "$dest"
      rm -rf "$dest"
    fi
    mkdir -p "''${dest%/*}"
    cp -R ${grafana-victorialogs-plugin} "$dest"
    chmod -R u+w "$dest"
    echo "installed victoriametrics-logs-datasource ${grafana-victorialogs-plugin.version}"
  '';
in
runCommand "grafana-victorialogs-plugin-installer-${grafana-victorialogs-plugin.version}" { } ''
  mkdir -p "$out/bin"
  ln -s ${install} "$out/bin/install-victorialogs-plugin"
''
