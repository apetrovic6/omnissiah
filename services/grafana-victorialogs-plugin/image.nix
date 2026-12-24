# The image Grafana's init container runs: a static busybox and the plugin, no
# distro. Grafana's plugin dir is an emptyDir, so every pod start copies the
# plugin from this image into it. An image volume would be simpler, but it is
# mounted noexec and the plugin's Go backend (gpx_*) has to run.
#
# Pushed to Zot as homelab/grafana-victorialogs-plugin (anonymous-read: only the
# public upstream plugin inside) and pinned by digest in
# modules/taghmata/nixidy/apps/augur/grafana/victorialogs.nix.
{
  dockerTools,
  writeScript,
  pkgsStatic,
  grafana-victorialogs-plugin,
}:
let
  busybox = pkgsStatic.busybox;
  dest = "/var/lib/grafana/plugins/victoriametrics-logs-datasource";
  # Idempotent: the emptyDir survives a container restart within the pod. Store
  # files are read-only, so the copy is made owner-writable, and a leftover copy
  # writable again before removal.
  install = writeScript "install-victorialogs-plugin" ''
    #!${busybox}/bin/sh
    set -eu
    dest=${dest}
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
dockerTools.buildLayeredImage {
  name = "grafana-victorialogs-plugin";
  tag = grafana-victorialogs-plugin.version;
  config = {
    # Grafana's uid (the chart's pod securityContext sets it too).
    User = "472:472";
    Entrypoint = [ "${install}" ];
    Labels = {
      "org.opencontainers.image.title" = "grafana-victorialogs-plugin";
      "org.opencontainers.image.version" = grafana-victorialogs-plugin.version;
      "org.opencontainers.image.source" = "https://github.com/VictoriaMetrics/victorialogs-datasource";
      "org.opencontainers.image.licenses" = "Apache-2.0";
    };
  };
}
