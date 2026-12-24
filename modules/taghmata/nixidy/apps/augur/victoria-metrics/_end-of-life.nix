# End-of-life tracking (HOM-191): the inventory of what runs, matched against
# the endoflife.date dates in modules/cartographa/_eol-dates.json, as the
# `vm-end-of-life` VMRule. docs/manual.md "End-of-life tracking (HOM-191)".
#
# Kept apart from _custom-rules.nix on purpose. Pure functions, so
# modules/manufactorum/checks.nix runs them on fixtures:
#
#   inventory { eol, applications, rke2Version, flakeLock }
#       -> [ { product, cycle, where = [ ... ], missing? | rolling? } ]
#     Versions come from the render where it has them (every CNPG Cluster's
#     imageName, the `app.kubernetes.io/version` of the charts in eol.charts),
#     the RKE2 minor, flake.lock's nixpkgs ref, and modules/cartographa/_eol.nix
#     for the rest. One entry per product and cycle.
#   classify { eol, dates } entry -> entry // { status, ... }
#     status: dated | ended | unannounced | rolling | missing.
#   vmRule { eol, dates, entries, meta } -> the VMRule.
#
# The rules have static dates, `vector(time()) > <epoch>`, so nothing in the
# cluster fetches anything:
#   EndOfLifeApproaching  warning   from 90 to 30 days before the date
#   EndOfLifeImminent     critical  from 30 days before, and after it
#   EndOfLifeDateMissing  warning   an inventoried cycle with no date at all;
#                                   checks.end-of-life-coverage fails on it
#   EndOfLifeDatesStale   warning   the dates are older than eol.staleAfterDays
# `vector(time())`, not bare `time()`: a scalar comparison needs `bool` in
# PromQL, which would fire on false too.
{ lib }:
let
  inherit (lib)
    concatMap
    concatStringsSep
    filter
    mapAttrsToList
    unique
    ;

  day = 86400;

  # "YYYY-MM-DD" -> Unix seconds at 00:00 UTC (days_from_civil, H. Hinnant).
  epochOfDate =
    date:
    let
      parts = builtins.match "([0-9]{4})-([0-9]{2})-([0-9]{2})" date;
      num = s: lib.toInt (lib.removePrefix "0" s);
      y0 = num (builtins.elemAt parts 0);
      m = num (builtins.elemAt parts 1);
      d = num (builtins.elemAt parts 2);
      y = if m <= 2 then y0 - 1 else y0;
      era = y / 400;
      yoe = y - era * 400;
      mp = if m > 2 then m - 3 else m + 9;
      doy = (153 * mp + 2) / 5 + d - 1;
      doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    in
    assert lib.assertMsg (parts != null) "end-of-life: ${date} is not YYYY-MM-DD";
    (era * 146097 + doe - 719468) * day;

  stripV = lib.removePrefix "v";
  cycleOf =
    eol: product: version:
    let
      kind =
        eol.products.${product}.cycle
          or (throw "end-of-life: ${product} is not in modules/cartographa/_eol.nix products");
      parts = lib.splitString "." (stripV version);
    in
    if kind == "major" then
      builtins.head parts
    else if builtins.length parts < 2 then
      throw "end-of-life: ${product} version ${version} has no minor"
    else
      "${builtins.elemAt parts 0}.${builtins.elemAt parts 1}";

  # CNPG Clusters anywhere in the render: the Postgres major of their image.
  cnpgEntries =
    eol: applications:
    concatMap (
      appName:
      map
        (
          obj:
          let
            image = obj.spec.imageName or null;
            tag =
              if image == null then
                null
              else
                lib.last (lib.splitString ":" (lib.head (lib.splitString "@" image)));
            version = if tag == null then null else builtins.match "([0-9]+(\\.[0-9]+)?).*" tag;
            where = "CNPG ${obj.metadata.namespace or appName}/${obj.metadata.name}";
          in
          if version == null then
            {
              product = "postgresql";
              cycle = "unknown";
              where = [ where ];
              missing = "the Cluster has no imageName with a version tag, so its Postgres major is the operator's default; set spec.imageName";
            }
          else
            {
              product = "postgresql";
              cycle = cycleOf eol "postgresql" (builtins.head version);
              where = [ where ];
            }
        )
        (
          filter (
            obj: obj.kind or null == "Cluster" && obj.apiVersion or null == "postgresql.cnpg.io/v1"
          ) applications.${appName}.objects
        )
    ) (builtins.attrNames applications);

  # The charts eol.charts names: their app version, from the labels Helm sets.
  chartEntries =
    eol: applications:
    mapAttrsToList (
      chart: product:
      let
        found = concatMap (
          appName:
          map
            (obj: {
              app = appName;
              version = obj.metadata.labels."app.kubernetes.io/version";
            })
            (
              filter (
                obj:
                let
                  labels = obj.metadata.labels or { };
                  helmChart = labels."helm.sh/chart" or "";
                in
                labels ? "app.kubernetes.io/version"
                && builtins.match "${lib.escapeRegex chart}-v?[0-9].*" helmChart != null
              ) applications.${appName}.objects
            )
        ) (builtins.attrNames applications);
        versions = unique (map (f: f.version) found);
        apps = unique (map (f: f.app) found);
      in
      if found == [ ] then
        throw "end-of-life: chart ${chart} (modules/cartographa/_eol.nix charts) is rendered by no app; remove it or fix the name"
      else if builtins.length versions != 1 then
        throw "end-of-life: chart ${chart} renders several app versions (${concatStringsSep ", " versions})"
      else
        {
          inherit product;
          cycle = cycleOf eol product (builtins.head versions);
          where = map (app: "the ${app} app (chart ${chart})") apps;
        }
    ) eol.charts;

  # The nixpkgs the machines use: rolling on an unstable branch.
  nixosEntry =
    flakeLock:
    let
      ref0 = flakeLock.nodes.${flakeLock.root}.inputs.nixpkgs;
      # `follows` is a path of input names from the root.
      nodeName =
        if builtins.isList ref0 then
          lib.foldl' (node: input: flakeLock.nodes.${node}.inputs.${input}) flakeLock.root ref0
        else
          ref0;
      ref = flakeLock.nodes.${nodeName}.original.ref or "";
      release = builtins.match "nixos-([0-9]{2}\\.[0-9]{2})" ref;
      where = [ "every NixOS machine (nixpkgs ${ref})" ];
    in
    if
      builtins.elem ref [
        "nixos-unstable"
        "nixpkgs-unstable"
      ]
    then
      {
        product = "nixos";
        cycle = "unstable";
        rolling = true;
        inherit where;
      }
    else if release != null then
      {
        product = "nixos";
        cycle = builtins.head release;
        inherit where;
      }
    else
      throw "end-of-life: the nixpkgs input's ref ${builtins.toJSON ref} is neither a NixOS release nor unstable";

  group =
    entries:
    let
      byKey = lib.groupBy (e: "${e.product}@${e.cycle}") entries;
    in
    mapAttrsToList (
      _: es:
      builtins.foldl' (
        acc: e:
        acc
        // e
        // {
          where = lib.sort lib.lessThan (unique (acc.where ++ e.where));
        }
        // lib.optionalAttrs (acc ? missing || e ? missing) {
          missing = concatStringsSep "; " (
            unique (
              filter (m: m != null) [
                (acc.missing or null)
                (e.missing or null)
              ]
            )
          );
        }
      ) { where = [ ]; } es
    ) byKey;

  inventory =
    {
      eol,
      applications,
      rke2Version,
      flakeLock,
    }:
    let
      kubernetes = builtins.replaceStrings [ "_" ] [ "." ] rke2Version;
      bundledStale = eol.rke2Bundled.rke2 != kubernetes;
      untrackedOk = lib.all (r: builtins.isString r && r != "") (builtins.attrValues eol.untracked);
    in
    assert lib.assertMsg untrackedOk
      "end-of-life: every modules/cartographa/_eol.nix untracked entry needs a reason";
    group (
      [
        {
          product = "kubernetes";
          cycle = kubernetes;
          where = [ "RKE2 ${kubernetes} on every taghmata node" ];
        }
        (nixosEntry flakeLock)
        {
          product = "argo-cd";
          inherit (eol.argo-cd) cycle;
          where = [ "RKE2 autoDeployCharts (argo-cd chart ${eol.argo-cd.chart})" ];
        }
      ]
      ++
        map
          (
            product:
            {
              inherit product;
              cycle = eol.rke2Bundled.${product};
              where = [ "bundled with RKE2 ${eol.rke2Bundled.rke2}" ];
            }
            // lib.optionalAttrs bundledStale {
              missing = "it was recorded for RKE2 ${eol.rke2Bundled.rke2}, but RKE2 ${kubernetes} runs; re-record rke2Bundled in modules/cartographa/_eol.nix from the live cluster";
            }
          )
          [
            "calico"
            "traefik"
          ]
      ++ concatMap (
        host:
        mapAttrsToList (product: cycle: {
          inherit product cycle;
          where = [ "${host} (NixOS)" ];
        }) eol.hosts.${host}
      ) (builtins.attrNames eol.hosts)
      ++ cnpgEntries eol applications
      ++ chartEntries eol applications
    );

  classify =
    { eol, dates }:
    entry:
    let
      releases = dates.products.${entry.product} or null;
      release = if releases == null then null else releases.${entry.cycle} or null;
    in
    entry
    // (
      if entry.rolling or false then
        { status = "rolling"; }
      else if entry ? missing then
        { status = "missing"; }
      else if releases == null then
        {
          status = "missing";
          missing = "${entry.product} is not in modules/cartographa/_eol-dates.json";
        }
      else if release == null then
        {
          status = "missing";
          missing = "modules/cartographa/_eol-dates.json has no ${entry.product} ${entry.cycle} (fetched ${dates.fetched})";
        }
      else if release.eol == null then
        {
          status = if release.isEol then "ended" else "unannounced";
          inherit release;
        }
      else
        {
          status = "dated";
          inherit release;
          epoch = epochOfDate release.eol;
        }
    );

  vmRule =
    {
      eol,
      dates,
      entries,
      meta,
    }:
    let
      classified = map (classify { inherit eol dates; }) entries;
      byStatus = status: filter (e: e.status == status) classified;
      sorted = lib.sort (a: b: "${a.product}@${a.cycle}" < "${b.product}@${b.cycle}");
      name = e: "${eol.products.${e.product}.name} ${e.cycle}";
      where = e: concatStringsSep ", " e.where;
      latest =
        e:
        lib.optionalString (
          e.release.latest or null != null
        ) " The newest ${e.cycle} release is ${e.release.latest}.";
      todo = e: "What to do: ${eol.products.${e.product}.todo}; ${eol.runbook}.";
      source = "endoflife.date, fetched ${dates.fetched}";
      labels =
        e: severity:
        {
          inherit severity;
          inherit (e) product cycle;
        }
        // lib.optionalAttrs (severity == "warning") { notify = "phone"; };

      dated = e: [
        {
          alert = "EndOfLifeApproaching";
          expr = "vector(time()) > ${toString (e.epoch - 90 * day)} <= ${toString (e.epoch - 30 * day)}";
          labels = labels e "warning";
          annotations = {
            summary = "${name e} reaches end of life on ${e.release.eol}, within 90 days";
            description = "${name e} reaches end of life on ${e.release.eol} (${source}), with no security fixes after that. It runs on: ${where e}.${latest e} ${todo e}";
          };
        }
        {
          alert = "EndOfLifeImminent";
          expr = "vector(time()) > ${toString (e.epoch - 30 * day)}";
          labels = labels e "critical";
          annotations = {
            summary = "${name e} reaches end of life on ${e.release.eol}: within 30 days, or already past";
            description = "${name e} reaches end of life on ${e.release.eol} (${source}), or has reached it, with no security fixes after that date. It runs on: ${where e}.${latest e} Upgrade now. ${todo e}";
          };
        }
      ];
      ended = e: [
        {
          alert = "EndOfLifeImminent";
          expr = "vector(1)";
          labels = labels e "critical";
          annotations = {
            summary = "${name e} is end of life";
            description = "endoflife.date marks ${name e} as end of life, without a date (${source}). It runs on: ${where e}.${latest e} Upgrade now. ${todo e}";
          };
        }
      ];
      missing = e: [
        {
          alert = "EndOfLifeDateMissing";
          expr = "vector(1)";
          labels = labels e "warning";
          annotations = {
            summary = "No end-of-life date for ${name e}";
            description = "There is no end-of-life date for ${name e}, which runs on: ${where e}. The reason: ${e.missing}. Run `nix run .#eol-dates` or fix modules/cartographa/_eol.nix, then render and commit; ${eol.runbook}.";
          };
        }
      ];
      staleAt = epochOfDate dates.fetched + eol.staleAfterDays * day;
    in
    {
      metadata = meta;
      spec.groups = [
        {
          name = "end-of-life";
          rules =
            concatMap dated (sorted (byStatus "dated"))
            ++ concatMap ended (sorted (byStatus "ended"))
            ++ concatMap missing (sorted (byStatus "missing"))
            ++ [
              {
                alert = "EndOfLifeDatesStale";
                expr = "vector(time()) > ${toString staleAt}";
                labels = {
                  severity = "warning";
                  notify = "phone";
                };
                annotations = {
                  summary = "The end-of-life dates are over ${toString eol.staleAfterDays} days old";
                  description = "modules/cartographa/_eol-dates.json was fetched on ${dates.fetched}. Dates endoflife.date announced since then (many cycles have none until the next release) are not alerted on. Run `nix run .#eol-dates`, then render and commit; ${eol.runbook}.";
                };
              }
            ];
        }
      ];
    };
in
{
  inherit
    epochOfDate
    inventory
    classify
    vmRule
    ;
}
