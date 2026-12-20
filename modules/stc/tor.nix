# clan-core's tor service on every NixOS machine: each one is reachable as a
# Tor onion service, clan's fallback connection when the direct one fails.
# Docs: https://docs.clan.lol/services/official/tor
{
  clan.inventory.instances.tor = {
    roles.server.tags.nixos = { };
  };
}
