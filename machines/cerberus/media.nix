# Media libraries: Plex, Immich and Audiobookshelf, and the Intel GPU they
# transcode with.
{
  self,
  lib,
  config,
  pkgs,
  ...
}:
{
  boot.kernelModules = [ "i915" ];

  # Without the GuC and DMC firmware the i915 driver declares the GPU wedged at
  # boot, and every transcode runs on the CPU.
  hardware.enableRedistributableFirmware = true;

  hardware.graphics.enable = true;

  hardware.graphics.extraPackages = with pkgs; [
    intel-media-driver
    libva-vdpau-driver
  ];

  users.users.audiobookshelf.extraGroups = [ "media" ];

  services.imperium.audiobookshelf = {
    enable = true;
    port = 8008;
    group = "media";
    openFirewall = false;
    subdomain = "audiobookshelf";
  };

  # The media lives on NFS, but the immich module only orders the server after
  # /var/lib/immich. Without the mount dependency, shutdown can unmount
  # /mnt/nas/photos while immich still holds files there, and the unmount
  # waits on it.
  systemd.services.immich-server.unitConfig.RequiresMountsFor = [
    config.services.imperium.immich.mediaLocation
  ];

  services.imperium.immich = {
    enable = true;

    host = "0.0.0.0";
    port = 2283;
    openFirewall = true;

    database = {
      name = "immich";
      host = "127.0.0.1";
      port = 5432;
    };

    subdomain = "immich";

    user = "immich";
    group = "photos";
    mediaLocation = "/mnt/nas/photos/immich";
    accelerationDevices = [ "/dev/dri/renderD128" ];
  };

  services.imperium.plex = {
    enable = true;
    port = 32400; # This is just for Caddy, Plex doesn't expose a port option.
    openFirewall = true;
    user = "plex";
    group = "media";
    accelerationDevices = [ "*" ];
  };

  # The Tautulli service moved to taghmata; keep the old LAN/VPN URL working.
  services.caddy.virtualHosts."${self.lib.mkDomain "tautulli"}".extraConfig =
    self.lib.mkRedirectVHost "https://tautulli.${config.noosphere.domain}";

  # Tiles on the Glance Services page (modules/rites/dashboard.nix). Plex and
  # Immich have no di: icon, hence sh:. Plex answers 401 at / without a token,
  # so it is probed at /identity, as JSON (XML otherwise).
  imperium.dashboard =
    let
      labUrl = name: "https://${config.services.imperium.${name}.subdomain}.${self.lib.lab.domain}";
    in
    {
      immich = {
        category = "media";
        description = "Photos and videos";
        family = "Photos and videos";
        url = labUrl "immich";
        checkUrl = "${labUrl "immich"}/api/server/ping";
        icon = "sh:immich";
      };
      plex = {
        category = "media";
        description = "Movies and shows";
        family = "Watch films and series";
        url = labUrl "plex";
        checkUrl = "${labUrl "plex"}/identity";
        acceptJson = true;
        icon = "sh:plex";
      };
      audiobookshelf = {
        category = "media";
        description = "Audiobooks and podcasts";
        family = "Listen to audiobooks and podcasts";
        url = labUrl "audiobookshelf";
        checkUrl = "${labUrl "audiobookshelf"}/healthcheck";
      };
    };

  users.users.plex.extraGroups = [ "media" ];

  # In the nightly borg backup (modules/stc/borgbackup.nix, docs/manual.md "Backups"): the zips
  # of Audiobookshelf's own backup (on in its UI, 01:30, 7 kept, ~89 MB each),
  # finished files that need no stop. cerberus's borg job starts at 02:30
  # (modules/cartographa/_chart.nix `backup.clients`), after it.
  clan.core.state.audiobookshelf = {
    folders = [
      "/var/lib/audiobookshelf/metadata/backups"
    ];
  };

  users.users.immich.extraGroups = [ "photos" ];

  users.groups.photos = {
    gid = 65541;
  };

  users.groups.media = {
    gid = 1337;
  };
}
