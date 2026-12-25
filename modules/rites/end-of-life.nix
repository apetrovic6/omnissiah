# End-of-life tracking (HOM-191): keep modules/cartographa/_eol.nix true for
# this host. docs/manual.md "End-of-life tracking (HOM-191)".
#
# Imported by the `base` role. Eval-time assertions only, no configuration:
# the versions a host runs (Postgres major, Forgejo minor, the Argo CD chart
# RKE2 installs) must be the ones the end-of-life alerts are generated for.
# A host that starts running one without an entry, or moves to another
# version, stops evaluating with the one-line fix in the message.
{ self, ... }:
{
  flake.nixosModules.end-of-life =
    { config, lib, ... }:
    let
      eol = self.lib.eol;
      host = config.networking.hostName;
      recorded = eol.hosts.${host} or { };
      fix = "Then run `nix run .#eol-dates` and `nix run .#render-prod`, and commit both (docs/manual.md \"End-of-life tracking (HOM-191)\").";

      # One tracked service: `running` is its cycle, or null when it is off.
      check =
        product: running:
        let
          entry = recorded.${product} or null;
        in
        {
          assertion = entry == running;
          message =
            if running == null then
              "end-of-life: modules/cartographa/_eol.nix says ${host} runs ${product} ${entry}, but it does not. Remove `hosts.${host}.${product}` there. ${fix}"
            else
              "end-of-life: ${host} runs ${product} ${running}, but modules/cartographa/_eol.nix says ${
                if entry == null then "nothing" else entry
              }. Set `hosts.${host}.${product} = \"${running}\";` there. ${fix}";
        };

      pg = config.services.postgresql;
      forgejo = config.services.forgejo;
      # The rke2 module's `apply` keeps only the fetched chart, whose name
      # fetchHelm builds as <repo>-<name>-<version>.tgz.
      argo = config.services.rke2.autoDeployCharts.argo-cd or null;
      argoVersion =
        let
          m = builtins.match ".*-argo-cd-([^-]+)\\.tgz" argo.package.name;
        in
        if m == null then "unknown (chart package ${argo.package.name})" else builtins.head m;
    in
    {
      assertions = [
        (check "postgresql" (if pg.enable then lib.versions.major pg.package.version else null))
        (check "forgejo" (if forgejo.enable then lib.versions.majorMinor forgejo.package.version else null))
      ]
      ++ lib.optional (argo != null && argo.enable) {
        assertion = argoVersion == eol.argo-cd.chart;
        message = "end-of-life: ${host} installs the argo-cd chart ${argoVersion}, but modules/cartographa/_eol.nix says ${eol.argo-cd.chart}. Set `argo-cd.chart = \"${argoVersion}\";` there, and `argo-cd.cycle` to that chart's Argo CD minor if it moved (its appVersion). ${fix}";
      };
    };
}
