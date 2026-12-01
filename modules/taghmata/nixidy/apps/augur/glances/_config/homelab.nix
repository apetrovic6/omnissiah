# The "Homelab" page: what runs outside the cluster, grouped by where it runs.
#
# `homelabSites` comes from ../default.nix as { <group> = [ <monitor site> ]; }
# (the machines' `imperium.dashboard`, ../_devices.nix, and the `outside`
# Ingresses such as Hermes). This file only decides the layout: edit `layout`
# and `groupTitles` to rearrange.
{
  lib,
  homelabSites ? { },
  ...
}:
let
  cache = "1m";

  # Shown instead of the group name where set.
  groupTitles = {
    cypramundi = "cypramundi (VPS)";
  };

  # Columns left to right: at most 3, one or two `full`. A column lists
  # `groups` (one monitor widget each, in this order) and then `widgets`. A
  # group that no column names goes to the column with `rest = true`, so a new
  # host is never silently left off the page.
  layout = [
    {
      size = "full";
      groups = [ "cerberus" ];
    }
    {
      size = "full";
      groups = [
        "cypramundi"
        "ryza"
        "servitor"
        "LAN devices"
      ];
      rest = true;
    }
    {
      size = "small";
      widgets = [ hosts ];
    }
  ];

  monitor = group: {
    type = "monitor";
    title = groupTitles.${group} or group;
    style = "compact";
    inherit cache;
    sites = homelabSites.${group};
  };

  placed = lib.concatMap (c: c.groups or [ ]) layout;
  unplaced = lib.filter (g: !(lib.elem g placed)) (lib.attrNames homelabSites);

  column = c: {
    inherit (c) size;
    widgets =
      map monitor (lib.filter (g: homelabSites ? ${g}) (c.groups or [ ]))
      ++ lib.optionals (c.rest or false) (map monitor unplaced)
      ++ (c.widgets or [ ]);
  };

  # Hosts outside the cluster, from the cluster's Prometheus: the node_exporter
  # jobs `<host>-node` (prometheus-stack/nodes.nix), whose `instance` label is
  # already the host name. Instant queries only, one per figure, joined on
  # `instance` in the template. Disk is the fullest real filesystem: tmpfs and
  # ramfs are left out (ryza and the workstations have impermanence roots),
  # vfat is kept because a full /boot matters. Workstations that are off show
  # red; that is expected.
  prometheus = "http://prometheus-prometheus.observability.svc:9090/api/v1/query";
  nodes = ''job=~".+-node"'';
  realFs = ''${nodes},fstype=~"ext4|btrfs|xfs|zfs|vfat"'';
  query = q: {
    url = prometheus;
    parameters.query = q;
  };

  # One `<span>` per figure: the matching series of a subrequest, formatted.
  figure =
    name: label: format:
    ''{{ range (.Subrequest "${name}").JSON.Array "data.result" }}{{ if eq (.String "metric.instance") $host }}<span>${label} {{ printf "${format}" (.Float "value.1") }}</span>{{ end }}{{ end }}'';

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
in
{
  homelab = [
    {
      name = "Homelab";
      center-vertically = true;
      columns = map column layout;
    }
  ];
}
