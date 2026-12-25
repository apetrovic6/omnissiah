# Everything in this directory that is plain data, for code that is not a
# module of this flake (the OpenTofu configuration, the clan inventory).
let
  chart = import ./_chart.nix;
in
chart
// {
  # The router's DHCP reservations, see ./_dhcp-leases.nix.
  dhcpLeases = import ./_dhcp-leases.nix chart;

  noosphere = import ./_noosphere-values.nix;
  lab = import ./_lab.nix;
  # The disks SMART monitoring reads, see ./_disks.nix.
  disks = import ./_disks.nix;
  # End-of-life tracking (HOM-191): what we run, see ./_eol.nix, and the
  # endoflife.date dates `nix run .#eol-dates` fetches.
  eol = import ./_eol.nix;
  eolDates = builtins.fromJSON (builtins.readFile ./_eol-dates.json);
  obsidian = import ./_obsidian.nix;
  vars = import ./_vars.nix;
  ownerAgePq = import ./_owner-age-pq.nix;
  offsiteHostsEnabled = import ../../inventory/offsite-hosts.nix;
  offsiteScrapes = import ../../inventory/offsite-scrapes.nix;
}
