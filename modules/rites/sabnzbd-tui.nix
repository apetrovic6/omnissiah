# SABnzbd's API key for sabnzbd-tui, whose home-manager module
# (programs.sabnzbd-tui in modules/users/apetrovic/_home-configuration.nix) reads it
# at start through apiKeyFile.
#
# Prompted, not derived: the arr-api-keys var holds SABnzbd's key only
# sops-encrypted to the cluster, so the workstations keep their own copy.
# Shared, so one answer serves every machine that imports this module. Owned
# by apetrovic, who runs the program.
#
# Set it, and set it again after every arr-api-keys rotation
# (docs/manual.md "yarr API key rotation (HOM-220)"):
#   nix run nixpkgs#sops -- decrypt --input-type yaml \
#     --extract '["spec"]["secretTemplates"][0]["stringData"]["SABNZBD_API_KEY"]' \
#     vars/shared/arr-api-keys/arr-api-keys/value \
#     | clan vars set <machine> sabnzbd-tui-api-key/api-key
{ ... }: {
  flake.nixosModules.sabnzbd-tui =
    { pkgs, ... }:
    {
      clan.core.vars.generators.sabnzbd-tui-api-key = {
        share = true;
        prompts.api-key = {
          description = "SABnzbd API key (SABNZBD_API_KEY in the arr-api-keys var)";
          type = "hidden";
        };
        files.api-key.owner = "apetrovic";
        runtimeInputs = [ pkgs.coreutils ];
        script = ''
          tr -d '[:space:]' < "$prompts/api-key" > "$out/api-key"
          test -s "$out/api-key"
        '';
      };
    };
}
