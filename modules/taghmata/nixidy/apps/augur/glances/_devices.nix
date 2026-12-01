# Homelab page entries for devices this flake does not configure, so they have
# no NixOS config to declare `imperium.dashboard` in (modules/rites/dashboard.nix).
# Same fields as that option (modules/rites/_dashboard-entry.nix), and typed by
# it in ./default.nix.
#
# Plain data: checks.homelab-dashboard-coverage (modules/manufactorum/checks.nix)
# imports it too, because the NAS and pve vhosts on cerberus are covered here.
{ cartographa }:
let
  lab = cartographa.lab.domain;
  group = "LAN devices";
in
{
  router = {
    title = "Router";
    url = "http://${cartographa.lan.gateway}";
    inherit group;
  };

  nas = {
    title = "Synology NAS";
    url = "https://syn.${lab}";
    icon = "di:synology";
    inherit group;
  };

  pve = {
    title = "Proxmox pve";
    url = "https://proxmox.${lab}";
    icon = "di:proxmox";
    inherit group;
  };

  # pve2 (ryza, stygies and mars run on it) has no Caddy vhost and is not in
  # cartographa: adding it there would change Blocky's map on three machines.
  # The address is the one tofunix uses (modules/taghmata/_tofunix/conduits.nix).
  # Self-signed certificate on a raw IP, the one place allowInsecure is right.
  pve2 = {
    title = "Proxmox pve2";
    url = "https://192.168.1.11:8006";
    icon = "di:proxmox";
    allowInsecure = true;
    inherit group;
  };
}
