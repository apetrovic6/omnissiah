# Native VMRules for all 8 custom rule sets ported 1:1 from prometheus-stack
# (Blocky, Cerberus, Clan nodes incl. conditional #140 offsite hosts,
# Forge write-access audit, Garage, Hermes, Obsidian, Renovate).
#
# Kept independent of prometheus-stack so PR 7 can delete prometheus-grafana's
# PrometheusRules without breaking VictoriaMetrics alerting.
#
# Plus rule sets written natively here after the switch, with no
# PrometheusRule twin (so not in _rule-overrides.json `custom_crs`): Backups,
# Etcd (RKE2 etcd alerts), Capacity (HOM-189 OOM/eviction/memory-pressure,
# HOM-182 disk-full predictions), VictoriaLogs ingestion (HOM-71), Disk
# health (HOM-70 SMART), and Site probes (HOM-72).
{
  cartographa,
  lib,
  vars,
  namespace,
  partOfLabels,
  vlService,
  # ./_probes.nix, and how many sites its LAN probe has.
  probes,
  lanSiteCount,
}:
let
  meta = {
    inherit namespace;
    labels = partOfLabels;
  };

  # ---- Shared host/resolver discovery (same inputs as _scrapes.nix) ---------
  inherit ((import ../../../../../../inventory/machines.nix { }).inventory) machines;
  overlay = import ../../../../../cartographa/_offsite-monitoring.nix {
    inherit lib machines vars;
    inherit (cartographa) hosts;
    enableHosts = cartographa.offsiteHostsEnabled;
  };
  offsite = host: overlay.controllers ? ${host};
  offsiteHosts =
    if !cartographa.offsiteScrapes then
      [ ]
    else if !overlay.enableHosts then
      throw "offsite monitoring: enable the hosts before enabling scrapes"
    else if overlay.ready then
      builtins.attrNames overlay.controllers
    else
      throw "offsite monitoring: provision Clan network and key vars for every participant before enabling scrapes";

  lanHosts = builtins.filter (
    name:
    let
      m = machines.${name};
      tags = m.tags or [ ];
    in
    builtins.elem "base" tags
    && !offsite name
    && !(builtins.elem "taghmata" tags)
    && (m.machineClass or "nixos") == "nixos"
    && cartographa.hosts ? ${name}
  ) (builtins.attrNames machines);

  servers = builtins.filter (
    name:
    let
      tags = machines.${name}.tags or [ ];
    in
    name != "cerberus" && !(builtins.elem "workstation" tags) && !(builtins.elem "laptop" tags)
  ) lanHosts;

  hostOf =
    address:
    let
      names = builtins.filter (n: cartographa.hosts.${n}.ip == address) (
        builtins.attrNames cartographa.hosts
      );
    in
    assert lib.assertMsg (names != [ ]) "lan.resolvers entry ${address} is not in cartographa.hosts";
    builtins.head names;
  resolvers = map hostOf cartographa.lan.resolvers;

  # ---- Blocky ---------------------------------------------------------------
  blockyProxyPort = 4001;
  blockyJob = host: "${host}-blocky";
  blockyJobs = lib.concatMapStringsSep "|" blockyJob resolvers;
  blockySel = ''job=~"${blockyJobs}"'';
  blockyNodeJobs = lib.concatMapStringsSep "|" (h: "${h}-node") (
    builtins.filter (h: h != "cerberus") resolvers
  );
  phoneWarn = {
    severity = "warning";
    notify = "phone";
  };
  denylistGroups = {
    ads = 300000;
    nrd = 2000000;
  };
  denylistRules = lib.concatLists (
    lib.mapAttrsToList (group: min: [
      {
        alert = "BlockyDenylist${lib.toUpper (builtins.substring 0 1 group)}${
          builtins.substring 1 (-1) group
        }TooSmall";
        expr = ''sum by (instance, host) (blocky_denylist_cache_entries{${blockySel},group="${group}"}) < ${toString min}'';
        "for" = "30m";
        labels = phoneWarn;
        annotations = {
          summary = "Blocky {{ $labels.host }} has a suspiciously small ${group} denylist";
          description = "The ${group} denylist group has {{ $value }} entries on {{ $labels.host }} (alert below ${toString min}; 30 minutes, since servitor loads its lists for a while after every restart). Its lists failed to download or parse and no cached copy was used, so those names are being answered normally. Check `journalctl -u blocky` on {{ $labels.host }} for download errors, `blocky_failed_downloads_total` in the Blocky dashboard${
            lib.optionalString (
              group == "nrd"
            ) ", and `blocky-nrd.service` (the list is converted into /var/lib/blocky-nrd)"
          }.";
        };
      }
      {
        alert = "BlockyDenylist${lib.toUpper (builtins.substring 0 1 group)}${
          builtins.substring 1 (-1) group
        }Missing";
        expr = ''up{${blockySel}} == 1 unless on (instance) blocky_denylist_cache_entries{group="${group}"}'';
        "for" = "30m";
        labels = phoneWarn;
        annotations = {
          summary = "Blocky {{ $labels.host }} reports no ${group} denylist";
          description = "Blocky on {{ $labels.host }} is up but exports no blocky_denylist_cache_entries for the ${group} group: the group is not configured or its lists never loaded. Check `journalctl -u blocky` on the host and the denylists in modules/rites/blocky.nix.";
        };
      }
    ]) denylistGroups
  );

  # ---- Cerberus -------------------------------------------------------------
  cerberusTarget = "${cartographa.hosts.cerberus.ip}:9100";
  cerberusSel = ''job="cerberus-node"'';
  cerberusFs = ''fstype=~"ext4|btrfs|xfs",mountpoint!="/nix/store"'';

  # ---- Clan nodes -----------------------------------------------------------
  nodeJob = host: "${host}-node";
  gatewayUp = ''up{job="${nodeJob overlay.gateway}"}'';
  proxyActive = ''node_systemd_unit_state{job="${nodeJob overlay.gateway}",name="offsite-scrape-proxy.service",state="active"}'';
  gatewayReady = "(max_over_time(${gatewayUp}[2m]) == 1 and on() max_over_time(${proxyActive}[2m]) == 1)";
  clanNodeAvailabilityRules =
    host:
    let
      sel = ''job="${nodeJob host}"'';
    in
    [
      {
        alert = "ClanNodeTargetDown";
        expr = "up{${sel}} == 0" + lib.optionalString (offsite host) " and on() ${gatewayReady}";
        "for" = "5m";
        labels = {
          severity = "critical";
          inherit host;
        };
        annotations = {
          summary = "${host} is not answering its metrics scrape";
          description =
            if offsite host then
              "The scrape of ${overlay.target host} via ${overlay.gateway} has failed for over 5 minutes: check the VPS exporter, gateway proxy, WireGuard handshake, and provider UDP ${toString overlay.controllerPort}."
            else
              "The scrape of ${cartographa.hosts.${host}.ip}:9100 has failed for over 5 minutes: the host is down, prometheus-node-exporter.service is not running, or its firewall no longer admits the scraper node (modules/rites/node-exporter.nix).";
        };
      }
      {
        alert = "ClanNodeTargetAbsent";
        expr = "absent(up{${sel}})";
        "for" = "5m";
        labels = {
          severity = "critical";
          inherit host;
        };
        annotations = {
          summary = "${host} is not being scraped at all";
          description = "No target for job=${nodeJob host} exists in the VMAgent configuration: check VMStaticScrape ${nodeJob host} in observability.";
        };
      }
    ];

  # ---- Garage ---------------------------------------------------------------
  garageSel = ''garage_cluster=~"garage-main|garage-backup"'';
  garageBound = metric: ''
    (
      ${metric}{${garageSel}}
      * on (persistentvolume) group_left ()
      (kube_persistentvolume_status_phase{phase="Bound"} == 1)
    )
  '';
  censusBlocks = garageBound "garage_census_blocks";

  # ---- Site probes (HOM-72) -------------------------------------------------
  lanProbe = ''probe_success{job="${probes.lanJob}"}'';
  publicProbe = ''probe_success{job="${probes.publicJob}"}'';
  # More than a quarter of the sites fail together only when something they
  # share is down: then SitesMostlyDown is the one phone alert.
  sitesMostlyDown = "count(${lanProbe} == 0) / count(${lanProbe}) > 0.25";
  siteDown = "max by (site, instance) (${lanProbe}) == 0";
  siteDownAnnotations = {
    summary = "{{ $labels.site }} does not answer on the LAN";
    description = "{{ $labels.instance }} has failed its probe for over 5 minutes: no connection, a TLS certificate that doesn't verify, or a status other than 2xx, 3xx, 401 and 403. Open it, then check its pods, Service and Ingress.";
  };
  certExpiry = ''min by (site) (probe_ssl_earliest_cert_expiry{job=~"${probes.lanJob}|${probes.publicJob}|${probes.cerberusJob}"}) - time()'';
  day = 24 * 60 * 60;
in
{
  vm-site-probes = {
    metadata = meta;
    spec.groups = [
      {
        name = "site-probes.availability";
        rules = [
          {
            alert = "SiteDown";
            expr = "${siteDown} unless on () (${sitesMostlyDown})";
            "for" = "5m";
            labels = phoneWarn;
            annotations = siteDownAnnotations;
          }
          {
            # The same detail during a SitesMostlyDown, without the phone.
            alert = "SiteDown";
            expr = "${siteDown} and on () (${sitesMostlyDown})";
            "for" = "5m";
            labels.severity = "info";
            annotations = siteDownAnnotations;
          }
          {
            alert = "SitesMostlyDown";
            expr = sitesMostlyDown;
            "for" = "5m";
            labels.severity = "critical";
            annotations = {
              summary = "{{ $value | humanizePercentage }} of the sites do not answer on the LAN";
              description = "More than a quarter of the probed sites have failed for over 5 minutes, so something they share is down: Traefik (rke2-traefik in kube-system), its address ${cartographa.vips.traefik}, cluster DNS, or a node with many apps. The info-level SiteDown alerts in Alertmanager list the sites.";
            };
          }
          {
            # One notification even when cerberus itself is down: the phone
            # route groups by alert name.
            alert = "CerberusSiteDown";
            expr = ''max by (site, instance) (probe_success{job="${probes.cerberusJob}"}) == 0'';
            "for" = "5m";
            labels = phoneWarn;
            annotations = {
              summary = "{{ $labels.site }} does not answer on cerberus";
              description = "{{ $labels.instance }} has failed its probe for over 5 minutes. If only this site is listed, check its service behind cerberus's Caddy. If all are listed, cerberus (${cartographa.hosts.cerberus.ip}), its Caddy or DNS for ${cartographa.lab.domain} is down.";
            };
          }
          {
            # One notification even when both are down: the phone route groups
            # by alert name.
            alert = "PublicSiteDown";
            expr = "max by (site) (${publicProbe}) == 0";
            "for" = "5m";
            labels = phoneWarn;
            annotations = {
              summary = "{{ $labels.site }} does not answer from the internet side";
              description = "The VPS cypramundi (${cartographa.hosts.cypramundi.ip}) has not served {{ $labels.site }} for over 5 minutes. When every public site is listed, the VPS, its Traefik or our internet connection is down; the probe runs at home.";
            };
          }
        ];
      }
      {
        name = "site-probes.certificates";
        rules = [
          {
            # cert-manager, Caddy and the VPS's Traefik renew weeks earlier than this.
            alert = "SiteCertificateExpiring";
            expr = "(${certExpiry}) < ${toString (14 * day)} >= ${toString (3 * day)}";
            "for" = "1h";
            labels = phoneWarn;
            annotations = {
              summary = "The certificate of {{ $labels.site }} expires in {{ $value | humanizeDuration }}";
              description = "It should have been renewed by now. For a cluster site, read the events of its Certificate and CertificateRequest; for a site on cerberus, the caddy.service journal there; for a site on the VPS, the traefik.service journal on cypramundi.";
            };
          }
          {
            alert = "SiteCertificateExpiresSoon";
            expr = "(${certExpiry}) < ${toString (3 * day)}";
            "for" = "10m";
            labels.severity = "critical";
            annotations = {
              summary = "The certificate of {{ $labels.site }} expires in {{ $value | humanizeDuration }}";
              description = "After that browsers and apps refuse {{ $labels.site }}. For a cluster site, read the events of its Certificate and CertificateRequest; for a site on cerberus, the caddy.service journal there; for a site on the VPS, the traefik.service journal on cypramundi.";
            };
          }
        ];
      }
      {
        name = "site-probes.coverage";
        # Fewer results than probed sites: the exporter is down (no series at
        # all, hence vector(0)) or VMAgent lost the VMProbe.
        rules =
          map
            (
              { job, count }:
              {
                alert = "SiteProbesMissing";
                expr = ''(count(probe_success{job="${job}"}) or vector(0)) < ${toString count}'';
                "for" = "10m";
                labels = phoneWarn // {
                  inherit job;
                };
                annotations = {
                  summary = "Probe results are missing for ${job}";
                  description = "Only {{ $value }} sites report a result, so the site and certificate alerts can't fire for the others. Check Deployment blackbox-exporter and VMProbe ${job} in observability.";
                };
              }
            )
            [
              {
                job = probes.lanJob;
                count = lanSiteCount;
              }
              {
                job = probes.publicJob;
                count = lib.length (lib.attrNames probes.publicSites);
              }
              {
                job = probes.cerberusJob;
                count = lib.length (lib.attrNames probes.cerberusSites);
              }
            ];
      }
    ];
  };

  vm-blocky = {
    metadata = meta;
    spec.groups = [
      {
        name = "blocky.availability";
        rules = [
          {
            alert = "BlockyInstanceDown";
            expr = "up{${blockySel}} == 0";
            "for" = "5m";
            labels = phoneWarn;
            annotations = {
              summary = "Blocky on {{ $labels.host }} is not answering its metrics scrape";
              description = "The scrape of {{ $labels.host }}:${toString blockyProxyPort} has failed for over 5 minutes. Clients fail over to the other resolvers, so DNS still works but redundancy is gone. Check, in order: the host is up; `systemctl status blocky blocky-metrics-proxy` on it; its firewall admits the k8s node the VMAgent pod runs on (modules/rites/blocky.nix, metricsProxy.sources). If only this alert fires and `dig @{{ $labels.host }}` works, it is the proxy or the firewall, not DNS.";
            };
          }
          {
            alert = "BlockyAllInstancesDown";
            expr = "(sum(up{${blockySel}} == 1) or vector(0)) == 0";
            "for" = "2m";
            labels.severity = "critical";
            annotations = {
              summary = "No Blocky resolver is answering its metrics scrape";
              description = "None of ${lib.concatStringsSep ", " resolvers} has been scraped successfully for 2 minutes. Either all three resolvers are down (the LAN has no DNS: check `dig @${builtins.head cartographa.lan.resolvers} example.org` from a LAN machine) or the scrape path is broken for all of them.";
            };
          }
        ];
      }
      {
        name = "blocky.health";
        rules = [
          {
            alert = "BlockyBlockingDisabled";
            expr = "blocky_blocking_enabled{${blockySel}} == 0";
            "for" = "30m";
            labels = phoneWarn;
            annotations = {
              summary = "Blocking is disabled on Blocky {{ $labels.host }}";
              description = "blocky_blocking_enabled has been 0 for 30 minutes: ads and newly registered domains are being answered normally on {{ $labels.host }}. Re-enable on the host: `curl -X GET http://127.0.0.1:4000/api/blocking/enable`, or restart blocky.service.";
            };
          }
        ]
        ++ denylistRules;
      }
      {
        name = "blocky.units";
        rules = [
          {
            alert = "BlockyHelperUnitFailed";
            expr = ''node_systemd_unit_state{job=~"${blockyNodeJobs}",name=~"blocky-(querylog-watchdog|nrd)[.]service",state="failed"} == 1'';
            "for" = "5m";
            labels = phoneWarn;
            annotations = {
              summary = "{{ $labels.name }} is failed on {{ $labels.instance }}";
              description = "blocky-nrd.service failing means the newly-registered-domains list is stale (the previous file is kept); blocky-querylog-watchdog.service failing is deliberate when Postgres refused Blocky's login. Read `journalctl -u {{ $labels.name }}` on the host, fix the cause, then `systemctl reset-failed {{ $labels.name }}`.";
            };
          }
        ];
      }
    ];
  };

  vm-cerberus = {
    metadata = meta;
    spec.groups = [
      {
        name = "cerberus.availability";
        rules = [
          {
            alert = "CerberusTargetDown";
            expr = "up{${cerberusSel}} == 0";
            "for" = "3m";
            labels.severity = "critical";
            annotations = {
              summary = "cerberus is not answering its metrics scrape";
              description = "The scrape of ${cerberusTarget} has failed for over 3 minutes. Either the host is down, prometheus-node-exporter.service is not running, or the node-IP firewall rules no longer match the node the scraper pod is on.";
            };
          }
          {
            alert = "CerberusTargetAbsent";
            expr = "absent(up{${cerberusSel}})";
            "for" = "3m";
            labels.severity = "critical";
            annotations = {
              summary = "cerberus is not being scraped at all";
              description = "No target for job=cerberus-node exists in the VMAgent configuration for over 3 minutes. Check VMStaticScrape cerberus-node in observability.";
            };
          }
        ];
      }
      {
        name = "cerberus.storage";
        rules = [
          {
            alert = "CerberusFilesystemHighUsage";
            expr = ''
              1 - (
                node_filesystem_avail_bytes{${cerberusSel},${cerberusFs}}
                /
                node_filesystem_size_bytes{${cerberusSel},${cerberusFs}}
              ) > 0.85
            '';
            "for" = "15m";
            labels = phoneWarn;
            annotations = {
              summary = "cerberus filesystem {{ $labels.mountpoint }} is over 85% full";
              description = "Used has been above 85% for over 15 minutes ({{ $value | humanizePercentage }} used on {{ $labels.mountpoint }}, device {{ $labels.device }}). First suspects: nix store/gc margins, runner workspaces, /var/lib container volumes.";
            };
          }
          {
            alert = "CerberusFilesystemAlmostFull";
            expr = ''
              1 - (
                node_filesystem_avail_bytes{${cerberusSel},${cerberusFs}}
                /
                node_filesystem_size_bytes{${cerberusSel},${cerberusFs}}
              ) > 0.95
            '';
            "for" = "10m";
            labels.severity = "critical";
            annotations = {
              summary = "cerberus filesystem {{ $labels.mountpoint }} is over 95% full";
              description = "Used has been above 95% for over 10 minutes ({{ $value | humanizePercentage }}). At this level Postgres, Forgejo and the nix daemon start failing writes.";
            };
          }
          {
            alert = "CerberusFilesystemSpaceFillingUp";
            expr = ''
              (
                node_filesystem_avail_bytes{${cerberusSel},${cerberusFs}}
                /
                node_filesystem_size_bytes{${cerberusSel},${cerberusFs}} < 0.20
              )
              and
              (
                predict_linear(node_filesystem_avail_bytes{${cerberusSel},${cerberusFs}}[6h], 24*60*60) < 0
              )
              and
              (
                node_filesystem_readonly{${cerberusSel},${cerberusFs}} == 0
              )
            '';
            "for" = "30m";
            labels = phoneWarn;
            annotations = {
              summary = "cerberus filesystem {{ $labels.mountpoint }} is predicted to fill within 24 hours";
              description = "predict_linear over 6h projects node_filesystem_avail_bytes on {{ $labels.mountpoint }} crossing zero within the next 24 hours while available is already under 20% (available now: {{ $value | humanizePercentage }} of the filesystem).";
            };
          }
        ];
      }
      {
        name = "cerberus.system";
        rules = [
          {
            alert = "CerberusSystemdUnitFailed";
            expr = ''node_systemd_unit_state{${cerberusSel},state="failed"} == 1'';
            "for" = "5m";
            labels = phoneWarn;
            annotations = {
              summary = "systemd unit {{ $labels.name }} is failed on cerberus";
              description = "node_systemd_unit_state{name={{ $labels.name }},state=failed} has been 1 for over 5 minutes (unit type {{ $labels.type }}). Check the unit and run `systemctl reset-failed`.";
            };
          }
          {
            alert = "CerberusMemoryPressure";
            expr = ''
              node_memory_MemAvailable_bytes{${cerberusSel}}
              /
              node_memory_MemTotal_bytes{${cerberusSel}} < 0.10
            '';
            "for" = "15m";
            labels = phoneWarn;
            annotations = {
              summary = "cerberus has been low on available memory for 15 minutes";
              description = "node_memory_MemAvailable_bytes has been under 10% of node_memory_MemTotal_bytes for over 15 minutes ({{ $value | humanizePercentage }} available).";
            };
          }
        ];
      }
    ];
  };

  vm-clan-nodes = {
    metadata = meta;
    spec.groups = [
      {
        name = "clan-nodes.availability";
        rules =
          # Titan's rules are in vm-titan: this group is checked against the
          # frozen Prometheus baseline, which predates the hypervisor.
          builtins.concatMap clanNodeAvailabilityRules (
            builtins.filter (host: host != "titan") servers ++ offsiteHosts
          )
          ++ lib.optional (offsiteHosts != [ ]) {
            alert = "ClanOffsiteScrapeProxyDown";
            expr = "${gatewayUp} == 1 unless on() (${proxyActive} == 1)";
            "for" = "5m";
            labels = {
              severity = "critical";
              host = overlay.gateway;
            };
            annotations = {
              summary = "${overlay.gateway}'s off-site metrics proxy is not active";
              description = "The gateway responds to its LAN scrape but offsite-scrape-proxy.service has not reported active for over 5 minutes. Check that unit on ${overlay.gateway}; it is shared by all off-site node scrapes.";
            };
          };
      }
    ];
  };

  vm-trivy-operator =
    let
      # Match the registry manifest digest, not a mutable tag or a ReplicaSet
      # name. Keep the running side instant so stopped images stop alerting.
      runningImages = ''
        max by (namespace, image_digest) (
          label_replace(
            (
              kube_pod_container_info{image_id=~".+@sha256:[a-f0-9]{64}"}
              and on (namespace, pod, uid, container) (kube_pod_container_status_running == 1)
            ) or (
              kube_pod_init_container_info{image_id=~".+@sha256:[a-f0-9]{64}"}
              and on (namespace, pod, uid, container) (kube_pod_init_container_status_running == 1)
            ),
            "image_digest", "$1", "image_id", ".+@(sha256:[a-f0-9]{64})"
          )
        )
      '';
    in
    {
      metadata = meta;
      spec.groups = [
        {
          name = "trivy.images";
          rules = [
            {
              alert = "TrivyRunningImageFixableCritical";
              # One alert per running image, valued by its number of fixable
              # Critical CVEs (one per CVE paged ~50 times on the first full
              # scan, 2026-12-15). Alertmanager groups them into one phone
              # notification, re-sent weekly (route in default.nix). Bridge brief
              # report gaps during rescan with max_over_time.
              expr = ''
                count by (namespace, image_registry, image_repository, image_digest) (
                  max by (namespace, image_registry, image_repository, image_digest, vuln_id) (
                    max_over_time(trivy_vulnerability_id{severity="Critical",fixed_version!="",image_digest!=""}[15m])
                  )
                ) and on (namespace, image_digest) (${runningImages})
              '';
              "for" = "1h";
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.image_repository }}: {{ $value }} fixable Critical CVEs";
                description = "{{ $labels.image_registry }}/{{ $labels.image_repository }}@{{ $labels.image_digest }} is running in {{ $labels.namespace }} with {{ $value }} Critical vulnerabilities that have a fixed version. Its VulnerabilityReport lists them; the Grafana \"Trivy Operator\" dashboard has the overview.";
              };
            }
            {
              alert = "TrivyRunningImageHigh";
              expr = ''
                (
                  max by (namespace, image_registry, image_repository, image_digest) (
                    max_over_time(trivy_image_vulnerabilities{severity="High",image_digest!=""}[15m])
                  ) > 0
                ) and on (namespace, image_digest) (${runningImages})
              '';
              "for" = "1h";
              # Dashboard only: no `notify` label, so Alertmanager's root route
              # drops it (null receiver). Review in Grafana during triage.
              labels.severity = "warning";
              annotations = {
                summary = "{{ $labels.image_repository }} has High vulnerabilities";
                description = "{{ $labels.image_registry }}/{{ $labels.image_repository }}@{{ $labels.image_digest }} has {{ $value }} High findings and is running in {{ $labels.namespace }}. Review its VulnerabilityReport during triage.";
              };
            }
          ];
        }
      ];
    };

  ${if builtins.elem "titan" servers then "vm-titan" else null} = {
    metadata = meta;
    spec.groups = [
      {
        name = "titan.availability";
        rules = clanNodeAvailabilityRules "titan";
      }
      {
        name = "titan.incus";
        rules = [
          {
            alert = "IncusInstanceDrift";
            expr = ''incus_reconcile_drift_info{job="titan-node",category!="cpu_memory_pending_restart"} == 1'';
            "for" = "15m";
            labels.severity = "warning";
            annotations = {
              # The node scrape reserves `instance` for the scrape target.
              summary = "Incus VM {{ $labels.exported_instance }} has {{ $labels.category }} drift on titan";
              description = "The reconciler reports but does not apply this change. Compare the expanded Incus config (or list of managed VMs) with machines/titan/instances.nix.";
            };
          }
          {
            # Increases are already written; Incus applies them when QEMU next starts.
            alert = "IncusInstanceRestartPending";
            expr = ''incus_reconcile_drift_info{job="titan-node",category="cpu_memory_pending_restart"} == 1'';
            "for" = "15m";
            # Not "info": the always-firing InfoInhibitor would silence it.
            labels.severity = "warning";
            annotations = {
              summary = "Incus VM {{ $labels.exported_instance }} needs a reboot to get its new vCPU/memory";
              description = "Reboot the guest (drain it first if it's a k8s node); a reboot from inside the guest is enough. See docs/manual.md \"Incus CPU and memory changes\".";
            };
          }
          {
            alert = "IncusReconcileFailed";
            expr = ''incus_reconcile_last_exit_status{job="titan-node"} != 0'';
            "for" = "15m";
            labels.severity = "warning";
            annotations = {
              summary = "Incus reconcile on titan exited with status {{ $value }}";
              description = "Check `journalctl -u incus-reconcile.service` on titan.";
            };
          }
          {
            alert = "IncusReconcileStale";
            expr = ''
              (time() - incus_reconcile_last_success_timestamp_seconds{job="titan-node"} > 1800)
              or
              (up{job="titan-node"} == 1 unless on (instance) incus_reconcile_last_success_timestamp_seconds{job="titan-node"})
            '';
            "for" = "5m";
            labels.severity = "warning";
            annotations = {
              summary = "Incus reconcile on titan has no recent success";
              description = "The last success is older than 30 minutes or missing. Check `incus-reconcile.timer`, `journalctl -u incus-reconcile.service` and the node_exporter textfile.";
            };
          }
        ];
      }
      {
        name = "titan.zfs";
        rules = [
          {
            alert = "TitanZfsPoolDegraded";
            expr = ''node_zfs_zpool_state{job="titan-node",zpool="tank",state!="online"} > 0'';
            "for" = "2m";
            labels.severity = "critical";
            annotations = {
              summary = "Titan ZFS pool {{ $labels.zpool }} is {{ $labels.state }}";
              description = "Run `zpool status tank` on titan and inspect the affected devices.";
            };
          }
          {
            # A pool that isn't imported has no state at all, so the alert above
            # stays silent.
            alert = "TitanZfsPoolMissing";
            expr = ''up{job="titan-node"} == 1 unless on (instance) node_zfs_zpool_state{job="titan-node",zpool="tank"}'';
            "for" = "5m";
            labels.severity = "critical";
            annotations = {
              summary = "Titan reports no ZFS pool tank";
              description = "Titan is up, but its kernel shows no pool tank: it is not imported, or node_exporter's zfs collector failed. Run `zpool status` and `zpool import` (which only lists) on titan, and check `journalctl -u zfs-import-tank.service`.";
            };
          }
          {
            # zpool-capacity runs every minute and keeps the last good numbers
            # when it fails, so TitanZfsPoolSpaceHigh would judge old ones.
            alert = "TitanZfsPoolSampleStale";
            expr = ''
              (time() - node_textfile_mtime_seconds{job="titan-node",file=~".*/zpool-tank[.]prom"} > 900)
              or
              (up{job="titan-node"} == 1 unless on (instance) titan_zpool_size_bytes{job="titan-node",zpool="tank"})
            '';
            "for" = "5m";
            labels = phoneWarn;
            annotations = {
              summary = "Titan's free pool space has not been read for over 15 minutes";
              description = "Until this works, nothing warns when pool tank fills up. Check `journalctl -u zpool-capacity.service` and `zpool list tank` on titan.";
            };
          }
          {
            alert = "TitanZfsPoolSpaceHigh";
            expr = ''
              titan_zpool_allocated_bytes{job="titan-node",zpool="tank"}
              / titan_zpool_size_bytes{job="titan-node",zpool="tank"} > 0.80
            '';
            "for" = "15m";
            labels = phoneWarn;
            annotations = {
              summary = "Titan ZFS pool tank is over 80% full";
              description = "The physical pool is below its 20% free-space floor. Check `zpool list tank` and review snapshot and dataset growth before writing more data.";
            };
          }
        ];
      }
    ];
  };

  # ---- Descheduler (HOM-200 follow-up) -----------------------------------
  # The descheduler Deployment serves its own metrics (port 10258 https, job
  # `descheduler` via VMServiceScrape). `descheduler_pods_evicted_total` carries
  # result="success" for pods actually evicted, result="error" for pods the
  # eviction API refused, and the longer "maximum number of evicted pods per a
  # descheduling cycle reached" for pods skipped by the per-run cap (max 5/run).
  vm-descheduler = {
    metadata = meta;
    spec.groups = [
      {
        name = "descheduler.evictions";
        rules = [
          {
            alert = "DeschedulerEvictionSpike";
            expr = ''sum(increase(descheduler_pods_evicted_total{result="success"}[1h])) > 10'';
            "for" = "5m";
            labels.severity = "warning";
            annotations = {
              summary = "Descheduler evicted more than 10 pods in the last hour";
              description = "sum(increase(descheduler_pods_evicted_total{result=\"success\"}[1h])) is {{ $value }}. The descheduler runs every 30 minutes and is capped at 5 evictions per run (3 per node), so this means back-to-back saturated passes. Check `kubectl --context default -n descheduler logs deploy/descheduler | grep 'Evicted pods'` and node memory headroom (`kubectl --context default top nodes`). Kill switch: `kubectl --context default -n descheduler scale deploy/descheduler --replicas=0`.";
            };
          }
          {
            alert = "DeschedulerEvictionFailures";
            expr = ''sum(increase(descheduler_pods_evicted_total{result="error"}[1h])) > 0'';
            "for" = "5m";
            labels.severity = "warning";
            annotations = {
              summary = "Descheduler failed to evict pods in the last hour";
              description = "descheduler_pods_evicted_total{result=\"error\"} increased by {{ $value }} in the last hour: the eviction API refused a pod the descheduler tried to move. Check `kubectl --context default -n descheduler logs deploy/descheduler | grep -i 'Error evicting'` for the per-pod reason (usually a PodDisruptionBudget or the eviction API). Kill switch: `kubectl --context default -n descheduler scale deploy/descheduler --replicas=0`.";
            };
          }
        ];
      }
      {
        name = "descheduler.availability";
        rules = [
          {
            alert = "DeschedulerNotRunning";
            expr = ''(up{job="descheduler"} == 0) or absent(up{job="descheduler"})'';
            "for" = "15m";
            labels.severity = "warning";
            annotations = {
              summary = "Descheduler is not being scraped";
              description = "The descheduler target (job=descheduler, namespace descheduler) has been down or absent from VictoriaMetrics for over 15 minutes, so no eviction alerts can fire. Check `kubectl --context default -n descheduler get deploy,po descheduler` and `kubectl --context default -n descheduler logs deploy/descheduler`. Kill switch: `kubectl --context default -n descheduler scale deploy/descheduler --replicas=0`.";
            };
          }
        ];
      }
    ];
  };

  # Argo CD application state (HOM-85), from the application controller's own
  # metrics. These go through vmalert and Alertmanager like every other alert
  # instead of argocd-notifications, so grouping, silences, the ntfy route and
  # runbook_url are shared, and there is no second notification config or token.
  vm-argocd = {
    metadata = meta;
    spec.groups = [
      {
        name = "argocd.apps";
        rules = [
          {
            # The counter also counts Argo CD's own retries. The window keeps
            # the alert up between them.
            alert = "ArgoCDAppSyncFailed";
            expr = ''sum by (name) (increase(argocd_app_sync_total{phase=~"Error|Failed"}[30m])) > 0'';
            labels = phoneWarn;
            annotations = {
              summary = "Argo CD could not sync {{ $labels.name }}";
              description = "A sync of the Argo CD application {{ $labels.name }} failed in the last 30 minutes, so what is merged is not, or only partly, applied. The reason: `kubectl --context default -n argocd get application {{ $labels.name }} -o jsonpath='{.status.operationState.message}'`.";
            };
          }
          {
            alert = "ArgoCDAppUnhealthy";
            expr = ''max by (name, health_status) (argocd_app_info{health_status=~"Degraded|Missing"}) == 1'';
            "for" = "15m";
            labels = phoneWarn;
            annotations = {
              summary = "Argo CD application {{ $labels.name }} is {{ $labels.health_status }}";
              description = "{{ $labels.name }} has been {{ $labels.health_status }} for over 15 minutes. Degraded: a workload in it fails; Missing: a declared resource does not exist. Open the application in Argo CD to see which resource.";
            };
          }
          {
            alert = "ArgoCDAppOutOfSync";
            expr = ''max by (name) (argocd_app_info{sync_status="OutOfSync"}) == 1'';
            "for" = "1h";
            labels = phoneWarn;
            annotations = {
              summary = "Argo CD application {{ $labels.name }} has been out of sync for an hour";
              description = "The cluster differs from the merged manifests of {{ $labels.name }}. Either its sync fails, it is a manual-sync application waiting for the owner, or something changed the resource in the cluster. The diff is in Argo CD.";
            };
          }
          {
            # One alert, not one per application: the usual cause (the repo is
            # unreachable) puts all of them in Unknown together.
            alert = "ArgoCDAppsSyncUnknown";
            expr = ''count(argocd_app_info{sync_status="Unknown"}) > 0'';
            "for" = "30m";
            labels = phoneWarn;
            annotations = {
              summary = "Argo CD cannot compare {{ $value }} application(s) with git";
              description = "{{ $value }} Argo CD applications have had an Unknown sync status for over 30 minutes, so merges are not applied. If it is all of them, the repo-server can't reach the git repository: `kubectl --context default -n argocd logs deploy/argo-cd-argocd-repo-server --since=1h`.";
            };
          }
          {
            alert = "ArgoCDMetricsAbsent";
            expr = "absent(argocd_app_info)";
            "for" = "15m";
            labels = phoneWarn;
            annotations = {
              summary = "Argo CD's application metrics are missing";
              description = "VictoriaMetrics has had no argocd_app_info for over 15 minutes, so none of the other Argo CD alerts can fire. Check the application controller: `kubectl --context default -n argocd get pods`.";
            };
          }
        ];
      }
    ];
  };

  # Exportarr (HOM-268): the yarr *arr stack, scraped as job=exportarr with an
  # `app` label per exporter (_scrapes.nix). Native only, like Backups: no
  # PrometheusRule twin. Exportarr v2.3.0 serves /metrics with
  # promhttp.HandlerOpts{} (HTTPErrorOnError): an unreachable app makes a
  # collector emit an InvalidMetric, the scrape returns 500 and up==0 — so
  # ExportarrDown covers the exporter pod AND the app. A v3 bump changes this
  # (200 plus per-collector error gauges) and needs these rules revisited.
  # Bazarr is not exported (its key is in no Secret); the regexes simply match
  # nothing for it until it is.
  vm-exportarr =
    let
      sel = ''job="exportarr"'';
      # Indexer failures page once, via ProwlarrIndexerUnavailable: exclude the
      # two health sources that feed it (v2.3.0 prowlarr.go
      # UnavailableIndexerEmitter). Sonarr/Radarr/Lidarr raise the same indexer
      # sources; Prowlarr manages the stack's indexers, so exclude them there
      # too rather than page per app for one bad indexer.
      # AllowedHostsCheck is a standing setup hint, not a fault: it would page for ever.
      healthSel = ''{__name__=~"(sonarr|radarr|lidarr|prowlarr)_system_health_issues",${sel},source!~"IndexerStatusCheck|IndexerLongTermStatusCheck|AllowedHostsCheck"}'';
      rootfolderSel = ''{__name__=~"(sonarr|radarr|lidarr)_rootfolder_freespace_bytes",${sel}}'';
      runbook = ''docs/manual.md "Exportarr alerts (HOM-268)"'';
    in
    {
      metadata = meta;
      spec.groups = [
        {
          name = "exportarr.availability";
          rules = [
            {
              alert = "ExportarrDown";
              expr = "up{${sel}} == 0";
              "for" = "15m";
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.app }}: exportarr scrape is failing";
                description = "The scrape of the {{ $labels.app }} exporter (job=exportarr) has failed for over 15 minutes. Exportarr v2.3.0 returns HTTP 500 when it cannot reach the app, so either the exporter pod is down or the app itself is unreachable. Check `kubectl --context default -n yarr get pods -l app=exportarr-{{ $labels.app }}` and the app's own pod, then `kubectl --context default -n yarr logs deploy/exportarr-{{ $labels.app }}`; ${runbook}.";
              };
            }
          ];
        }
        {
          name = "exportarr.health";
          rules = [
            {
              alert = "ArrHealthIssues";
              expr = "sum by (app) (${healthSel}) > 0";
              "for" = "30m";
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.app }}: health checks are failing";
                description = "{{ $labels.app }} has reported {{ $value }} health issue(s) for over 30 minutes. Open the app's System > Status page to read them (download client unreachable, failing connections, ...). Indexer health sources are excluded here: indexer failures page once via ProwlarrIndexerUnavailable; ${runbook}.";
              };
            }
            {
              alert = "ProwlarrIndexerUnavailable";
              expr = "prowlarr_indexer_unavailable{${sel}} == 1";
              "for" = "30m";
              labels = phoneWarn;
              annotations = {
                summary = "prowlarr: indexer {{ $labels.indexer }} is unavailable";
                description = "Prowlarr has marked indexer {{ $labels.indexer }} unavailable after repeated errors, for over 30 minutes: searches through it fail. Check the indexer's site and credentials, and Prowlarr's System > Status page; ${runbook}.";
              };
            }
          ];
        }
        {
          name = "exportarr.queue";
          rules = [
            {
              alert = "SabnzbdQueueStalled";
              # The three gauges share one target's labels, so plain `and`
              # matches them; `paused == 0` keeps an intentional pause quiet.
              expr = "sabnzbd_queue_length{${sel}} > 0 and sabnzbd_speed_bps{${sel}} == 0 and sabnzbd_paused{${sel}} == 0";
              "for" = "30m";
              labels = phoneWarn;
              annotations = {
                summary = "sabnzbd: queue is stalled";
                description = "SABnzbd has {{ $value }} item(s) in the queue but has downloaded at 0 B/s for over 30 minutes, and is not paused: the queue is stuck. Check the Usenet servers (Settings > Servers), the host's network, and `kubectl --context default -n yarr logs deploy/sabnzbd`; ${runbook}.";
              };
            }
          ];
        }
        {
          name = "exportarr.storage";
          rules = [
            {
              alert = "ArrRootFolderLowSpace";
              # 500 GiB: the NAS has terabytes free and one download batch is
              # large. v2.3.0 has no diskspace totals, so this is free bytes,
              # not a ratio. The root folders sit on the manjaca NFS share,
              # which no node-exporter or PVC alert covers.
              expr = "${rootfolderSel} < 536870912000";
              "for" = "30m";
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.app }}: root folder {{ $labels.path }} is under 500 GiB free";
                description = "Root folder {{ $labels.path }} has been under 500 GiB free for over 30 minutes. The root folders sit on the manjaca NFS share (/volume1/data), whose free space no other alert watches and every app shares. Clean up or grow the share before downloads fail; ${runbook}.";
              };
            }
          ];
        }
      ];
    };

  vm-forge-collab-audit = {
    metadata = meta;
    spec.groups = [
      {
        name = "forge-collab-audit.units";
        rules = [
          {
            alert = "ForgeWriteAuditFailed";
            expr = ''node_systemd_unit_state{job="cerberus-node",name="forge-collab-audit.service",state="failed"} == 1'';
            "for" = "10m";
            labels = phoneWarn;
            annotations = {
              summary = "The forge write-access audit failed on cerberus";
              description = "forge-collab-audit.service is failed on {{ $labels.instance }}. `journalctl -u forge-collab-audit` on cerberus says why; `sudo systemctl start forge-collab-audit` re-checks.";
            };
          }
          {
            alert = "ForgeWriteAuditStale";
            expr = ''time() - node_systemd_timer_last_trigger_seconds{job="cerberus-node",name="forge-collab-audit.timer"} > 50 * 3600'';
            "for" = "1h";
            labels = phoneWarn;
            annotations = {
              summary = "The forge write-access audit has not run for two days";
              description = "forge-collab-audit.timer on {{ $labels.instance }} last fired {{ $value | humanizeDuration }} ago; it should fire daily. `systemctl list-timers forge-collab-audit` on cerberus.";
            };
          }
        ];
      }
    ];
  };

  vm-garage = {
    metadata = meta;
    spec.groups = [
      {
        name = "garage.cluster";
        rules = [
          {
            alert = "GarageClusterUnavailable";
            expr = "min by (garage_cluster) (cluster_available{${garageSel}}) == 0";
            "for" = "1m";
            labels.severity = "critical";
            annotations = {
              summary = "Garage cluster {{ $labels.garage_cluster }} is unavailable";
              description = "cluster_available has been 0 for over a minute: the cluster lost quorum and is refusing reads/writes.";
            };
          }
          {
            alert = "GarageClusterUnhealthy";
            expr = "min by (garage_cluster) (cluster_healthy{${garageSel}}) == 0";
            "for" = "3m";
            labels.severity = "critical";
            annotations = {
              summary = "Garage cluster {{ $labels.garage_cluster }} reports unhealthy";
              description = "cluster_healthy has been 0 for over 3 minutes. The cluster still serves requests but is degraded.";
            };
          }
          {
            alert = "GarageStorageNodesMissing";
            expr = ''
              (
                min by (garage_cluster) (cluster_connected_nodes{${garageSel}})
                <
                min by (garage_cluster) (garage_replication_factor{${garageSel}})
              )
              or
              (
                min by (garage_cluster) (cluster_storage_nodes_ok{${garageSel}})
                <
                min by (garage_cluster) (garage_replication_factor{${garageSel}})
              )
            '';
            "for" = "5m";
            labels.severity = "critical";
            annotations = {
              summary = "Garage cluster {{ $labels.garage_cluster }} has fewer than {{ $value }} storage nodes available";
              description = "cluster_connected_nodes or cluster_storage_nodes_ok has been below garage_replication_factor for over 5 minutes.";
            };
          }
          {
            alert = "GaragePartitionsWithoutQuorum";
            expr = ''
              min by (garage_cluster) (cluster_partitions_quorum{${garageSel}})
              <
              min by (garage_cluster) (cluster_partitions{${garageSel}})
            '';
            "for" = "5m";
            labels.severity = "critical";
            annotations = {
              summary = "Garage cluster {{ $labels.garage_cluster }} has partitions without quorum";
              description = "cluster_partitions_quorum < cluster_partitions for over 5 minutes ({{ $value }} partitions in quorum).";
            };
          }
          {
            alert = "GaragePartitionsUnderReplicated";
            expr = ''
              min by (garage_cluster) (cluster_partitions_all_ok{${garageSel}})
              <
              min by (garage_cluster) (cluster_partitions{${garageSel}})
            '';
            "for" = "15m";
            labels.severity = "warning";
            annotations = {
              summary = "Garage cluster {{ $labels.garage_cluster }} has under-replicated partitions";
              description = "cluster_partitions_all_ok < cluster_partitions for over 15 minutes: quorum is one node loss away.";
            };
          }
        ];
      }
      {
        name = "garage.scrape";
        rules = [
          {
            alert = "GarageTargetDown";
            expr = "up{${garageSel}} == 0";
            "for" = "5m";
            labels.severity = "critical";
            annotations = {
              summary = "Garage admin endpoint {{ $labels.pod }} ({{ $labels.garage_cluster }}) is down";
              description = "The scrape of /metrics on admin port 3903 has failed for over 5 minutes.";
            };
          }
          {
            alert = "GarageClusterNotScraped";
            expr = "count by (garage_cluster) (up{${garageSel}}) < 3";
            "for" = "15m";
            labels.severity = "warning";
            annotations = {
              summary = "Garage cluster {{ $labels.garage_cluster }} is not fully scraped";
              description = "Fewer than 3 Garage admin targets are present for this cluster for over 15 minutes ({{ $value }} seen).";
            };
          }
        ];
      }
      {
        name = "garage.storage";
        rules = [
          {
            alert = "GarageDiskCapacityHigh";
            expr = ''
              1 -
              min by (garage_cluster, instance, pod, node) (
                garage_local_disk_avail{${garageSel}}
                /
                garage_local_disk_total{${garageSel}}
              ) > 0.85
            '';
            "for" = "15m";
            labels.severity = "warning";
            annotations = {
              summary = "Garage node {{ $labels.pod }} ({{ $labels.garage_cluster }}) is over 85% full";
              description = "The most-used filesystem on this storage node has been above 85% for over 15 minutes ({{ $value }} used).";
            };
          }
          {
            alert = "GarageDiskAlmostFull";
            expr = ''
              1 -
              min by (garage_cluster, instance, pod, node) (
                garage_local_disk_avail{${garageSel}}
                /
                garage_local_disk_total{${garageSel}}
              ) > 0.95
            '';
            "for" = "10m";
            labels.severity = "critical";
            annotations = {
              summary = "Garage node {{ $labels.pod }} ({{ $labels.garage_cluster }}) is over 95% full";
              description = "Above 95% used for over 10 minutes ({{ $value }}). Writes start failing and a full metadata volume takes the node out of the cluster.";
            };
          }
          {
            alert = "GarageBlockResyncErrors";
            expr = "max by (garage_cluster) (block_resync_errored_blocks{${garageSel}}) > 0";
            "for" = "10m";
            labels.severity = "critical";
            annotations = {
              summary = "Garage cluster {{ $labels.garage_cluster }} has block resync errors";
              description = "block_resync_errored_blocks has been non-zero for over 10 minutes ({{ $value }} blocks).";
            };
          }
          {
            alert = "GarageResyncQueueStalled";
            expr = ''
              (block_resync_queue_length{${garageSel}} > 0)
              and
              (increase(block_resync_counter{${garageSel}}[1h]) < 1)
            '';
            "for" = "10m";
            labels.severity = "warning";
            annotations = {
              summary = "Garage node {{ $labels.pod }} ({{ $labels.garage_cluster }}) has a stalled resync queue";
              description = "block_resync_queue_length has been non-empty with fewer than one completed resync in the last hour ({{ $value }} blocks queued).";
            };
          }
        ];
      }
      {
        name = "garage.bucket";
        rules = [
          {
            alert = "GarageBucketQuotaNearing";
            expr = ''
              max by (namespace, bucket)
                (garage_operator_bucket_quota_size_utilization_ratio{bucket=~"sccache|sccache-ci"})
              > 0.85
            '';
            "for" = "15m";
            labels = {
              severity = "warning";
              garage_cluster = "garage-main";
            };
            annotations = {
              summary = "Garage bucket {{ $labels.bucket }} ({{ $labels.garage_cluster }}) is above 85% of its size quota";
              description = "garage_operator_bucket_quota_size_utilization_ratio has been above 0.85 for over 15 minutes ({{ $value }} of quota used).";
            };
          }
        ];
      }
      {
        name = "garage.census";
        rules = [
          {
            alert = "GarageDataMarkerMissing";
            expr = "${garageBound "garage_census_marker_present"} == 0";
            "for" = "1m";
            labels.severity = "critical";
            annotations = {
              summary = "Garage data directory {{ $labels.persistentvolumeclaim }} ({{ $labels.garage_cluster }}) has lost its garage-marker";
              description = "The garage-marker file is gone from a live data directory of {{ $labels.garage_cluster }}. Do not restart the node before restoring the marker and running `garage repair --yes blocks`.";
            };
          }
          {
            alert = "GarageBlockCountDivergence";
            expr = ''
              (
                max by (garage_cluster) (${censusBlocks})
                -
                min by (garage_cluster) (${censusBlocks})
              )
              /
              max by (garage_cluster) (${censusBlocks})
              > 0.01
            '';
            "for" = "40m";
            labels.severity = "warning";
            annotations = {
              summary = "Garage cluster {{ $labels.garage_cluster }} nodes hold different numbers of blocks";
              description = "With replication factor 3 every node holds every block, but the nodes' block counts have differed by more than 1% for over 40 minutes ({{ $value | humanizePercentage }}).";
            };
          }
          {
            alert = "GarageBlockCensusIncomplete";
            expr = ''
              (time() - min by (garage_cluster) (garage_census_last_scan_timestamp_seconds{${garageSel}}) > 3600)
              or
              absent(garage_census_last_scan_timestamp_seconds{garage_cluster="garage-backup"})
              or
              absent(garage_census_last_scan_timestamp_seconds{garage_cluster="garage-main"})
              or
              (count by (garage_cluster) (${censusBlocks}) < 3)
            '';
            "for" = "40m";
            labels.severity = "warning";
            annotations = {
              summary = "The {{ $labels.garage_cluster }} block census is stale or missing a node";
              description = "The census has not finished a scan in over an hour, or has fewer than 3 live data directories to report.";
            };
          }
        ];
      }
    ];
  };

  # Backups (docs/manual.md "Backups", HOM-24). Native only: there is no PrometheusRule
  # twin, so this set is not in _rule-overrides.json `custom_crs`.
  #
  # Sources, all textfile metrics on clan machines' node exporters (`<host>-node`):
  #   - borgbackup_* from each client's borg job (modules/rites/_borgbackup-client.nix),
  #     clients listed in cartographa `backup.clients`;
  #   - koofr_sync_* from the NAS container's Koofr sync, copied in by
  #     `backup.koofrStatus.reader` (modules/rites/borg-nas.nix).
  #
  # Each pair is failed (a run went wrong), stale (nothing good for 30 h, which also
  # catches a job that stopped running), and missing (never reported: not deployed,
  # a reboot without persistence, the reader not reading). Missing waits 26 h, so
  # rules that land before a machine's first nightly run don't page.
  vm-backups =
    let
      inherit (cartographa.backup) clients cerberusDatabases koofrStatus;
      clientNames = builtins.attrNames clients;
      clientCount = toString (builtins.length clientNames);
      # RKE2 nodes have no NixOS node_exporter: the cluster's DaemonSet reads
      # their textfile metrics under job="node-exporter" with a node label,
      # while every other client is scraped as job="<host>-node"
      # (modules/rites/node-exporter.nix, _scrapes.nix).
      rke2Clients = builtins.filter (
        name: builtins.elem "taghmata" (machines.${name}.tags or [ ])
      ) clientNames;
      # Only the fabricators write etcd snapshots, so only they report the two
      # etcd_snapshot_backup_* series (modules/taghmata/rke2/etcd-snapshot-backup.nix).
      # Intersected with the clients, so a new control-plane node is alerted on
      # once it is enrolled (the module asserts it is).
      fabricatorClients = builtins.filter (
        name: builtins.elem "fabricator" (machines.${name}.tags or [ ])
      ) clientNames;
      job = host: ''job="${nodeJob host}"'';
      rke2Job = host: ''job="node-exporter",node="${host}"'';
      clientJob = host: if builtins.elem host rke2Clients then rke2Job host else job host;
      staleSeconds = toString (30 * 3600);
      restore = "docs/manual.md \"Backups\"";
    in
    {
      metadata = meta;
      spec.groups = [
        {
          name = "backups.borg";
          rules = [
            {
              alert = "BorgBackupFailed";
              # The metric covers borg itself; the unit state also covers a failed
              # pre-backup command (e.g. a SQLite copy), after which borg never ran,
              # and a run stopped by a timeout. `max by (instance)`: one alert per
              # machine, not one per branch (their label sets differ).
              expr = ''max by (instance) (borgbackup_last_exit_status != 0 or node_systemd_unit_state{name="borgbackup-job-nas.service",state="failed"} == 1)'';
              "for" = "5m";
              labels = phoneWarn;
              annotations = {
                summary = "A nightly borg backup failed on {{ $labels.instance }}";
                description = "The last borgbackup-job-nas run on {{ $labels.instance }} failed. `journalctl -u borgbackup-job-nas` there says why: a pre-backup command (SQLite copy, service stop), the NAS container unreachable (port ${toString cartographa.backup.nas.port}), a lock held past 15 min by the Koofr sync, a timeout (pre-backup 30 min, borg 3 h: a stalled NAS), or the repository. Fix, then `systemctl start borgbackup-job-nas`. See ${restore}.";
              };
            }
            {
              alert = "BorgBackupStale";
              expr = "time() - borgbackup_last_success_timestamp_seconds > ${staleSeconds}";
              "for" = "30m";
              labels = phoneWarn;
              annotations = {
                summary = "No successful borg backup from {{ $labels.instance }} for 30 hours";
                description = "{{ $labels.instance }} last backed up successfully more than 30 hours ago. Either its job keeps failing (see BorgBackupFailed) or it no longer runs: `systemctl list-timers borgbackup-job-nas` on {{ $labels.instance }}.";
              };
            }
            {
              # borg only warns about a backup path that does not exist, and the
              # job ignores warnings (modules/rites/_borgbackup-client.nix), so the
              # run counts as a success without it.
              alert = "BorgBackupPathMissing";
              expr = "borgbackup_missing_paths > 0";
              "for" = "5m";
              labels = phoneWarn;
              annotations = {
                summary = "{{ $value }} backup folder(s) missing on {{ $labels.instance }}";
                description = "The last borg run on {{ $labels.instance }} could not find {{ $value }} of its clan.core.state folders, so the archive lacks them although the run succeeded. `journalctl -u borgbackup-job-nas | grep 'does not exist'` there names them: a service that moved its data, or a typo in a new state.";
              };
            }
          ]
          ++ map (host: {
            alert = "BorgBackupMissing";
            expr = "absent(borgbackup_last_success_timestamp_seconds{${clientJob host}})";
            "for" = "26h";
            labels = phoneWarn // {
              instance = host;
            };
            annotations = {
              summary = "${host} has never reported a successful borg backup";
              description = "${host} is a backup client (cartographa backup.clients) but its node exporter has no borgbackup_last_success_timestamp_seconds: not deployed with the backup yet, its vars not generated, the textfile directory not persisted, or no run has ever succeeded. `systemctl status borgbackup-job-nas` on ${host}.";
            };
          }) clientNames;
        }
        {
          # HOM-163 PR 2: the etcd half of the fabricators' backup. RKE2 writes
          # a snapshot every 12 h into /var/lib/rancher/rke2/server/db/snapshots;
          # the fabricator's borg job archives the newest one and only then
          # rewrites etcd-snapshot-backup.prom (never after a failure), so the
          # metric's value is the age of the last snapshot that actually left
          # the node.
          name = "backups.etcd";
          rules =
            map (host: {
              alert = "EtcdSnapshotOffNodeStale";
              # 26 h, not the 12 h snapshot interval: a job that fails once, a
              # NAS outage, or a machine deployed the day before its first run
              # would otherwise page immediately. A second missed cycle pages.
              expr = "time() - etcd_snapshot_backup_newest_timestamp_seconds{${rke2Job host}} > 26 * 3600";
              "for" = "30m";
              labels = phoneWarn;
              annotations = {
                summary = "The newest etcd snapshot off ${host} is more than 26 hours old";
                description = "The newest etcd snapshot in ${host}'s last successful borg archive was already older than 26 hours, so either RKE2 stopped writing snapshots (disk full, etcd unhealthy, its snapshot schedule changed) or the job has not archived a fresh one since. The metric is written only after a successful run, so a failing job shows here as well as in BorgBackupFailed. Check `ls -lh /var/lib/rancher/rke2/server/db/snapshots` on ${host} and `journalctl -u borgbackup-job-nas` there. See ${restore}.";
              };
            }) fabricatorClients
            ++ map (host: {
              alert = "EtcdSnapshotBackupMissing";
              expr = "absent(etcd_snapshot_backup_newest_timestamp_seconds{${rke2Job host}})";
              "for" = "2h";
              labels = phoneWarn // {
                instance = host;
              };
              annotations = {
                summary = "${host} has never reported a successful etcd snapshot backup";
                description = "${host} is a fabricator and a backup client (cartographa backup.clients), but the cluster node exporter has no etcd_snapshot_backup_newest_timestamp_seconds for it: the etcd snapshot module is not deployed there, its pre-check failed every run (the .prom is written only after a successful archive), the textfile directory is gone, or the cluster node-exporter DaemonSet no longer reads it. `journalctl -u borgbackup-job-nas` and `ls -lh /var/lib/rancher/rke2/server/db/snapshots` on ${host}. See ${restore}.";
              };
            }) fabricatorClients;
        }
        {
          # HOM-249: cerberus's active PostgreSQL dumps (/mnt/nas/postgres_backup/manjo),
          # checked by pg_restore --list in borgbackup-job-nas's preHook, with
          # the results recorded only after a successful archive.
          name = "backups.postgresql";
          rules = [
            {
              alert = "PostgresqlBackupDumpInvalid";
              expr = "postgresql_backup_dump_ok == 0";
              "for" = "30m";
              labels = phoneWarn;
              annotations = {
                summary = "The cerberus PostgreSQL dump for {{ $labels.database }} failed its backup check";
                description = "In the last successful borg run on cerberus, the newest scheduled dump for {{ $labels.database }} was missing, at least 26 hours old, or unreadable by pg_restore --list. Borg still ran. Check `systemctl status postgresqlBackup-{{ $labels.database }}` and `journalctl -u borgbackup-job-nas` on cerberus. See ${restore}.";
              };
            }
            {
              alert = "PostgresqlBackupOffHostStale";
              expr = "time() - postgresql_backup_newest_timestamp_seconds{${cerberusSel}} > ${staleSeconds}";
              "for" = "30m";
              labels = phoneWarn;
              annotations = {
                summary = "The newest archived cerberus PostgreSQL dump for {{ $labels.database }} is more than 30 hours old";
                description = "The newest {{ $labels.database }} pg_dump in cerberus's last successful borg archive was already older than 30 hours, so either postgresqlBackup-{{ $labels.database }}.service stopped writing fresh dumps to /mnt/nas/postgres_backup/manjo or borgbackup-job-nas on cerberus has not archived one since. The metric is written only after a successful borg run, so a failing job shows here as well as in BorgBackupFailed. Check `systemctl status postgresqlBackup-{{ $labels.database }}` and `journalctl -u borgbackup-job-nas` on cerberus. See ${restore}.";
              };
            }
          ]
          ++ map (db: {
            alert = "PostgresqlBackupMissing";
            expr = ''absent(postgresql_backup_newest_timestamp_seconds{${cerberusSel},database="${db}"})'';
            "for" = "26h";
            labels = phoneWarn // {
              instance = "cerberus";
              database = db;
            };
            annotations = {
              summary = "cerberus is not reporting a verified archived PostgreSQL dump for ${db}";
              description = "cerberus exports no postgresql_backup_newest_timestamp_seconds for database ${db} (cartographa backup.cerberusDatabases): the backup metrics are not deployed, no Borg run has succeeded, or the pre-check for ${db} failed during the last successful run. Check `journalctl -u borgbackup-job-nas` and `ls -lh /mnt/nas/postgres_backup/manjo/${db}-*.dump` on cerberus. See ${restore}.";
            };
          }) cerberusDatabases;
        }
        (
          # HOM-251: garage-backup's metadata snapshot, staged and archived by
          # the borg job of each `backup.garageMetadataHosts` machine
          # (modules/taghmata/rke2/garage-metadata-backup.nix). An RKE2 node, so
          # the DaemonSet scrape (job="node-exporter", node=<host>). Fail-soft:
          # a failed staging check archives the previous copy and reports
          # garage_metadata_backup_ok 0, and the .prom is rewritten only after a
          # successful archive.
          let
            garageHosts = cartographa.backup.garageMetadataHosts;
            garageRestore = "docs/manual.md \"Garage-backup metadata restore (HOM-251)\"";
          in
          {
            name = "backups.garage";
            rules =
              map (host: {
                alert = "GarageMetadataSnapshotOffNodeStale";
                # 32 h: a snapshot is up to 7.2 h old when archived (6 h interval,
                # Garage's +20% jitter) and the next run is 12 h later, so 19.2 h
                # is normal and one missed run (31.2 h) does not page; a second
                # one does.
                expr = "time() - garage_metadata_backup_snapshot_timestamp_seconds{${rke2Job host}} > 32 * 3600";
                "for" = "30m";
                labels = phoneWarn;
                annotations = {
                  summary = "The newest garage-backup metadata snapshot off ${host} is more than 32 hours old";
                  description = "The garage-backup metadata snapshot in ${host}'s last successful borg archive started more than 32 hours ago. Either Garage stopped writing snapshots (the storage pod restarting more often than every 3 h, a full disk), the staging check keeps rejecting them (GarageMetadataSnapshotInvalid), or borg has not succeeded since (BorgBackupFailed). Check `ls -l /mnt/storage/garage/pvc-*_garage-operator_metadata-garage-backup-*/snapshots` and `journalctl -u borgbackup-job-nas | grep garage-meta-stage` on ${host}. See ${garageRestore}.";
                };
              }) garageHosts
              ++ map (host: {
                alert = "GarageMetadataSnapshotInvalid";
                expr = "garage_metadata_backup_ok{${rke2Job host}} == 0";
                "for" = "30m";
                labels = phoneWarn;
                annotations = {
                  summary = "${host}'s last borg run archived no fresh garage-backup metadata snapshot";
                  description = "In ${host}'s last successful borg run, staging the newest garage-backup metadata snapshot failed, so the archive holds the previous staged copy, if any. Causes: no or several garage-backup metadata PV directories under /mnt/storage/garage, no complete snapshot, the newest complete one older than 15 h or under 1 MiB, a failed quick_check, or no node_key. `journalctl -u borgbackup-job-nas | grep garage-meta-stage` on ${host} names it. See ${garageRestore}.";
                };
              }) garageHosts
              ++ map (host: {
                alert = "GarageMetadataBackupMissing";
                expr = "absent(garage_metadata_backup_snapshot_timestamp_seconds{${rke2Job host}})";
                # As BorgBackupMissing: the first run is up to 12 h after a deploy.
                "for" = "26h";
                labels = phoneWarn // {
                  instance = host;
                };
                annotations = {
                  summary = "${host} has never reported an archived garage-backup metadata snapshot";
                  description = "${host} is in cartographa backup.garageMetadataHosts, but the cluster node exporter has no garage_metadata_backup_snapshot_timestamp_seconds for it: the module is not deployed there, no borg run has succeeded since, staging has never succeeded (see GarageMetadataSnapshotInvalid), or the textfile directory is not read. `journalctl -u borgbackup-job-nas` and `ls -l /mnt/storage/garage-metadata-backup-staging/current` on ${host}. See ${garageRestore}.";
                };
              }) garageHosts;
          }
        )
        (
          # The chosen apps' Longhorn backups, archived by one node's borg job
          # (modules/taghmata/rke2/longhorn-offsite-backup.nix). The timestamp is
          # the backup's own, and only moves when it was copied in full and the
          # archive succeeded, so Stale covers every kind of failure.
          let
            inherit (cartographa.backup.longhornOffsite) host include;
            section = "docs/manual.md \"App volumes off-site\"";
          in
          {
            name = "backups.longhorn-offsite";
            rules = [
              {
                alert = "LonghornOffsiteBackupStale";
                # 48 h: the 02:00 UTC backup is archived around noon and replaced
                # a day later, at up to 34 h. One missed run (46 h) does not page.
                expr = "time() - longhorn_offsite_backup_timestamp_seconds{${rke2Job host}} > 48 * 3600";
                "for" = "30m";
                labels = phoneWarn;
                annotations = {
                  summary = "The off-site copy of {{ $labels.volume }} is more than 48 hours old";
                  description = "The Longhorn backup of {{ $labels.volume }} in ${host}'s last successful borg archive is more than 48 hours old. Either Longhorn stopped backing it up, the copy from the NAS fails, or borg has not succeeded since (BorgBackupFailed). `journalctl -u borgbackup-job-nas | grep longhorn` on ${host} names it. See ${section}.";
                };
              }
              {
                alert = "LonghornOffsiteVolumeUnclassified";
                expr = "longhorn_offsite_unclassified{${rke2Job host}} == 1";
                "for" = "1h";
                labels = phoneWarn;
                annotations = {
                  summary = "{{ $labels.volume }} is not copied off-site, and nobody decided that";
                  description = "The volume {{ $labels.volume }} has Longhorn backups on the NAS but is in neither list of backup.longhornOffsite (modules/cartographa/_chart.nix). Add it to include or skip and deploy ${host}. See ${section}.";
                };
              }
            ]
            ++ map (volume: {
              alert = "LonghornOffsiteBackupMissing";
              expr = "absent(longhorn_offsite_backup_timestamp_seconds{${rke2Job host},volume=\"${volume}\"})";
              # As BorgBackupMissing: the first run is up to 12 h after a deploy.
              "for" = "26h";
              labels = phoneWarn // {
                instance = host;
              };
              annotations = {
                summary = "${volume} has never been copied off-site";
                description = "${volume} is in backup.longhornOffsite.include, but ${host} reports no archived Longhorn backup of it: ${host} is not deployed, the PVC has another name, Longhorn does not back it up, or the copy has never succeeded. `journalctl -u borgbackup-job-nas | grep longhorn` on ${host} names it. See ${section}.";
              };
            }) include;
          }
        )
        {
          name = "backups.koofr";
          rules = [
            {
              alert = "KoofrSyncFailed";
              expr = "koofr_sync_last_exit_status != 0";
              "for" = "5m";
              labels = phoneWarn;
              annotations = {
                summary = "The nightly copy of the NAS backups to Koofr failed";
                description = "The Koofr sync in the NAS's borg-nas container did not copy every repository. Its log is /volume1/borg/logs/koofr-sync-<date>.log on the NAS. 'borg check FAILED' means a damaged repository on the NAS, which was deliberately not copied: follow docs/manual.md \"Backups\" > \"Koofr sync failed\" and never start with `--repair`. Otherwise rerun with `docker exec borg-nas koofr-sync` (DSM, as root). See ${restore}.";
              };
            }
            {
              # The sync only fails when it finds no repository at all; one
              # repository gone (deleted, or its config lost) shows only here.
              alert = "KoofrSyncRepositoryMissing";
              expr = "koofr_sync_repositories < ${clientCount}";
              "for" = "1h";
              labels = phoneWarn;
              annotations = {
                summary = "The Koofr sync found {{ $value }} borg repositories, expected ${clientCount}";
                description = "The last Koofr sync found fewer repositories under /volume1/borg/repos on the NAS than there are backup clients (cartographa backup.clients: ${builtins.concatStringsSep ", " clientNames}). A client that has never backed up has no repository yet; otherwise one was deleted or lost its config. The last copy of a deleted one stays on Koofr (koofr:borg/<machine>); if a new repository replaces it, the next sync moves the old files to koofr:borg-old/<date> for 30 days. See ${restore}.";
              };
            }
            {
              alert = "KoofrSyncStale";
              expr = "time() - koofr_sync_last_success_timestamp_seconds > ${staleSeconds}";
              "for" = "30m";
              labels = phoneWarn;
              annotations = {
                summary = "No successful Koofr sync for 30 hours";
                description = "The off-site copy is more than 30 hours old. Either the sync keeps failing (see KoofrSyncFailed), the DSM Task Scheduler job no longer runs, the container is down, or ${koofrStatus.reader} cannot read ${koofrStatus.mountPoint}/${koofrStatus.subdir}/${koofrStatus.file} (`systemctl status koofr-sync-status` there).";
              };
            }
            {
              alert = "KoofrSyncMissing";
              expr = "absent(koofr_sync_last_success_timestamp_seconds{${job koofrStatus.reader}})";
              "for" = "26h";
              labels = phoneWarn // {
                instance = koofrStatus.reader;
              };
              annotations = {
                summary = "The Koofr sync has never reported success";
                description = "${koofrStatus.reader} exports no koofr_sync_last_success_timestamp_seconds: the sync never succeeded, it writes its status elsewhere than ${koofrStatus.share}/${koofrStatus.subdir}, or koofr-sync-status.service on ${koofrStatus.reader} fails.";
              };
            }
            {
              alert = "KoofrQuotaHigh";
              expr = "koofr_sync_used_bytes / koofr_sync_total_bytes > 0.8";
              "for" = "1h";
              labels = phoneWarn;
              annotations = {
                summary = "Koofr is {{ $value | humanizePercentage }} full";
                description = "The off-site copy is near the Koofr quota. Append-only repositories only grow until the NAS compacts them (${restore}, \"Growth and compaction\"); koofr:borg-old holds 30 days of superseded files.";
              };
            }
          ];
        }
        {
          # HOM-304: per-repository stats, collected on each client right after a
          # good backup (modules/rites/_borgbackup-client.nix) because only the
          # client holds the repokey. The textfile is scraped continuously, so the
          # series are continuous and `offset 2d` reads the value two days ago; for
          # a repository younger than two days the offset side is empty and the
          # comparison yields nothing, so the initial seed does not page. The
          # deduplicated size is that of the archives borg lists: it falls when prune
          # removes archives, while the repository on the NAS does not shrink until
          # it is compacted. Growth thresholds sit far above the normal growth in
          # "Growth and compaction".
          name = "backups.repo";
          rules =
            let
              gib = 1024 * 1024 * 1024;
              size = host: "borgbackup_repo_deduplicated_size_bytes{${clientJob host}}";
              count = host: "borgbackup_repo_archives{${clientJob host}}";
            in
            map (host: {
              alert = "BorgRepoGrowingFast";
              expr = "${size host} - (${size host} offset 2d) > ${toString (5 * gib)}";
              "for" = "1h";
              labels = phoneWarn;
              annotations = {
                summary = "${host}'s borg repository grew unusually fast";
                description = "The deduplicated size of ${host}'s borg repository grew by more than 5 GiB in two days. Something big entered a backup: a new large state folder, a dump that stopped deduplicating, or logs. Normal growth is well under 1 GiB a day (${restore}, \"Growth and compaction\"). Check what the newest archives added with `borg-job-nas list` and `journalctl -u borgbackup-job-nas` on ${host}.";
              };
            }) clientNames
            ++ map (host: {
              alert = "BorgRepoShrinking";
              # A collapse, not routine retention: more than half of the size two days
              # ago gone AND more than 1 GiB. The deduplicated size falls as prune
              # removes archives, so a small drop is normal.
              expr = "((${size host} offset 2d) - ${size host} > (${size host} offset 2d) / 2) and ((${size host} offset 2d) - ${size host} > ${toString (1 * gib)})";
              "for" = "1h";
              labels = phoneWarn;
              annotations = {
                summary = "${host}'s borg repository size collapsed";
                description = "More than half of the deduplicated size of the archives borg lists on ${host} disappeared in two days (and more than 1 GiB). This size falls when prune removes archives, so routine retention only drops a little; a collapse means most archives were removed, a mass prune or delete. The repository on the NAS does not shrink until it is compacted. Compare `borg-job-nas list` on ${host} with what retention should keep and read the NAS transactions log and snapshots before touching anything (${restore}, \"Growth and compaction\").";
              };
            }) clientNames
            ++ map (host: {
              alert = "BorgRepoArchiveCountFalling";
              expr = "(${count host} offset 2d) - ${count host} > 5";
              "for" = "1h";
              labels = phoneWarn;
              annotations = {
                summary = "${host}'s borg repository lost archives";
                description = "${host}'s borg repository has more than 5 fewer archives than two days ago, beyond normal retention churn. A deliberate `borg delete` plus prune can look routine in the transactions log. Compare `borg-job-nas list` on ${host} with what retention should keep and check the NAS snapshots (${restore}, \"Growth and compaction\").";
              };
            }) clientNames
            ++ map (host: {
              alert = "BorgRepoStatsStale";
              expr = "borgbackup_last_success_timestamp_seconds{${clientJob host}} - borgbackup_repo_last_archive_timestamp_seconds{${clientJob host}} > ${toString (2 * 86400)}";
              "for" = "30m";
              labels = phoneWarn;
              annotations = {
                summary = "${host}'s borg repository stats stopped being collected";
                description = "The newest archive in ${host}'s repository metrics is more than 2 days older than its last successful backup, so the per-repository stats stopped being collected although backups still succeed: `borg info`/`borg list` in the job's postHook keep failing (a held lock, a cache or key problem). The size and history panels for ${host} are stale. Check `journalctl -u borgbackup-job-nas | grep 'borg repo stats'` on ${host}. See ${restore}.";
              };
            }) clientNames;
        }
      ];
    };

  # CNPG restore tests (HOM-174), from kube-state-metrics' CronJob status:
  # lastSuccessfulTime is the last verified restore, and it outlives the Job.
  # A suspended test is off on purpose, so it is neither failed nor overdue; after
  # it is switched on it has 8 days, one weekly run and a day, before it can be
  # overdue. A test suspended for 30 days is reported as forgotten.
  vm-cnpg-restore-tests =
    let
      restoreTests = (import ../../datavault/restore-tests/_databases.nix).tests;
      sel = ''namespace="restore-tests"'';
      by = "max by (namespace, cronjob)";
      runbook = ''docs/manual.md "CNPG restore tests (HOM-174)"'';
    in
    {
      metadata = meta;
      spec.groups = [
        {
          name = "cnpg.restore-tests";
          rules = [
            {
              alert = "CNPGRestoreTestFailed";
              expr = ''
                (
                  ${by} (kube_cronjob_status_last_schedule_time{${sel}})
                  unless on (namespace, cronjob) (
                    ${by} (kube_cronjob_status_last_successful_time{${sel}})
                    >= on (namespace, cronjob)
                    ${by} (kube_cronjob_status_last_schedule_time{${sel}})
                  )
                )
                unless on (namespace, cronjob) (${by} (kube_cronjob_spec_suspend{${sel}}) == 1)
              '';
              # A run ends within an hour (activeDeadlineSeconds).
              "for" = "2h";
              labels = phoneWarn;
              annotations = {
                summary = "The backup restore of {{ $labels.cronjob }} failed";
                description = "The last scheduled run restored nothing, found bad data, or could not clean up, and no run has succeeded since. The backup may be unusable. Read the run's last lines in VictoriaLogs (namespace restore-tests), then run it again by hand: ${runbook}.";
              };
            }
            {
              alert = "CNPGRestoreTestOverdue";
              expr = ''
                (
                  (
                    time() - ${by} (kube_cronjob_status_last_successful_time{${sel}})
                    or on (namespace, cronjob)
                    time() - ${by} (kube_cronjob_created{${sel}})
                  ) > 15 * 86400
                )
                unless on (namespace, cronjob) (${by} (max_over_time(kube_cronjob_spec_suspend{${sel}}[8d])) == 1)
              '';
              "for" = "1h";
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.cronjob }} has not proven its backup for 15 days";
                description = "No successful restore for {{ $value | humanizeDuration }} (counted from the CronJob's creation if there never was one). It runs weekly, so at least two runs failed or never started. Check that lucius is up and has room, and run it by hand: ${runbook}.";
              };
            }
            {
              # No "0" sample in the 30 days that VMSingle keeps. The clock is that
              # history plus the CronJob's creation time, not the alert's `for`, so a
              # restart or a gap doesn't reset it. `min by`: every kube-state-metrics
              # pod has its own series, and a "0" in any of them counts.
              alert = "CNPGRestoreTestSuspended";
              expr = ''
                time() - ${by} (max_over_time(kube_cronjob_created{${sel}}[1d])) > 30 * 86400
                and on (namespace, cronjob)
                min by (namespace, cronjob) (min_over_time(kube_cronjob_spec_suspend{${sel}}[30d])) == 1
              '';
              "for" = "1h";
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.cronjob }} has been suspended for more than 30 days";
                description = "Nothing tests this backup and no other alert says so. Set `suspend = false` in apps/datavault/restore-tests/_databases.nix, or move the database to `exempt` with a reason: ${runbook}.";
              };
            }
          ]
          ++ map (name: {
            alert = "CNPGRestoreTestMissing";
            expr = ''absent(kube_cronjob_info{${sel},cronjob="restore-test-${name}"})'';
            "for" = "2h";
            labels = phoneWarn;
            annotations = {
              summary = "The restore test of ${name} doesn't exist in the cluster";
              description = "CronJob restore-tests/restore-test-${name} is not in the metrics, so nothing tests this backup. Check the restore-tests application in Argo CD: ${runbook}.";
            };
          }) (builtins.attrNames restoreTests);
        }
      ];
    };

  # Availability is checked independently by the prober. The logs filesystem
  # is already covered by LuciusDataDisk{HighUsage,AlmostFull} in _vm-health-rules.nix.
  vm-victoria-logs = {
    metadata = meta;
    spec.groups = [
      {
        name = "victoria-logs.ingestion";
        rules = [
          {
            alert = "VictoriaLogsIngestionErrors";
            expr = ''increase(vl_http_errors_total{job="${vlService}",namespace="${namespace}",path="/insert/native"}[10m]) > 0'';
            "for" = "5m";
            labels = phoneWarn;
            annotations = {
              summary = "VictoriaLogs is reporting native ingestion errors";
              description = "VLSingle failed to decode native ingestion requests over the last 10 minutes. Check the VLSingle and VLAgent logs.";
            };
          }
          {
            alert = "VictoriaLogsRowsDropped";
            expr = ''increase(vl_rows_dropped_total{job="${vlService}",namespace="${namespace}",reason!="debug"}[10m]) > 0'';
            "for" = "5m";
            labels = phoneWarn;
            annotations = {
              summary = "VictoriaLogs is dropping log rows ({{ $labels.reason }})";
              description = "VLSingle dropped log rows over the last 10 minutes. Check agent/source timestamps, field limits, and VLSingle logs.";
            };
          }
        ];
      }
    ];
  };

  # Etcd (RKE2's embedded etcd, scraped as job="etcd" by _scrapes.nix once
  # --etcd-expose-metrics=true binds it to 0.0.0.0:2381). Native only: there is
  # no PrometheusRule twin, so this set is not in _rule-overrides.json
  # `custom_crs`. Ported from the upstream etcd-mixin (etcd-io/etcd
  # contrib/mixin) and adapted: the member is named by the `node` label (the
  # scrape sets it to the hostname), quota thresholds lowered to page well
  # before the DB freezes, and severity/notify follow the other rules here.
  vm-etcd = {
    metadata = meta;
    spec.groups = [
      {
        name = "etcd.cluster";
        rules = [
          {
            alert = "etcdMembersDown";
            expr = ''count by (job) (up{job="etcd"} == 0) > 0'';
            "for" = "10m";
            labels = phoneWarn;
            annotations = {
              summary = "etcd has {{ $value }} member(s) down";
              description = "{{ $value }} etcd member(s) have not been scraped for 10 minutes (job=etcd). With 4 members quorum survives one down; two down takes the cluster down. Check `kubectl --context default get nodes -l role=control-plane`, `etcdctl endpoint health` from a healthy member, and `journalctl -u rke2-server` on the affected node(s).";
            };
          }
          {
            alert = "etcdNoLeader";
            expr = ''etcd_server_has_leader{job="etcd"} == 0'';
            "for" = "1m";
            labels.severity = "critical";
            annotations = {
              summary = "etcd member {{ $labels.node }} has no leader";
              description = "etcd_server_has_leader has been 0 on {{ $labels.node }} for 1 minute: the member cannot elect or reach a leader. This usually accompanies an etcd outage or a network partition, and the apiserver may already be failing. Check `etcdctl endpoint health` and `journalctl -u rke2-server` on {{ $labels.node }}.";
            };
          }
          {
            alert = "etcdHighNumberOfLeaderChanges";
            expr = ''increase(etcd_server_leader_changes_seen_total{job="etcd"}[15m]) >= 4'';
            "for" = "5m";
            labels = phoneWarn;
            annotations = {
              summary = "etcd has seen {{ $value }} leader changes in 15 minutes on {{ $labels.node }}";
              description = "Frequent elections are a sign of insufficient resources, high network latency, or disruption by other components. Check `etcdctl endpoint status -w table`, correlate with node load (the CI slots on luna/sol/terra), and the fsync/commit duration alerts.";
            };
          }
          {
            alert = "etcdHighFsyncDurations";
            expr = ''histogram_quantile(0.99, rate(etcd_disk_wal_fsync_duration_seconds_bucket{job="etcd"}[5m])) > 0.5'';
            "for" = "10m";
            labels = phoneWarn;
            annotations = {
              summary = "etcd WAL fsync p99 is {{ $value }}s on {{ $labels.node }}";
              description = "The 99th percentile WAL fsync duration has been above 0.5s for 10 minutes. Slow fsync means the datastore disk cannot keep up and etcd writes (hence the apiserver) stall. Check `iostat`, SMART, and `journalctl -u rke2-server` on {{ $labels.node }}.";
            };
          }
          {
            alert = "etcdHighFsyncDurations";
            expr = ''histogram_quantile(0.99, rate(etcd_disk_wal_fsync_duration_seconds_bucket{job="etcd"}[5m])) > 1'';
            "for" = "10m";
            labels.severity = "critical";
            annotations = {
              summary = "etcd WAL fsync p99 is {{ $value }}s on {{ $labels.node }}";
              description = "The 99th percentile WAL fsync duration has been above 1s for 10 minutes. The datastore disk is severely overloaded or failing; etcd and the apiserver will stall. Check `iostat`, SMART, and `journalctl -u rke2-server` on {{ $labels.node }}.";
            };
          }
          {
            alert = "etcdHighCommitDurations";
            expr = ''histogram_quantile(0.99, rate(etcd_disk_backend_commit_duration_seconds_bucket{job="etcd"}[5m])) > 0.25'';
            "for" = "10m";
            labels = phoneWarn;
            annotations = {
              summary = "etcd commit p99 is {{ $value }}s on {{ $labels.node }}";
              description = "The 99th percentile backend commit duration has been above 0.25s for 10 minutes. This is the same disk-pressure signature as slow fsync; check the datastore disk on {{ $labels.node }}.";
            };
          }
          {
            alert = "etcdDatabaseQuotaLowSpace";
            expr = ''(last_over_time(etcd_mvcc_db_total_size_in_bytes{job="etcd"}[5m]) / last_over_time(etcd_server_quota_backend_bytes{job="etcd"}[5m])) > 0.8'';
            "for" = "10m";
            labels = phoneWarn;
            annotations = {
              summary = "etcd database is over 80% of quota on {{ $labels.node }}";
              description = "etcd's database is at {{ $value | humanizePercentage }} of its quota on {{ $labels.node }}. Defragment (`etcdctl defrag`) to reclaim space or raise the quota; when the database hits the quota, writes stop and the cluster freezes.";
            };
          }
          {
            alert = "etcdBackendQuotaLowSpace";
            expr = ''(etcd_mvcc_db_total_size_in_bytes{job="etcd"} / etcd_server_quota_backend_bytes{job="etcd"}) > 0.95'';
            "for" = "10m";
            labels.severity = "critical";
            annotations = {
              summary = "etcd database is over 95% of quota on {{ $labels.node }}";
              description = "etcd's database is at {{ $value | humanizePercentage }} of its quota on {{ $labels.node }}. Writes will be rejected when it reaches the quota, freezing the cluster. Defragment or raise the quota now.";
            };
          }
        ];
      }
    ];
  };

  vm-rke2-breakglass = {
    metadata = meta;
    spec.groups = [
      {
        name = "rke2.breakglass";
        # Match the node label on the DaemonSet scrape, not its pod IP.
        rules =
          lib.concatMap
            (
              node:
              let
                selector = ''{job="node-exporter",node="${node}"}'';
                expiry = "rke2_admin_kubeconfig_expiry_timestamp_seconds${selector}";
                checked = "rke2_admin_kubeconfig_check_timestamp_seconds${selector}";
              in
              [
                {
                  alert = "RKE2AdminKubeconfigExpiring";
                  expr = "max by (job, node) (${expiry}) - time() <= 30 * 24 * 3600";
                  labels = phoneWarn;
                  annotations = {
                    summary = "RKE2 break-glass kubeconfig on {{ $labels.node }} expires within 30 days or has expired";
                    description = "Check the RKE2 admin certificate and plan a one-node-at-a-time renewal; see docs/manual.md \"Etcd restore path and break-glass (HOM-162)\".";
                  };
                }
                {
                  alert = "RKE2AdminKubeconfigCheckUnavailable";
                  expr = ''
                    absent(${expiry}) or absent(${checked})
                    or (time() - max by (job, node) (${checked}) > 2 * 3600)
                  '';
                  "for" = "10m";
                  labels = phoneWarn;
                  annotations = {
                    summary = "No fresh RKE2 break-glass kubeconfig check on {{ $labels.node }}";
                    description = "Check journalctl -u rke2-breakglass-check on the fabricator and verify the node-exporter textfile scrape.";
                  };
                }
              ]
            )
            (builtins.attrNames (lib.filterAttrs (_: m: builtins.elem "fabricator" (m.tags or [ ])) machines));
      }
    ];
  };

  vm-hermes = {
    metadata = meta;
    spec.groups = [
      {
        name = "hermes.units";
        rules = [
          {
            alert = "HermesWorkTokenUnitFailed";
            expr = ''node_systemd_unit_state{job="ryza-node",name="hermes-work-token.service",state="failed"} == 1'';
            "for" = "10m";
            labels = phoneWarn;
            annotations = {
              summary = "The Hermes work profile's DevZero token check is failing";
              description = "hermes-work-token.service has been failed on {{ $labels.instance }} for 10 minutes. Check `journalctl -u hermes-work-token` on ryza.";
            };
          }
        ];
      }
    ];
  };

  vm-obsidian = {
    metadata = meta;
    spec.groups = [
      {
        name = "obsidian.vaults";
        rules = [
          {
            alert = "ObsidianVaultUnhealthy";
            expr = ''node_systemd_unit_state{job="stygies-node",name=~"(livesync-watchdog|obsidian-history|obsidian-perms)-.+[.]service",state="failed"} == 1'';
            "for" = "10m";
            labels = phoneWarn;
            annotations = {
              summary = "An Obsidian agent vault on stygies needs attention";
              description = "{{ $labels.name }} has been failed on {{ $labels.instance }} for 10 minutes. Check `journalctl -u {{ $labels.name }}` on stygies.";
            };
          }
        ];
      }
    ];
  };

  vm-renovate = {
    metadata = meta;
    spec.groups = [
      {
        name = "renovate.units";
        rules = [
          {
            alert = "RenovateRunFailed";
            expr = ''node_systemd_unit_state{job="ryza-node",name="renovate.service",state="failed"} == 1'';
            "for" = "10m";
            labels = phoneWarn;
            annotations = {
              summary = "The weekly Renovate run on ryza failed";
              description = "renovate.service is failed on {{ $labels.instance }}. Check `journalctl -u renovate` on ryza; `sudo systemctl start renovate` retries.";
            };
          }
        ];
      }
    ];
  };

  # Capacity (HOM-189 + HOM-182). Native only, like Backups: no PrometheusRule
  # twin, so not in _rule-overrides.json `custom_crs`.
  #
  # HOM-189 complements the KPS-ported rules, which exist but do not page:
  # KubePodCrashLooping (warning, no notify), KubeMemoryOvercommit (warning,
  # no notify), KubeNodePressure/KubeNodeEviction (severity info, routed to
  # null), NodeMemoryHighUtilization (warning, no notify). The rules here are
  # the phone-delivered signals the owner asked for; the ported ones stay as
  # dashboard context. Descheduler evictions are deliberately NOT alerted
  # here: they go through the eviction API (the pod is deleted, no Evicted
  # status remains) and have their own vm-descheduler rules.
  #
  # HOM-182: the ported NodeFilesystemSpaceFillingUp only selects
  # job="node-exporter" (cluster nodes); the clan hosts are scraped as
  # <host>-node jobs, so they get native rules here, generated from the same
  # inventory as the scrapes (a new machine is covered automatically).
  # cerberus keeps its own CerberusFilesystemSpaceFillingUp (24 h) and is
  # excluded from the clan 24 h rule to avoid double paging; it is still
  # covered by the 4-day and /boot rules, which cerberus.storage lacks.
  # SMART disk health (HOM-70) from the smartctl exporter on the bare-metal
  # hosts (modules/rites/disk-health.nix, scrape `smartctl` in _scrapes.nix).
  # "Rising" is `x > min_over_time(x[24h])`, not increase()/delta(): those can
  # count a new series' first value as an increase, which would page at the
  # first deploy for a disk with old errors. A rise alerts for up to 24 h.
  # The ATA attribute rules (5 Reallocated_Sector_Ct, 197
  # Current_Pending_Sector) match no disk today: every listed disk is NVMe.
  vm-disk-health =
    let
      sel = ''job="smartctl"'';
      diskHosts = builtins.filter (name: cartographa.hosts ? ${name}) (
        builtins.attrNames cartographa.disks
      );
      runbook = ''docs/manual.md "Disk health (SMART, HOM-70)"'';
      smartctlX = "`smartctl -x /dev/disk/by-id/{{ $labels.device }}` on {{ $labels.host }}";
      rising = metric: "${metric} > min_over_time(${metric}[24h])";
      ataRaw = id: ''smartctl_device_attribute{${sel},attribute_id="${id}",attribute_value_type="raw"}'';
    in
    {
      metadata = meta;
      spec.groups = [
        {
          name = "disk-health";
          rules = [
            {
              alert = "SmartDeviceFailing";
              expr = "smartctl_device_smart_status{${sel}} == 0";
              "for" = "5m";
              labels.severity = "critical";
              annotations = {
                summary = "{{ $labels.host }} disk {{ $labels.device }} fails its SMART health check";
                description = "smartctl reports the overall SMART health of {{ $labels.device }} on {{ $labels.host }} as FAILED: the drive itself predicts failure. Back up what lives on it now (Longhorn replicas, etcd, Garage, the ZFS pool on titan) and plan the replacement. Details: ${smartctlX}; ${runbook}.";
              };
            }
            {
              alert = "SmartNvmeCriticalWarning";
              expr = "smartctl_device_critical_warning{${sel}} > 0";
              "for" = "5m";
              labels.severity = "critical";
              annotations = {
                summary = "{{ $labels.host }} NVMe {{ $labels.device }} raises a critical warning";
                description = "The NVMe critical warning field of {{ $labels.device }} on {{ $labels.host }} is {{ $value }} (bits: 1 spare below threshold, 2 temperature, 4 reliability degraded, 8 read-only, 16 volatile backup failed). Read `Critical Warning` in ${smartctlX}; ${runbook}.";
              };
            }
            {
              alert = "SmartReallocatedSectorsIncreasing";
              expr = rising (ataRaw "5");
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.host }} disk {{ $labels.device }} reallocated more sectors";
                description = "Reallocated_Sector_Ct (SMART 5) of {{ $labels.device }} on {{ $labels.host }} rose within 24 hours, to {{ $value }}: the drive is remapping bad sectors. A steady climb means it is wearing out. Check ${smartctlX}; ${runbook}.";
              };
            }
            {
              alert = "SmartPendingSectorsIncreasing";
              expr = rising (ataRaw "197");
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.host }} disk {{ $labels.device }} has more pending sectors";
                description = "Current_Pending_Sector (SMART 197) of {{ $labels.device }} on {{ $labels.host }} rose within 24 hours, to {{ $value }}: sectors the drive could not read and has not yet remapped. Data on them may be lost. Check ${smartctlX}; ${runbook}.";
              };
            }
            {
              alert = "SmartNvmeMediaErrorsIncreasing";
              expr = rising "smartctl_device_media_errors{${sel}}";
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.host }} NVMe {{ $labels.device }} logged new media errors";
                description = "Media and Data Integrity Errors of {{ $labels.device }} on {{ $labels.host }} rose within 24 hours, to {{ $value }}: the controller hit unrecovered data integrity errors. Check ${smartctlX} and the kernel log for I/O errors; ${runbook}.";
              };
            }
            {
              alert = "SmartNvmeWearHigh";
              expr = "smartctl_device_percentage_used{${sel}} >= 80";
              "for" = "1h";
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.host }} NVMe {{ $labels.device }} is {{ $value }}% worn";
                description = "Percentage Used of {{ $labels.device }} on {{ $labels.host }} is {{ $value }}%: the vendor's estimate of how much of the drive's rated endurance is spent. Plan its replacement before 100%. Check ${smartctlX}; ${runbook}.";
              };
            }
            {
              alert = "SmartDeviceUnreadable";
              # Configured devices against those that report a status; a device
              # that never read successfully has no series at all. Every side is
              # aggregated to the same labels: VMAgent adds a `prometheus` label,
              # and with it on the fallback, `or` kept the 0 next to the real
              # count, so this fired for every healthy host.
              expr = ''
                max by (job, instance, host) (smartctl_devices{${sel}})
                >
                (
                  count by (job, instance, host) (smartctl_device_smart_status{${sel}})
                  or
                  0 * max by (job, instance, host) (smartctl_devices{${sel}})
                )
              '';
              "for" = "30m";
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.host }}'s smartctl exporter cannot read every configured disk";
                description = "prometheus-smartctl-exporter on {{ $labels.host }} is configured with {{ $value }} disks but reports a SMART status for fewer: a disk is missing, renamed, or smartctl cannot open it. Compare modules/cartographa/_disks.nix with `ls -l /dev/disk/by-id/` and read `journalctl -u prometheus-smartctl-exporter` on {{ $labels.host }}; ${runbook}.";
              };
            }
            {
              alert = "SmartExporterDown";
              expr = "up{${sel}} == 0";
              "for" = "15m";
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.host }}'s smartctl exporter is not answering";
                description = "The scrape of {{ $labels.host }}:9633 has failed for over 15 minutes, so its disks are unwatched: the host is down, prometheus-smartctl-exporter.service is not running, or its firewall no longer admits the scraper node (modules/rites/disk-health.nix); ${runbook}.";
              };
            }
          ]
          ++ map (host: {
            alert = "SmartExporterAbsent";
            expr = ''absent(up{${sel},host="${host}"})'';
            "for" = "15m";
            labels = phoneWarn // {
              inherit host;
            };
            annotations = {
              summary = "${host}'s disks are not being scraped at all";
              description = "No target for job=smartctl, host=${host} exists in the VMAgent configuration: check VMStaticScrape smartctl in observability and modules/cartographa/_disks.nix; ${runbook}.";
            };
          }) diskHosts;
        }
      ];
    };

  vm-capacity =
    let
      clanHosts = lanHosts ++ offsiteHosts;
      clanJobSel = lib.concatMapStringsSep "|" nodeJob clanHosts;
      allJobSel = "node-exporter|${clanJobSel}";
      # Pseudo filesystems fill and drain with RAM, not with disk growth;
      # /nix/store is the same device as / on every host here.
      fsSel = ''job=~"${allJobSel}",fstype!="",fstype!~"tmpfs|ramfs|overlay|nsfs|squashfs",mountpoint!="",mountpoint!="/nix/store"'';
      clan24JobSel = lib.concatMapStringsSep "|" nodeJob (builtins.filter (h: h != "cerberus") clanHosts);
      clan24Sel = ''job=~"${clan24JobSel}",fstype!="",fstype!~"tmpfs|ramfs|overlay|nsfs|squashfs",mountpoint!="",mountpoint!="/nix/store"'';
      bootSel = ''job=~"${allJobSel}",mountpoint="/boot"'';
      fillingUp = sel: horizon: ''
        (
          node_filesystem_avail_bytes{${sel}}
          /
          node_filesystem_size_bytes{${sel}} < 0.15
        )
        and
        (
          predict_linear(node_filesystem_avail_bytes{${sel}}[6h], ${horizon}) < 0
        )
        and
        (
          node_filesystem_readonly{${sel}} == 0
        )
      '';
    in
    {
      metadata = meta;
      spec.groups = [
        {
          name = "capacity.oom";
          rules = [
            {
              alert = "KubeContainerOOMKilled";
              # The restart delta makes a single OOM fire once (for the 10 m
              # window after the restart), not for as long as KSM keeps
              # reporting last_terminated_reason=OOMKilled.
              expr = ''
                increase(kube_pod_container_status_restarts_total{job="kube-state-metrics"}[10m]) > 0
                and on (namespace, pod, container)
                kube_pod_container_status_last_terminated_reason{job="kube-state-metrics",reason="OOMKilled"} == 1
              '';
              "for" = "0m";
              labels = phoneWarn;
              annotations = {
                summary = "Container {{ $labels.container }} in {{ $labels.namespace }}/{{ $labels.pod }} was OOMKilled";
                description = "The container restarted and its last termination reason is OOMKilled: it hit its memory limit and the kernel killed it. Check `kubectl --context default -n {{ $labels.namespace }} describe pod {{ $labels.pod }}` (Last State, limits) and `kubectl --context default -n {{ $labels.namespace }} logs {{ $labels.pod }} -c {{ $labels.container }} --previous`. Raise the container's memory limit or fix the leak; if it repeats, look at what changed in the workload.";
              };
            }
          ];
        }
        {
          name = "capacity.evictions";
          rules = [
            {
              alert = "KubePodPressureEvicted";
              # kubelet node-pressure evictions leave the pod object behind
              # with status.reason=Evicted. Descheduler evictions use the
              # eviction API, which deletes the pod, so they never appear
              # here (they are covered by DeschedulerEvictionSpike).
              #
              # Nothing here deletes Failed pods promptly (no descheduler
              # RemoveFailedPods, terminated-pod-gc threshold 12500), so the
              # bare gauge would page forever. The unless-offset window fires
              # only while the eviction is fresh: it resolves on its own once
              # the pod has been Evicted for an hour.
              expr = ''
                kube_pod_status_reason{job="kube-state-metrics",reason="Evicted"} == 1
                unless
                (kube_pod_status_reason{job="kube-state-metrics",reason="Evicted"} offset 1h == 1)
              '';
              "for" = "0m";
              labels = phoneWarn;
              annotations = {
                summary = "Pod {{ $labels.namespace }}/{{ $labels.pod }} was evicted by node pressure";
                description = "The kubelet evicted this pod under node pressure (MemoryPressure/DiskPressure); the pod is left in phase Failed with reason Evicted. This is NOT a descheduler eviction (those delete the pod and are alerted by DeschedulerEvictionSpike). The alert fires for the first hour after the eviction and then resolves on its own, but the Failed pod object stays until deleted. Find the node with `kubectl --context default -n {{ $labels.namespace }} get pod {{ $labels.pod }} -o wide`, check `kubectl --context default describe node <node>` for the pressure condition and `kubectl --context default top nodes`, then delete the pod (`kubectl --context default -n {{ $labels.namespace }} delete pod {{ $labels.pod }}`); its controller reschedules it.";
              };
            }
          ];
        }
        {
          name = "capacity.memory";
          rules = [
            {
              alert = "KubeNodeMemoryPressure";
              # KubeNodePressure (ported) covers this at severity info/10 m
              # and skips cordoned nodes; this is the paging signal.
              expr = ''kube_node_status_condition{job="kube-state-metrics",condition="MemoryPressure",status="true"} == 1'';
              "for" = "5m";
              labels = phoneWarn;
              annotations = {
                summary = "Node {{ $labels.node }} has MemoryPressure";
                description = "The kubelet on {{ $labels.node }} reports MemoryPressure for over 5 minutes: it is evicting pods to reclaim memory. Check `kubectl --context default describe node {{ $labels.node }}` (conditions, allocatable, allocated resources) and `kubectl --context default top nodes` / `top pods -A --sort-by=memory`. Requests on terra/luna/sol run close to allocatable (KubeMemoryOvercommit); a node above its actual memory is eviction territory.";
              };
            }
            {
              alert = "KubeNodeMemoryOverAllocatable";
              expr = ''
                (
                  1 -
                  node_memory_MemAvailable_bytes{job="node-exporter"}
                  / on (node) group_left ()
                  kube_node_status_allocatable{job="kube-state-metrics",resource="memory"}
                ) > 0.95
              '';
              "for" = "15m";
              labels = phoneWarn;
              annotations = {
                summary = "Node {{ $labels.node }} has under 5% of allocatable memory available";
                description = "node_memory_MemAvailable_bytes on {{ $labels.node }} has been under 5% of the kubelet's allocatable memory for 15 minutes: the node is using more memory than Kubernetes thinks it can schedule, so the kubelet will evict or the kernel will OOM regardless of requests. Check `kubectl --context default top nodes` and `top pods -A --sort-by=memory`, and node_memory_MemAvailable_bytes in Grafana; move workload off the node or lower requests/limits elsewhere.";
              };
            }
            {
              alert = "KubeAPIServerGCPressure";
              expr = ''
                (
                  (go_memstats_sys_bytes{job="apiserver"} - go_memstats_heap_released_bytes{job="apiserver"})
                  / go_gc_gomemlimit_bytes{job="apiserver"} >= 0.95
                )
                and on (instance, job) (rate(go_gc_duration_seconds_count{job="apiserver"}[5m]) > 0.4)
                and on (instance, job) (rate(process_cpu_seconds_total{job="apiserver"}[5m]) > 0.75)
              '';
              "for" = "15m";
              labels.severity = "warning";
              annotations = {
                summary = "Kubernetes API server {{ $labels.instance }} has sustained Go GC pressure";
                description = "Go-managed memory on {{ $labels.instance }} has stayed at or above 95% of GOMEMLIMIT while GC exceeded 0.4 cycles/s and process CPU exceeded 0.75 cores for 15 minutes. Compare watch payload throughput by resource (apiserver_watch_events_sizes_sum) and node memory headroom (node_memory_MemAvailable_bytes) before changing the limit.";
              };
            }
          ];
        }
        {
          name = "capacity.filesystem";
          rules = [
            {
              alert = "NodeFilesystemFullIn4Days";
              expr = fillingUp fsSel "4 * 24 * 3600";
              "for" = "1h";
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.instance }} {{ $labels.mountpoint }} is predicted to fill within 4 days";
                description = "predict_linear over 6 h projects node_filesystem_avail_bytes on {{ $labels.mountpoint }} ({{ $labels.device }}) crossing zero within 4 days while available is already under 15%. Slow-burn fill: check what grows there (nix store/gc margins, logs, container volumes, model caches) with `du -xh --max-depth=2 <mountpoint> | sort -h | tail` on the host, then clean up or grow the filesystem. Cluster nodes: job=node-exporter; clan hosts: <host>-node.";
              };
            }
            {
              alert = "ClanNodeFilesystemSpaceFillingUp";
              expr = fillingUp clan24Sel "24 * 3600";
              "for" = "1h";
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.host }} {{ $labels.mountpoint }} is predicted to fill within 24 hours";
                description = "predict_linear over 6 h projects node_filesystem_avail_bytes on {{ $labels.mountpoint }} ({{ $labels.device }}) crossing zero within 24 hours while available is already under 15%. Check `df -h {{ $labels.mountpoint }}` and `du -xh --max-depth=2 {{ $labels.mountpoint }} | sort -h | tail` on {{ $labels.host }}; nix store/gc margins, runner workspaces and /var/lib volumes are the usual suspects. cerberus has its own CerberusFilesystemSpaceFillingUp; cluster nodes are covered by the ported NodeFilesystemSpaceFillingUp.";
              };
            }
          ];
        }
        {
          name = "capacity.boot";
          rules = [
            {
              alert = "NodeBootSpaceLow";
              # /boot is small (512 MiB on the cluster nodes) and fills with
              # kernels/initrds per generation; a full /boot breaks bootctl
              # updates long before the root disk notices. The generic
              # 4-day/24-hour predictions above also cover /boot.
              expr = ''
                node_filesystem_avail_bytes{${bootSel}}
                /
                node_filesystem_size_bytes{${bootSel}} < 0.25
              '';
              "for" = "15m";
              labels = phoneWarn;
              annotations = {
                summary = "{{ $labels.instance }} /boot is under 25% free";
                description = "/boot on {{ $labels.instance }} ({{ $labels.device }}) has under 25% available space: NixOS generations accumulate kernels and initrds there, and a full /boot fails switch-to-configuration/bootctl updates. Check `bootctl list` and `df -h /boot` on the host, remove old generations (`nix-collect-garbage -d` or `nix-env --delete-generations` plus the boot entry cleanup the host's boot setup documents), and keep at least two good generations.";
              };
            }
          ];
        }
      ];
    };
}
