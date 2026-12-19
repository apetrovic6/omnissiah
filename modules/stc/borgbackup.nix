# Backups (docs/manual.md "Backups", HOM-24): every machine in `backup.clients`
# (modules/cartographa/_chart.nix) sends its `clan.core.state` folders to its
# own repository on the NAS's append-only borg container. The NAS is not a
# clan machine, so there is no server role: each client gets an external
# destination `nas`, hence the unit borgbackup-job-nas. Per machine, the
# `borgbackup` vars generator makes the ssh key and the repokey passphrase
# (`clan vars generate <machine>`, no prompts). What clan-core's service
# hard-codes (retention, append-only init, host key, metrics) is overridden
# in ../rites/_borgbackup-client.nix; the NAS end is ../rites/borg-nas.nix.
let
  inherit ((import ../cartographa/_cartographa.nix).backup) nas clients;
in
{
  clan.inventory.instances.borgbackup = {
    module = {
      name = "borgbackup";
      input = "clan-core";
    };

    roles.client.machines = builtins.mapAttrs (machine: startAt: {
      settings = {
        inherit startAt;
        destinations.nas.repo = "ssh://${nas.user}@${nas.host}:${toString nas.port}${nas.base}/${machine}";
      };
    }) clients;

    roles.client.extraModules = [ ../rites/_borgbackup-client.nix ];
  };
}
