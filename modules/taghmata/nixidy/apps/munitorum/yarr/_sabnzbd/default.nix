{
  yarr,
  config,
  cartographa,
  ...
}:
let
  inherit (yarr) namespace;
  domain = config.noosphere.domain;
  labels = {
    app = "sabnzbd";
  };

  # The pod network: RKE2's default cluster-cidr (rke2/server.nix sets none),
  # the range Kanidm and figcraft also trust for X-Forwarded-For. SABnzbd
  # listens on ::, so Traefik arrives as ::ffff:10.42.x.x; it adds that
  # IPv4-mapped form of each entry itself.
  podCidr = "10.42.0.0/16";

  # Patches the keys it owns in sabnzbd.ini before SABnzbd starts. Each one
  # replaces its line when present and inserts it under [misc] otherwise, so a
  # second run changes nothing and the rest of the file is untouched.
  # SABNZBD_INI is for checks.sabnzbd-init-config, which runs the rendered
  # script against fixtures; the pod leaves it unset.
  # docs/manual.md "SABnzbd behind Traefik (HOM-261)".
  initScript = ''
    #!/bin/sh
    INI="''${SABNZBD_INI:-/config/sabnzbd.ini}"
    if [ ! -f "$INI" ]; then
      echo "sabnzbd.ini not found, skipping patch"
      exit 0
    fi
    if grep -q '^host_whitelist' "$INI"; then
      sed -i "s|^host_whitelist.*|host_whitelist = sab.${domain}|" "$INI"
    else
      sed -i '/^\[misc\]/a host_whitelist = sab.${domain}' "$INI"
    fi
    echo "host_whitelist patched"
    # The generated API key (arr-api-keys Secret), written in place of the
    # one SABnzbd minted in its UI.
    if [ -n "$SABNZBD_API_KEY" ]; then
      if grep -q '^api_key' "$INI"; then
        sed -i "s|^api_key.*|api_key = $SABNZBD_API_KEY|" "$INI"
      else
        sed -i '/^\[misc\]/a api_key = '"$SABNZBD_API_KEY" "$INI"
      fi
      echo "api_key patched"
    fi
    # Believe X-Forwarded-For from Traefik, wherever its pods land. With it
    # off, SABnzbd refuses every request that carries the header (HOM-261).
    if grep -q '^verify_xff_header' "$INI"; then
      sed -i "s|^verify_xff_header.*|verify_xff_header = 1|" "$INI"
    else
      sed -i '/^\[misc\]/a verify_xff_header = 1' "$INI"
    fi
    echo "verify_xff_header patched"
    if grep -q '^xff_trusted_hosts' "$INI"; then
      sed -i "s|^xff_trusted_hosts.*|xff_trusted_hosts = ${podCidr}|" "$INI"
    else
      sed -i '/^\[misc\]/a xff_trusted_hosts = ${podCidr}' "$INI"
    fi
    echo "xff_trusted_hosts patched"
  '';
in
{
  applications.sabnzbd = {
    resources.persistentVolumeClaims.sabnzbd-config = {
      metadata = {
        inherit namespace;
        annotations = {
          "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
          "argocd.argoproj.io/sync-wave" = "0";
        };
      };

      spec = {
        accessModes = [ "ReadWriteOnce" ];
        storageClassName = "longhorn";
        resources.requests.storage = "2Gi";
      };
    };

    resources.configMaps.sabnzbd-init = {
      metadata = { inherit namespace; };
      data."init-config.sh" = initScript;
    };

    resources.deployments.sabnzbd = {
      metadata = {
        inherit namespace labels;
      };

      spec = {
        # Do not let the old SABnzbd save its INI after the init container patches it.
        strategy.type = "Recreate";
        selector.matchLabels = labels;
      };

      spec.template = {
        metadata = {
          inherit labels;
          annotations = {
            "checksum/arr-api-keys" = yarr.apiKeysChecksum;
            # The init container runs only at pod start: roll the pod when the
            # script changes, or its patches wait for the next restart.
            "checksum/sabnzbd-init" = builtins.hashString "sha256" initScript;
          };
        };
        spec.priorityClassName = "best-effort-apps";
        # The app never talks to the Kubernetes API (HOM-348).
        spec.automountServiceAccountToken = false;
        spec.initContainers = [
          {
            name = "init-config";
            image = "docker.io/library/busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5";
            command = [
              "sh"
              "/scripts/init-config.sh"
            ];
            env = [
              {
                name = "SABNZBD_API_KEY";
                valueFrom.secretKeyRef = {
                  name = "arr-api-keys";
                  key = "SABNZBD_API_KEY";
                };
              }
            ];
            volumeMounts = [
              {
                name = "config";
                mountPath = "/config";
              }
              {
                name = "init-scripts";
                mountPath = "/scripts";
              }
            ];
          }
        ];

        spec.volumes = [
          {
            name = "config";
            persistentVolumeClaim.claimName = "sabnzbd-config";
          }
          {
            name = "init-scripts";
            configMap = {
              name = "sabnzbd-init";
              defaultMode = 493; # 0755
            };
          }
          {
            name = "data";
            nfs = {
              server = cartographa.hosts.manjaca.ip;
              path = "/volume1/data/";
            };
          }
        ];

        spec.containers = [
          {
            name = "sabnzbd";
            image = "lscr.io/linuxserver/sabnzbd:5.2.0@sha256:361b58afad0cd626c467b70ee96380e8d06b7770146d5013271245fa3cc9590a";
            volumeMounts = [
              {
                name = "config";
                mountPath = "/config";
              }

              {
                name = "data";
                mountPath = "/data";
              }
            ];

            env = [
              {
                name = "PUID";
                value = "1031";
              }
              {
                name = "PGID";
                value = "65537";
              }
            ];

            ports = [ { containerPort = 8080; } ];
            readinessProbe.tcpSocket.port = 8080;

            # 7-day usage: memory p95 112 Mi but max 1.07 Gi (par2 repair/unpack
            # balloons during a download), CPU p90 0.0080 cores. Request keeps
            # it out of BestEffort; the 2Gi limit bounds the ballooning.
            resources = {
              requests = {
                cpu = "10m";
                memory = "144Mi";
              };
              limits.memory = "2Gi";
            };
          }
        ];
      };
    };

    resources.services.sabnzbd = {
      metadata = {
        inherit namespace;
      };

      spec = {
        type = "ClusterIP";
        selector = labels;
        ports = [
          {
            protocol = "TCP";
            port = 80;
            targetPort = 8080;
          }
        ];
      };
    };

    ingresses.sabnzbd-ip-root = {
      inherit namespace;
      host = "sab.${domain}";
      service = "sabnzbd";
      port = 80;
      tlsSecret = "sabnzbd-tls";
      auth.native = "SABnzbd's own login (Config > General > Security). Traefik forwards only node addresses, so every request counts as local to SABnzbd and its login is the only gate; docs/manual.md \"SABnzbd behind Traefik (HOM-261)\" says how to check one is set";
      protect = true;
      glance = {
        name = "sabnzbd";
        icon = "di:sabnzbd";
        description = "Binary newsreader";
        id = "sabnzbd";
        parent = "sabnzbd";
        category = "yarr";
      };
    };
  };
}
