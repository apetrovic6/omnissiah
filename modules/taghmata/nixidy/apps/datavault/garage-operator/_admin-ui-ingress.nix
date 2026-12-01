# The Ingress for one Garage cluster's web admin UI, the one Garage itself
# serves on the admin port (3903) from v2.6.0 on:
#
#   (import ./_admin-ui-ingress.nix { cluster = "main"; ... })
#
# The admin port serves more than the UI. These are the only paths routed:
#
#   /             302 to /ui/
#   /ui/...       the app (unknown paths fall back to its index.html)
#   /v2/...       the Admin API, which the app calls on its own origin with
#                 `Authorization: Bearer <admin token>`
#   /favicon.*    icons
#
# /metrics (unauthenticated, scraped in-cluster by the garageAdminMetrics
# ServiceMonitors), /health and /check stay inside the cluster.
#
# Who can reach it: the host resolves to Traefik only through Blocky (LAN and
# VPN only; Pangolin serves nothing for it) AND requires Pocket ID group
# `admin` (oauth2-proxy forward auth, apps/pharos/sso). After SSO the UI still
# asks for a Garage admin token (sent as `Authorization: Bearer ...`, kept in
# localStorage for this origin); oauth2-proxy never touches the Authorization
# header, so the Bearer token passes straight through.
#
# Break-glass, bypassing Traefik and the SSO:
#   kubectl --context default -n garage-operator port-forward svc/garage-<cluster>-admin 3903:3903
{
  # "main" or "backup".
  cluster,
  namespace,
  domain,
}:
let
  name = "garage-${cluster}-admin-ui";
  host = "admin.${cluster}.garage.${domain}";
  title = if cluster == "main" then "Main" else "Backup";
in
{
  applications.garage-operator.ingresses.${name} = {
    inherit namespace host;
    # The repo-owned admin Service of the cluster (all three nodes; each
    # serves the UI and the whole Admin API).
    service = "garage-${cluster}-admin";
    port = 3903;
    tlsSecret = "${name}-tls";
    entrypoints = "websecure";
    sso.groups = [ "admin" ];
    paths = [
      {
        path = "/";
        pathType = "Exact";
      }
      {
        path = "/ui";
        pathType = "Prefix";
      }
      {
        path = "/v2";
        pathType = "Prefix";
      }
      {
        path = "/favicon.ico";
        pathType = "Exact";
      }
      {
        path = "/favicon.svg";
        pathType = "Exact";
      }
    ];
    glance = {
      name = "Garage ${title} admin";
      icon = "di:garage";
      description = "Garage web admin (${title})";
      id = "garage-${cluster}-admin";
      category = "storage";
      url = "https://${host}/ui/";
    };
  };
}
