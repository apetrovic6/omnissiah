# Products generated from rust-app-template, and the registry/forge wiring each one gets.
#
# Plain data, read by:
#   - reliquary/tofunix/product-robot-secrets.nix: one generated Harbor robot secret per product
#   - reliquary/zot: one zot push user per product, `<product>-ci`, and its `<product>/**`
#     repositories in zot (apps/scriptorium/zot)
#   - _tofunix/fabricata.nix: the Forgejo repo on forge.ugalabugala.org, the Harbor project, the
#     project-scoped robot, the repo's HARBOR_USERNAME/HARBOR_PASSWORD action secrets, its
#     REGISTRY_USERNAME/REGISTRY_PASSWORD action secrets (the zot user), and, for a product with
#     `auth`, a public Pocket ID client
#
# The secrets are set on the REPO, never on the user: user-level secrets reach every repo of
# `manjo`, rust-app-template included, and the template must never push its own images.
#
# Adding a product: add it here, `clan vars generate terra` (its robot secret and zot user),
# re-render and sync zot, then tofunix apply. docs/manual.md "Zot push users".
let
  inherit (import ../cartographa/_cartographa.nix) noosphere lab;
in
{
  pilot = {
    description = "M1 pilot: a rust-app-template product deployed to taghmata and cerberus";
    # Pull without credentials: RKE2 nodes already reach harbor.noosphere.uk anonymously, and
    # Harbor is homelab-only. Private projects + a pull secret are deferred.
    public = true;

    # A public OIDC client in Pocket ID, client_id = the product name (no secret anywhere):
    # the service checks access tokens (aud = client_id), the clients log in with PKCE.
    # Both deployments: the cluster (noosphere.uk) and cerberus (ugalabugala.org).
    auth.webHosts = [
      "pilot.${noosphere.domain}"
      "pilot.${lab.domain}"
    ];
  };
}
