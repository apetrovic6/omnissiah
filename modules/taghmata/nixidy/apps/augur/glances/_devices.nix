# Services page tiles for devices this flake does not configure, so they have
# no NixOS config to declare `imperium.dashboard` in (modules/rites/dashboard.nix).
# Same fields as that option (modules/rites/_dashboard-entry.nix), and typed by
# it in ./default.nix.
#
# Plain data: checks.homelab-dashboard-coverage (modules/manufactorum/checks.nix)
# imports it too, because the NAS and pve vhosts on cerberus are covered here.
{ cartographa }:
let
  lab = cartographa.lab.domain;

  # Proxmox's API answers 401 with an empty body without a token: up, and the
  # probe stays JSON-clean (the web UI at / is HTML).
  proxmox = base: {
    url = base;
    checkUrl = "${base}/api2/json/version";
    altStatusCodes = [ 401 ];
    icon = "di:proxmox";
    category = "infra";
  };
in
{
  router = {
    title = "Router";
    description = "LAN gateway";
    category = "infra";
    url = "http://${cartographa.lan.gateway}";
  };

  nas = {
    title = "Synology NAS";
    description = "NAS (DSM)";
    category = "storage";
    url = "https://syn.${lab}";
    # Unauthenticated JSON: the API index.
    checkUrl = "https://syn.${lab}/webapi/query.cgi?api=SYNO.API.Info&version=1&method=query";
    icon = "di:synology";
  };

  pve = proxmox "https://proxmox.${lab}" // {
    title = "Proxmox pve";
    description = "Hypervisor: cerberus";
  };

  # pve2 has no Caddy vhost and is not in cartographa: adding it there would
  # change Blocky's map on three machines. The address is the one tofunix uses
  # (modules/taghmata/_tofunix/conduits.nix). Self-signed certificate on a raw
  # IP, the one place allowInsecure is right.
  pve2 = proxmox "https://192.168.1.11:8006" // {
    title = "Proxmox pve2";
    description = "Hypervisor: mars, ryza, stygies";
    allowInsecure = true;
  };
}
