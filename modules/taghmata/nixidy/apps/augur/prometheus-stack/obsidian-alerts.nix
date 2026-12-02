# Alerts for the Obsidian agent vaults on stygies (modules/rites/obsidian-vaults,
# HOM-53).
#
# livesync-watchdog-<vault>.service runs every 15 minutes and fails when the
# vault's sync daemon has stalled (it never exits on replication errors, so
# nothing else notices). obsidian-history-<vault> fails when the folder can't be
# committed, obsidian-perms-<vault> when an agent's files can't be repaired. A
# failed oneshot stays failed until its next run, which is what this catches.
#
# The series comes from stygies' node exporter (systemd collector, every `base`
# machine, modules/rites/node-exporter.nix) through the `stygies-node`
# ScrapeConfig that ./nodes.nix generates. Nothing matches until a vault is
# enabled there.
{ ... }: {
  nixidy.envs.prod.apps.prometheus-obsidian-alerts =
    { ... }:
    let
      namespace = "observability";
    in
    {
      applications.prometheus-grafana.resources.prometheusRules.obsidian = {
        metadata = {
          inherit namespace;
          # spec.ruleSelector = matchLabels {release = kube-prometheus-stack}.
          labels = {
            release = "kube-prometheus-stack";
          };
        };
        spec.groups = [
          {
            name = "obsidian.vaults";
            rules = [
              {
                alert = "ObsidianVaultUnhealthy";
                expr = ''node_systemd_unit_state{job="stygies-node",name=~"(livesync-watchdog|obsidian-history|obsidian-perms)-.+[.]service",state="failed"} == 1'';
                # Each of these units runs every 5 or 15 minutes; a failed run can
                # pass through `activating` for an instant at a scrape.
                "for" = "10m";
                # `notify: phone` routes a warning to ntfy (./default.nix, as in
                # ./hermes-alerts.nix).
                labels = {
                  severity = "warning";
                  notify = "phone";
                };
                annotations = {
                  summary = "An Obsidian agent vault on stygies needs attention";
                  description = "{{ $labels.name }} has been failed on {{ $labels.instance }} for 10 minutes. `journalctl -u {{ $labels.name }}` on stygies says why; README \"Agent vaults on stygies\" has what to do for each message (sync the obsidian app, `livesync-refetch <vault>`, or a database that was emptied).";
                };
              }
            ];
          }
        ];
      };
    };
}
