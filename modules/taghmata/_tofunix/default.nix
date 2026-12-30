# The OpenTofu configuration of the estate: what exists on the forges, in the
# registry and in the identity provider. Built into the `tofunix` CLI by
# ../tofunix.nix, which also passes in `noosphere`, `vars` and `products`.
#
#   conduits.nix   every provider and the credential it logs in with
#   patterns/      options that stamp out the resources repeated per item
#   scriptorium/   code hosting: both forges, their GitHub mirrors, Harbor
#   pharos/        identity: Pocket ID groups, users and OIDC clients
#   fabricata.nix  per-product wiring, from ../_products.nix
#   nas.nix        Synology shared folders and their NFS exports
#   yarr.nix       media applications and download clients
#   network/       the MikroTik routers: a separate configuration with its own
#                  state, run as `nix run .#tofunix.network`; not imported here
#   hallway/       the wireless repeater upstairs, likewise its own:
#                  `nix run .#tofunix.hallway`
#
# The state holds resources by type and name (`forgejo_repository.nvf`),
# never by file, so moving a declaration between these files changes nothing.
# `nix build .#tofunix.tfjson` prints the generated configuration; an
# unchanged store path means an unchanged plan.
{
  imports = [
    ./conduits.nix
    ./patterns/reliquary.nix
    ./patterns/repos.nix
    ./patterns/robots.nix
    ./patterns/clients.nix
    ./patterns/nas.nix
    ./patterns/imports.nix
    ./patterns/encryption.nix
    ./scriptorium/forge-noosphere.nix
    ./scriptorium/forge-cerberus.nix
    ./scriptorium/harbor.nix
    ./pharos
    ./fabricata.nix
    ./nas.nix
    ./yarr.nix
  ];

  # The state holds plaintext secrets until the owner's migration apply has
  # rewritten it: `migrate` reads plain through the unencrypted fallback and
  # writes aes_gcm. Flip to `enforced` after the migration (docs/manual.md
  # "State encryption (HOM-98)").
  stateEncryption = {
    name = "estate";
    mode = "migrate";
  };

  terraform.backend.s3 = {
    bucket = "opentofu";
    key = "terraform.tfstate";
    region = "main";
    endpoints.s3 = "https://s3.main.garage.noosphere.uk";
    skip_credentials_validation = true;
    skip_requesting_account_id = true;
    skip_metadata_api_check = true;
    skip_region_validation = true;
    use_path_style = true;
  };
}
