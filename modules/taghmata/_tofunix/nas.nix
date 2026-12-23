# Existing manjaca exports. Keep every rule in DSM order during adoption.
{ lib, ... }:
let
  inherit (import ../../cartographa/_cartographa.nix) hosts;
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
  # Every RKE2 node can run a csi-driver-nfs mount or a Longhorn backup.
  # The adopted three come first so their DSM order is unchanged.
  clusterClients =
    with hosts;
    map (host: host.ip) [
      terra
      luna
      sol
      mars # runs the csi-driver-nfs controller
      lucius
      phobos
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
            (lib.recursiveUpdate (allAdmin hosts.phalanx.ip) { security_flavor.kerberos_privacy = true; })
            (rule hosts.keksic.ip)
          ]
          ++ map rule clusterClients;
        };
        media.nfsRules = [ (rule hosts.keksic.ip) ];
        postgres_backup.nfsRules = map (host: rule host.ip) (
          with hosts;
          [
            cerberus
            keksic
          ]
        );
        git.nfsRules = [ (rule hosts.cerberus.ip) ];
        photos.nfsRules = [ (rule hosts.cerberus.ip) ];
        iso.nfsRules = map (host: allAdmin host.ip) (
          with hosts;
          [
            proxmox
            titan # pve2 until the HOM-209 cutover, same address
            # Read-write from the workstation: uploads ISOs and images, and
            # verifies the HOM-209 staging images independently of pve2.
            phalanx
          ]
        );
        programica.nfsRules = [ (rule hosts.keksic.ip) ];
        # Its clients (.180, .16) are gone; keep the share, export it nowhere.
        programica2.nfsRules = [ ];
        nextcloud = {
          settings.enable_share_compress = false;
          # Nextcloud is retired; keep the data, export it nowhere.
          nfsRules = [ ];
        };
      };
}
