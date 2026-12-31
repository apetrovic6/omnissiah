# One tile on the Glance Services page for a service outside the cluster
# (apps/augur/glances/_config/services.nix): name, description, icon and a live
# status, rendered next to the cluster's glance-k8s tiles of the same category.
#
# Shared by the NixOS option `imperium.dashboard.<name>` (./dashboard.nix) and
# the hand-kept list of devices without a NixOS config
# (apps/augur/glances/_devices.nix), so both are typed the same way. It refers
# to no outer `config`; the Glance collector adds the host.
{ lib }:
let
  inherit (lib) mkOption types toSentenceCase;
in
types.submodule (
  { name, ... }:
  {
    options = {
      title = mkOption {
        type = types.str;
        default = toSentenceCase name;
        description = "Name shown on the tile.";
      };

      description = mkOption {
        type = types.str;
        default = "";
        description = "One line under the name, like the cluster tiles' `glance/description`.";
      };

      category = mkOption {
        type = types.str;
        example = "media";
        description = ''
          Services page category the tile is listed in: one of the ids in
          `categories` of apps/augur/glances/_config/services.nix (an unknown id
          fails the render rather than hiding the tile).
        '';
      };

      url = mkOption {
        type = types.str;
        description = "Where the tile links to; also the health probe unless checkUrl is set. Must be reachable from the Glance pod.";
      };

      checkUrl = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Health probe. Prefer an endpoint that answers JSON: the probe runs in a
          Glance template, where a 2xx with a non-JSON body still counts as up
          but logs two errors per refresh.
        '';
      };

      acceptJson = mkOption {
        type = types.bool;
        default = false;
        description = "Send `Accept: application/json` with the probe (Plex answers XML otherwise).";
      };

      icon = mkOption {
        type = types.str;
        default = "di:${name}";
        description = "di: (dashboard-icons), sh: (selfh.st), si: (Simple Icons), mdi:, or a URL. A `.png` suffix picks the PNG.";
      };

      allowInsecure = mkOption {
        type = types.bool;
        default = false;
        description = "Accept a self-signed certificate. Only for raw-IP targets with no real certificate.";
      };

      family = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "Photos and videos";
        description = ''
          Puts the service on the family page too (apps/augur/glances/family.nix), with
          this line under its name. Say what it is for, not what it is.
        '';
      };

      altStatusCodes = mkOption {
        type = types.listOf types.int;
        default = [ ];
        description = "Status codes besides 2xx that count as up.";
      };
    };
  }
)
