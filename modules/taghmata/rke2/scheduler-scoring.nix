# kube-scheduler scoring: make request headroom dominate.
#
# Owner-approved 2026-12-13. See docs/manual.md "Scheduler scoring" and the
# report ~/.herdr/notes/sched-scoring.md.
#
# The finding: RKE2 runs kube-scheduler with NO --config (default profile).
# For SCORING, the scheduler counts every container without requests as
# 100m CPU / 200Mi (non-zero defaults). terra has 28 such containers, luna 20,
# sol 16, so in scheduler terms terra and luna are >100% requested while sol
# is not. NodeResourcesFit (LeastAllocated) then scores the over-full nodes
# ~0, and NodeResourcesBalancedAllocation caps its fractions at 1, so those
# same over-full nodes look "perfectly balanced" (score 100) while sol loses
# points; ImageLocality tips the result to whichever node already has the
# image. Bare probe pods (50m/320Mi, image on every node) landed 4/4 on luna
# and never on sol, and descheduler evictions from terra went back to terra.
#
# The fix: one KubeSchedulerConfiguration profile that
#   - raises NodeResourcesFit's score weight to 5 (cpu/memory weight 1 each,
#     LeastAllocated) so request headroom dominates, and
#   - disables NodeResourcesBalancedAllocation in score, whose capped
#     fractions reward the over-full nodes.
# Everything else stays at the scheduler defaults.
#
# Which rke2 flags survive --config (kube-scheduler options.ApplyTo, v1.35):
#   - --kubeconfig is a DEPRECATED flag and is IGNORED once --config is set,
#     so clientConnection.kubeconfig must be given in the file (below).
#   - leader-elect* flags still apply; rke2 only passes --leader-elect=false
#     when NoLeaderElect, so the file's leaderElection (enabled) is what runs.
#   - --authentication-kubeconfig / --authorization-kubeconfig and the
#     TLS/serving flags (--bind-address, --secure-port, --tls-cert-file,
#     --tls-private-key-file) are applied by SecureServing/Authentication/
#     Authorization.ApplyTo regardless of --config, so rke2's keep working.
#   - --profiling is DEPRECATED and IGNORED with --config; the file default
#     is true, so set enableProfiling=false to keep rke2's --profiling=false.
{ ... }: {
  flake.nixosModules.taghmata =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.services.imperium.taghmata.rke2.server;

      # Host path (environment.etc) and the path the scheduler reads inside its
      # static pod. They are the same: --kube-scheduler-extra-mount bind-mounts
      # the host file at this path in the container, and --kube-scheduler-arg
      # points --config at it. (rke2's podtemplate.ReadFiles also auto-mounts
      # any --flag=/abs/path file arg, so the file is present either way.)
      configPath = "/etc/rancher/rke2/scheduler-config.yaml";

      schedulerConfig = (pkgs.formats.yaml_1_2 { }).generate "rke2-scheduler-config.yaml" {
        apiVersion = "kubescheduler.config.k8s.io/v1";
        kind = "KubeSchedulerConfiguration";

        # With --config the scheduler takes clientConnection from the file, not
        # from rke2's --kubeconfig flag. This is rke2's scheduler kubeconfig
        # (DataDir/server/cred/scheduler.kubeconfig).
        clientConnection.kubeconfig = "/var/lib/rancher/rke2/server/cred/scheduler.kubeconfig";

        leaderElection.leaderElect = true;

        # rke2 passes --profiling=false, but that deprecated flag is ignored
        # once --config is set and the file default is true. Keep it off.
        enableProfiling = false;

        profiles = [
          {
            schedulerName = "default-scheduler";
            plugins.score = {
              # Override the MultiPoint default weight (1) for Score only;
              # NodeResourcesFit keeps its default Filter/other extension points.
              enabled = [
                {
                  name = "NodeResourcesFit";
                  weight = 5;
                }
              ];
              # Disabling in score is valid in the v1 API; the plugin is dropped
              # from Score even though it remains enabled via MultiPoint.
              disabled = [
                { name = "NodeResourcesBalancedAllocation"; }
              ];
            };
            pluginConfig = [
              {
                name = "NodeResourcesFit";
                args = {
                  apiVersion = "kubescheduler.config.k8s.io/v1";
                  kind = "NodeResourcesFitArgs";
                  scoringStrategy = {
                    type = "LeastAllocated";
                    resources = [
                      {
                        name = "cpu";
                        weight = 1;
                      }
                      {
                        name = "memory";
                        weight = 1;
                      }
                    ];
                  };
                };
              }
            ];
          }
        ];
      };
    in
    {
      config = lib.mkIf cfg.enable {
        environment.etc."rancher/rke2/scheduler-config.yaml" = {
          mode = "0644";
          source = schedulerConfig;
        };

        services.rke2.extraFlags = [
          "--kube-scheduler-arg=config=${configPath}"
          "--kube-scheduler-extra-mount=${configPath}:${configPath}:ro"
        ];

        # The flags reference a constant path, so a content-only change to the
        # config would not otherwise rewrite the unit. Restart rke2-server when
        # the file changes so it regenerates the scheduler static pod (new
        # FILE_HASH) and kubelet picks up the new config. Roll out one
        # fabricator at a time (docs/manual.md "Scheduler scoring").
        systemd.services.rke2-server.restartTriggers = [ schedulerConfig ];
      };
    };
}
