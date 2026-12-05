# CUDA packages come from the `cuda-packages` flake (manjo/cuda-packages on
# forge.ugalabugala.org), never from a local `cudaSupport` override: its CI
# builds them on the large slots and uploads them to ncps, so machines and the
# Machines workflow only substitute. A CUDA object takes 3-4 min on a 2-vCPU
# slot; llama.cpp from source (2026-12-01, jobs 1699/1700) cost 2.5 h per
# machine and pushed both workstation builds past the job limit.
#
# That flake pins its own nixpkgs on purpose (no `follows`): omnissiah's
# lock updates leave its store paths alone. It moves only when bumped there,
# then here with `nix flake update cuda-packages`; the Machines cron skips the
# input (.forgejo/workflows/machines.yml).
#
#   nixosModules.cuda       services.imperium.cuda.arch picks the host's set;
#                           .packages is that set (llama-cpp, strata-engine,
#                           strata-engine-q4-lite).
#                           Asserts the set's CUDA toolkit is not newer than
#                           the host's own nixpkgs' (the driver guard).
#   cudaAllowed             every CUDA derivation that flake builds, with its
#                           `out` path (legacyPackages, read by the check).
#   cudaArch                each machine's arch (null if none).
#   apps.cuda-provenance    fails if a machine closure has a CUDA consumer the
#                           flake does not build, or one whose closure is not
#                           complete in ncps, or if a machine with an arch has
#                           no consumer it can recognise. Run by the Machines
#                           workflow before each build.
{ self, ... }:
let
  cudaPackages = self.inputs.cuda-packages;
in
{
  flake.nixosModules.cuda = {
    # Imported by the strata module and by each host's llama-swap.nix; the key
    # makes the module system load it once.
    key = "omnissiah#nixosModules.cuda";
    imports = [
      (
        {
          config,
          lib,
          pkgs,
          ...
        }:
        let
          inherit (lib) mkOption types;
          cfg = config.services.imperium.cuda;
          system = pkgs.stdenv.hostPlatform.system;
          # The host's default toolkit tracks what its NVIDIA driver package
          # supports (both come from omnissiah's nixpkgs).
          hostCuda = pkgs.cudaPackages.cudaMajorMinorVersion;
        in
        {
          options.services.imperium.cuda = {
            arch = mkOption {
              type = types.nullOr (types.enum (builtins.attrNames cudaPackages.lib.capabilities));
              default = null;
              example = "sm86";
              description = ''
                The cuda-packages set built for this host's GPU, named by its
                SASS: sm86 = Ampere (RTX 30x0), sm89 = Ada (RTX 40x0). Replaces
                nixpkgs.config.cudaCapabilities, which nothing here reads any
                more. A new GPU generation is added in cuda-packages first.
                Required on every host that imports this module (the Strata
                module and the llama-swap configs do).
              '';
            };
            packages = mkOption {
              type = types.lazyAttrsOf types.raw;
              readOnly = true;
              default =
                if cfg.arch == null then
                  throw "services.imperium.cuda.arch is not set: this host uses a CUDA package (Strata or llama.cpp), so it must name its GPU's set (modules/rites/cuda.nix)."
                else
                  cudaPackages.legacyPackages.${system}.sets.${cfg.arch};
              defaultText = lib.literalExpression "inputs.cuda-packages.legacyPackages.\${system}.sets.\${arch}";
              description = "This host's CUDA set: llama-cpp, strata-engine, strata-engine-q4-lite, cudaVersions.";
            };
          };

          # The package's toolkit (cudart, cuBLAS, NVRTC) runs against the
          # host's driver (libcuda in /run/opengl-driver/lib), which runs every
          # older toolkit but nothing newer than what it supports. The host's
          # default toolkit stands in for that, so a cuda-packages bump that
          # got ahead of omnissiah fails here instead of at the first model
          # load. Older is fine across majors too: omnissiah moving to CUDA 14
          # does not force cuda-packages to follow. The kernel module and
          # userspace driver both come from this host and are not affected by
          # cuda-packages at all.
          config.assertions =
            if cfg.arch == null then
              [
                {
                  assertion = false;
                  message = "services.imperium.cuda.arch is not set: this host uses a CUDA package (Strata or llama.cpp), so it must name its GPU's set, e.g. \"sm86\" (modules/rites/cuda.nix).";
                }
              ]
            else
              lib.mapAttrsToList (name: version: {
                assertion = lib.versionAtLeast hostCuda version;
                message = "cuda-packages ${cfg.arch}.${name} is built with CUDA ${version}, but this host's nixpkgs (and NVIDIA driver) is at CUDA ${hostCuda}. Bump omnissiah's nixpkgs first, or pin cuda-packages' nixpkgs back (its README, \"Bumping\").";
              }) cfg.packages.cudaVersions;
        }
      )
    ];
  };

  perSystem =
    { pkgs, system, ... }:
    {
      legacyPackages.cudaAllowed = map (p: {
        drv = p.drvPath;
        out = p.outPath;
      }) (builtins.attrValues (cudaPackages.packages.${system} or { }));

      # services.imperium.cuda.arch per machine, null where unset or not
      # imported. A machine with an arch must have CUDA consumers: the
      # provenance check fails if it finds none, which is what a nixpkgs
      # rename of the redistributables would look like.
      legacyPackages.cudaArch = builtins.mapAttrs (
        _: machine: machine.config.services.imperium.cuda.arch or null
      ) self.nixosConfigurations;

      apps.cuda-provenance = {
        type = "app";
        meta.description = "Check that a machine's CUDA packages come from cuda-packages and are in ncps";
        program = pkgs.lib.getExe (
          pkgs.writeShellApplication {
            name = "cuda-provenance";
            runtimeInputs = with pkgs; [
              coreutils
              gnugrep
              jq
            ];
            text = builtins.readFile ./_cuda-provenance.sh;
          }
        );
      };
    };
}
