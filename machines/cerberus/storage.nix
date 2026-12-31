# Mounts from the Synology NAS (manjaca), over NFS and SMB.
{
  self,
  lib,
  ...
}:
{
  services.imperium.nfs =
    let
      serverRoot = "/mnt/nas";
    in
    {
      enable = true;

      hosts.manjaca =
        let
          nasRoot = "/volume1";
        in
        {
          host = self.lib.hosts.manjaca.ip;

          exports.backup = {
            remotePath = "${nasRoot}/postgres_backup"; # path on the NAS
            mountPoint = "${serverRoot}/postgres_backup";
          };

          exports.git = {
            remotePath = "${nasRoot}/git";
            mountPoint = "${serverRoot}/git";
            nfsVersion = "3";
            extraOptions = [ "nolock" ];
          };

          # NFSv3 like git: after the 2026-12-10 power loss the v4.1 mount hung past
          # its 30 s mount timeout at boot (likely the NAS holding the old client
          # state through its grace period) while v3 git mounted at once, and
          # immich-server failed on the dependency. Immich is the only client, so
          # local locks (nolock) are enough.
          exports.photos = {
            remotePath = "${nasRoot}/photos";
            mountPoint = "${serverRoot}/photos";
            nfsVersion = "3";
            extraOptions = [ "nolock" ];
          };

          # exports.media = {
          #   remotePath = "/volume1/media";
          #   mountPoint = "/mnt/nas/media";
          # };

          # exports.selfhosted = {
          #   remotePath = "/volume1/selfhosted";
          #   mountPoint = "/mnt/nas/selfhosted";
          # };
        };
    };

  users.users.postgres.extraGroups = [ "backup" ];

  users.groups.backup = {
    gid = 65539;
  };

  services.imperium.smb.enable = true;

  services.imperium.smb.hosts.manjaca = {
    host = self.lib.hosts.manjaca.ip;
    credentialsVarName = "manjaca-nas-credentials";

    shares.data = {
      mountPoint = "/mnt/nas/data";
      gid = 1337;
      # The mount's owner is uid 1000 and the cifs default mode is 0755, so
      # Plex (group media) could only read. It saves optimized versions next to
      # the source files ("Plex Versions"), which needs group write.
      extraOptions = [
        "file_mode=0775"
        "dir_mode=0775"
      ];
    };

    # shares.docker = {
    #   mountPoint = "/mnt/nas/docker";
    # };

    shares.selfhosted = {
      mountPoint = "/mnt/nas/selfhosted";
    };
  };
}
