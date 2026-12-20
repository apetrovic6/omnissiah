{
  lib,
  self,
  ...
}:
{
  # Shared by every workstation's home-manager config: _home-configuration.nix
  # (NixOS) and _home-configuration-darwin.nix (genetor).

  # ── SSH client config and public keys ────────────────────────────────────
  # Declarative so every workstation gets the same ~/.ssh/config instead of it
  # being copied between machines by hand and drifting.
  #
  # Only the PUBLIC halves live here. The private keys are held by the
  # Bitwarden SSH agent, which is why every IdentityFile below points at a
  # .pub: ssh offers the public key and the agent supplies the signature. A
  # machine without the agent running gets a working config and no ability to
  # authenticate -- the config alone is not enough.
  #
  # Deliberately NOT managed here: known_hosts (mutable, per-machine, and
  # home-manager would make it a read-only store symlink that ssh cannot
  # append to) and ~/.ssh/opentofu/id_rsa, which is a real private key and
  # must not go into the world-readable Nix store.
  programs.ssh = {
    enable = true;

    # `ssh root@ryza` and friends: one alias per machine in the chart
    # (modules/cartographa/_chart.nix), resolved here rather than in DNS.
    # The `*.ugalabugala.org` wildcard would answer every name with cerberus,
    # and SSH must keep working when Blocky is the thing being fixed. Only
    # the address is set; keys come from the blocks below (ssh merges every
    # matching Host block), and known_hosts stays keyed by the IP.
    # OpenSSH directive names (programs.ssh.settings): the attribute name is the
    # Host pattern unless `header` is set.
    enableDefaultConfig = false;
    # Not `k8s`: the Kubernetes API VIP, which moves between control-plane
    # nodes (and their host keys).
    settings = lib.mapAttrs (_: ip: { HostName = ip; }) (removeAttrs self.lib.hosts [ "k8s" ]) // {
      "github.com" = {
        HostName = "github.com";
        User = "git";
        IdentityFile = "~/.ssh/devzero.pub";
        IdentitiesOnly = true;
      };

      # Codilas self-hosted GitLab (natl/monorepo). Only the codilas key is
      # authorized there; unpinned, it can sort past MaxAuthTries in the agent.
      "gitlab.codilas.com" = {
        User = "git";
        Port = 8022;
        IdentityFile = "~/.ssh/codilas.pub";
        IdentitiesOnly = true;
      };

      "forge.${self.lib.lab.domain}" = {
        HostName = self.lib.hosts.cerberus;
        Port = 2222;
        # The wildcard *.ugalabugala.org record resolves to cerberus for every
        # name, so the IP is pinned above and the host-IP check would fail.
        CheckHostIP = false;
        IdentityFile = "~/.ssh/apetrovic.pub";
        IdentitiesOnly = true;
      };

      # clan deploy targets (inventory/machines.nix). The Bitwarden agent holds
      # more keys than sshd's MaxAuthTries (6) allows offers for, and the only
      # key root accepts (modules/stc/sshd.nix) sorts 7th -- so without
      # pinning it here the connection is cut with "Too many authentication
      # failures" before that key is ever tried. clan overwrites NIX_SSHOPTS
      # with its own options, so ssh_config is the only place this can be set
      # for `clan machines update`.
      #
      # Keep the addresses in step with inventory/machines.nix: a target that
      # is missing from this list silently reverts to the failure above.
      "clan-targets" = {
        header =
          "Host "
          + lib.concatStringsSep " " (
            [
              "localhost"
              "127.0.0.1"
              "::1"
              "phalanx"
              "enginseer"
              "genetor"
              "cerberus"
              "cypramundi"
              "terra"
              "luna"
              "sol"
              "servitor"
              "ryza"
              "stygies"
              "lucius"
              "phobos"
              self.lib.hosts.phalanx # phalanx
              self.lib.hosts.enginseer # enginseer
              self.lib.hosts.servitor # servitor
              self.lib.hosts.genetor
              self.lib.hosts.cerberus # cerberus
              self.lib.hosts.terra # terra
              self.lib.hosts.luna
              self.lib.hosts.sol
              self.lib.hosts.mars # mars
              self.lib.hosts.cypramundi # cypramundi
              self.lib.hosts.alfrost # alfrost
              self.lib.hosts.ryza
              self.lib.hosts.stygies
              self.lib.hosts.lucius
              self.lib.hosts.phobos
            ]
            ++ lib.optionals (self.lib.hosts ? titan) [
              "titan"
              self.lib.hosts.titan
            ]
          );
        IdentityFile = "~/.ssh/apetrovic.pub";
        IdentitiesOnly = true;
      };

      # Home Manager's old implicit defaults, written out now that
      # enableDefaultConfig is off (upstream is dropping them), so the generated
      # ~/.ssh/config stays as it was. Last, like before.
      "*" = lib.hm.dag.entryAfter [ "clan-targets" ] {
        AddKeysToAgent = "no";
        Compression = false;
        ControlMaster = "no";
        ControlPath = "~/.ssh/master-%r@%n:%p";
        ControlPersist = "no";
        ForwardAgent = false;
        HashKnownHosts = false;
        ServerAliveCountMax = 3;
        ServerAliveInterval = 0;
        UserKnownHostsFile = "~/.ssh/known_hosts";
      };
    };
  };

  home.file = {
    ".ssh/apetrovic.pub".text = ''
      ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOuTvHKw/dHSm0NLjCQsk/9sPyNRerLB/wWuwitVpvdg
    '';
    ".ssh/devzero.pub".text = ''
      ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM5HUXziQ+9jPfnqvCmd4MAIyMolk3EfDdGgHta8kEDM devzero
    '';
    ".ssh/codilas.pub".text = ''
      ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB3Mce+RNo8zHxm3IPryIOfiVl1rvqejZHsm+9BFdPFX codilas
    '';
    ".ssh/forgejo.pub".text = ''
      ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAID/JTrEMUUkts8LUq0JKzqcQIr/t7k26jjlq7nVNxnFq forgejo
    '';
  };
}
