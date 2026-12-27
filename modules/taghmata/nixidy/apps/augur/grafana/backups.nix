# Borg backup dashboard (HOM-304). VictoriaMetrics owns the scrapes and the
# vm-backups alerts; this is only the view. Per machine: the job's last success,
# exit status, duration and missing paths (modules/rites/_borgbackup-client.nix),
# the repository's size / dedup ratio / growth / archive count collected on the
# client after each good backup, and the Koofr sync's age.
#
# Written here rather than vendored, like smart.nix; the Grafana dashboard
# sidecar picks the ConfigMap up by its label. The clients are scraped under two
# label schemes (clan hosts job="<host>-node" with a `host` label, RKE2 nodes
# job="node-exporter" with a `node` label, _scrapes.nix), so every selector unions
# the two and the legend shows whichever of host/node is present. `$host` is a
# custom variable built from cartographa.backup.clients, so a new client needs a
# re-render to appear in it.
{ ... }: {
  nixidy.envs.prod.apps.grafana-backups =
    { cartographa, lib, ... }:
    let
      clientNames = builtins.attrNames cartographa.backup.clients;
      ds = {
        type = "prometheus";
        uid = "prometheus";
      };

      hostSel = ''borg_job="nas",host=~"$host"'';
      nodeSel = ''borg_job="nas",node=~"$host"'';
      # Union of the clan (`host`) and RKE2 (`node`) label schemes; disjoint, so
      # `or` just concatenates them.
      sel = metric: "(${metric}{${hostSel}} or ${metric}{${nodeSel}})";
      derivSel = metric: "(deriv(${metric}{${hostSel}}[2d]) or deriv(${metric}{${nodeSel}}[2d]))";
      legend = "{{host}}{{node}}";

      target =
        refId: expr: extra:
        {
          inherit refId expr;
          datasource = ds;
          legendFormat = legend;
        }
        // extra;
      instant = {
        instant = true;
        range = false;
      };

      thresholds = steps: {
        mode = "absolute";
        steps = map (s: {
          color = builtins.elemAt s 0;
          value = builtins.elemAt s 1;
        }) steps;
      };
      zeroGood = thresholds [
        [
          "green"
          null
        ]
        [
          "red"
          1
        ]
      ];
      # BorgBackupStale / KoofrSyncStale page at 30 h.
      stale = thresholds [
        [
          "green"
          null
        ]
        [
          "red"
          108000
        ]
      ];
      exitMappings = [
        {
          type = "value";
          options."0" = {
            text = "OK";
            color = "green";
            index = 0;
          };
        }
      ];

      grid = x: y: w: h: {
        inherit
          x
          y
          w
          h
          ;
      };
      reduce = {
        calcs = [ "lastNotNull" ];
        fields = "";
        values = false;
      };
      row = y: title: {
        type = "row";
        inherit title;
        collapsed = false;
        gridPos = grid 0 y 24 1;
        panels = [ ];
      };
      stat =
        {
          title,
          description,
          gridPos,
          targets,
          defaults,
        }:
        {
          type = "stat";
          inherit
            title
            description
            gridPos
            targets
            ;
          datasource = ds;
          fieldConfig = {
            defaults = {
              color.mode = "thresholds";
            }
            // defaults;
            overrides = [ ];
          };
          options = {
            reduceOptions = reduce;
            colorMode = "background";
            graphMode = "none";
            textMode = "value_and_name";
            justifyMode = "auto";
            orientation = "auto";
            wideLayout = true;
          };
        };
      timeseries =
        {
          title,
          description,
          gridPos,
          targets,
          unit,
          stepped ? false,
        }:
        {
          type = "timeseries";
          inherit
            title
            description
            gridPos
            targets
            ;
          datasource = ds;
          fieldConfig = {
            defaults = {
              inherit unit;
              color.mode = "palette-classic";
              custom = {
                drawStyle = "line";
                lineInterpolation = if stepped then "stepAfter" else "linear";
                lineWidth = 1;
                fillOpacity = 0;
                showPoints = "never";
                spanNulls = false;
              };
            };
            overrides = [ ];
          };
          options = {
            legend = {
              displayMode = "table";
              placement = "right";
              calcs = [ "lastNotNull" ];
            };
            tooltip = {
              mode = "multi";
              sort = "desc";
            };
          };
        };

      nowY = 1;
      nowH = 6;
      now = [
        (row 0 "Now")
        (stat {
          title = "Last success";
          description = "Time since the machine's last successful borg backup. BorgBackupStale pages at 30 hours.";
          gridPos = grid 0 nowY 4 nowH;
          targets = [ (target "A" "time() - ${sel "borgbackup_last_success_timestamp_seconds"}" instant) ];
          defaults = {
            unit = "s";
            thresholds = stale;
          };
        })
        (stat {
          title = "Last exit status";
          description = "Exit status of the last borg job run (0 = success, warnings ignored). BorgBackupFailed pages on a non-zero exit or a failed unit.";
          gridPos = grid 4 nowY 4 nowH;
          targets = [ (target "A" (sel "borgbackup_last_exit_status") instant) ];
          defaults = {
            mappings = exitMappings;
            thresholds = zeroGood;
          };
        })
        (stat {
          title = "Last duration";
          description = "How long the last borg run took (pre-backup commands excluded).";
          gridPos = grid 8 nowY 4 nowH;
          targets = [ (target "A" (sel "borgbackup_last_duration_seconds") instant) ];
          defaults = {
            unit = "s";
            thresholds = thresholds [
              [
                "green"
                null
              ]
            ];
          };
        })
        (stat {
          title = "Missing paths";
          description = "clan.core.state folders that did not exist at the last run. BorgBackupPathMissing pages on any.";
          gridPos = grid 12 nowY 4 nowH;
          targets = [ (target "A" (sel "borgbackup_missing_paths") instant) ];
          defaults = {
            thresholds = zeroGood;
          };
        })
        (stat {
          title = "Repository size";
          description = "Deduplicated compressed size of the archives borg lists for the machine's repository. It falls when prune removes archives; the repository on the NAS does not shrink until it is compacted.";
          gridPos = grid 16 nowY 4 nowH;
          targets = [ (target "A" (sel "borgbackup_repo_deduplicated_size_bytes") instant) ];
          defaults = {
            unit = "decbytes";
            thresholds = thresholds [
              [
                "green"
                null
              ]
            ];
          };
        })
        (stat {
          title = "Koofr sync";
          description = "Time since the nightly NAS-to-Koofr copy last succeeded. KoofrSyncStale pages at 30 hours.";
          gridPos = grid 20 nowY 4 nowH;
          targets = [
            (target "A" "time() - koofr_sync_last_success_timestamp_seconds" (
              instant // { legendFormat = "koofr"; }
            ))
          ];
          defaults = {
            unit = "s";
            thresholds = stale;
          };
        })
      ];

      histY = nowY + nowH;
      histH = 8;
      history = [
        (row histY "History")
        (timeseries {
          title = "Repository size";
          description = "Original (source bytes), compressed and deduplicated size of the archives borg lists in each repository. The gap between original and deduplicated is what deduplication saves. The deduplicated size falls when prune removes archives.";
          gridPos = grid 0 (histY + 1) 12 histH;
          unit = "decbytes";
          targets = [
            (target "A" (sel "borgbackup_repo_original_size_bytes") {
              legendFormat = "{{host}}{{node}} original";
            })
            (target "B" (sel "borgbackup_repo_compressed_size_bytes") {
              legendFormat = "{{host}}{{node}} compressed";
            })
            (target "C" (sel "borgbackup_repo_deduplicated_size_bytes") {
              legendFormat = "{{host}}{{node}} deduplicated";
            })
          ];
        })
        (timeseries {
          title = "Dedup ratio";
          description = "Deduplicated size / original size of the listed archives: the fraction of the source data they occupy after deduplication. Lower is better; a sudden rise means something stopped deduplicating.";
          gridPos = grid 12 (histY + 1) 12 histH;
          unit = "percentunit";
          targets = [
            (target "A"
              "${sel "borgbackup_repo_deduplicated_size_bytes"} / ${sel "borgbackup_repo_original_size_bytes"}"
              { }
            )
          ];
        })
        (timeseries {
          title = "Growth per day";
          description = "Rate of change of the deduplicated size of the listed archives over two days, scaled to bytes per day. BorgRepoGrowingFast pages above 5 GiB in two days.";
          gridPos = grid 0 (histY + 1 + histH) 12 histH;
          unit = "decbytes";
          targets = [
            (target "A" "${derivSel "borgbackup_repo_deduplicated_size_bytes"} * 86400" { })
          ];
        })
        (timeseries {
          title = "Archive count";
          description = "Archives in each repository (borg list). Retention keeps it roughly steady; BorgRepoArchiveCountFalling pages on a drop of more than 5 in two days.";
          gridPos = grid 12 (histY + 1 + histH) 12 histH;
          unit = "none";
          stepped = true;
          targets = [ (target "A" (sel "borgbackup_repo_archives") { }) ];
        })
      ];

      hostVariable = {
        type = "custom";
        name = "host";
        label = "host";
        includeAll = true;
        allValue = ".*";
        multi = true;
        current = {
          selected = true;
          text = [ "All" ];
          value = [ "$__all" ];
        };
        options = [
          {
            selected = true;
            text = "All";
            value = "$__all";
          }
        ]
        ++ map (h: {
          selected = false;
          text = h;
          value = h;
        }) clientNames;
        query = lib.concatStringsSep "," clientNames;
        queryValue = "";
        skipUrlSync = false;
      };

      dashboard = {
        uid = "borg-backups";
        title = "Borg backups";
        description = "Per-machine borg backup health and per-repository size/history (HOM-24, HOM-304). docs/manual.md \"Backups\".";
        tags = [
          "borg"
          "backups"
        ];
        editable = false;
        graphTooltip = 1;
        schemaVersion = 41;
        version = 1;
        refresh = "1m";
        time = {
          from = "now-7d";
          to = "now";
        };
        timezone = "browser";
        links = [ ];
        annotations.list = [
          {
            builtIn = 1;
            datasource = {
              type = "grafana";
              uid = "-- Grafana --";
            };
            enable = true;
            hide = true;
            iconColor = "rgba(0, 211, 255, 1)";
            name = "Annotations & Alerts";
            type = "dashboard";
          }
        ];
        templating.list = [ hostVariable ];
        panels = lib.imap1 (id: p: p // { inherit id; }) (now ++ history);
      };
    in
    {
      applications.grafana.resources.configMaps.backups-grafana-dashboard = {
        metadata = {
          namespace = "observability";
          labels.grafana_dashboard = "1";
        };
        data."backups.json" = builtins.toJSON dashboard;
      };
    };
}
