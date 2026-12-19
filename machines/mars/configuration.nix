{ lib, ... }:
{
  imports = [ ./network.nix ];

  virtualisation.incus.agent.enable = true;
  services.qemuGuest.enable = lib.mkForce false;
}
