# FigCraft (HOM-219): the self-hosted FigCraft server, INTERNAL ONLY.
#
# Served at figcraft.noosphere.uk by the LAN's Traefik, exactly like
# excalidraw/obsidian: Blocky maps noosphere.uk to the Traefik VIP on the LAN,
# and the newt resource `noosphere` (machines/cerberus/newt.nix) carries
# *.noosphere.uk over the Pangolin VPN. Public DNS answers the name too (the
# Cloudflare wildcard points at cypramundi), but Pangolin has no public
# resource for it, so the VPS answers 404. Never make it public: there are no
# accounts, and a share link (or a join code) IS the access.
#
# It runs from the Nix store through nixkube, on luna (HOM-229): the flake's
# `figcraft-server` package, upstream's release binary patched for the store
# (services/figcraft). Its path moves, and so restarts the pod, on a version
# bump and whenever the root `nixpkgs` moves glibc or stdenv. The closure must
# be in ncps when Argo syncs: luna's toplevel carries it
# (machines/luna/configuration.nix), and the Machines runs upload it. Until it
# is there the pod waits in ContainerCreating, and because of Recreate no old
# pod is left serving. While luna is down, so is FigCraft.
#
# The Zot image is the rollback: remove the lines marked `nixkube` below and
# set `inherit image;`. Zot, not Harbor (Harbor is being retired): built from
# the same package by `nix build .#figcraft-server-image`
# (services/figcraft) and pushed to zot.noosphere.uk/homelab/figcraft-server.
# The repository is anonymous-read like homelab/borg-nas (the image holds only
# the public upstream binary, and Zot is LAN-only), so no imagePullSecret.
# RKE2 nodes pull it directly: zot.noosphere.uk resolves on the LAN to the
# Traefik VIP and its certificate is the usual Let's Encrypt one, so containerd
# verifies it with the node's system roots and no registries.yaml entry is
# needed (the only mirror configs there are for docker.io and ghcr.io).
#
# The server stores every file and its share links under one directory (/data)
# with a plain-text server.key, and a LOCK file means one replica; hence one
# pod, Recreate, and a Longhorn RWO volume with the default daily snapshot and
# NAS backup. See docs/manual.md "FigCraft".
{ self, ... }: {
  nixidy.envs.prod.apps.figcraft =
    { config, lib, ... }:
    let
      namespace = "figcraft";
      domain = config.noosphere.domain;
      host = "figcraft.${domain}";
      port = 47900;
      nixkube = import ../../../_modules/nixkube.nix;
      package = self.packages.x86_64-linux.figcraft-server;
      labels = {
        app = "figcraft";
      };
      # The rollback image, not deployed while the pod runs from nixkube.
      # Replace only after pushing the image to Zot. Use the registry manifest
      # digest (`skopeo inspect --raw docker://zot.${domain}/homelab/figcraft-server:0.20.0 | sha256sum`).
      digest = "sha256:d8deb062d1cc6e4ce5ab92aff59eae746f8578f36e6f3276cada03c40086f457";
      image = "zot.${domain}/homelab/figcraft-server@${digest}";

      # The uid the image also uses (buildLayeredImage User), and the owner of
      # the data; fsGroup makes the PVC writable by it.
      uid = 65532;

      # The upstream server.toml at v0.20.0 (key names checked against the
      # tarball's server.md "Configuration" table). trusted_proxy is the
      # cluster pod CIDR: only Traefik may set X-Forwarded-For, and the client
      # address behind it is used for the per-address limits.
      # data is a subdirectory, not the volume root: the server chmods its data
      # dir to 0700 at start, and the Longhorn mount point is owned by root
      # (fsGroup only sets its group), so on /data itself that fails with EPERM
      # ("can't restrict the data directory"). It creates /data/figcraft itself.
      serverToml = ''
        listen = "0.0.0.0:${toString port}"
        data = "/data/figcraft"
        public_url = "wss://${host}/"
        trusted_proxy = "10.42.0.0/16"
        open_publish = false
      '';
    in
    assert lib.assertMsg (builtins.match "sha256:[0-9a-f]{64}" digest != null)
      "FigCraft: push .#figcraft-server-image to zot.${domain}/homelab/figcraft-server:0.20.0 and pin its manifest digest in modules/taghmata/nixidy/apps/cogitator/figcraft/default.nix.";
    {
      applications.figcraft = {
        inherit namespace;
        createNamespace = true;

        resources.persistentVolumeClaims.figcraft-data = {
          metadata = {
            inherit namespace;
            annotations = {
              "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
            };
          };
          spec = {
            accessModes = [ "ReadWriteOnce" ];
            storageClassName = "longhorn";
            resources.requests.storage = "5Gi";
          };
        };

        resources.configMaps.figcraft-config = {
          metadata = { inherit namespace; };
          data."server.toml" = serverToml;
        };

        resources.deployments.figcraft = {
          metadata = { inherit namespace labels; };
          spec = {
            replicas = 1;
            # The PVC is ReadWriteOnce: a rolling update deadlocks (the new pod
            # waits for the volume the old pod holds). The LOCK file also
            # forbids two replicas anyway.
            strategy.type = "Recreate";
            selector.matchLabels = labels;
            template = {
              metadata.labels = labels;
              spec = {
                automountServiceAccountToken = false;
                nodeSelector."kubernetes.io/hostname" = nixkube.node; # nixkube
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = uid;
                  runAsGroup = uid;
                  fsGroup = uid;
                  seccompProfile.type = "RuntimeDefault";
                };
                volumes = [
                  {
                    name = "config";
                    configMap.name = "figcraft-config";
                  }
                  {
                    name = "data";
                    persistentVolumeClaim.claimName = "figcraft-data";
                  }
                  (nixkube.volume package) # nixkube
                ];
                containers = [
                  {
                    name = "figcraft";
                    # nixkube: scratch and the image's entrypoint and arguments,
                    # spelled out. The image sets nothing else the server needs:
                    # no environment, passwd entry, CA roots or /tmp.
                    image = nixkube.scratchImage;
                    command = [ "${nixkube.storePath package}/bin/figcraft-server" ];
                    args = [
                      "--config"
                      "/etc/figcraft/server.toml"
                    ];
                    ports = [
                      {
                        name = "http";
                        containerPort = port;
                        protocol = "TCP";
                      }
                    ];
                    securityContext = {
                      allowPrivilegeEscalation = false;
                      readOnlyRootFilesystem = true;
                      capabilities.drop = [ "ALL" ];
                    };
                    volumeMounts = [
                      {
                        name = "config";
                        mountPath = "/etc/figcraft";
                        readOnly = true;
                      }
                      {
                        name = "data";
                        mountPath = "/data";
                      }
                      nixkube.mount # nixkube
                    ];
                    # /healthz on the listen port answers 200 for uptime checks.
                    readinessProbe = {
                      httpGet = {
                        path = "/healthz";
                        port = "http";
                      };
                      periodSeconds = 10;
                      timeoutSeconds = 3;
                    };
                    livenessProbe = {
                      httpGet = {
                        path = "/healthz";
                        port = "http";
                      };
                      periodSeconds = 20;
                      timeoutSeconds = 3;
                    };
                    resources = {
                      requests = {
                        cpu = "20m";
                        memory = "32Mi";
                      };
                      limits.memory = "1Gi";
                    };
                  }
                ];
              };
            };
          };
        };

        resources.services.figcraft = {
          metadata = { inherit namespace labels; };
          spec = {
            type = "ClusterIP";
            selector = labels;
            ports = [
              {
                name = "http";
                protocol = "TCP";
                port = port;
                targetPort = "http";
              }
            ];
          };
        };

        # Traefik upgrades the WebSocket on / (the server speaks plain ws:// on
        # 47900; TLS terminates at the entrypoint). The desktop app connects to
        # wss://figcraft.noosphere.uk/.
        ingresses.figcraft-ip-root = {
          inherit namespace host port;
          service = "figcraft";
          tlsSecret = "figcraft-tls";
          auth.public = "no accounts by design: a share link or join code is the access (see the top of this file)";
          glance = {
            name = "FigCraft";
            # dashboard-icons (di:) has no FigCraft; selfh.st does.
            icon = "https://cdn.jsdelivr.net/gh/selfhst/icons/svg/figma.svg";
            description = "Design and collaborate on files";
            category = "productivity";
          };
        };
      };
    };
}
