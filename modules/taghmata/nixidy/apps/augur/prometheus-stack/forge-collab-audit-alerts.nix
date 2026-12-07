# Alerts for the forge write-access audit on cerberus (machines/cerberus/forge-collab-audit.nix, README
# "Forge write-access audit").
#
# forge-collab-audit.service runs daily and fails when an unexpected account can write to a repository, or
# when it cannot finish the audit; the failed state lasts until the next run. Same series and route as
# ./renovate-alerts.nix, from cerberus' node exporter (systemd collector) through the `cerberus-node` job.
# The second rule watches the timer itself, so an audit that stopped running does not look like a clean one.
{ ... }:
{
  nixidy.envs.prod.apps.prometheus-forge-collab-audit-alerts =
    { ... }:
    {
      applications.prometheus-grafana.resources.prometheusRules.forge-collab-audit = {
        metadata = {
          namespace = "observability";
          # spec.ruleSelector = matchLabels {release = kube-prometheus-stack}.
          labels = {
            release = "kube-prometheus-stack";
          };
        };
        spec.groups = [
          {
            name = "forge-collab-audit.units";
            rules = [
              {
                alert = "ForgeWriteAuditFailed";
                expr = ''node_systemd_unit_state{job="cerberus-node",name="forge-collab-audit.service",state="failed"} == 1'';
                "for" = "10m";
                # `notify: phone` routes a warning to ntfy (./default.nix).
                labels = {
                  severity = "warning";
                  notify = "phone";
                };
                annotations = {
                  summary = "The forge write-access audit failed on cerberus";
                  description = "forge-collab-audit.service is failed on {{ $labels.instance }}. `journalctl -u forge-collab-audit` on cerberus says which: `UNEXPECTED WRITER ...` lines name an account that can write to a repository it does not own (a collaborator at write or above, a team granting write, or a new site administrator); remove the grant, or add it to `allow` in machines/cerberus/forge-collab-audit.nix if it is intended. `audit failed: ...` means the audit could not finish: the token was revoked, expired or lacks a scope (HTTP 401/403), or the forge was down. `sudo systemctl start forge-collab-audit` re-checks.";
                };
              }
              {
                alert = "ForgeWriteAuditStale";
                expr = ''time() - node_systemd_timer_last_trigger_seconds{job="cerberus-node",name="forge-collab-audit.timer"} > 50 * 3600'';
                "for" = "1h";
                labels = {
                  severity = "warning";
                  notify = "phone";
                };
                annotations = {
                  summary = "The forge write-access audit has not run for two days";
                  description = "forge-collab-audit.timer on {{ $labels.instance }} last fired {{ $value | humanizeDuration }} ago; it should fire daily. `systemctl list-timers forge-collab-audit` on cerberus.";
                };
              }
            ];
          }
        ];
      };
    };
}
