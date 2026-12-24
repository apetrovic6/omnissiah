# SMART history dashboard (HOM-146), from the smartctl exporters of HOM-70
# (docs/manual.md "Disk health (SMART, HOM-70)"). VictoriaMetrics owns the
# scrape (job `smartctl`, label `host`) and the alerts (vm-disk-health); this
# is only the view: each disk's health, wear, errors, temperature and power-on
# time now and over time, filtered by host and device.
#
# Written here rather than vendored: there is no upstream dashboard to track.
# The Grafana dashboard sidecar picks the ConfigMap up by its label, as it does
# blocky's. Metric names are those of smartctl_exporter 0.15.0.
{ ... }: {
  nixidy.envs.prod.apps.grafana-smart =
    { lib, ... }:
    let
      ds = {
        type = "prometheus";
        uid = "prometheus";
      };

      hostSel = ''job="smartctl", host=~"$host"'';
      sel = ''${hostSel}, device=~"$device"'';

      # `disk`: the by-id name without its bus prefix and serial number
      # (nvme-WD_Red_SN700_2000GB_25421G801582 -> WD_Red_SN700_2000GB), which is
      # unique per host and short enough for a tile. A name that does not have
      # that shape is kept whole. The table shows the full device.
      short =
        expr:
        ''label_replace(label_replace(${expr}, "disk", "$1", "device", "(.+)"), "disk", "$1", "device", "[a-z]+-(.+)_[^_]+")'';
      legend = "{{host}} {{disk}}";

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
      # Green at 0, red from 1: a count that should never move.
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
      wear = thresholds [
        [
          "green"
          null
        ]
        [
          "yellow"
          60
        ]
        # SmartNvmeWearHigh pages at 80.
        [
          "red"
          80
        ]
      ];
      healthMappings = [
        {
          type = "value";
          options = {
            "0" = {
              text = "FAILED";
              color = "red";
              index = 0;
            };
            "1" = {
              text = "PASSED";
              color = "green";
              index = 1;
            };
          };
        }
      ];
      noneMapping = [
        {
          type = "value";
          options."0" = {
            text = "none";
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
          overrides ? [ ],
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
            inherit overrides;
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

      # ---- Now --------------------------------------------------------------
      nowY = 1;
      nowH = 7;
      now = [
        (row 0 "Now")
        (stat {
          title = "SMART health";
          description = "The drive's own overall SMART health check (smartctl_device_smart_status). FAILED fires SmartDeviceFailing.";
          gridPos = grid 0 nowY 5 nowH;
          targets = [ (target "A" (short "smartctl_device_smart_status{${sel}}") instant) ];
          defaults = {
            mappings = healthMappings;
            thresholds = thresholds [
              [
                "red"
                null
              ]
              [
                "green"
                1
              ]
            ];
          };
        })
        (stat {
          title = "Critical warning";
          description = "The NVMe critical warning bit field; any non-zero value fires SmartNvmeCriticalWarning. Bits: 1 available spare below threshold, 2 temperature over a threshold, 4 reliability degraded by media or internal errors, 8 media placed in read-only mode, 16 volatile memory backup failed.";
          gridPos = grid 5 nowY 5 nowH;
          targets = [ (target "A" (short "smartctl_device_critical_warning{${sel}}") instant) ];
          defaults = {
            mappings = noneMapping;
            thresholds = zeroGood;
          };
        })
        {
          type = "bargauge";
          title = "Percentage used";
          description = "NVMe Percentage Used: the vendor's estimate of life used, from 0 to 100 (it can pass 100). SmartNvmeWearHigh pages at 80.";
          gridPos = grid 10 nowY 7 nowH;
          datasource = ds;
          targets = [ (target "A" (short "smartctl_device_percentage_used{${sel}}") instant) ];
          fieldConfig = {
            defaults = {
              unit = "percent";
              min = 0;
              max = 100;
              color.mode = "thresholds";
              thresholds = wear;
            };
            overrides = [ ];
          };
          options = {
            reduceOptions = reduce;
            orientation = "horizontal";
            displayMode = "gradient";
            valueMode = "color";
            showUnfilled = true;
            namePlacement = "auto";
            sizing = "auto";
          };
        }
        (stat {
          title = "Media errors";
          description = "Media and Data Integrity Errors: unrecovered data integrity errors over the drive's life. A rise within 24 h fires SmartNvmeMediaErrorsIncreasing.";
          gridPos = grid 17 nowY 4 nowH;
          targets = [ (target "A" (short "smartctl_device_media_errors{${sel}}") instant) ];
          defaults = {
            thresholds = zeroGood;
          };
        })
        (stat {
          title = "Unreadable disks";
          description = "Disks the exporters are configured for but report no SMART status for (smartctl_devices against the smart_status series), as SmartDeviceUnreadable counts them. Follows the host filter only. A host whose exporter is down counts nothing here; SmartExporterDown covers it.";
          gridPos = grid 21 nowY 3 nowH;
          targets = [
            (target "A"
              "sum(smartctl_devices{${hostSel}}) - (count(smartctl_device_smart_status{${hostSel}}) or vector(0))"
              (
                instant
                // {
                  legendFormat = "unreadable";
                }
              )
            )
          ];
          defaults = {
            mappings = noneMapping;
            thresholds = zeroGood;
          };
        })
      ];

      # ---- Inventory --------------------------------------------------------
      invY = nowY + nowH;
      invH = 9;
      # Table columns, in order: field name after the merge -> header, the
      # instant query behind it, and its cell settings.
      columns = [
        {
          ref = "B";
          name = "Health";
          metric = "smartctl_device_smart_status";
          properties = [
            {
              id = "mappings";
              value = healthMappings;
            }
            {
              id = "custom.cellOptions";
              value.type = "color-background";
            }
          ];
        }
        {
          ref = "C";
          name = "Critical warning";
          metric = "smartctl_device_critical_warning";
          properties = [
            {
              id = "mappings";
              value = noneMapping;
            }
            {
              id = "thresholds";
              value = zeroGood;
            }
            {
              id = "custom.cellOptions";
              value.type = "color-background";
            }
          ];
        }
        {
          ref = "D";
          name = "Used";
          metric = "smartctl_device_percentage_used";
          properties = [
            {
              id = "unit";
              value = "percent";
            }
            {
              id = "thresholds";
              value = wear;
            }
            {
              id = "custom.cellOptions";
              value.type = "color-text";
            }
          ];
        }
        {
          ref = "E";
          name = "Spare";
          metric = "smartctl_device_available_spare";
          properties = [
            {
              id = "unit";
              value = "percent";
            }
          ];
        }
        {
          ref = "F";
          name = "Spare threshold";
          metric = "smartctl_device_available_spare_threshold";
          properties = [
            {
              id = "unit";
              value = "percent";
            }
          ];
        }
        {
          ref = "G";
          name = "Media errors";
          metric = "smartctl_device_media_errors";
          properties = [
            {
              id = "thresholds";
              value = zeroGood;
            }
            {
              id = "custom.cellOptions";
              value.type = "color-background";
            }
          ];
        }
        {
          ref = "H";
          name = "Error log entries";
          metric = "smartctl_device_num_err_log_entries";
          properties = [ ];
        }
        {
          ref = "I";
          name = "Temperature";
          metric = ''smartctl_device_temperature{${sel}, temperature_type="current"}'';
          properties = [
            {
              id = "unit";
              value = "celsius";
            }
          ];
        }
        {
          ref = "J";
          name = "Power-on";
          metric = "smartctl_device_power_on_seconds";
          properties = [
            {
              id = "unit";
              value = "dtdurations";
            }
          ];
        }
        {
          ref = "K";
          name = "Power cycles";
          metric = "smartctl_device_power_cycle_count";
          properties = [ ];
        }
        {
          ref = "L";
          name = "Written";
          metric = "smartctl_device_bytes_written";
          properties = [
            {
              id = "unit";
              value = "decbytes";
            }
          ];
        }
        {
          ref = "M";
          name = "Capacity";
          metric = "smartctl_device_capacity_bytes";
          properties = [
            {
              id = "unit";
              value = "decbytes";
            }
          ];
        }
      ];
      # A bare metric name gets the dashboard selector; a full selector is kept.
      selected = m: if lib.hasInfix "{" m then m else "${m}{${sel}}";
      tableTarget =
        refId: expr:
        {
          inherit refId expr;
          datasource = ds;
          format = "table";
          legendFormat = "__auto";
        }
        // instant;
      labelColumns = [
        "host"
        "device"
        "model_name"
        "serial_number"
        "firmware_version"
      ];
      inventory = [
        (row invY "Inventory")
        {
          type = "table";
          title = "Disks";
          description = "One row per disk, as last scraped. The error log count is the drive's own Error Information log; Kingston drives count benign entries there by the million, so it is not a health signal on its own.";
          gridPos = grid 0 (invY + 1) 24 invH;
          datasource = ds;
          targets = [
            (tableTarget "A" "max by (${lib.concatStringsSep ", " labelColumns}) (smartctl_device{${sel}})")
          ]
          ++ map (c: tableTarget c.ref "max by (host, device) (${selected c.metric})") columns;
          transformations = [
            {
              id = "merge";
              options = { };
            }
            {
              id = "organize";
              options = {
                excludeByName = {
                  Time = true;
                  "Value #A" = true;
                };
                indexByName = lib.listToAttrs (
                  lib.imap0 (i: n: lib.nameValuePair n i) (labelColumns ++ map (c: "Value #${c.ref}") columns)
                );
                renameByName = {
                  host = "Host";
                  device = "Device";
                  model_name = "Model";
                  serial_number = "Serial";
                  firmware_version = "Firmware";
                }
                // lib.listToAttrs (map (c: lib.nameValuePair "Value #${c.ref}" c.name) columns);
              };
            }
          ];
          fieldConfig = {
            defaults = {
              color.mode = "thresholds";
              thresholds = thresholds [
                [
                  "text"
                  null
                ]
              ];
              custom = {
                align = "auto";
                cellOptions.type = "auto";
              };
            };
            overrides = map (c: {
              matcher = {
                id = "byName";
                options = c.name;
              };
              inherit (c) properties;
            }) columns;
          };
          options = {
            showHeader = true;
            cellHeight = "sm";
            sortBy = [
              {
                displayName = "Host";
                desc = false;
              }
            ];
          };
        }
      ];

      # ---- History ----------------------------------------------------------
      histY = invY + 1 + invH;
      history = [
        (row histY "History")
        (timeseries {
          title = "Temperature";
          description = "Composite temperature. The dashed line is the lowest operating limit (op_limit_max) among the disks shown.";
          gridPos = grid 0 (histY + 1) 12 9;
          unit = "celsius";
          targets = [
            (target "A" (short ''smartctl_device_temperature{${sel}, temperature_type="current"}'') { })
            (target "B" ''min(smartctl_device_temperature{${sel}, temperature_type="op_limit_max"})'' {
              legendFormat = "operating limit";
            })
          ];
          overrides = [
            {
              matcher = {
                id = "byName";
                options = "operating limit";
              };
              properties = [
                {
                  id = "custom.lineStyle";
                  value = {
                    fill = "dash";
                    dash = [
                      10
                      10
                    ];
                  };
                }
                {
                  id = "color";
                  value = {
                    mode = "fixed";
                    fixedColor = "red";
                  };
                }
              ];
            }
          ];
        })
        (timeseries {
          title = "Percentage used";
          description = "Wear over time. SmartNvmeWearHigh pages at 80.";
          gridPos = grid 12 (histY + 1) 12 9;
          unit = "percent";
          stepped = true;
          targets = [ (target "A" (short "smartctl_device_percentage_used{${sel}}") { }) ];
        })
        (timeseries {
          title = "Media errors";
          description = "Lifetime count of unrecovered data integrity errors. Any step up fires SmartNvmeMediaErrorsIncreasing.";
          gridPos = grid 0 (histY + 10) 8 8;
          unit = "none";
          stepped = true;
          targets = [ (target "A" (short "smartctl_device_media_errors{${sel}}") { }) ];
        })
        (timeseries {
          title = "Write rate";
          description = "Host writes, averaged over an hour. Sustained writes are what wear the disk.";
          gridPos = grid 8 (histY + 10) 8 8;
          unit = "Bps";
          targets = [ (target "A" (short "rate(smartctl_device_bytes_written{${sel}}[1h])") { }) ];
        })
        (timeseries {
          title = "Power-on hours";
          description = "Lifetime power-on time. A flat stretch is time the host was off.";
          gridPos = grid 16 (histY + 10) 8 8;
          unit = "h";
          targets = [ (target "A" (short "smartctl_device_power_on_seconds{${sel}} / 3600") { }) ];
        })
      ];

      variable = name: query: {
        inherit name query;
        label = name;
        type = "query";
        datasource = ds;
        definition = query;
        refresh = 2;
        includeAll = true;
        multi = true;
        sort = 1;
        current = { };
        options = [ ];
      };

      dashboard = {
        uid = "smart-disk-health";
        title = "Disk health (SMART)";
        description = "SMART health, wear, errors, temperature and power-on time of the bare-metal hosts' disks (HOM-70, HOM-146). docs/manual.md \"Disk health (SMART, HOM-70)\".";
        tags = [
          "smart"
          "disks"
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
        templating.list = [
          (variable "host" ''label_values(smartctl_device_smart_status{job="smartctl"}, host)'')
          (variable "device" "label_values(smartctl_device_smart_status{${hostSel}}, device)")
        ];
        panels = lib.imap1 (id: p: p // { inherit id; }) (now ++ inventory ++ history);
      };
    in
    {
      applications.grafana.resources.configMaps.smart-grafana-dashboard = {
        metadata = {
          namespace = "observability";
          labels.grafana_dashboard = "1";
        };
        data."smart.json" = builtins.toJSON dashboard;
      };
    };
}
