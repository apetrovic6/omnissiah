{
  topology ? null,
}:
{
  lib,
  ...
}:
let
  offsite =
    if topology == null then
      import ../modules/cartographa/_offsite-monitoring.nix { inherit lib; }
    else
      topology;
in
{
  modules."@imperium/offsite-monitoring" = import ./offsite-monitoring.nix { topology = offsite; };

  inventory.instances = lib.optionalAttrs (offsite.enableHosts && offsite.controllers != { }) {
    ${offsite.interface} = {
      module.input = "clan-core";
      module.name = "wireguard";

      roles.controller = {
        settings = {
          port = offsite.controllerPort;
          inherit (offsite) mtu;
        };
        machines = lib.mapAttrs (_: endpoint: { settings = { inherit endpoint; }; }) offsite.controllers;
      };
      roles.peer.machines.${offsite.gateway}.settings = {
        controller = builtins.head (builtins.attrNames offsite.controllers);
        inherit (offsite) mtu;
      };
    };

    offsite-monitoring = {
      module.input = "self";
      module.name = "@imperium/offsite-monitoring";

      roles.exporter.tags.offsite = { };
      roles.gateway.machines.${offsite.gateway} = { };
    };
  };
}
