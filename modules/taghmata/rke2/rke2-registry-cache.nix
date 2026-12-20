{ ... }: {
  flake.nixosModules.taghmata =
    {
      lib,
      pkgs,
      config,
      ...
    }:
    let
      cfg = config.services.imperium.taghmata.rke2.registryCache;
      domain = config.noosphere.domain;

      # Where containerd looks for an image (HOM-121, docs/manual.md "Image
      # pulls: Spegel, then zot"), in this order:
      #
      #   1. Spegel, RKE2's embedded registry (`embedded-registry: true` on the
      #      servers): any node that already has the image. RKE2 puts it first
      #      for every registry listed below, endpoint or not.
      #   2. zot's on-demand pull-through cache, for the registries in
      #      `zotRegistries` (apps/scriptorium/zot: sync under /<registry>).
      #   3. The registry itself, containerd's default endpoint, always last.
      #
      # Spegel is what breaks the bootstrap cycles Harbor had: Longhorn, Calico,
      # CNPG and zot's own images come from peers while zot, Garage or Traefik
      # are down, and the upstream is still there behind both.
      #
      # RKE2 mirror keys are registry hostnames, with no repository-path
      # scoping; the rewrite maps `library/nginx` to zot's `docker.io/library/nginx`.
      zotMirror = registry: [
        "  \"${registry}\":"
        "    endpoint:"
        "      - \"https://${cfg.zotHost}\""
        "    rewrite:"
        "      \"^(.*)$\": \"${registry}/$1\""
      ];
      # A bare entry: Spegel, then the registry itself.
      peerOnly = registry: [ "  \"${registry}\": {}" ];
      registriesYaml = lib.concatStringsSep "\n" (
        [ "mirrors:" ]
        ++ lib.concatMap zotMirror cfg.zotRegistries
        ++ lib.concatMap peerOnly cfg.peerRegistries
        ++ [ "" ]
      );
    in
    {
      options.services.imperium.taghmata.rke2.registryCache = {
        enable = lib.mkEnableOption "RKE2 image pulls through Spegel and zot's pull-through cache";
        zotHost = lib.mkOption {
          type = lib.types.str;
          default = "zot.${domain}";
          description = "zot's host; its Let's Encrypt certificate needs no `configs` entry.";
        };
        zotRegistries = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [
            "docker.io"
            "ghcr.io"
          ];
          description = ''
            Registries pulled through zot after Spegel. Each needs a sync entry
            with destination `/<registry>` and anonymous read on `<registry>/**`
            in zot's config (apps/scriptorium/zot).
          '';
        };
        peerRegistries = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [
            "quay.io"
            "registry.k8s.io"
          ];
          description = ''
            Registries shared between nodes by Spegel only, with no cache
            behind it: a miss goes straight to the registry.
          '';
        };
      };

      config = lib.mkIf cfg.enable {
        environment.etc."rancher/rke2/registries.yaml" = {
          mode = "0644";
          text = registriesYaml;
        };

        # Spegel on every node: its registry on 9345 (servers already open it as
        # the supervisor port) and its peer-to-peer network on 5001. Both are
        # authenticated: a client certificate from the cluster CA, and a key the
        # servers hand out.
        networking.firewall.allowedTCPPorts = [
          5001 # Spegel peer-to-peer
          9345 # Spegel registry (RKE2 supervisor on servers)
        ];

        # Restart RKE2 when registries.yaml changes (without referencing config.systemd.services)
        systemd.services.rke2-restart-on-registries-change = {
          description = "Restart rke2 when /etc/rancher/rke2/registries.yaml changes";
          serviceConfig = {
            Type = "oneshot";
            # Was `bash -lc ''…''` inside a "…" string: Nix kept the '' as literal
            # quotes, so the unit ran `bash -lc ''` (a no-op) and systemd ignored
            # the two command lines as malformed. rke2 never restarted on a
            # registries.yaml change.
            ExecStart = pkgs.writeShellScript "rke2-restart-on-registries-change" ''
              ${pkgs.systemd}/bin/systemctl try-restart rke2-server.service || true
              ${pkgs.systemd}/bin/systemctl try-restart rke2-agent.service || true
            '';
          };
        };

        systemd.paths.rke2-registries = {
          description = "Watch rke2 registries.yaml";
          wantedBy = [ "multi-user.target" ];
          pathConfig = {
            PathChanged = "/etc/rancher/rke2/registries.yaml";
            Unit = "rke2-restart-on-registries-change.service";
          };
        };
      };
    };
}
