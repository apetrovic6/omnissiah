{ ... }: {
  perSystem =
    {
      pkgs,
      inputs',
      self',
      ...
    }:
    {
      treefmt = {
        projectRootFile = "flake.nix";
        programs.nixfmt.enable = true; # Nix formatter (the nixpkgs standard, RFC 166)
        # add more: programs.prettier.enable = true; etc.
      };

      devShells.default = pkgs.mkShell {
        packages = with pkgs; [
          inputs'.clan-core.packages.clan-cli
          inputs'.nixidy.packages.default
          sops
          argocd
          nil
          nixd
          garage_2
          self'.packages.tofunix
          # Structural search and rewrite by syntax tree, Nix included
          # (`ast-grep run -l nix -p 'lib.mkIf $C $B'`); see the ast-grep skill.
          ast-grep
          # rituals/drv-compare.sh compares two machine drvPaths; see its docs
          # entry in docs/manual.md.
          nix-diff
          # modules/rites/secret-scan.nix; the shellHook below installs its hook.
          self'.packages.secret-scan
          # `flake-bump [input ...]`: a manual bump the pre-push hook accepts
          # (modules/rites/flake-bump.nix).
          self'.packages.flake-bump
        ];
        # The secret-scan pre-push hook, in the common git dir (every worktree).
        # Rewritten only when it differs, so entering the shell stays quick.
        # Opt out: SECRET_SCAN_NO_HOOK=1. Skip one push: SECRET_SCAN_SKIP=1 git
        # push, or --no-verify. No git, or not this repository: nothing happens.
        shellHook = ''
          if [ -z "''${SECRET_SCAN_NO_HOOK:-}" ] && command -v git >/dev/null 2>&1; then
            ${pkgs.lib.getExe self'.packages.secret-scan} install-hook --quiet || true
          fi
        '';
      };
    };
}
