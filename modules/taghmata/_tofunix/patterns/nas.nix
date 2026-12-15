{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  inherit (config.nas) shares;
  nfsShares = lib.filterAttrs (_: share: share.nfsRules != null) shares;
  importsFor =
    type: resources:
    lib.mapAttrsToList (name: _: {
      to = "${type}.${name}";
      id = name;
    }) (lib.filterAttrs (_: share: share.adopt) resources);
in
{
  options.nas.shares = mkOption {
    type = types.attrsOf (
      types.submodule {
        options = {
          settings = mkOption {
            type = types.attrs;
            description = "Synology share attributes, as accepted by the provider.";
          };
          nfsRules = mkOption {
            type = types.nullOr (types.listOf types.attrs);
            default = null;
            description = "Ordered, authoritative NFS rules. Null leaves them unmanaged; an empty list clears them.";
          };
          adopt = mkOption {
            type = types.bool;
            default = false;
            description = "Import the existing share and its managed NFS rules by share name.";
          };
        };
      }
    );
    default = { };
    description = "Synology shared folders, keyed by their DSM names.";
  };

  config = {
    resource.synology_share = lib.mapAttrs (
      name: share:
      share.settings
      // {
        inherit name;
        lifecycle.prevent_destroy = true;
      }
    ) shares;

    resource.synology_nfs_rules = lib.mapAttrs (name: share: {
      share = "\${synology_share.${name}.name}";
      rules = share.nfsRules;
      clear_on_destroy = false;
    }) nfsShares;

    # The pinned tofunix module has no import option; final adds top-level JSON blocks.
    final.import = importsFor "synology_share" shares ++ importsFor "synology_nfs_rules" nfsShares;
  };
}
