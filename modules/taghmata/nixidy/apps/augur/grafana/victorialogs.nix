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
#   - dashboard: "Cluster changes", the apiserver's audit log (HOM-79,
#     modules/taghmata/rke2/audit-log.nix): who changed what, who opened a
#     shell in a pod, who read a Secret.
#
# All need the plugin, which the init container in default.nix installs.
{ ... }: {
  nixidy.envs.prod.apps.grafana-victorialogs =
    { ... }:
    let
      namespace = "observability";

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

      # The audit log shares the apiserver's stdout; only its lines have auditID.
      audit = ''{kubernetes.container_name="kube-apiserver"} auditID:* user.username:in($user)'';
      # People: Pocket ID logins, and a node's own admin kubeconfig.
      people = ''user.username:~"^(oidc:|system:admin$)"'';
      changes = "verb:in(create,update,patch,delete,deletecollection)";
      shells = "objectRef.subresource:in(exec,attach,portforward,proxy)";
      auditLine = ''format "<user.username> <verb> <objectRef.resource>/<objectRef.subresource> <objectRef.namespace>/<objectRef.name> -> <responseStatus.code>" as _msg'';
      auditPanel = id: y: title: description: expr: {
        inherit
          id
          title
          description
          datasource
          ;
        type = "logs";
        gridPos = {
          h = 11;
          w = 24;
          x = 0;
          inherit y;
        };
        targets = [ (target "A" "instant" "${expr} | ${auditLine}" { maxLines = 300; }) ];
        options = {
          showTime = true;
          wrapLogMessage = true;
          enableLogDetails = true;
          sortOrder = "Descending";
          dedupStrategy = "none";
        };
      };

      auditDashboard = {
        uid = "cluster-changes";
        title = "Cluster changes";
        description = "The Kubernetes audit log: who changed what (HOM-79).";
        tags = [
          "logs"
          "audit"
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
            name = "user";
            label = "User";
            type = "query";
            inherit datasource;
            query = {
              refId = "VictoriaLogsVariableQueryEditor-VariableQuery";
              type = "fieldValue";
              field = "user.username";
              query = ''{kubernetes.container_name="kube-apiserver"} auditID:*'';
            };
            definition = "user.username";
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
              w = 24;
              x = 0;
              y = 0;
            }
            "Changes by user"
            "Creates, updates and deletes per interval, by user or service account."
            "${audit} ${changes} | stats by (user.username) count() changes"
            "{{user.username}}"
          )
          (auditPanel 2 9 "Changes by people"
            "The newest 300 changes made with a Pocket ID login or a node's admin kubeconfig."
            "${audit} ${changes} ${people}"
          )
          (auditPanel 3 20 "Shells and tunnels into pods"
            "exec, attach, port-forward and proxy, by anyone. Open a line for the full request."
            "${audit} ${shells}"
          )
          (auditPanel 4 31 "Secrets read"
            "Who read a Secret or listed them, without kubelets and the control plane. The log has names, never contents."
            "${audit} objectRef.resource:=secrets verb:in(get,list)"
          )
          (auditPanel 5 42 "All deletions" "Everything deleted, by anyone."
            "${audit} verb:in(delete,deletecollection)"
          )
        ];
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
    {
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
        cluster-changes-dashboard = {
          metadata = {
            inherit namespace;
            labels.grafana_dashboard = "1";
          };
          data."cluster-changes.json" = builtins.toJSON auditDashboard;
        };
      };
    };
}
