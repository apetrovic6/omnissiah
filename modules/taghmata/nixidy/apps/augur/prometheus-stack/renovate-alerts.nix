# Alert for Renovate on ryza (machines/ryza/renovate.nix, README "Renovate").
#
# renovate.service runs once a week. A failed run (the token mint, the fork
# sync, Renovate itself, the pull request mirror, or the token revoke) leaves
# the unit failed until the next run, so the failed state is the signal and
# this carries it to the phone. Same series and route as ./hermes-alerts.nix:
# ryza's node exporter (systemd collector) through the `ryza-node` ScrapeConfig.
{ ... }: {
  nixidy.envs.prod.apps.prometheus-renovate-alerts =
    { ... }:
    {
      applications.prometheus-grafana.resources.prometheusRules.renovate = {
        metadata = {
          namespace = "observability";
          # spec.ruleSelector = matchLabels {release = kube-prometheus-stack}.
          labels = {
            release = "kube-prometheus-stack";
          };
        };
        spec.groups = [
          {
            name = "renovate.units";
            rules = [
              {
                alert = "RenovateRunFailed";
                expr = ''node_systemd_unit_state{job="ryza-node",name="renovate.service",state="failed"} == 1'';
                "for" = "10m";
                # `notify: phone` routes a warning to ntfy (./default.nix).
                labels = {
                  severity = "warning";
                  notify = "phone";
                };
                annotations = {
                  summary = "The weekly Renovate run on ryza failed";
                  description = "renovate.service is failed on {{ $labels.instance }}. `journalctl -u renovate` on ryza says which step: `renovate-token` (mint or revoke: the password var and the account no longer match, or the forge is down), `renovate-mirror ... prepare` (the fork's master diverged from the template's: reset it by hand), Renovate itself (`renovate exited with status N`: 3 system, 4 platform, 5 config, 6 temporary, 7 lock file / external host / credentials, 8 unknown; the `result` of its `Repository finished` line names it, and `LOG_LEVEL=debug` shows the cause), or `renovate-mirror ... mirror` (an upstream pull request could not be opened or edited). A failed revoke can leave a `renovate-<time>` token on the account until the next run deletes it. `sudo systemctl start renovate` retries.";
                };
              }
            ];
          }
        ];
      };
    };
}
