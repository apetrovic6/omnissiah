# The "Homelab" page: the infrastructure view. Machines and node pressure, DNS,
# alerts, CI, certificates, ArgoCD, storage and backups, mostly read from the
# cluster's Prometheus and Alertmanager. The web services themselves are
# tiles on the Services page.
#
# Every Prometheus query is an instant query (rate windows inside are fine);
# each widget is cached for a minute. Edit `layout` to rearrange.
{
  domain,
  lib,
  # Which token Secrets exist (../default.nix); a card that interpolates one
  # is emitted only when it does.
  secrets ? { },
  # Home Assistant entity of each of cerberus's daily energy meters, by the
  # meter's YAML key (../default.nix).
  haEnergyToday ? { },
  # The repositories Hermes works on, per forge (_tofunix/scriptorium/_hermes-repos.nix).
  hermesRepos ? { },
  vmUiLinks,
  ...
}:
let
  cache = "1m";
  grafana = "https://grafana.${domain}";

  # Columns left to right: at most 3, one or two `full`. Two here, so the full
  # column is wide enough for three cards in one row (`split`: masonry columns
  # are at least 330 px). The small column stacks the machines first: the
  # cluster nodes, then the hosts outside it.
  layout = [
    {
      size = "small";
      widgets = [
        clusterNodes
        hosts
      ]
      ++ lib.optional (secrets.homeassistant or false) power
      ++ [
        garage
        certificates
        dnsClients
      ];
    }
    {
      size = "full";
      widgets = [
        alerts
        {
          type = "bookmarks";
          groups = [
            {
              title = "Observability";
              links = vmUiLinks;
            }
          ];
        }
        blocky
        (split [
          nodePressure
          argocd
          ci
        ])
        (split [
          cnpg
          otherBackups
          longhorn
        ])
        hermes
      ];
    }
  ];

  prometheus = "http://vmsingle-victoria-metrics.observability.svc:8428/api/v1/query";
  query = q: {
    url = prometheus;
    parameters.query = q;
  };

  # Template snippet: for the series of subrequest `sub` whose label `key`
  # equals the template variable `var`, render `body` (with that series as
  # `.`). Joins the subrequests onto the main query's rows.
  joined =
    sub: key: var: body:
    ''{{ range (.Subrequest "${sub}").JSON.Array "data.result" }}{{ if eq (.String "metric.${key}") ${var} }}${body}{{ end }}{{ end }}'';

  # One `<span>` per figure of the row's host.
  figure =
    name: label: format:
    joined name "instance" "$host"
      ''<span>${label} {{ printf "${format}" (.Float "value.1") }}</span>'';

  # Hosts outside the cluster: the node_exporter jobs `<host>-node`
  # (prometheus-stack/nodes.nix), whose `instance` label is already the host
  # name. Disk is the fullest real filesystem: tmpfs and ramfs are left out
  # (ryza and the workstations have impermanence roots), vfat is kept because a
  # full /boot matters. Workstations that are off show red; that is expected.
  nodes = ''job=~".+-node"'';
  realFs = ''${nodes},fstype=~"ext4|btrfs|xfs|zfs|vfat"'';

  hosts = {
    type = "custom-api";
    title = "Hosts";
    inherit cache;
    inherit (query "up{${nodes}}") url parameters;
    subrequests = {
      load = query "node_load1{${nodes}}";
      mem = query "100 * (1 - node_memory_MemAvailable_bytes{${nodes}} / node_memory_MemTotal_bytes{${nodes}})";
      disk = query "max by (instance) (100 * (1 - node_filesystem_avail_bytes{${realFs}} / node_filesystem_size_bytes{${realFs}}))";
    };
    template = ''
      {{ $root := . }}
      <ul class="list list-gap-10">
      {{ range sortByString "metric.instance" "asc" (.JSON.Array "data.result") }}
        {{ $host := .String "metric.instance" }}
        <li>
          <div class="size-h4 {{ if eq (.String "value.1") "1" }}color-positive{{ else }}color-negative{{ end }}">● {{ $host }}</div>
          <div class="size-h6 color-subdue flex justify-between">
            {{ with $root }}${figure "load" "load" "%.2f"}${figure "mem" "mem" "%.0f%%"}${figure "disk" "disk" "%.0f%%"}{{ end }}
          </div>
        </li>
      {{ end }}
      </ul>
    '';
  };

  # Blocky, the LAN's three resolvers (modules/rites/blocky.nix), scraped as
  # `<host>-blocky` (prometheus-stack/blocky.nix): one small card each, side by
  # side in a split-column. Glance's dns-stats widget does not speak the
  # Blocky API, hence Prometheus. The metrics carry clients but no
  # domains: top domains are in the Postgres query log, which Grafana shows
  # (dashboard AVmWSVWgz), linked from the DNS clients card.
  #
  # Names, not cartographa's lan.resolvers: those are addresses, and the jobs
  # and `instance` labels are host names.
  resolvers = [
    "cerberus"
    "ryza"
    "servitor"
  ];

  blockyCard =
    host:
    let
      job = ''job="${host}-blocky"'';
      # The single series of a subrequest, formatted; 0 when it has none.
      value =
        sub: format:
        ''{{ printf "${format}" ((.Subrequest "${sub}").JSON.Float "data.result.0.value.1") }}'';
      stat =
        label: sub: format:
        ''<li class="flex justify-between"><span>${label}</span><span class="color-highlight">${value sub format}</span></li>'';
    in
    {
      type = "custom-api";
      title = "DNS · ${host}";
      title-url = "${grafana}/d/blocky-dns";
      inherit cache;
      inherit (query "up{${job}}") url parameters;
      subrequests = {
        qpm = query "sum(rate(blocky_query_total{${job}}[5m])) * 60";
        blocked = query ''100 * sum(rate(blocky_response_total{${job},response_type="BLOCKED"}[1h])) / sum(rate(blocky_response_total{${job}}[1h]))'';
        cached = query "100 * sum(rate(blocky_cache_hits_total{${job}}[1h])) / (sum(rate(blocky_cache_hits_total{${job}}[1h])) + sum(rate(blocky_cache_misses_total{${job}}[1h])))";
        enabled = query "blocky_blocking_enabled{${job}}";
        entries = query "sum(blocky_denylist_cache_entries{${job}}) / 1000";
        age = query "(time() - max(blocky_last_list_group_refresh_timestamp_seconds{${job}})) / 3600";
      };
      template = ''
        {{ $up := eq (.JSON.String "data.result.0.value.1") "1" }}
        <div class="flex justify-between">
          <span class="size-h4 {{ if $up }}color-positive{{ else }}color-negative{{ end }}">● {{ if $up }}up{{ else }}down{{ end }}</span>
          {{ if and $up (ne ((.Subrequest "enabled").JSON.String "data.result.0.value.1") "1") }}<span class="color-negative">blocking off</span>{{ end }}
        </div>
        {{ if $up }}
        <ul class="list list-gap-4 margin-top-10 size-h6">
          ${stat "queries/min" "qpm" "%.0f"}
          ${stat "blocked" "blocked" "%.0f%%"}
          ${stat "cached" "cached" "%.0f%%"}
          ${stat "block lists" "entries" "%.0fk"}
          ${stat "lists updated" "age" "%.0fh ago"}
        </ul>
        {{ end }}
      '';
    };

  # Glance's split-column is a masonry with columns at least 330 px wide
  # (static/js/masonry.js), so three cards in one row need a full column of
  # about 1000 px: hence two page columns, not three. On a narrower screen the
  # cards wrap.
  blocky = {
    type = "split-column";
    max-columns = 3;
    widgets = map blockyCard resolvers;
  };

  # The busiest DNS clients across all three resolvers, last hour.
  dnsClients = {
    type = "custom-api";
    title = "DNS clients";
    title-url = "${grafana}/d/AVmWSVWgz";
    inherit cache;
    inherit (query ''topk(8, sum by (client) (increase(blocky_query_total{job=~".+-blocky"}[1h])))'')
      url
      parameters
      ;
    template = ''
      <div class="size-h6 color-subdue">Queries, last hour</div>
      <ul class="list list-gap-4 margin-top-10">
      {{ range sortByFloat "value.1" "desc" (.JSON.Array "data.result") }}
        <li class="flex justify-between size-h6">
          {{- /* A client with several PTR names (cerberus: every vhost) shows one: its omnissiah.internal name, else the first. */ -}}
          {{ $c := .String "metric.client" }}{{ $n := findMatch "[^,]*\\.omnissiah\\.internal" $c }}{{ if not $n }}{{ $n = findMatch "^[^,]*" $c }}{{ end }}
          <span class="text-truncate">{{ trimSuffix ".omnissiah.internal" $n }}</span>
          <span class="color-highlight">{{ printf "%.0f" (.Float "value.1") }}</span>
        </li>
      {{ end }}
      </ul>
      <a class="size-h6 color-primary block margin-top-10" href="${grafana}/d/AVmWSVWgz" target="_blank" rel="noreferrer">Top domains: query log →</a>
    '';
  };

  # Read active alerts (except Watchdog) independently of the metrics store.
  alerts = {
    type = "custom-api";
    title = "Alerts";
    inherit cache;
    url = "http://vmalertmanager-victoria-metrics.observability.svc:9093/api/v2/alerts";
    parameters = {
      active = "true";
      silenced = "false";
      inhibited = "false";
    };
    template = ''
      {{ $alerts := .JSON.Array "#(labels.alertname!=\"Watchdog\")#" }}
      {{ if eq (len $alerts) 0 }}
      <p class="color-positive">Nothing firing</p>
      {{ else }}
      <ul class="list list-gap-10 collapsible-container" data-collapse-after="6">
      {{ range $alerts }}
        <li>
          <div class="flex justify-between">
            <span class="size-h4 text-truncate {{ if eq (.String "labels.severity") "critical" }}color-negative{{ else }}color-highlight{{ end }}">{{ .String "labels.alertname" }}</span>
            <span class="size-h6 color-subdue shrink-0" {{ parseRelativeTime "rfc3339" (.String "startsAt") }}></span>
          </div>
          <div class="size-h6 color-subdue text-truncate">{{ .String "labels.severity" }}{{ with .String "labels.instance" }} · {{ . }}{{ else }}{{ with .String "labels.namespace" }} · {{ . }}{{ end }}{{ end }}</div>
          {{ with .String "annotations.summary" }}<div class="size-h6 text-truncate">{{ . }}</div>{{ end }}
        </li>
      {{ end }}
      </ul>
      {{ end }}
    '';
  };

  # CloudNativePG base backups, per cluster (`job` is <namespace>/<cluster>).
  # The Barman Cloud plugin's metrics: the operator's own
  # cnpg_collector_last_available_backup_timestamp stays 0 with the plugin.
  # Green dot: the newest backup is at most 26 h old (daily schedule plus
  # slack) and newer than the newest failed one; red otherwise (stale, failed
  # or never). The figure is the time since the last successful backup.
  barman = "barman_cloud_cloudnative_pg_io";
  cnpg = {
    type = "custom-api";
    title = "Postgres backups";
    inherit cache;
    inherit (query "(time() - max by (job) (${barman}_last_available_backup_timestamp)) / 3600")
      url
      parameters
      ;
    subrequests = {
      failed = query "max by (job) (${barman}_last_failed_backup_timestamp) > max by (job) (${barman}_last_available_backup_timestamp)";
      wal = query "min by (job) (cnpg_pg_stat_archiver_seconds_since_last_archival) / 3600";
    };
    template = ''
      {{ $root := . }}
      <ul class="list list-gap-8">
      {{ range sortByString "metric.job" "asc" (.JSON.Array "data.result") }}
        {{ $job := .String "metric.job" }}
        {{ $age := .Float "value.1" }}
        {{ $failed := false }}
        {{ with $root }}${joined "failed" "job" "$job" "{{ $failed = true }}"}{{ end }}
        {{ $ok := and (not $failed) (le $age 26.0) }}
        <li class="flex justify-between">
          <span class="text-truncate"><span class="{{ if $ok }}color-positive{{ else }}color-negative{{ end }}">●</span> {{ $job }}</span>
          <span class="size-h6 color-subdue shrink-0" title="time since the last successful base backup">{{ if gt $age 100000.0 }}never{{ else }}{{ printf "%.0fh" $age }}{{ end }}{{ if $failed }} · failed{{ end }}{{ with $root }}${
            joined "wal" "job" "$job" ''{{ printf " · WAL %.0fh" (.Float "value.1") }}''
          }{{ end }}</span>
        </li>
      {{ end }}
      </ul>
    '';
  };

  # The two Garage clusters (garage-operator): `cluster_healthy` (every node
  # up, every partition at full replication) and `cluster_available` (every
  # partition has quorum), as reported by each node.
  garage = {
    type = "custom-api";
    title = "Garage";
    inherit cache;
    inherit (query "min by (garage_cluster) (cluster_healthy)") url parameters;
    subrequests = {
      available = query "min by (garage_cluster) (cluster_available)";
      nodes = query "count by (garage_cluster) (cluster_healthy)";
    };
    template = ''
      {{ $root := . }}
      <ul class="list list-gap-8">
      {{ range sortByString "metric.garage_cluster" "asc" (.JSON.Array "data.result") }}
        {{ $c := .String "metric.garage_cluster" }}
        {{ $healthy := eq (.String "value.1") "1" }}
        {{ $available := false }}
        {{ with $root }}${
          joined "available" "garage_cluster" "$c"
            ''{{ if eq (.String "value.1") "1" }}{{ $available = true }}{{ end }}''
        }{{ end }}
        <li class="flex justify-between">
          <span class="{{ if $healthy }}color-positive{{ else if $available }}color-highlight{{ else }}color-negative{{ end }}">● {{ $c }}</span>
          <span class="size-h6 color-subdue">{{ if $healthy }}healthy{{ else if $available }}degraded{{ else }}unavailable{{ end }}{{ with $root }}${
            joined "nodes" "garage_cluster" "$c" ''{{ printf " · %.0f nodes" (.Float "value.1") }}''
          }{{ end }}</span>
        </li>
      {{ end }}
      </ul>
    '';
  };
  # The cluster's own nodes (glance-k8s), moved here from the Services page;
  # stacked above Hosts, the machines outside the cluster.
  clusterNodes = {
    type = "extension";
    title = "Cluster nodes";
    url = "http://glance-k8s/extension/nodes";
    allow-potentially-dangerous-html = true;
    inherit cache;
  };

  # Template snippet: set the template variable `var` to the value of the
  # series of subrequest `sub` whose label `key` equals `$<key var>`.
  assign =
    sub: key: var: target:
    joined sub key var "{{ ${target} = .Float \"value.1\" }}";

  # Memory and pressure on the RKE2 nodes, from the chart's node-exporter
  # (`instance` is IP:port there, so node_uname_info supplies the name) and
  # kube-state-metrics. "of alloc" is memory in use against what the kubelet
  # may hand to pods (allocatable), "req" the memory pods have requested. PSI:
  # share of the last 5 min some task waited for memory / was stalled on IO.
  # Red when either PSI passes 10 % or memory use passes 90 % of allocatable.
  nodeJob = ''job="node-exporter"'';
  byNode =
    expr: "sum by (nodename) (${expr} * on(instance) group_left(nodename) node_uname_info{${nodeJob}})";
  allocatable = ''sum by (nodename) (label_replace(kube_node_status_allocatable{resource="memory"}, "nodename", "$1", "node", "(.+)"))'';
  nodePressure = {
    type = "custom-api";
    title = "Node pressure";
    inherit cache;
    inherit (query "node_uname_info{${nodeJob}}") url parameters;
    subrequests = {
      used = query "100 * ${byNode "(node_memory_MemTotal_bytes{${nodeJob}} - node_memory_MemAvailable_bytes{${nodeJob}})"} / ${allocatable}";
      requested = query ''100 * sum by (nodename) (label_replace(kube_pod_container_resource_requests{resource="memory"} * on(namespace, pod) group_left() (kube_pod_status_phase{phase=~"Pending|Running"} == 1), "nodename", "$1", "node", "(.+)")) / ${allocatable}'';
      psiMem = query "100 * ${byNode "rate(node_pressure_memory_waiting_seconds_total{${nodeJob}}[5m])"}";
      psiIo = query "100 * ${byNode "rate(node_pressure_io_stalled_seconds_total{${nodeJob}}[5m])"}";
    };
    template = ''
      {{ $root := . }}
      <ul class="list list-gap-10">
      {{ range sortByString "metric.nodename" "asc" (.JSON.Array "data.result") }}
        {{ $n := .String "metric.nodename" }}
        {{ $used := 0.0 }}{{ $req := 0.0 }}{{ $mem := 0.0 }}{{ $io := 0.0 }}
        {{ with $root }}${assign "used" "nodename" "$n" "$used"}${
          assign "requested" "nodename" "$n" "$req"
        }${assign "psiMem" "nodename" "$n" "$mem"}${assign "psiIo" "nodename" "$n" "$io"}{{ end }}
        <li>
          <div class="size-h4 {{ if or (gt $used 90.0) (gt $mem 10.0) (gt $io 10.0) }}color-negative{{ else }}color-positive{{ end }}">● {{ $n }}</div>
          <div class="size-h6 color-subdue flex justify-between"><span>mem {{ printf "%.0f%%" $used }} of alloc</span><span>req {{ printf "%.0f%%" $req }}</span></div>
          <div class="size-h6 color-subdue flex justify-between"><span>PSI mem {{ printf "%.1f%%" $mem }}</span><span>io {{ printf "%.1f%%" $io }}</span></div>
        </li>
      {{ end }}
      </ul>
    '';
  };

  # cert-manager's Certificates, soonest expiry first (prometheus-stack/
  # dashboard-sources.nix). Red under 14 days or when not Ready.
  certificates = {
    type = "custom-api";
    title = "Certificates";
    inherit cache;
    inherit (query "(certmanager_certificate_expiration_timestamp_seconds - time()) / 86400")
      url
      parameters
      ;
    subrequests.notReady = query ''certmanager_certificate_ready_status{condition="True"} == 0'';
    template = ''
      {{ $root := . }}
      <ul class="list list-gap-4 collapsible-container" data-collapse-after="6">
      {{ range sortByFloat "value.1" "asc" (.JSON.Array "data.result") }}
        {{ $name := .String "metric.name" }}
        {{ $days := .Float "value.1" }}
        {{ $ready := true }}
        {{ with $root }}${joined "notReady" "name" "$name" "{{ $ready = false }}"}{{ end }}
        <li class="flex justify-between size-h6">
          <span class="text-truncate"><span class="{{ if and $ready (ge $days 14.0) }}color-positive{{ else }}color-negative{{ end }}">●</span> {{ .String "metric.namespace" }}/{{ $name }}</span>
          <span class="color-subdue shrink-0">{{ printf "%.0fd" $days }}{{ if not $ready }} · not ready{{ end }}</span>
        </li>
      {{ end }}
      </ul>
    '';
  };

  # ArgoCD apps that are not Synced and Healthy (`argocd_app_info`, scraped
  # by a PodMonitor in prometheus-stack/dashboard-sources.nix).
  argocd = {
    type = "custom-api";
    title = "ArgoCD";
    title-url = "https://argocd.${domain}";
    inherit cache;
    inherit (query "count(argocd_app_info)") url parameters;
    subrequests.unwell = query ''argocd_app_info{sync_status!="Synced"} or argocd_app_info{health_status!="Healthy"}'';
    template = ''
      {{ $unwell := (.Subrequest "unwell").JSON.Array "data.result" }}
      {{ if not (.JSON.Exists "data.result.0") }}
      <p class="color-subdue">No data yet</p>
      {{ else if eq (len $unwell) 0 }}
      <p class="color-positive">● All {{ printf "%.0f" (.JSON.Float "data.result.0.value.1") }} apps synced and healthy</p>
      {{ else }}
      <div class="size-h6 color-subdue">{{ len $unwell }} of {{ printf "%.0f" (.JSON.Float "data.result.0.value.1") }} apps need attention</div>
      <ul class="list list-gap-4 margin-top-10 collapsible-container" data-collapse-after="6">
      {{ range sortByString "metric.name" "asc" $unwell }}
        <li class="flex justify-between size-h6">
          <span class="text-truncate"><span class="{{ if eq (.String "metric.health_status") "Degraded" "Missing" }}color-negative{{ else }}color-highlight{{ end }}">●</span> {{ .String "metric.name" }}</span>
          <span class="color-subdue shrink-0">{{ .String "metric.sync_status" }} · {{ .String "metric.health_status" }}</span>
        </li>
      {{ end }}
      </ul>
      {{ end }}
    '';
  };

  # Longhorn volume robustness (0 unknown, which includes detached volumes; 1
  # healthy; 2 degraded; 3 faulted) and disk use per node.
  longhorn = {
    type = "custom-api";
    title = "Longhorn";
    title-url = "https://longhorn.${domain}";
    inherit cache;
    inherit (query "longhorn_volume_robustness > 1") url parameters;
    subrequests = {
      byState = query "count_values(\"state\", longhorn_volume_robustness)";
      disk = query "100 * sum by (node) (longhorn_node_storage_usage_bytes) / sum by (node) (longhorn_node_storage_capacity_bytes)";
    };
    template = ''
      {{ $healthy := 0.0 }}{{ $unknown := 0.0 }}
      {{ range (.Subrequest "byState").JSON.Array "data.result" }}{{ if eq (.String "metric.state") "1" }}{{ $healthy = .Float "value.1" }}{{ else if eq (.String "metric.state") "0" }}{{ $unknown = .Float "value.1" }}{{ end }}{{ end }}
      {{ $bad := .JSON.Array "data.result" }}
      <div class="{{ if eq (len $bad) 0 }}color-positive{{ else }}color-negative{{ end }}">● {{ printf "%.0f" $healthy }} healthy{{ if gt $unknown 0.0 }} · {{ printf "%.0f" $unknown }} detached/unknown{{ end }}{{ if gt (len $bad) 0 }} · {{ len $bad }} degraded/faulted{{ end }}</div>
      {{ if gt (len $bad) 0 }}
      <ul class="list list-gap-4 margin-top-10">
      {{ range $bad }}
        <li class="flex justify-between size-h6"><span class="text-truncate">{{ .String "metric.pvc_namespace" }}/{{ .String "metric.pvc" }}</span><span class="color-negative shrink-0">{{ if eq (.String "value.1") "3" }}faulted{{ else }}degraded{{ end }}</span></li>
      {{ end }}
      </ul>
      {{ end }}
      <div class="size-h6 color-subdue margin-top-10">Disk used per node</div>
      <ul class="list list-gap-4">
      {{ range sortByString "metric.node" "asc" ((.Subrequest "disk").JSON.Array "data.result") }}
        <li class="flex justify-between size-h6"><span>{{ .String "metric.node" }}</span><span class="{{ if gt (.Float "value.1") 85.0 }}color-negative{{ else }}color-highlight{{ end }}">{{ printf "%.0f%%" (.Float "value.1") }}</span></li>
      {{ end }}
      </ul>
    '';
  };

  # Backups other than Postgres:
  # - Longhorn volumes (recurring job backup-daily, 02:00): the newest backup
  #   per existing volume, from kube-state-metrics' BackupVolume metric
  #   (prometheus-stack/default.nix). Stale after 26 h. Volumes that were
  #   never backed up are counted, not flagged: not every volume is in the job.
  # - HOM-24's borg jobs and Koofr sync (modules/rites/_borgbackup-client.nix,
  #   node_exporter textfiles), stale after 30 h like its BorgBackupStale alert.
  #   Until HOM-24 is deployed they show "not reporting yet".
  lbAge = "((time() - max by (volume) (longhorn_backupvolume_last_backup_timestamp_seconds)) / 3600) * on(volume) group_left(pvc_namespace, pvc) max by (volume, pvc_namespace, pvc) (longhorn_volume_robustness * 0 + 1)";
  otherBackups = {
    type = "custom-api";
    title = "Volume & host backups";
    inherit cache;
    inherit (query "${lbAge} > 26") url parameters;
    subrequests = {
      fresh = query "count(${lbAge} <= 26)";
      never = query "count(max by (volume) (longhorn_volume_robustness) unless on(volume) longhorn_backupvolume_last_backup_timestamp_seconds)";
      borg = query "(time() - borgbackup_last_success_timestamp_seconds) / 3600";
      borgFailed = query "borgbackup_last_exit_status != 0";
      koofr = query "koofr_sync_last_exit_status";
    };
    template = ''
      {{ $root := . }}
      {{ $stale := .JSON.Array "data.result" }}
      <div class="size-h5">Longhorn volumes</div>
      <div class="size-h6 {{ if eq (len $stale) 0 }}color-positive{{ else }}color-negative{{ end }}">● {{ printf "%.0f" ((.Subrequest "fresh").JSON.Float "data.result.0.value.1") }} backed up in 26 h{{ if gt (len $stale) 0 }} · {{ len $stale }} stale{{ end }}{{ with (.Subrequest "never").JSON.Float "data.result.0.value.1" }} · {{ printf "%.0f" . }} never{{ end }}</div>
      {{ if gt (len $stale) 0 }}
      <ul class="list list-gap-4 collapsible-container" data-collapse-after="4">
      {{ range sortByFloat "value.1" "desc" $stale }}
        <li class="flex justify-between size-h6"><span class="text-truncate">{{ .String "metric.pvc_namespace" }}/{{ .String "metric.pvc" }}</span><span class="color-negative shrink-0">{{ printf "%.0fh" (.Float "value.1") }}</span></li>
      {{ end }}
      </ul>
      {{ end }}
      <div class="size-h5 margin-top-10">Borg (HOM-24)</div>
      {{ $borg := (.Subrequest "borg").JSON.Array "data.result" }}
      {{ if eq (len $borg) 0 }}
      <div class="size-h6 color-subdue">Not reporting yet</div>
      {{ else }}
      <ul class="list list-gap-4">
      {{ range sortByString "metric.instance" "asc" $borg }}
        {{ $host := .String "metric.instance" }}{{ $job := .String "metric.borg_job" }}
        {{ $failed := false }}
        {{ with $root }}{{ range (.Subrequest "borgFailed").JSON.Array "data.result" }}{{ if and (eq (.String "metric.instance") $host) (eq (.String "metric.borg_job") $job) }}{{ $failed = true }}{{ end }}{{ end }}{{ end }}
        <li class="flex justify-between size-h6">
          <span><span class="{{ if or $failed (gt (.Float "value.1") 30.0) }}color-negative{{ else }}color-positive{{ end }}">●</span> {{ $host }} · {{ $job }}</span>
          <span class="color-subdue">{{ printf "%.0fh" (.Float "value.1") }}{{ if $failed }} · failed{{ end }}</span>
        </li>
      {{ end }}
      </ul>
      {{ end }}
      {{ range (.Subrequest "koofr").JSON.Array "data.result" }}
      <div class="size-h6 margin-top-4"><span class="{{ if eq (.String "value.1") "0" }}color-positive{{ else }}color-negative{{ end }}">●</span> Koofr sync · {{ .String "metric.instance" }}{{ if ne (.String "value.1") "0" }} · failed{{ end }}</div>
      {{ end }}
    '';
  };

  # CI: the Forgejo Actions tasks (one per job) of manjo/omnissiah from the
  # forge's public API (anonymous, no token), and the nix-eph slot
  # dispatchers on cerberus (systemd state via node_exporter). Per-slot busy
  # / queue data needs the dispatcher to export it (follow-up after HOM-24's
  # textfile collector lands).
  #
  # Shown: the tasks active now, then those finished in the last 24 h, newest
  # first, at most `ciRows` in all, "and N more" for the rest. The tasks API
  # filters by one `status` server-side but not by time, and ignores `limit`
  # without `page` (it then returns every task), hence:
  # - active: one subrequest per active status (exact, whatever their age);
  # - finished: the newest `ciPage` tasks, cut to 24 h in the template. If even
  #   the oldest of those is within 24 h the count of the rest is a lower bound
  #   ("N+ more").
  forge = "https://forge.ugalabugala.org";
  tasksUrl = "${forge}/api/v1/repos/manjo/omnissiah/actions/tasks";
  ciRows = 8;
  ciPage = 40;
  activeStatuses = [
    "running"
    "waiting"
    "blocked"
  ];

  # One task row, counted against the cap. `when` is the timestamp shown.
  ciRow = when: ''
    {{ if lt $shown ${toString ciRows}.0 }}
      {{ $s := .String "status" }}
      <li class="flex justify-between size-h6">
        <a class="text-truncate {{ if eq $s "failure" }}color-negative{{ end }}" href="${forge}/manjo/omnissiah/actions/runs/{{ .Int "run_number" }}" target="_blank" rel="noreferrer"><span class="{{ if eq $s "success" }}color-positive{{ else if eq $s "failure" "cancelled" }}color-negative{{ else }}color-highlight{{ end }}">●</span> {{ .String "name" }}</a>
        <span class="color-subdue shrink-0">{{ if eq $s "failure" "cancelled" "success" }}{{ .String "head_branch" }}{{ else }}{{ $s }}{{ end }} · <span {{ parseRelativeTime "rfc3339" (.String "${when}") }}></span></span>
      </li>
      {{ $shown = add $shown 1.0 }}
    {{ else }}
      {{ $more = add $more 1.0 }}
    {{ end }}'';

  ci = {
    type = "custom-api";
    title = "CI";
    title-url = "${forge}/manjo/omnissiah/actions";
    inherit cache;
    url = tasksUrl;
    parameters = {
      page = "1";
      limit = toString ciPage;
    };
    subrequests = {
      slots = query ''node_systemd_unit_state{instance="cerberus", name=~"forgejo-ephemeral-dispatcher@.+", state="active"}'';
    }
    // lib.genAttrs activeStatuses (status: {
      url = tasksUrl;
      parameters.status = status;
    });
    template = ''
      <div class="flex flex-wrap gap-10 size-h6">
      {{ range sortByString "metric.name" "asc" ((.Subrequest "slots").JSON.Array "data.result") }}
        <span><span class="{{ if eq (.String "value.1") "1" }}color-positive{{ else }}color-negative{{ end }}">●</span> {{ trimSuffix ".service" (trimPrefix "forgejo-ephemeral-dispatcher@" (.String "metric.name")) }}</span>
      {{ end }}
      </div>
      {{ $shown := 0.0 }}{{ $more := 0.0 }}{{ $lowerBound := false }}
      {{ $cutoff := offsetNow "-24h" }}
      {{ $page := .JSON.Array "workflow_runs" }}
      <ul class="list list-gap-4 margin-top-10">
      ${lib.concatMapStrings (status: ''
        {{ range (.Subrequest "${status}").JSON.Array "workflow_runs" }}${ciRow "created_at"}{{ end }}
      '') activeStatuses}
      {{ range $page }}
        {{ if not (eq (.String "status") ${lib.concatMapStringsSep " " (s: ''"${s}"'') activeStatuses}) }}
          {{ $t := parseTime "rfc3339" (.String "updated_at") }}
          {{ if $t.After $cutoff }}${ciRow "updated_at"}{{ $lowerBound = true }}{{ else }}{{ $lowerBound = false }}{{ end }}
        {{ end }}
      {{ end }}
      </ul>
      {{ if eq $shown 0.0 }}<p class="size-h6 color-subdue margin-top-10">Nothing running, nothing finished in the last 24 h</p>{{ end }}
      {{ if gt $more 0.0 }}<a class="size-h6 color-primary block margin-top-10" href="${forge}/manjo/omnissiah/actions" target="_blank" rel="noreferrer">and {{ printf "%.0f" $more }}{{ if and $lowerBound (eq (len $page) ${toString ciPage}) }}+{{ end }} more →</a>{{ end }}
    '';
  };

  # Power from Home Assistant (ha.ugalabugala.org): live W per device and
  # today's kWh, from the daily utility meters declared on cerberus
  # (machines/cerberus/home-assistant.nix, YAML key `<key>_energy_daily`; HA
  # names the entity after the meter's `name`, so its id comes from
  # `haEnergyToday`, derived in ../default.nix from cerberus's config). REST GETs of
  # /api/states/<entity> with the long-lived token from the glance-homeassistant
  # SopsSecret; the card is only emitted when that Secret exists. An entity
  # that is unavailable, unknown or missing (404 before the meters are
  # deployed) shows "—" and is left out of the totals.
  # A device whose meter cerberus does not declare fails the render.
  ha = "https://ha.ugalabugala.org";
  powerDevices = [
    {
      key = "ugala_bugala";
      label = "cerberus";
      power = "sensor.ugala_bugala_power";
    }
    {
      key = "asus_nuc";
      label = "pve2 (Asus NUC)";
      power = "sensor.asus_nuc_power_2";
    }
    {
      key = "beelink_lucija";
      label = "Beelink Lucija";
      power = "sensor.beelink_lucija_power";
    }
    {
      key = "synology";
      label = "Synology NAS";
      power = "sensor.synology_power";
    }
    {
      key = "desktop_ante";
      label = "Desktop (Ante)";
      power = "sensor.desktop_ante_power";
    }
  ];
  todayEntity =
    d:
    haEnergyToday."${d.key}_energy_daily"
      or (throw "glance Power card: cerberus declares no Home Assistant utility_meter \"${d.key}_energy_daily\" (machines/cerberus/home-assistant.nix)");
  haState = entity: {
    url = "${ha}/api/states/${entity}";
    headers.Authorization = "Bearer \${GLANCE_HOMEASSISTANT_TOKEN}";
  };
  # Template snippet: the numeric state of subrequest `sub` into `var` (and
  # into the running total `total`), or "—".
  haFigure =
    sub: var: total: format:
    ''{{ $s := (.Subrequest "${sub}").JSON.String "state" }}{{ if findMatch "^-?[0-9]+(\\.[0-9]+)?$" $s }}{{ ${var} = (.Subrequest "${sub}").JSON.Float "state" }}{{ ${total} = add ${total} ${var} }}{{ printf "${format}" ${var} }}{{ else }}—{{ end }}'';
  power = {
    type = "custom-api";
    title = "Power";
    title-url = "${ha}/energy";
    inherit cache;
    subrequests = lib.listToAttrs (
      lib.concatMap (d: [
        (lib.nameValuePair "p_${d.key}" (haState d.power))
        (lib.nameValuePair "d_${d.key}" (haState (todayEntity d)))
      ]) powerDevices
    );
    template = ''
      {{ $w := 0.0 }}{{ $kwh := 0.0 }}{{ $totalW := 0.0 }}{{ $totalKwh := 0.0 }}
      <div class="flex justify-between size-h6 color-subdue"><span></span><span>now · today</span></div>
      <ul class="list list-gap-4 margin-top-4">
      ${lib.concatMapStrings (d: ''
        <li class="flex justify-between size-h6">
          <span class="text-truncate">${d.label}</span>
          <span class="color-highlight shrink-0">${haFigure "p_${d.key}" "$w" "$totalW" "%.0f W"} · ${
            haFigure "d_${d.key}" "$kwh" "$totalKwh" "%.2f kWh"
          }</span>
        </li>
      '') powerDevices}
        <li class="flex justify-between size-h5 margin-top-4">
          <span>Total</span>
          <span class="color-highlight">{{ printf "%.0f W" $totalW }} · {{ printf "%.2f kWh" $totalKwh }}</span>
        </li>
      </ul>
    '';
  };

  # Hermes, the always-on agent on ryza: its pull requests on both forges,
  # open ones first (with the CI state of their head commit), then those merged
  # in the last 7 days, at most `hermesRows`, "and N more" for the rest.
  #
  # One request per repository Hermes works on (`hermesRepos`, the tofunix
  # list in _tofunix/scriptorium/_hermes-repos.nix), the `hermesPerRepo` most
  # recently updated PRs each, filtered to Hermes's in the template. Not the
  # forge-wide issue search: on cerberus its newest 50 are all omnissiah's, and
  # on noosphere it needs read:issue, which glance-reader's token deliberately
  # lacks (read:repository only). 8 requests plus one status lookup per open
  # Hermes PR, every 5 minutes.
  # - forge.ugalabugala.org: anonymous (public repos);
  # - forge.noosphere.uk: needs sign-in; the read:repository token of the
  #   restricted glance-reader account (tofunix scriptorium/forge-noosphere.nix,
  #   read grants on these repos only). Emitted only once that account's
  #   password var exists, i.e. once tofunix can have minted the Secret.
  hermesLogin = "hermes";
  hermesRows = 8;
  hermesPerRepo = 20;
  hermesForges = [
    {
      id = "cerberus";
      title = "forge.ugalabugala.org";
      base = "https://forge.ugalabugala.org";
      auth = null;
      repos = hermesRepos.cerberus or [ ];
    }
  ]
  ++ lib.optional (secrets.noosphereForge or false) {
    id = "noosphere";
    title = "forge.noosphere.uk";
    base = "https://forge.noosphere.uk";
    auth = "token \${GLANCE_NOOSPHERE_FORGE_TOKEN}";
    repos = hermesRepos.noosphere or [ ];
  };
  pullsKey = forge: r: "${forge.id}:${r.owner}/${r.repo}";
  pullsRequest =
    forge: r:
    {
      url = "${forge.base}/api/v1/repos/${r.owner}/${r.repo}/pulls";
      parameters = {
        state = "all";
        sort = "recentupdate";
        limit = toString hermesPerRepo;
      };
    }
    // lib.optionalAttrs (forge.auth != null) { headers.Authorization = forge.auth; };
  # An in-template request to the forge, with its token if it needs one.
  forgeGet =
    forge: url:
    "(newRequest ${url}${
      lib.optionalString (forge.auth != null) " | withHeader \"Authorization\" \"${forge.auth}\""
    } | getResponse)";
  hermesRow =
    body:
    "{{ if lt $shown ${toString hermesRows}.0 }}${body}{{ $shown = add $shown 1.0 }}{{ else }}{{ $more = add $more 1.0 }}{{ end }}";
  hermesOpen = forge: r: ''
    {{ range (.Subrequest "${pullsKey forge r}").JSON.Array "" }}{{ if and (eq (.String "user.login") "${hermesLogin}") (eq (.String "state") "open") }}
      {{ $ci := (${forgeGet forge ''(concat "${forge.base}/api/v1/repos/${r.owner}/${r.repo}/commits/" (.String "head.sha") "/status")''}).JSON.String "state" }}
      ${hermesRow ''
        <li class="flex justify-between size-h6">
          <a class="text-truncate" href="{{ .String "html_url" }}" target="_blank" rel="noreferrer"><span class="{{ if eq $ci "success" }}color-positive{{ else if eq $ci "failure" "error" }}color-negative{{ else }}color-highlight{{ end }}">●</span> {{ .String "title" }}</a>
          <span class="color-subdue shrink-0">${r.repo}#{{ .Int "number" }} · open{{ with $ci }} · CI {{ . }}{{ end }}</span>
        </li>''}
    {{ end }}{{ end }}'';
  hermesMerged = forge: r: ''
    {{ range (.Subrequest "${pullsKey forge r}").JSON.Array "" }}{{ if and (eq (.String "user.login") "${hermesLogin}") (.Bool "merged") }}
      {{ $t := parseTime "rfc3339" (.String "merged_at") }}{{ if $t.After $weekAgo }}
      ${hermesRow ''
        <li class="flex justify-between size-h6">
          <a class="text-truncate" href="{{ .String "html_url" }}" target="_blank" rel="noreferrer"><span class="color-positive">●</span> {{ .String "title" }}</a>
          <span class="color-subdue shrink-0">${r.repo}#{{ .Int "number" }} · merged <span {{ parseRelativeTime "rfc3339" (.String "merged_at") }}></span></span>
        </li>''}
    {{ end }}{{ end }}{{ end }}'';
  hermesSection = forge: ''
    <div class="size-h6 color-subdue margin-top-10">${forge.title}</div>
    <ul class="list list-gap-4">
    ${lib.concatMapStrings (hermesOpen forge) forge.repos}
    ${lib.concatMapStrings (hermesMerged forge) forge.repos}
    </ul>
  '';
  hermes = {
    type = "custom-api";
    title = "Hermes";
    cache = "5m";
    subrequests = lib.listToAttrs (
      lib.concatMap (f: map (r: lib.nameValuePair (pullsKey f r) (pullsRequest f r)) f.repos) hermesForges
    );
    template = ''
      {{ $shown := 0.0 }}{{ $more := 0.0 }}
      {{ $weekAgo := offsetNow "-168h" }}
      ${lib.concatMapStrings hermesSection hermesForges}
      {{ if eq $shown 0.0 }}<p class="size-h6 color-subdue margin-top-10">No pull requests open or merged in the last 7 days</p>{{ end }}
      {{ if gt $more 0.0 }}<p class="size-h6 color-subdue margin-top-10">and {{ printf "%.0f" $more }} more</p>{{ end }}
    '';
  };

  split = widgets: {
    type = "split-column";
    max-columns = 3;
    inherit widgets;
  };

in
{
  homelab = [
    {
      name = "Homelab";
      center-vertically = true;
      columns = map (c: { inherit (c) size widgets; }) layout;
    }
  ];
}
