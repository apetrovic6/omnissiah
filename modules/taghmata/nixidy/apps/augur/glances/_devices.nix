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
    category = "infra";
    url = "https://syn.${lab}";
    # Unauthenticated JSON: the API index.
    checkUrl = "https://syn.${lab}/webapi/query.cgi?api=SYNO.API.Info&version=1&method=query";
    icon = "di:synology";
  };

  pve = proxmox "https://proxmox.${lab}" // {
    title = "Proxmox pve";
    description = "Hypervisor: cerberus";
  };

  # The Incus UI on titan (HOM-209), which replaced pve2. Like pve2 it has no
  # Caddy vhost. titan is still in the chart's `pendingCutover`, which nixidy
  # strips from `cartographa.hosts`, so read the address from the chart
  # itself; switch to `cartographa.hosts.titan` when PR 5 clears it. /1.0 is
  # the unauthenticated server endpoint, a JSON 200. Self-signed certificate
  # on a raw IP, the one place allowInsecure is right.
  titan =
    let
      chart = import ../../../../../cartographa/_chart.nix;
      base = "https://${chart.hosts.titan}:${toString chart.titanUI.port}";
    in
    {
      title = "Incus titan";
      description = "Hypervisor: mars, ryza, stygies, lucius";
      category = "infra";
      url = base;
      checkUrl = "${base}/1.0";
      icon = "di:incus";
      allowInsecure = true;
    };
}
