# Seerr from the official chart (seerr-team/seerr, seerr-chart), HOM-49.
#
# The chart deploys a StatefulSet, but it is given the existing config claim
# (existingClaim), so it renders no PVC and no volumeClaimTemplates. seerr-pvc
# below is the claim seerr has always had and must stay byte-for-byte: it holds
# settings.json, and ArgoCD neither prunes nor deletes it.
#
# The chart is declared in ../default.nix until nixhelm has it.
{
  yarr,
  config,
  charts,
  lib,
  ...
}:
let
  domain = config.noosphere.domain;
  initScript = builtins.readFile ./patch-api-keys.js;
in
{
  applications.seerr = {
    resources.configMaps.seerr-init = {
      metadata = { inherit (yarr) namespace; };
      data."patch-api-keys.js" = initScript;
    };

    resources.persistentVolumeClaims.seerr-pvc = {
      metadata = {
        inherit (yarr) namespace;
        annotations = {
          "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
          "argocd.argoproj.io/sync-wave" = "0";
        };
      };
      spec = {
        accessModes = [ "ReadWriteMany" ];
        storageClassName = "longhorn";
        resources.requests.storage = "2Gi";
      };
    };

    helm.releases.seerr = {
      chart = charts.seerr-team.seerr;
      inherit (yarr) namespace;
      # helm template leaves metadata.namespace unset, and nixidy fills it with
      # the application's namespace, which defaults to its name (seerr). Setting
      # applications.seerr.namespace instead would also move the Application's
      # destination, so the objects get yarr here, like the resources below.
      transformer = map (
        object:
        lib.recursiveUpdate { metadata.namespace = yarr.namespace; } (
          if object.kind == "StatefulSet" then
            let
              pod = object.spec.template.spec;
              app = builtins.head pod.containers;
            in
            lib.recursiveUpdate object {
              spec.template.spec.initContainers = (pod.initContainers or [ ]) ++ [
                {
                  name = "patch-api-keys";
                  inherit (app) image imagePullPolicy;
                  command = [
                    "/usr/local/bin/node"
                    "/scripts/patch-api-keys.js"
                    "/app/config/settings.json"
                  ];
                  env = yarr.sonarrRadarrKeyEnv;
                  securityContext = app.securityContext // {
                    readOnlyRootFilesystem = true;
                  };
                  volumeMounts = (builtins.filter (mount: mount.name == "config") app.volumeMounts) ++ [
                    {
                      name = "init-scripts";
                      mountPath = "/scripts";
                      readOnly = true;
                    }
                  ];
                }
              ];
            }
          else
            object
        )
      );
      # Drops the chart's test-connection Pod (a helm test hook).
      extraOpts = [ "--skip-tests" ];

      values = {
        # Without these every object is named seerr-seerr-chart. The Service
        # has to stay `seerr`: the ingress below and Glance point at it.
        fullnameOverride = "seerr";
        nameOverride = "seerr";

        # docker.io goes through the Harbor mirror; ghcr.io, the chart default,
        # does not (stc/taghmata.nix).
        image = {
          registry = "docker.io";
          repository = "seerr/seerr";
          tag = "v3.5.2";
        };

        # The chart's 20 s would restart a slow first start (the Next.js boot
        # plus migrations) after about 65 s. Match the readiness delay instead.
        probes.livenessProbe.initialDelaySeconds = 60;

        # 7-day usage: memory p95 225 Mi / max 306 Mi, CPU p90 0.158 cores.
        # Request keeps it out of BestEffort; no CPU limit.
        resources.requests = {
          cpu = "160m";
          memory = "272Mi";
        };

        # seerr does not talk to the Kubernetes API.
        serviceAccount.automount = false;

        config.persistence.existingClaim = "seerr-pvc";

        podAnnotations = {
          "checksum/arr-api-keys" = yarr.apiKeysChecksum;
          "checksum/script" = builtins.hashString "sha256" initScript;
        };
        volumes = [
          {
            name = "init-scripts";
            configMap.name = "seerr-init";
          }
        ];

        extraEnv = [
          {
            name = "DB_TYPE";
            value = "postgres";
          }
          {
            name = "DB_HOST";
            value = "${yarr.dbClusterName}-rw";
          }
          {
            name = "DB_PORT";
            value = "5432";
          }
          {
            name = "DB_USER";
            valueFrom.secretKeyRef = {
              name = "pg-seerr-password";
              key = "username";
            };
          }
          {
            name = "DB_PASS";
            valueFrom.secretKeyRef = {
              name = "pg-seerr-password";
              key = "password";
            };
          }
          {
            name = "DB_NAME";
            value = "seerr";
          }
        ];
      };
    };

    ingresses.seerr-ip-root = {
      inherit (yarr) namespace;
      host = "seerr.${domain}";
      service = "seerr";
      port = 80;
      tlsSecret = "seerr-tls";
      protect = true;
      glance = {
        name = "Seerr";
        icon = "di:jellyseerr";
        description = "Media Management";
        id = "seerr";
        parent = "seerr";
        category = "yarr";
      };
    };

    sopsSecrets = [ "pg-seerr-sopssecret" ];
  };
}
