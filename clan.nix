{
  # Ensure this is unique among all clans you want to use.
  meta.name = "omnissiah";
  meta.domain = "omnissiah";

  # Which machines exist, their tags and deploy targets. The service
  # instances, roles built here and clan-core's alike, register themselves
  # from modules/stc/ (base, workstation, admin, borgbackup, tor, ...) and
  # modules/users/ (the user instances).
  # Docs: https://docs.clan.lol/reference/clanServices
  imports = [ ./inventory/machines.nix ];
}
