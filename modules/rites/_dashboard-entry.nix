# One entry on the Glance "Homelab" page (apps/augur/glances/_config/homelab.nix):
# a link with a live status dot, rendered as a site of a `monitor` widget.
#
# Shared by the NixOS option `imperium.dashboard.<name>` (./dashboard.nix) and
# the hand-kept list of devices without a NixOS config
# (apps/augur/glances/_devices.nix), so both are typed the same way. It refers
# to no outer `config`, which is why `group` defaults to null rather than the
# host name: the Glance collector fills that in.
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
        description = "Name shown on the page.";
      };

      url = mkOption {
        type = types.str;
        description = "Where the title links to; also the health probe unless checkUrl is set. Must be reachable from the Glance pod.";
      };

      checkUrl = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Health probe, for services whose `url` does not answer 200 or answers it from the proxy alone.";
      };

      icon = mkOption {
        type = types.nullOr types.str;
        default = "di:${name}";
        description = "Glance icon: di: (dashboard-icons), sh: (selfh.st), si: (Simple Icons), mdi:, or a URL.";
      };

      group = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Monitor widget the entry is listed in; null means the machine that declares it.";
      };

      timeout = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "5s";
        description = "Probe timeout; null keeps Glance's 3s.";
      };

      allowInsecure = mkOption {
        type = types.bool;
        default = false;
        description = "Accept a self-signed certificate. Only for raw-IP targets with no real certificate.";
      };

      altStatusCodes = mkOption {
        type = types.listOf types.int;
        default = [ ];
        description = "Status codes besides 200 that count as up.";
      };
    };
  }
)
