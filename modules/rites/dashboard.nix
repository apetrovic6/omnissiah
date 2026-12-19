# `imperium.dashboard.<name>`: a service's tile on the Glance "Services" page,
# declared next to the service itself (see the machines/cerberus/*.nix files).
#
# The Glance app (modules/taghmata/nixidy/apps/augur/glances) reads it from
# every `self.nixosConfigurations` machine at render time, so an entry moves or
# disappears with its service. It is metadata only: nothing here becomes part
# of a machine's system, so adding or changing an entry needs `render-prod` and
# an ArgoCD sync, never a machine deploy.
#
# checks.homelab-dashboard-coverage fails when a lab Caddy vhost has no entry.
#
# Imported by the `base` service (modules/stc/_base.nix) and by cypramundi, which is not
# `base`.
_: {
  flake.nixosModules.dashboard =
    { lib, ... }:
    {
      key = "omnissiah#nixosModules.dashboard";

      options.imperium.dashboard = lib.mkOption {
        type = lib.types.attrsOf (import ./_dashboard-entry.nix { inherit lib; });
        default = { };
        description = "This machine's entries on the Glance Homelab page.";
      };
    };
}
