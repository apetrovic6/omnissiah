# Harbor is being retired (HOM-349). OpenTofu forgets what it managed there and
# destroys nothing: a Harbor project can't be dropped from here without its
# stored images, and those go only when the owner says so.
#
# Once this is applied, the file goes, and with it the provider and its
# credential (../conduits.nix). The OIDC client goes together with the app.
let
  forget =
    type:
    map (name: {
      from = "${type}.${name}";
      lifecycle.destroy = false;
    });
in
{
  # The tofunix module has no option for `removed` blocks.
  finalExtra = [
    {
      removed =
        forget "harbor_robot_account" [
          "davical-ci"
          "pilot-ci"
        ]
        ++ forget "harbor_project" [
          "davical"
          "docker_cache"
          "ghcr_cache"
          "pilot"
        ]
        ++ forget "harbor_registry" [
          "docker"
          "ghcr"
        ];
    }
  ];
}
