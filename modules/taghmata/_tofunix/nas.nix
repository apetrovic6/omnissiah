# Existing manjaca exports. Keep every rule in DSM order during adoption.
{ lib, ... }:
let
  rule = client: {
    inherit client;
    privilege = "rw";
    root_squash = "root";
    async = true;
    insecure = true;
    crossmnt = true;
    security_flavor = {
      sys = true;
      kerberos = false;
      kerberos_integrity = false;
      kerberos_privacy = false;
    };
  };
  allAdmin = client: (rule client) // { root_squash = "all_admin"; };
  clusterClients = [
    "192.168.1.138"
    "192.168.1.232"
    "192.168.1.42"
  ];
  settings = {
    vol_path = "/volume1";
    desc = "";
    hidden = false;
    # The capture did not report hide_unreadable; leave it unmanaged.
    recycle_bin = true;
    recycle_bin_admin_only = true;
    enable_share_cow = true;
    enable_share_compress = true;
    quota_mb = 0;
    force_destroy = false;
  };
in
{
  nas.shares =
    lib.mapAttrs
      (_: share: {
        adopt = true;
        settings = settings // (share.settings or { });
        inherit (share) nfsRules;
      })
      {
        selfhosted.nfsRules = map allAdmin clusterClients;
        longhorn_backup.nfsRules = map allAdmin clusterClients;
        data = {
          settings = {
            recycle_bin = false;
            recycle_bin_admin_only = false;
            enable_share_cow = false;
            enable_share_compress = false;
          };
          nfsRules = [
            (allAdmin "192.168.1.81")
            (lib.recursiveUpdate (allAdmin "192.168.1.46") { security_flavor.kerberos_privacy = true; })
            (rule "192.168.1.243")
          ]
          ++ map rule clusterClients
          ++ [
            (allAdmin "192.168.1.16")
            (rule "192.168.1.48")
          ];
        };
        media.nfsRules = [ (rule "192.168.1.243") ];
        postgres_backup.nfsRules = map rule [
          "192.168.1.105"
          "192.168.1.243"
        ];
        git.nfsRules = [ (rule "192.168.1.105") ];
        photos.nfsRules = [ (rule "192.168.1.105") ];
        iso.nfsRules = map allAdmin [
          "192.168.1.10"
          "192.168.1.11"
        ];
        programica.nfsRules = [ (rule "192.168.1.243") ];
        programica2.nfsRules = [
          (rule "192.168.1.180")
          (allAdmin "192.168.1.16")
        ];
        nextcloud = {
          settings.enable_share_compress = false;
          nfsRules = [ ((rule "192.168.1.81") // { insecure = false; }) ];
        };
      };
}
