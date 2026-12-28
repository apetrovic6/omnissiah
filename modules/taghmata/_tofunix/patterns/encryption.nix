# Encryption of the estate's state and plans. The routers' is in
# ./encrypted-state.nix: they never had a plain state to migrate.
# The key provider is not here: the wrapper (../../tofunix.nix) passes it in
# TF_ENCRYPTION from the `tofunix-state-key` var, so no secret lands in the Nix store.
# This is the only writer of `finalJson`, and a plain one: a second plain
# definition is a conflict error. A `lib.mkForce` definition would silently
# override it and drop the encryption, so `checks.tofunix-encryption` asserts the
# expected block is present. Modules add blocks via
# `finalExtra` (the same idea as `importBlocks` in ./imports.nix).
{ config, lib, ... }:
let
  cfg = config.stateEncryption;
  aes = "method.aes_gcm.${cfg.name}";
  plain = "method.unencrypted.migrate";
  encryption = {
    method = {
      aes_gcm.${cfg.name}.keys = "\${key_provider.pbkdf2.${cfg.name}}";
    }
    // lib.optionalAttrs (cfg.mode != "enforced") { unencrypted.migrate = { }; };
    plan = {
      method = aes;
      enforced = true;
    };
    # migrate reads plaintext through the fallback and writes ciphertext;
    # rollback (incident only) does the reverse. Names stay stable across
    # modes: the encrypted metadata is bound to them.
    state =
      if cfg.mode == "enforced" then
        {
          method = aes;
          enforced = true;
        }
      else if cfg.mode == "migrate" then
        {
          method = aes;
          enforced = false;
          fallback.method = plain;
        }
      else
        {
          method = plain;
          enforced = false;
          fallback.method = aes;
        };
  };
in
{
  options.stateEncryption = {
    name = lib.mkOption {
      type = lib.types.str;
      description = "Method and key provider name; the wrapper passes the matching pbkdf2 key.";
    };
    mode = lib.mkOption {
      type = lib.types.enum [
        "migrate"
        "enforced"
        "rollback"
      ];
      default = "enforced";
      description = "migrate: plain read, encrypted write. enforced: ciphertext only. rollback: encrypted read, plain write.";
    };
  };
  options.finalExtra = lib.mkOption {
    type = lib.types.listOf lib.types.attrs;
    default = [ ];
    description = "Extra JSON merged into final, for blocks the tofunix module has no option for.";
  };
  config.finalJson = builtins.toJSON (
    lib.foldl' lib.recursiveUpdate config.final (
      [ { terraform.encryption = encryption; } ] ++ config.finalExtra
    )
  );
}
