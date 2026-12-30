# Fabricata: forge and registry wiring for every rust-app-template product in
# ../_products.nix.
#
# Per product:
#   - the repo on forge.ugalabugala.org (the cerberus Forgejo, where the template lives);
#   - REGISTRY_USERNAME/REGISTRY_PASSWORD as REPO action secrets, which the template's publish
#     step maps into `just publish::push`: the product's zot push user `<product>-ci`, from the
#     zot-product-<product> var (../reliquary/zot; docs/manual.md "Zot push users"). Never
#     user-level: those would reach the template repo.
#   - for a product with `auth`, a public Pocket ID client named after the product.
{
  config,
  lib,
  products,
  ref,
  relic,
  ...
}:
let
  inherit (config.scriptorium) owner;
  inherit (import ../../cartographa/_cartographa.nix) lab;
  zot = name: "zot_${name}";

  # { <key name> = <value name product>; } for every product.
  each =
    key: value:
    lib.mapAttrs' (name: product: lib.nameValuePair (key name) (value name product)) products;
  byName = each (name: name);

  actionSecret =
    suffix: secretName: data:
    each (name: "${name}-${suffix}") (
      name: _: {
        provider = "forgejo.cerberus";
        inherit owner;
        repository = ref.forgejo_repository.${name}.name;
        name = secretName;
        data = data name;
      }
    );
in
{
  # Per product: the zot push user (../reliquary/zot).
  reliquary = each zot (name: _: { generator = "zot-product-${name}"; });

  scriptorium.repos = byName (
    _: product: {
      forge = "cerberus";
      inherit (product) description;
    }
  );

  resource.forgejo_repository_actions_secret =
    actionSecret "registry-username" "REGISTRY_USERNAME" (name: relic (zot name) "username")
    // actionSecret "registry-password" "REGISTRY_PASSWORD" (name: relic (zot name) "password");

  # A public OIDC client for each product with `auth`, client_id = the product name, so there is
  # no secret to keep: the service checks access tokens (aud = client_id) and the clients log in
  # with PKCE. `http://127.0.0.1/callback` is the native desktop loopback redirect, and Pocket ID
  # ignores the port for loopback, so that single entry covers any port. A product without
  # `auth` gets nothing.
  resource.pocketid_client = lib.mapAttrs (
    name: product:
    let
      hosts = product.auth.webHosts;
    in
    {
      inherit name;
      client_id = name;
      is_public = true;
      pkce_enabled = true;
      callback_urls = (map (host: "https://${host}/auth/callback") hosts) ++ [
        "http://127.0.0.1/callback"
      ];
      logout_callback_urls = map (host: "https://${host}") hosts;
      launch_url = "https://${lib.head hosts}";
      allowed_user_groups = [ ref.pocketid_group.users.id ];
    }
  ) (lib.filterAttrs (_: product: product ? auth) products);
}
