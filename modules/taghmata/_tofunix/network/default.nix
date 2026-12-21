# The OpenTofu configuration of the home network: the MikroTik routers. Built
# into `nix run .#tofunix.network` by ../../tofunix.nix, beside the estate's
# `tofunix`, from the same pinned providers and lock file.
#
#   conduits.nix  the RouterOS provider and the relic it logs in with
#   router.nix    what tofunix manages on the hAP ax3
#
# Its own state, not the estate's: the RouterOS provider calls the router
# while it is being configured, so with the router in the estate's state every
# plan of the forges, Pocket ID or the NAS would fail whenever the router was
# unreachable or not set up yet (docs/manual.md "MikroTik routers").
{
  imports = [
    ../patterns/reliquary.nix
    ./conduits.nix
    ./router.nix
  ];

  # The estate's bucket, under another key.
  terraform.backend.s3 = {
    bucket = "opentofu";
    key = "network.tfstate";
    region = "main";
    endpoints.s3 = "https://s3.main.garage.noosphere.uk";
    skip_credentials_validation = true;
    skip_requesting_account_id = true;
    skip_metadata_api_check = true;
    skip_region_validation = true;
    use_path_style = true;
  };
}
