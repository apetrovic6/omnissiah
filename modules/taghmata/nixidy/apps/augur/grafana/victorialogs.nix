# Grafana's view of VictoriaLogs (HOM-71 step 4).
#
#   - datasource: a ConfigMap labelled `grafana_datasource` (the datasource
#     sidecar), uid `victorialogs`, pointing at VLSingle in-cluster. The
#     vlsingle-victoria-logs NetworkPolicy admits Grafana
#     (apps/augur/victoria-metrics).
#   - dashboard: "Logs overview", a small starter in a ConfigMap labelled
#     `grafana_dashboard`: log volume per journald host and per pod namespace,
#     journal errors (PRIORITY 0-3) per host and the latest of those errors.
#     Journald streams are keyed by _HOSTNAME and _SYSTEMD_UNIT (Fluent Bit,
#     modules/rites/log-shipping.nix); pod logs by kubernetes.pod_namespace,
#     _name and container_name (the VLAgent).
#
# Both need the plugin, which the init container in default.nix installs, so
# neither is rendered until its image digest is pinned (_victorialogs-plugin.nix).
{ ... }: {
  nixidy.envs.prod.apps.grafana-victorialogs =
    { lib, ... }:
    let
      namespace = "observability";
      plugin = import ./_victorialogs-plugin.nix;

      datasource = {
        type = "victoriametrics-logs-datasource";
        uid = "victorialogs";
      };

      datasources = {
        apiVersion = 1;
        datasources = [
          {
            name = "VictoriaLogs";
            inherit (datasource) type uid;
            access = "proxy";
            url = "http://vlsingle-victoria-logs.${namespace}.svc.cluster.local:9428";
            isDefault = false;
            editable = false;
          }
        ];
      };

      # Journald streams only: pod logs carry no _HOSTNAME. `$host` is a
      # multi-value fieldValue variable; the plugin turns `in($host)` into the
      # quoted list, and All (`*`) into `in(*)`.
      journal = ''{_HOSTNAME!=""} _HOSTNAME:in($host)'';
      journalErrors = "${journal} PRIORITY:<=3";

      target =
        refId: queryType: expr: extra:
        {
          inherit
            refId
            queryType
            expr
            datasource
            ;
          editorMode = "code";
        }
        // extra;

      volumePanel = id: gridPos: title: description: expr: legendFormat: {
        inherit
          id
          gridPos
          title
          description
          datasource
          ;
        type = "timeseries";
        targets = [ (target "A" "statsRange" expr { inherit legendFormat; }) ];
        fieldConfig = {
          defaults = {
            unit = "short";
            custom = {
              drawStyle = "bars";
              fillOpacity = 80;
              lineWidth = 0;
              stacking.mode = "normal";
            };
          };
          overrides = [ ];
        };
        options = {
          legend = {
            displayMode = "table";
            placement = "right";
            calcs = [ "sum" ];
            sortBy = "Total";
            sortDesc = true;
          };
          tooltip = {
            mode = "multi";
            sort = "desc";
          };
        };
      };

      dashboard = {
        uid = "victorialogs-overview";
        title = "Logs overview";
        description = "VictoriaLogs: journald from every clan host, pod logs from the cluster (HOM-71).";
        tags = [
          "logs"
          "victorialogs"
        ];
        editable = false;
        schemaVersion = 39;
        timezone = "browser";
        time = {
          from = "now-6h";
          to = "now";
        };
        refresh = "5m";
        templating.list = [
          {
            name = "host";
            label = "Host";
            type = "query";
            inherit datasource;
            query = {
              refId = "VictoriaLogsVariableQueryEditor-VariableQuery";
              type = "fieldValue";
              field = "_HOSTNAME";
              query = "_HOSTNAME:*";
            };
            definition = "_HOSTNAME";
            refresh = 2;
            sort = 1;
            multi = true;
            includeAll = true;
            allValue = "*";
            current = {
              text = [ "All" ];
              value = [ "$__all" ];
            };
          }
        ];
        panels = [
          (volumePanel 1
            {
              h = 9;
              w = 12;
              x = 0;
              y = 0;
            }
            "Journal lines by host"
            "Journald lines per interval, by _HOSTNAME."
            "${journal} | stats by (_HOSTNAME) count() lines"
            "{{_HOSTNAME}}"
          )
          (volumePanel 2
            {
              h = 9;
              w = 12;
              x = 12;
              y = 0;
            }
            "Pod log lines by namespace"
            "Container log lines per interval, by kubernetes.pod_namespace (not filtered by host)."
            ''{kubernetes.pod_namespace!=""} | stats by (kubernetes.pod_namespace) count() lines''
            "{{kubernetes.pod_namespace}}"
          )
          (volumePanel 3
            {
              h = 9;
              w = 24;
              x = 0;
              y = 9;
            }
            "Journal errors by host"
            "Journald entries with PRIORITY 0-3 (emerg, alert, crit, err) per interval."
            "${journalErrors} | stats by (_HOSTNAME) count() errors"
            "{{_HOSTNAME}}"
          )
          {
            id = 4;
            type = "logs";
            title = "Latest journal errors";
            description = "The newest 200 journald entries with PRIORITY 0-3.";
            inherit datasource;
            gridPos = {
              h = 14;
              w = 24;
              x = 0;
              y = 18;
            };
            targets = [ (target "A" "instant" journalErrors { maxLines = 200; }) ];
            options = {
              showTime = true;
              wrapLogMessage = true;
              enableLogDetails = true;
              sortOrder = "Descending";
              dedupStrategy = "none";
            };
          }
        ];
      };
    in
    lib.optionalAttrs (plugin.digest != null) {
      applications.grafana.resources.configMaps = {
        grafana-datasource-victorialogs = {
          metadata = {
            inherit namespace;
            labels.grafana_datasource = "1";
          };
          data."victorialogs.yaml" = builtins.toJSON datasources;
        };
        victorialogs-dashboard = {
          metadata = {
            inherit namespace;
            labels.grafana_dashboard = "1";
          };
          data."victorialogs-overview.json" = builtins.toJSON dashboard;
        };
      };
    };
}
