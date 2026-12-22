# Everything in this directory that is plain data, for code that is not a
# module of this flake (the OpenTofu configuration, the clan inventory).
let
  chart = import ./_chart.nix;
in
chart
// {
  # The router's DHCP reservations: every host with a MAC in the chart, at its
  # address (`{ name; ip; mac; }`, by name).
  dhcpLeases = map (name: {
    inherit name;
    ip = chart.hosts.${name}.ip;
    mac = chart.macs.${name};
  }) (builtins.attrNames chart.macs);

  noosphere = import ./_noosphere-values.nix;
  lab = import ./_lab.nix;
  obsidian = import ./_obsidian.nix;
  vars = import ./_vars.nix;
  ownerAgePq = import ./_owner-age-pq.nix;
  offsiteHostsEnabled = import ../../inventory/offsite-hosts.nix;
  offsiteScrapes = import ../../inventory/offsite-scrapes.nix;
}
