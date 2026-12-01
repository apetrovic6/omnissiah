# Kubelet's memory budget on a taghmata node, server or agent.
#
# Not just accounting. With enforceNodeAllocatable = [pods] (rke2's default)
# kubelet sets kubepods.slice's memory.max to capacity - system-reserved -
# kube-reserved, and evicts pods once their working set comes within
# `evictionHardMemory` of that limit, whatever the node as a whole has free.
# Pods don't swap. So every value here is a real ceiling for all pods on
# the node: lowering it on a node whose pods already sit near the new line
# evicts them, or gets them OOM-killed inside the slice.
#
# Before raising kubeReservedMemory or evictionHardMemory on a node, read its
# pods' working set while its CI slot runs a job, several times:
#
#   kubectl --context default get --raw /api/v1/nodes/<n>/proxy/stats/summary \
#     | jq '.node.systemContainers[] | select(.name == "pods") | .memory.workingSetBytes'
#
# and keep it at least 1 GiB under capacity - system-reserved - kube-reserved
# - evictionHardMemory. A slot node's system-reserved is its CI slot's cap,
# set by taghmata/node.nix. Changing any of this restarts rke2-server: one
# node at a time.
{ ... }:
{
  flake.nixosModules.taghmata =
    {
      config,
      lib,
      ...
    }:
    let
      inherit (lib) mkIf mkOption types;
      cfg = config.services.imperium.taghmata.kubelet;
    in
    {
      options.services.imperium.taghmata.kubelet = {
        kubeReservedMemory = mkOption {
          type = types.nullOr types.str;
          # rke2-server.service (kubelet, containerd, supervisor) used
          # 0.5-1.1 GiB on luna, terra and sol (2026-12-01).
          default = "1Gi";
          example = "512Mi";
          description = ''
            Kubelet's kube-reserved memory, or null for none. Comes off
            kubepods.slice's memory.max; see the header of this file
            before raising it on a node.
          '';
        };

        evictionHardMemory = mkOption {
          type = types.str;
          default = "100Mi";
          description = ''
            Hard eviction threshold for memory.available, applied to the node
            and to the pods' cgroup limit. Start low: on a full node a larger
            threshold evicts at once. 300Mi is the target once the nodes have
            the headroom.
          '';
        };
      };

      # rke2 copies this file to agent/etc/kubelet.conf.d/10-cli-config.conf,
      # after its own 00-rke2-defaults.conf, so it wins.
      config.services.rke2.extraKubeletConfig = mkIf (config.services.rke2.enable or false) (
        {
          # Without memory.available kubelet never evicts on memory: the node
          # goes straight to page-cache thrash and the kernel OOM killer.
          # rke2's defaults set only the two fs keys; repeat them so they hold
          # whether kubelet merges this map with rke2's or replaces it.
          evictionHard = {
            "memory.available" = cfg.evictionHardMemory;
            "nodefs.available" = "5%";
            "imagefs.available" = "5%";
          };
        }
        // lib.optionalAttrs (cfg.kubeReservedMemory != null) {
          kubeReserved.memory = cfg.kubeReservedMemory;
        }
      );
    };
}
