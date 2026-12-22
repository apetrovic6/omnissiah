# Everything in this directory that is plain data, for code that is not a
# module of this flake (the OpenTofu configuration, the clan inventory).
(import ./_chart.nix)
// {
  noosphere = import ./_noosphere-values.nix;
  lab = import ./_lab.nix;
  obsidian = import ./_obsidian.nix;
  vars = import ./_vars.nix;
  ownerAgePq = import ./_owner-age-pq.nix;
  offsiteHostsEnabled = import ../../inventory/offsite-hosts.nix;
  offsiteScrapes = import ../../inventory/offsite-scrapes.nix;
}
