# runbook_url for our own alerts (HOM-85): every alert in a rule set listed
# below gets a link to its docs/manual.md section on the forge. The upstream
# kube-prometheus sets keep their runbooks.prometheus-operator.dev URLs and
# never pass through here.
#
# `_runbook-check.py` (victoria-metrics-shadow) checks the render: a custom
# critical alert without runbook_url fails, and so does a URL or a
# `docs/manual.md "<section>"` citation that is not exactly one heading.
{ lib }:
let
  base = "https://forge.ugalabugala.org/manjo/omnissiah/src/branch/master/docs/manual.md";

  # Forgejo's heading anchor (17.0.3; all 130 manual headings checked against
  # the rendered page, 2026-12-24): lowercase, every run of characters other
  # than [a-z0-9] becomes one "-", trimmed at both ends. A repeated heading
  # gets "-1", "-2", ...; the check refuses to link one. Of non-ASCII, only
  # the observed → — – are known; `_` and other characters (letters such as é
  # could be kept by Forgejo) are refused here rather than guessed.
  slug =
    title:
    let
      known = builtins.replaceStrings [ "→" "—" "–" ] [ " " " " " " ] title;
    in
    assert lib.assertMsg (builtins.match "[ -~]+" known != null && !lib.hasInfix "_" title)
      "runbook section ${builtins.toJSON title}: only printable ASCII, → — and –, without '_', have a known anchor";
    lib.concatStringsSep "-" (
      builtins.filter (s: builtins.isString s && s != "") (
        builtins.split "[^a-z0-9]+" (lib.toLower title)
      )
    );

  url = title: "${base}#${slug title}";

  # VMRule name -> manual section, or { default; alerts.<AlertName> }.
  # Descriptions that cite a section point at it or at a heading under it.
  sections = {
    cnpg = "CNPG alerts";
    vm-argocd = "Argo CD alerts";
    vm-backups = {
      default = "Monitoring";
      alerts = {
        KoofrSyncFailed = "Koofr sync failed";
        GarageMetadataSnapshotOffNodeStale = "Garage-backup metadata restore (HOM-251)";
        GarageMetadataSnapshotInvalid = "Garage-backup metadata restore (HOM-251)";
        GarageMetadataBackupMissing = "Garage-backup metadata restore (HOM-251)";
        LonghornOffsiteBackupStale = "App volumes off-site";
        LonghornOffsiteBackupMissing = "App volumes off-site";
        LonghornOffsiteVolumeUnclassified = "App volumes off-site";
      };
    };
    vm-blocky = "Blocky alerts";
    vm-cnpg-restore-tests = "CNPG restore tests (HOM-174)";
    vm-capacity = "Capacity alerts";
    vm-cerberus = "Host availability alerts";
    vm-clan-nodes = {
      default = "Host availability alerts";
      alerts.ClanOffsiteScrapeProxyDown = "Off-site metrics (HOM-11)";
    };
    vm-descheduler = "Descheduler alerts";
    vm-exportarr = "Exportarr alerts (HOM-268)";
    vm-disk-health = "Disk health (SMART, HOM-70)";
    vm-end-of-life = "End-of-life tracking (HOM-191)";
    vm-etcd = "etcd alerts";
    vm-forge-collab-audit = "Forge write-access audit";
    vm-garage = "Garage alerts";
    vm-hermes = "A missing or bad token fails soft, and alerts";
    vm-obsidian = "Obsidian sync (HOM-53)";
    vm-renovate = "Renovate";
    vm-rke2-breakglass = "Etcd restore path and break-glass (HOM-162)";
    vm-site-probes = "Site probe alerts (HOM-72)";
    vm-titan = {
      default = "Incus hypervisor (titan) & disk limits";
      alerts = {
        ClanNodeTargetDown = "Host availability alerts";
        ClanNodeTargetAbsent = "Host availability alerts";
        IncusInstanceRestartPending = "Incus CPU and memory changes";
      };
    };
    vm-trivy-operator = "trivy-operator (HOM-222)";
    vm-victoria-logs = "VictoriaLogs";
    vm-victoria-metrics-health = "VictoriaMetrics self-monitoring";
  };

  sectionFor =
    setName: alert:
    let
      entry =
        sections.${setName}
          or (throw "VMRule ${setName} has no runbook section: add it to sections in _runbooks.nix");
    in
    if builtins.isString entry then entry else entry.alerts.${alert} or entry.default;

  annotateRule =
    setName: rule:
    if rule ? alert then
      rule
      // {
        annotations = (rule.annotations or { }) // {
          runbook_url = url (sectionFor setName rule.alert);
        };
      }
    else
      rule;
in
{
  inherit slug url sections;

  # The runbook_url `annotate` gives an alert, for unittest expectations.
  urlFor = setName: alert: url (sectionFor setName alert);

  # Add runbook_url to every alert of the given VMRules (ours only).
  annotate = lib.mapAttrs (
    setName: vmRule:
    vmRule
    // {
      spec = vmRule.spec // {
        groups = map (group: group // { rules = map (annotateRule setName) (group.rules or [ ]); }) (
          vmRule.spec.groups or [ ]
        );
      };
    }
  );
}
