# Preserved and rewritten upstream kube-prometheus-stack 94.6.0 VMRules.
#
# Generated deterministically by `_generate-rules.py` from the pinned 94.6.0
# rendered PrometheusRule CRs + `_rule-overrides.json` into `_upstream-rules.json`
# (verified by `_generate-rules.py --check`), so these native VMRules survive
# PR 7's retirement of prometheus-grafana without runtime file dependencies.
{
  lib,
  namespace,
  partOfLabels,
}:
let
  upstreamGroups = builtins.fromJSON (builtins.readFile ./_upstream-rules.json);
in
lib.mapAttrs (_name: groups: {
  metadata = {
    inherit namespace;
    labels = partOfLabels;
  };
  spec = { inherit groups; };
}) upstreamGroups
