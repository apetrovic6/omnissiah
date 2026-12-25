# End-of-life tracking (HOM-191): what the repo cannot derive about the
# versions we run. docs/manual.md "End-of-life tracking (HOM-191)".
#
# Everything else is read where it is defined: the RKE2 minor
# (modules/taghmata/rke2/_version.nix), the NixOS channel (flake.lock), the
# Postgres major of every CNPG Cluster and the tracked charts' app versions
# (the nixidy render). The inventory and the VMRules are in
# modules/taghmata/nixidy/apps/augur/victoria-metrics/_end-of-life.nix; the
# dates come from endoflife.date into ./_eol-dates.json (`nix run .#eol-dates`).
#
# Plain data, imported without nixpkgs (`nix eval -f ... slugs`).
let
  runbook = ''docs/manual.md "End-of-life tracking (HOM-191)"'';

  # endoflife.date product slugs. `cycle`: how a version maps to the
  # product's release cycle (`major` 17.12 -> 17, `minor` 1.37.3 -> 1.37).
  products = {
    kubernetes = {
      name = "Kubernetes (RKE2)";
      cycle = "minor";
      todo = "Move RKE2 to the next minor in modules/taghmata/rke2/_version.nix, one minor per step, control plane first, node by node";
    };
    nixos = {
      name = "NixOS";
      cycle = "minor";
      todo = "Move the nixpkgs input to a supported NixOS release in flake.nix";
    };
    postgresql = {
      name = "PostgreSQL";
      cycle = "major";
      todo = "Plan a major upgrade (a new CNPG Cluster with a fresh backup, or pg_upgrade on the host), never a routine deploy";
    };
    longhorn = {
      name = "Longhorn";
      cycle = "minor";
      todo = "Bump the longhorn chart one minor at a time (Longhorn refuses to skip minors)";
    };
    cert-manager = {
      name = "cert-manager";
      cycle = "minor";
      todo = "Bump the cert-manager chart";
    };
    forgejo = {
      name = "Forgejo";
      cycle = "minor";
      todo = "Upgrade Forgejo (the cluster's forgejo chart, cerberus's pkgs.forgejo) to a supported release, preferably an LTS";
    };
    argo-cd = {
      name = "Argo CD";
      cycle = "minor";
      todo = "Bump services.rke2.autoDeployCharts.argo-cd in modules/stc/_taghmata.nix and the argo-cd entry here";
    };
    calico = {
      name = "Calico (bundled with RKE2)";
      cycle = "minor";
      todo = "Upgrade RKE2: Calico is the version its release bundles";
    };
    traefik = {
      name = "Traefik (bundled with RKE2)";
      cycle = "minor";
      todo = "Upgrade RKE2: Traefik is the version its release bundles";
    };
  };
in
{
  inherit runbook products;

  # Every slug `nix run .#eol-dates` fetches.
  slugs = builtins.attrNames products;

  # Chart name (the `helm.sh/chart` label without its version) -> product.
  # The cycle is the chart's `app.kubernetes.io/version` in the render. A
  # chart listed here that no app renders fails the render.
  charts = {
    longhorn = "longhorn";
    cert-manager = "cert-manager";
    forgejo = "forgejo";
  };

  # What a NixOS host runs, by product. modules/rites/end-of-life.nix fails
  # the host's eval when a value is wrong or a host enables Postgres or
  # Forgejo without an entry here.
  hosts = {
    cerberus = {
      postgresql = "17";
      forgejo = "17.0";
    };
    cypramundi.postgresql = "17";
  };

  # Argo CD is installed by RKE2 (autoDeployCharts in modules/stc/_taghmata.nix),
  # so it is not in the render. `chart` must equal the chart version there
  # (checked at eval by modules/rites/end-of-life.nix); `cycle` is the chart's
  # appVersion (quay.io/argoproj/argocd:v3.5.3 for chart 10.9.6).
  argo-cd = {
    chart = "10.9.6";
    cycle = "3.5";
  };

  # Components RKE2 bundles, recorded from the live cluster for the RKE2
  # minor in `rke2`. When modules/taghmata/rke2/_version.nix moves to another
  # minor, these count as missing until they are re-recorded (the manual has
  # the kubectl command).
  rke2Bundled = {
    rke2 = "1.37";
    calico = "3.33";
    traefik = "3.7";
  };

  # What we run but do not track, and why. A reason is required.
  untracked = {
    cloudnative-pg = "not on endoflife.date; CloudNativePG supports its latest minor releases (cloudnative-pg.io/documentation/current/supported_releases)";
    proxmox-ve = "version not in the repo; record it by hand (HOM-191)";
    proxmox-backup-server = "version not in the repo; record it by hand (HOM-191)";
    synology-dsm = "version not in the repo; record it by hand (HOM-191)";
    home-assistant = "not on endoflife.date; cerberus runs nixpkgs' home-assistant, which follows the latest release";
    immich = "not on endoflife.date; cerberus runs nixpkgs' immich, which follows the latest release";
  };

  # The dates are re-fetched at least this often (EndOfLifeDatesStale).
  staleAfterDays = 60;
}
