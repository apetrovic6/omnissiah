# The OpenTofu configuration of the home network: the MikroTik routers. Built
# into `nix run .#tofunix.network` by ../../tofunix.nix, beside the estate's
# `tofunix`, from the same pinned providers and lock file.
#
#   conduits.nix  the RouterOS provider and the relic it logs in with
#   router.nix    the hAP ax3's identity
#   lan.nix       its LAN address, staged off, and defconf's DHCP client on ether1
#   dhcp.nix      its LAN DHCP from cartographa, staged disabled
#   firewall.nix  its IPv4 firewall and NAT, on defconf's adopted WAN/LAN lists
#   services.nix  its management services, DNS, IPv6 (off), MAC WinBox
#   wan.nix       its internet connection over PPPoE, staged off
#   wifi.nix      its two radios, staged off; name and passphrase from a var
#
# Its own state, not the estate's: the RouterOS provider calls the router
# while it is being configured, so with the router in the estate's state every
# plan of the forges, Pocket ID or the NAS would fail whenever the router was
# unreachable or not set up yet (docs/manual.md "MikroTik routers").
{ config, lib, ... }:
let
  # The state and saved plans are encrypted, so the bucket, its S3 key and
  # its backups hold only ciphertext; the state holds the router's password.
  # The key provider is not here: the wrapper (../../tofunix.nix) passes it in
  # TF_ENCRYPTION from the `tofunix-network-state-key` var. Without it every
  # command fails, and nothing is written in plain text (`enforced`).
  encryption = {
    method.aes_gcm.network.keys = "\${key_provider.pbkdf2.network}";
    # Static references: bare, not "\${...}".
    state = {
      method = "method.aes_gcm.network";
      enforced = true;
    };
    plan = {
      method = "method.aes_gcm.network";
      enforced = true;
    };
  };
in
{
  imports = [
    ../patterns/reliquary.nix
    # `importBlocks`, the only writer of `final.import` (./firewall.nix).
    ../patterns/imports.nix
    ./conduits.nix
    ./router.nix
    ./lan.nix
    ./dhcp.nix
    ./firewall.nix
    ./services.nix
    ./wifi.nix
    ./wan.nix
  ];

  # tofunix's module has no option for `terraform.encryption`, and its
  # `terraform` option cannot be extended, so add the block to the JSON.
  finalJson = lib.mkForce (
    builtins.toJSON (lib.recursiveUpdate config.final { terraform = { inherit encryption; }; })
  );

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
