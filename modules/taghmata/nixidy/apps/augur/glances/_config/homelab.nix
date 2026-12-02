# The "Homelab" page: the infrastructure view. Hosts, DNS, alerts, database
# backups and object storage, read from the cluster's Prometheus and
# Alertmanager. The web services themselves are tiles on the Services page.
#
# Every Prometheus query is an instant query (rate windows inside are fine);
# each widget is cached for a minute. Edit `layout` to rearrange.
{
  domain,
  lib,
  ...
}:
let
  cache = "1m";
  grafana = "https://grafana.${domain}";

  # Columns left to right: at most 3, one or two `full`.
  layout = [
    {
      size = "small";
      widgets = [ hosts ];
    }
    {
      size = "full";
      widgets = [
        alerts
        blocky
      ];
    }
    {
      size = "small";
      widgets = [
        cnpg
        garage
      ];
    }
  ];

  prometheus = "http://prometheus-prometheus.observability.svc:9090/api/v1/query";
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
  # `<host>-blocky` (prometheus-stack/blocky.nix). Glance's dns-stats widget
  # speaks only AdGuard, Pi-hole and Technitium, hence Prometheus. The metrics
  # carry clients but no domains: top domains are in the Postgres query log,
  # which Grafana shows (dashboard AVmWSVWgz).
  blockyJobs = ''job=~".+-blocky"'';
  blocky = {
    type = "custom-api";
    title = "DNS · Blocky";
    title-url = "${grafana}/d/blocky-dns";
    inherit cache;
    inherit (query "up{${blockyJobs}}") url parameters;
    subrequests = {
      qpm = query "sum by (instance) (rate(blocky_query_total{${blockyJobs}}[5m])) * 60";
      blocked = query ''100 * sum by (instance) (rate(blocky_response_total{${blockyJobs},response_type="BLOCKED"}[1h])) / sum by (instance) (rate(blocky_response_total{${blockyJobs}}[1h]))'';
      cached = query "100 * sum by (instance) (rate(blocky_cache_hits_total{${blockyJobs}}[1h])) / (sum by (instance) (rate(blocky_cache_hits_total{${blockyJobs}}[1h])) + sum by (instance) (rate(blocky_cache_misses_total{${blockyJobs}}[1h])))";
      enabled = query "blocky_blocking_enabled{${blockyJobs}}";
      entries = query "sum by (instance) (blocky_denylist_cache_entries{${blockyJobs}}) / 1000";
      age = query "(time() - max by (instance) (blocky_last_list_group_refresh_timestamp_seconds{${blockyJobs}})) / 3600";
      top = query "topk(5, sum by (client) (increase(blocky_query_total{${blockyJobs}}[1h])))";
    };
    template = ''
      {{ $root := . }}
      <ul class="list list-gap-10">
      {{ range sortByString "metric.instance" "asc" (.JSON.Array "data.result") }}
        {{ $host := .String "metric.instance" }}
        <li>
          <div class="flex justify-between">
            <span class="size-h4 {{ if eq (.String "value.1") "1" }}color-positive{{ else }}color-negative{{ end }}">● {{ $host }}</span>
            {{ with $root }}${
              joined "enabled" "instance" "$host"
                ''{{ if ne (.String "value.1") "1" }}<span class="color-negative">blocking off</span>{{ end }}''
            }{{ end }}
          </div>
          <div class="size-h6 color-subdue flex justify-between">
            {{ with $root }}${figure "qpm" "q/min" "%.0f"}${figure "blocked" "blocked" "%.0f%%"}${
              figure "cached" "cached" "%.0f%%"
            }${figure "entries" "lists" "%.0fk"}${figure "age" "updated" "%.0fh ago"}{{ end }}
          </div>
        </li>
      {{ end }}
      </ul>
      <div class="size-h5 margin-top-15">Top clients, last hour</div>
      <ul class="list list-gap-4">
      {{ range sortByFloat "value.1" "desc" ((.Subrequest "top").JSON.Array "data.result") }}
        <li class="flex justify-between size-h6">
          <span class="text-truncate">{{ trimSuffix ".omnissiah.internal" (.String "metric.client") }}</span>
          <span class="color-subdue">{{ printf "%.0f" (.Float "value.1") }}</span>
        </li>
      {{ end }}
      </ul>
      <a class="size-h6 color-primary block margin-top-10" href="${grafana}/d/AVmWSVWgz" target="_blank" rel="noreferrer">Top domains: query log →</a>
    '';
  };

  # What Alertmanager is firing now, minus the always-on Watchdog. Read from
  # Alertmanager itself, so it works while Prometheus is down.
  alerts = {
    type = "custom-api";
    title = "Alerts";
    inherit cache;
    url = "http://prometheus-alertmanager.observability.svc:9093/api/v2/alerts";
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
  # Red when the newest backup is older than 26 h (daily schedule plus slack),
  # missing, or older than the newest failed one.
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
        <li class="flex justify-between">
          <span class="text-truncate {{ if or $failed (gt $age 26.0) }}color-negative{{ else }}color-highlight{{ end }}">{{ $job }}</span>
          <span class="size-h6 color-subdue shrink-0">{{ if gt $age 100000.0 }}never{{ else }}{{ printf "%.0fh" $age }}{{ end }}{{ if $failed }} · failed{{ end }}{{ with $root }}${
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
