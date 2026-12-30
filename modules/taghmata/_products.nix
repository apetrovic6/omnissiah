# Products generated from rust-app-template, and the registry/forge wiring each one gets.
#
# Plain data, read by:
#   - reliquary/zot: one zot push user per product, `<product>-ci`, and its `<product>/**`
#     repositories in zot (apps/scriptorium/zot)
#   - _tofunix/fabricata.nix: the Forgejo repo on forge.ugalabugala.org, the repo's
#     REGISTRY_USERNAME/REGISTRY_PASSWORD action secrets (the zot user), and, for a product with
#     `auth`, a public Pocket ID client
#
# The secrets are set on the REPO, never on the user: user-level secrets reach every repo of
# `manjo`, rust-app-template included, and the template must never push its own images.
#
# Adding a product: add it here, `clan vars generate terra` (its zot user),
# re-render and sync zot, then tofunix apply. docs/manual.md "Zot push users".
let
  inherit (import ../cartographa/_cartographa.nix) noosphere lab;
in
{
  pilot = {
    description = "M1 pilot: a rust-app-template product deployed to taghmata and cerberus";
    # A public OIDC client in Pocket ID, client_id = the product name (no secret anywhere):
    # the service checks access tokens (aud = client_id), the clients log in with PKCE.
    # Both deployments: the cluster (noosphere.uk) and cerberus (ugalabugala.org).
    auth.webHosts = [
      "pilot.${noosphere.domain}"
      "pilot.${lab.domain}"
    ];
  };
}
