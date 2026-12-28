# What is specific to the taghmata cluster in its nixidy setup. The generic
# flake-parts support is ./flake-module.nix.
{
  lib,
  config,
  self,
  ...
}:
let
  global = config.noosphere;
  ingress = import ./_modules/ingress.nix { inherit lib; };
  vars = import ../../cartographa/_vars.nix;
  chart = import ../../cartographa/_cartographa.nix;
  live = attrs: builtins.removeAttrs attrs chart.pendingCutover;

  # HOM-181: the manifests must already be valid for the Kubernetes minor two
  # past the one the nodes run, so an API removal fails CI before an RKE2
  # upgrade (HOM-224), not during it. Follows `services.rke2.package` in
  # modules/stc/_taghmata.nix (one package for every node), read from terra.
  rke2Version = self.nixosConfigurations.terra.config.services.rke2.package.version;
  apiTargetVersion = "v${lib.versions.major rke2Version}.${
    toString (lib.toInt (lib.versions.minor rke2Version) + 2)
  }.0";

  # The SSO URL, derived from provider and domain unless it is set.
  ssoUrl =
    if global.sso.url != "" then
      global.sso.url
    else if global.sso.provider != "" && global.domain != "" then
      "${lib.toLower global.sso.provider}.${global.domain}"
    else
      "";
in
{
  nixidy = {
    repository = "https://github.com/apetrovic6/omnissiah.git";
    branch = "master";

    modules = [
      # `noosphere.*` (domain, SSO), with the flake's values
      ./_modules/noosphere-options.nix

      # `garage.keys`: S3 keys and buckets, declared by the application that uses them
      ./_modules/garage-keys.nix

      ({ lib, ... }: {
        noosphere.domain = lib.mkDefault global.domain;
        noosphere.sso.provider = lib.mkDefault global.sso.provider;
        noosphere.sso.wellKnownUrl = lib.mkDefault global.sso.wellKnownUrl;
        noosphere.sso.url = lib.mkDefault ssoUrl;
      })
    ];

    # Options this repo adds to every application.
    applicationImports = [
      (import ./_modules/sops-secrets.nix { inherit vars; })
      ingress.module
    ];

    # The network chart and the vars store (modules/cartographa), and the
    # ingress annotation helper, as arguments of every module.
    extraSpecialArgs = {
      # Inactive machines must not change CoreDNS, node scrapes, or the backup
      # rules (which alert on missing clients and count their NAS repositories).
      cartographa = chart // {
        hosts = live chart.hosts;
        backup = chart.backup // {
          clients = live chart.backup.clients;
        };
      };
      inherit vars;
      inherit (ingress) ingressAnnotations;
    };

    # The applications are under ./apps, each declaring itself with
    # `nixidy.envs.prod.apps.<name>`.
    envs.prod = {
      modules = [
        {
          nixidy.bootstrapManifest.enable = true;
          nixidy.defaults.syncPolicy.autoSync = {
            enable = true;
            prune = true;
            selfHeal = false;
          };
        }
      ];
      # The sources are in modules/taghmata, the rendered manifests are not:
      # see modules/noosphere/taghmata/README.md.
      rootPath = "modules/noosphere/taghmata/nixidy/manifests/prod";
      inherit apiTargetVersion;
    };
  };

  perSystem = { ... }: {
    nixidy.crds = {
      outputPath = "modules/taghmata/nixidy/_generated";
      generatedDir = ./_generated;
    };
  };
}
