# Throwaway probes for the nixkube spike (HOM-229), in namespace `nixkube-test`, on luna. None
# has a database, a Service or a token; each runs as uid 10001 with a read-only root. They exist
# to be watched, then removed by reverting this app (and deleting the namespace, which Argo
# orphans). docs/manual.md "nixkube (HOM-229)", the spike's measurements M3, M4, M9 and the
# security check:
#
#   missing    a store path that is a real derivation's output but was never built, so no cache
#              has it (M3). Expect ContainerCreating with a nixkube event, kubelet retrying, and
#              the other probes unaffected. M4: build it and push it to ncps by hand
#              (`nix build .#nixkube-probe-missing`, then the usual upload), and time how long
#              the pod takes to start on its own.
#   malformed  not a store path at all: the error nixkube reports for a typo.
#   userns     `hostUsers: false` on the scratch image (containerd 2.3.x refuses user-namespaced
#              containers from a zero-layer image; scratch 1.0.2 has one layer). Expect Running;
#              CSI serves a hardlink tree there.
#   closure    pilot's own closure plus busybox, to look at what a pod sees:
#              `kubectl -n nixkube-test exec deploy/closure -- ls /nix/store` lists only those
#              paths, and `... -- touch /nix/store/x` fails (read-only).
{ self, ... }:
{
  nixidy.envs.prod.apps.nixkube-probes =
    { pkgs, ... }:
    let
      namespace = "nixkube-test";
      uid = 10001;
      storePath = drv: builtins.unsafeDiscardStringContext (toString drv);
      busybox = storePath pkgs.busybox;
      sleep = [
        "${busybox}/bin/sleep"
        "infinity"
      ];
      scratch = "ghcr.io/nixidae/nixkube/scratch@sha256:f75e07b74e2e1948063c68eff2799d7cc88912c8d667f5bf0b79a732868577bf";

      probe =
        {
          name,
          path,
          extraSpec ? { },
        }:
        let
          labels."app.kubernetes.io/name" = name;
        in
        {
          metadata = {
            inherit namespace labels;
          };
          spec = {
            replicas = 1;
            strategy.type = "Recreate";
            selector.matchLabels = labels;
            template = {
              metadata.labels = labels;
              spec = {
                nodeSelector."kubernetes.io/hostname" = "luna";
                automountServiceAccountToken = false;
                enableServiceLinks = false;
                securityContext = {
                  runAsNonRoot = true;
                  runAsUser = uid;
                  runAsGroup = uid;
                  seccompProfile.type = "RuntimeDefault";
                };
                containers = [
                  {
                    name = "probe";
                    image = scratch;
                    command = sleep;
                    volumeMounts = [
                      {
                        name = "nix";
                        mountPath = "/nix";
                        subPath = "nix";
                        readOnly = true;
                      }
                    ];
                    securityContext = {
                      allowPrivilegeEscalation = false;
                      readOnlyRootFilesystem = true;
                      capabilities.drop = [ "ALL" ];
                    };
                    resources = {
                      requests = {
                        cpu = "1m";
                        memory = "4Mi";
                      };
                      limits.memory = "16Mi";
                    };
                  }
                ];
                volumes = [
                  {
                    name = "nix";
                    csi = {
                      driver = "nixkube";
                      readOnly = true;
                      volumeAttributes.x86_64-linux = path;
                    };
                  }
                ];
              }
              // extraSpec;
            };
          };
        };
    in
    {
      applications.nixkube-probes = {
        inherit namespace;
        createNamespace = true;

        resources.deployments = {
          missing = probe {
            name = "missing";
            # Never built anywhere: the path exists only as this derivation's output name.
            path = storePath self.packages.x86_64-linux.nixkube-probe-missing;
          };
          malformed = probe {
            name = "malformed";
            path = "/nix/store/not-a-store-path";
          };
          userns = probe {
            name = "userns";
            path = busybox;
            extraSpec.hostUsers = false;
          };
          closure = probe {
            name = "closure";
            # The volume's package is pilot's api; busybox comes in because the command names it.
            path = storePath self.inputs.pilot.packages.x86_64-linux.api;
          };
        };
      };
    };

  perSystem =
    { pkgs, ... }:
    {
      # M4: the `missing` probe's path, to build and push to ncps by hand when the probe has
      # shown what a missing closure does.
      packages.nixkube-probe-missing = pkgs.writeText "nixkube-spike-missing-2026-12-24" "HOM-229 M3\n";
    };
}
