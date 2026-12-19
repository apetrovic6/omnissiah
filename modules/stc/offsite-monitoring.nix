# Off-site monitoring: ./_offsite-inventory.nix registers the
# `@imperium/offsite-monitoring` service (./_offsite-monitoring.nix) and, once
# the hosts are enabled, its WireGuard network and instances. It is a clan
# module rather than plain definitions because the offsite-monitoring VM test
# (modules/manufactorum/offsite-monitoring-vm.nix) builds a fixture clan from
# it with its own topology.
{
  clan.imports = [ (import ./_offsite-inventory.nix { }) ];
}
