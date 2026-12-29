# The state of one network device (../network, ../hallway): its own key in the
# estate's bucket, encrypted by OpenTofu.
#
#   imports = [ (import ../patterns/encrypted-state.nix "network") ];
#
# State and saved plans are encrypted, so the bucket, its S3 key and its
# backups hold only ciphertext; the state holds the device's password and the
# Wi-Fi's. The key provider is not here: the wrapper (../../tofunix.nix) passes
# it in TF_ENCRYPTION from the `tofunix-network-state-key` var, the same for
# every device, hence one name, `network`. Without it every command fails, and
# nothing is written in plain text (`enforced`).
name:
{ config, lib, ... }:
let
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
  # tofunix's module has no option for `terraform.encryption`, and its
  # `terraform` option cannot be extended, so add the block to the JSON.
  finalJson = lib.mkForce (
    builtins.toJSON (lib.recursiveUpdate config.final { terraform = { inherit encryption; }; })
  );

  # The estate's bucket, under another key.
  terraform.backend.s3 = {
    bucket = "opentofu";
    key = "${name}.tfstate";
    region = "main";
    endpoints.s3 = "https://s3.main.garage.noosphere.uk";
    skip_credentials_validation = true;
    skip_requesting_account_id = true;
    skip_metadata_api_check = true;
    skip_region_validation = true;
    use_path_style = true;
  };
}
