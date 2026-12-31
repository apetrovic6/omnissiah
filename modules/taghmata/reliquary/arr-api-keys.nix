# API keys for the yarr media stack, one generated key per app: Sonarr,
# Radarr, Lidarr, Prowlarr and SABnzbd. Each is 32 lowercase hex characters
# (`openssl rand -hex 16`), the same shape as the keys the Servarr apps mint
# themselves.
#
# They replace the keys the apps minted in their UIs, which the owner pasted
# into clan vars (the prompted sonarr/radarr vars this file used to hold, for
# Recyclarr). Generated and injected instead, so rotation is
# `clan vars generate --regenerate` + deploy; nothing is pasted.
#
# One SopsSecret, `arr-api-keys`, in the yarr namespace. The *arr apps read
# theirs through <APP>__AUTH__APIKEY, Servarr's config.xml environment
# override (apps/munitorum/yarr/_arr.nix); Recyclarr reads SONARR_API_KEY and
# RADARR_API_KEY from the same Secret; SABnzbd has no such override, so its
# init container writes SABNZBD_API_KEY into sabnzbd.ini (_sabnzbd).
{
  self,
  ...
}:
{
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      # rotate: clan vars generate --regenerate --generator arr-api-keys + deploy
      arr-api-keys = {
        namespace = "yarr";
        random.sonarr = "-hex 16";
        random.radarr = "-hex 16";
        random.lidarr = "-hex 16";
        random.prowlarr = "-hex 16";
        random.sabnzbd = "-hex 16";
        data = {
          SONARR_API_KEY = "$sonarr";
          RADARR_API_KEY = "$radarr";
          LIDARR_API_KEY = "$lidarr";
          PROWLARR_API_KEY = "$prowlarr";
          SABNZBD_API_KEY = "$sabnzbd";
        };
      };

      # Not in arr-api-keys: adding a key there would regenerate the other five.
      # rotate: clan vars generate terra --regenerate --generator chaptarr-api-key + deploy
      chaptarr-api-key = {
        namespace = "yarr";
        random.key = "-hex 16";
        data.CHAPTARR_API_KEY = "$key";
      };
    };
  };
}
