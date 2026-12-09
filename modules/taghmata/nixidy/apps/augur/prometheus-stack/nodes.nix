# One ScrapeConfig per non-RKE2 LAN `base` or provisioned `offsite` host.
# The off-site jobs keep literal WireGuard targets; their LAN proxy opens
# the IPv6 connection on behalf of the IPv4 Prometheus pod.
#
# Each machine gets its own job, `<host>-node`. cerberus's is unchanged from
# when it was the only one, so ./cerberus-alerts.nix (job="cerberus-node")
# keeps working as is.
{ ... }: {
  nixidy.envs.prod.apps.prometheus-node-scrape =
    {
      cartographa,
      lib,
      vars,
      ...
    }:
    let
      namespace = "observability";
      port = 9100;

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

      # The job name is deliberately NOT "node-exporter".
      #
      # Every alert the kube-prometheus-stack itself ships for host metrics
      # (PrometheusRule-prometheus-node-exporter.yaml: NodeFilesystemAlmostOutOfSpace,
      # NodeFilesystemSpaceFillingUp, NodeSystemdServiceFailed, NodeClockSkewDetected,
      # ...) selects `job="node-exporter"`. Joining that job would mean cerberus is
      # alerted on twice, by two sets of thresholds that nobody chose together: its own
      # 85%/95% pair below, and the chart's 95%/97%-used pair, both critical at the top
      # end, so a full disk pages twice from two different runbooks. Those rules also
      # assume a `cluster` label and a kube_pod_info join that a machine outside the
      # cluster does not have.
      #
      # A separate job means: every alert that fires for cerberus is one of the rules in
      # ./cerberus-alerts.nix, with the thresholds and the routing written there. The
      # price is that the stock "Node Exporter / Nodes" Grafana dashboard (which
      # hardcodes job="node-exporter" in every query) will not offer cerberus; that is
      # reported rather than fixed, because cloning a dashboard is a separate change.
      jobName = host: "${host}-node";
      gatewayUp = ''up{job="${jobName overlay.gateway}"}'';
      proxyActive = ''node_systemd_unit_state{job="${jobName overlay.gateway}",name="offsite-scrape-proxy.service",state="active"}'';
      # Bridge a missed gateway scrape without resolving an existing VPS alert.
      gatewayReady = "(max_over_time(${gatewayUp}[2m]) == 1 and on() max_over_time(${proxyActive}[2m]) == 1)";
    in
    {
      # Why a ScrapeConfig and not a selector-less Service + Endpoints + ServiceMonitor:
      #
      # * ScrapeConfig (monitoring.coreos.com/v1alpha1) exists precisely for scrape
      #   targets that are not Kubernetes objects: its `staticConfigs` says "this
      #   address", which is the truth here. It is one repo-owned object instead of
      #   three.
      # * A Service+Endpoints pair would be two objects that describe something that
      #   does not exist in the cluster: a Service with no selector and no pods, whose
      #   Endpoints are hand-maintained and go stale the moment cerberus's address
      #   changes, and which kube-controller-manager will happily adopt the moment
      #   anyone adds a selector. It is also not inert: a selector-less Service with
      #   Endpoints publishes `<name>.observability.svc.cluster.local` -> 192.168.1.105,
      #   i.e. it creates a cluster DNS alias for a LAN host that nothing in the app
      #   stack is meant to use.
      # * This repo already has a reason to distrust hand-rolled Endpoints: the chart's
      #   control-plane monitors were disabled because "these create Endpoint resources
      #   that ArgoCD excludes" (see prometheus-stack/default.nix).
      # * The ServiceMonitor route would not avoid the relabel either: a ServiceMonitor
      #   derives `instance` from the endpoint address, so the same
      #   `instance -> cerberus` relabel has to be written anyway.
      #
      # The one real cost of ScrapeConfig is that the CRD is still v1alpha1 (the operator
      # docs call it alpha). That is accepted: the installed operator is v0.94.2, the
      # CRD is installed by the prometheus-crds app in this same stack, and
      # `kubectl apply --server-side --dry-run=server` was run against it before any
      # push.
      #
      # Labels: `release = kube-prometheus-stack` is load-bearing. This Prometheus has
      # `spec.scrapeConfigSelector = matchLabels {release: kube-prometheus-stack}`
      # (scrapeConfigSelectorNilUsesHelmValues is on), so a ScrapeConfig without that
      # label is never read — the same reason the Garage ServiceMonitors and the
      # PrometheusRules carry it. `scrapeConfigNamespaceSelector` is `{}`, i.e. all
      # namespaces, so it lives with the rest of the monitoring objects.
      applications.prometheus-grafana.resources.scrapeConfigs = builtins.listToAttrs (
        map (
          host:
          let
            target =
              if offsite host then overlay.target host else "${cartographa.hosts.${host}}:${toString port}";
          in
          {
            name = jobName host;
            value = {
              metadata = {
                inherit namespace;
                labels = {
                  release = "kube-prometheus-stack";
                };
              };

              spec = {
                jobName = jobName host;

                # Same cadence as the Garage admin endpoints (30s), which is also the cadence
                # the node dashboards' rate windows assume. 10s timeout keeps a slow or sick
                # cerberus from tying up a scrape slot; the operator rejects a scrapeTimeout
                # >= scrapeInterval outright.
                scrapeInterval = "30s";
                scrapeTimeout = "10s";

                scheme = "http";
                metricsPath = "/metrics";

                staticConfigs = [
                  {
                    targets = [ target ];

                    # A stable, human-readable label that survives every relabel below and
                    # appears on every series and every alert. The address is the thing a
                    # firewall or a `targets` page has to be checked against; `host` is the
                    # thing an alert should say.
                    labels = { inherit host; };
                  }
                ];

                relabelings = [
                  # Prometheus would otherwise put "192.168.1.105:9100" in `instance`, and
                  # every alert would page with an IP. Replacing it (rather than adding a
                  # second label and leaving the IP in place) is what keeps a disk-full page
                  # readable on a phone, and keeps cerberus from ever appearing in a query
                  # that has to be written as a regex over an address.
                  #
                  # Written the same way the Garage monitors stamp garage_cluster
                  # (_modules/templates/garage-admin-metrics.nix): take __address__, replace
                  # it with a constant, so nothing depends on which label the operator
                  # happened to populate.
                  {
                    action = "replace";
                    sourceLabels = [ "__address__" ];
                    regex = ".*";
                    replacement = host;
                    targetLabel = "instance";
                  }
                ];
              }
              // lib.optionalAttrs (offsite host) {
                inherit (overlay) proxyUrl;
                honorTimestamps = false;
                bodySizeLimit = "5MB";
                sampleLimit = 10000;
                metricRelabelings = [
                  {
                    action = "keep";
                    sourceLabels = [ "__name__" ];
                    regex = "(node_|process_|go_|promhttp_).*";
                  }
                ];
              };
            };
          }
        ) (lanHosts ++ offsiteHosts)
      );

      # Down/absent alerts for the servers among them. Workstations and laptops
      # are scraped but never alerted on: they are off or away every evening.
      # cerberus is left out because ./cerberus-alerts.nix already covers it,
      # with its own wording and thresholds; any server added later gets these.
      applications.prometheus-grafana.resources.prometheusRules.clan-nodes = {
        metadata = {
          inherit namespace;
          # spec.ruleSelector = matchLabels {release = kube-prometheus-stack}.
          labels = {
            release = "kube-prometheus-stack";
          };
        };
        spec.groups = [
          {
            name = "clan-nodes.availability";
            rules =
              builtins.concatMap (
                host:
                let
                  sel = ''job="${jobName host}"'';
                in
                [
                  {
                    alert = "ClanNodeTargetDown";
                    # If the shared gateway is down, page on it instead of
                    # attributing two independent outages to the VPSes.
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
                          "The scrape of ${cartographa.hosts.${host}}:${toString port} has failed for over 5 minutes: the host is down, prometheus-node-exporter.service is not running, or its firewall no longer admits the node the Prometheus pod is on (modules/rites/node-exporter.nix).";
                    };
                  }
                  {
                    # up == 0 goes silent when the target vanishes from the config,
                    # which is the monitoring breaking rather than the host.
                    alert = "ClanNodeTargetAbsent";
                    expr = "absent(up{${sel}})";
                    "for" = "5m";
                    labels = {
                      severity = "critical";
                      inherit host;
                    };
                    annotations = {
                      summary = "${host} is not being scraped at all";
                      description = "No target for job=${jobName host} exists in the Prometheus configuration: check the ScrapeConfig ${jobName host} in observability and the Targets page.";
                    };
                  }
                ]
              ) (servers ++ offsiteHosts)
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
    };
}
