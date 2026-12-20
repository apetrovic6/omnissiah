# clan-core's sshd service on every NixOS machine: sshd with the persistent
# host keys of the `openssh` generator, password logins off, and SSH access for
# root with the key below. It replaces the deprecated `admin` service (HOM-217),
# which used the same `openssh` generator, so the host keys stay.
# Docs: https://docs.clan.lol/services/official/sshd
{
  clan.inventory.instances.sshd = {
    # `nixos`, not `all`: admin configured NixOS machines only, so genetor
    # (darwin) stays as it was.
    roles.server.tags.nixos = { };
    roles.server.settings = {
      # SSH access for root on every machine. Per machine, use
      # users.users.root.openssh.authorizedKeys.keys instead.
      authorizedKeys.admin = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOuTvHKw/dHSm0NLjCQsk/9sPyNRerLB/wWuwitVpvdg";
      # admin had no host certificates; a host CA would be HOM-166.
      certificate.enable = false;
    };
  };
}
