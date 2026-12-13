# The container image for figcraft-server: the patched release binary plus its
# runtime libraries (the whole closure of the package), nothing else. The
# server holds only the public upstream binary, so the image is pushed to the
# LAN-only Zot registry and pulled anonymously (see
# modules/taghmata/nixidy/apps/scriptorium/zot/default.nix).
#
# The config file and the data directory are mounted at runtime by the
# Deployment: /etc/figcraft/server.toml from a ConfigMap, /data from the
# Longhorn PVC.
{
  lib,
  dockerTools,
  figcraft-server,
}:
dockerTools.buildLayeredImage {
  name = "figcraft-server";
  tag = figcraft-server.version;

  contents = [ figcraft-server ];

  config = {
    # The data directory is the one place state lives; run as a non-root user
    # (matches the Deployment's pod securityContext).
    User = "65532:65532";
    Entrypoint = [ "/bin/figcraft-server" ];
    Cmd = [
      "--config"
      "/etc/figcraft/server.toml"
    ];
    ExposedPorts."47900/tcp" = { };
    Labels = {
      "org.opencontainers.image.title" = "figcraft-server";
      "org.opencontainers.image.version" = figcraft-server.version;
      "org.opencontainers.image.source" = "https://github.com/storytold/figcraft";
      "org.opencontainers.image.licenses" = "MIT OR Apache-2.0";
    };
  };

  meta = figcraft-server.meta // {
    mainProgram = "figcraft-server";
    hydraPlatforms = [ ];
  };
}
