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
      data."init-config.sh" = ''
        #!/bin/sh
        INI=/config/sabnzbd.ini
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
        # one SABnzbd minted in its UI. Idempotent: replaces the line when
        # present, inserts it under [misc] otherwise; the rest of the file is
        # untouched.
        if [ -n "$SABNZBD_API_KEY" ]; then
          if grep -q '^api_key' "$INI"; then
            sed -i "s|^api_key.*|api_key = $SABNZBD_API_KEY|" "$INI"
          else
            sed -i '/^\[misc\]/a api_key = '"$SABNZBD_API_KEY" "$INI"
          fi
          echo "api_key patched"
        fi
      '';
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
          annotations."checksum/arr-api-keys" = yarr.apiKeysChecksum;
        };
        spec.initContainers = [
          {
            name = "init-config";
            image = "busybox:latest";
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
            image = "lscr.io/linuxserver/sabnzbd:latest";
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
      auth.native = "SABnzbd's own access control decides; today it refuses every request through Traefik (X-Forwarded-For with verify_xff_header off)";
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
