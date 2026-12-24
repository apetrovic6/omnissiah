# checks.end-of-life-coverage (HOM-191): every inventoried product and cycle
# has an end-of-life date. docs/manual.md "End-of-life tracking (HOM-191)".
#
# The render puts an `EndOfLifeDateMissing` rule in VMRule vm-end-of-life for
# every cycle with no date in modules/cartographa/_eol-dates.json (a product
# never fetched, a cycle the fetch predates, bundled versions recorded for
# another RKE2 minor). `guard` fails on any, so a new product or a bump
# without a fetch fails CI; nixidyChecks proves the committed render is the
# source's.
#
# Mutation tests: the guard must fail on the generator's output for each
# mutant below (and name its product), and the inventory must throw on the
# inputs it refuses. The unmutated fixture, with the real _eol.nix,
# _eol-dates.json, RKE2 minor and flake.lock, must pass.
{ self, lib, ... }:
{
  perSystem =
    { pkgs, ... }:
    let
      endOfLife = import ../taghmata/nixidy/apps/augur/victoria-metrics/_end-of-life.nix { inherit lib; };
      cartographa = import ../cartographa/_cartographa.nix;
      realEol = cartographa.eol;
      realDates = cartographa.eolDates;
      rke2Version = import ../taghmata/rke2/_version.nix;
      realLock = builtins.fromJSON (builtins.readFile ../../flake.lock);
      k8sCycle = builtins.replaceStrings [ "_" ] [ "." ] rke2Version;
      render = "${self}/modules/noosphere/taghmata/nixidy/manifests/prod/victoria-metrics/VMRule-vm-end-of-life.yaml";

      cluster = name: image: {
        kind = "Cluster";
        apiVersion = "postgresql.cnpg.io/v1";
        metadata = {
          inherit name;
          namespace = name;
        };
        spec = lib.optionalAttrs (image != null) { imageName = image; };
      };
      pgImage = major: "ghcr.io/cloudnative-pg/postgresql:${major}-minimal-trixie@sha256:00";
      chartObject = chart: version: {
        kind = "Deployment";
        metadata = {
          name = chart;
          labels = {
            "helm.sh/chart" = "${chart}-0.0.1";
            "app.kubernetes.io/version" = version;
          };
        };
      };
      # Every real chart, at a cycle the real dates have.
      fixtureApps = {
        db.objects = [ (cluster "pg-db" (pgImage "18.7")) ];
        charts.objects = lib.mapAttrsToList (
          chart: product: chartObject chart "v${lib.head (lib.attrNames realDates.products.${product})}.0"
        ) realEol.charts;
      };

      inventory =
        {
          eol ? realEol,
          applications ? fixtureApps,
          flakeLock ? realLock,
        }:
        endOfLife.inventory {
          inherit
            eol
            applications
            flakeLock
            rke2Version
            ;
        };
      ruleFile =
        name:
        {
          eol ? realEol,
          dates ? realDates,
          ...
        }@args:
        pkgs.writeText "eol-${name}.yaml" (
          builtins.toJSON (
            {
              apiVersion = "operator.victoriametrics.com/v1beta1";
              kind = "VMRule";
            }
            // endOfLife.vmRule {
              inherit eol dates;
              entries = inventory (builtins.removeAttrs args [ "dates" ]);
              meta.name = "vm-end-of-life";
            }
          )
        );

      withoutCycle =
        product: cycle:
        realDates
        // {
          products = realDates.products // {
            ${product} = builtins.removeAttrs realDates.products.${product} [ cycle ];
          };
        };
      # name -> [ inputs, the product the guard must name ].
      mutants = {
        product-never-fetched = [
          {
            dates = realDates // {
              products = builtins.removeAttrs realDates.products [ "kubernetes" ];
            };
          }
          "kubernetes"
        ];
        running-cycle-not-fetched = [
          { dates = withoutCycle "kubernetes" k8sCycle; }
          "kubernetes"
        ];
        bundled-recorded-for-another-rke2 = [
          {
            eol = realEol // {
              rke2Bundled = realEol.rke2Bundled // {
                rke2 = "0.1";
              };
            };
          }
          "calico"
        ];
        new-postgres-major = [
          {
            applications = fixtureApps // {
              new.objects = [ (cluster "pg-new" (pgImage "99.1")) ];
            };
          }
          "postgresql"
        ];
        cluster-without-image = [
          {
            applications = fixtureApps // {
              new.objects = [ (cluster "pg-new" null) ];
            };
          }
          "postgresql"
        ];
        new-host-cycle = [
          {
            eol = realEol // {
              hosts = realEol.hosts // {
                newhost.forgejo = "0.1";
              };
            };
          }
          "forgejo"
        ];
        new-chart-cycle = [
          {
            applications = fixtureApps // {
              charts.objects = map (
                o:
                if o.metadata.name == "longhorn" then
                  lib.recursiveUpdate o { metadata.labels."app.kubernetes.io/version" = "v0.0.1"; }
                else
                  o
              ) fixtureApps.charts.objects;
            };
          }
          "longhorn"
        ];
      };

      # The inventory refuses these outright (the render fails).
      throws = {
        empty-untracked-reason.eol = realEol // {
          untracked = realEol.untracked // {
            x = "";
          };
        };
        chart-rendered-nowhere.eol = realEol // {
          charts = realEol.charts // {
            nowhere = "longhorn";
          };
        };
        chart-two-app-versions.applications = fixtureApps // {
          other.objects = [ (chartObject "longhorn" "v0.0.2") ];
        };
        unknown-nixpkgs-ref.flakeLock = lib.recursiveUpdate realLock {
          nodes.nixpkgs-unstable.original.ref = "main";
        };
      };
      notThrowing = lib.filterAttrs (
        _: args: (builtins.tryEval (builtins.deepSeq (inventory args) true)).success
      ) throws;
      # The rolling NixOS entry stays out of the rules; a release is tracked.
      onRelease = inventory {
        flakeLock = lib.recursiveUpdate realLock { nodes.nixpkgs-unstable.original.ref = "nixos-26.11"; };
      };
    in
    {
      checks.end-of-life-coverage =
        assert lib.assertMsg (
          notThrowing == { }
        ) "end-of-life: the inventory accepted ${builtins.toJSON (builtins.attrNames notThrowing)}";
        assert lib.assertMsg (lib.any (
          e: e.product == "nixos" && e.cycle == "26.11" && !(e.rolling or false)
        ) onRelease) "end-of-life: a NixOS release branch is not tracked";
        pkgs.runCommand "end-of-life-coverage" { nativeBuildInputs = [ pkgs.yq-go ]; } ''
          set -euo pipefail

          # Fails on any inventoried cycle without a date, and on a file that
          # is not the end-of-life VMRule at all (so it never passes vacuously).
          guard() {
            local f=$1 missing
            [ "$(yq '.kind' "$f")" = VMRule ] || { echo "$f: not a VMRule" >&2; return 1; }
            yq -e '.spec.groups[] | select(.name == "end-of-life") | .rules | length > 0' "$f" >/dev/null \
              || { echo "$f: no end-of-life rules" >&2; return 1; }
            missing=$(yq '.spec.groups[].rules[] | select(.alert == "EndOfLifeDateMissing") | .labels.product + " " + .labels.cycle + ": " + .annotations.description' "$f")
            if [ -n "$missing" ]; then
              printf 'end-of-life: no date for\n%s\n' "$missing" >&2
              return 1
            fi
          }

          echo "== the committed render"
          guard ${render}

          echo "== the unmutated fixture"
          guard ${ruleFile "fixture" { }}

          ${lib.concatStrings (
            lib.mapAttrsToList (name: m: ''
              echo "== mutant ${name}"
              if result=$(guard ${ruleFile name (builtins.head m)} 2>&1); then
                echo "mutant ${name} passed the guard" >&2
                exit 1
              fi
              printf "%s\n" "$result"
              grep -q '^${lib.last m} ' <<<"$result" || { echo "mutant ${name}: ${lib.last m} not named" >&2; exit 1; }
            '') mutants
          )}

          touch "$out"
        '';
    };
}
