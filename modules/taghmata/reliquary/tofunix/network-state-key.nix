{ self, ... }: {
  flake.nixosModules.reliquary = { pkgs, ... }: {
    clan.core.vars.generators = self.lib.mkSopsGenerators pkgs {
      # The passphrase the network configuration's state and plans are
      # encrypted with (../../_tofunix/network/default.nix). The
      # `tofunix.network` wrapper decrypts it for each run. Losing it loses
      # the state; regenerating it makes the existing state unreadable.
      tofunix-network-state-key = {
        random.passphrase = "-hex 32";
        data.passphrase = "$passphrase";
      };
    };
  };
}
