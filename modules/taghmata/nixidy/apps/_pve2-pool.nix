# Scheduling for stateless apps that should run on Lucius, the opt-in worker on pve2
# (machines/lucius/configuration.nix: label and NoSchedule taint
# `taghmata.omnissiah.uk/node-pool=pve2`). The toleration admits the pool; the
# *preferred* affinity sends the pod there while Lucius is up, and lets it fall back
# to luna, sol or terra when it is not. Only for pods without Longhorn volumes:
# Longhorn does not run on Lucius.
let
  key = "taghmata.omnissiah.uk/node-pool";
  value = "pve2";
in
{
  tolerations = [
    {
      inherit key value;
      operator = "Equal";
      effect = "NoSchedule";
    }
  ];
  affinity.nodeAffinity.preferredDuringSchedulingIgnoredDuringExecution = [
    {
      weight = 100;
      preference.matchExpressions = [
        {
          inherit key;
          operator = "In";
          values = [ value ];
        }
      ];
    }
  ];
}
