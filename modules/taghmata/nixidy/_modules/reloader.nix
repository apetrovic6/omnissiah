# Reloader (HOM-100) opt-in helpers, shared so the annotation and the ArgoCD
# ignore-rule are defined once. docs/manual.md "Reloader (HOM-100)".
#
# Reloader runs with the `annotations` reload strategy: on a Secret/ConfigMap data
# change it writes `reloader.stakater.com/last-reloaded-from` to the workload's pod
# template to trigger a rollout. That annotation exists only in the live cluster, so
# ArgoCD must ignore it or every reload shows OutOfSync (HOM-85 ArgoCDAppOutOfSync).
{ lib }:
let
  # stakater/Reloader constants.LastReloadedFromAnnotation, prefixed with
  # ReloaderAnnotationPrefix ("reloader.stakater.com").
  lastReloadedFrom = "reloader.stakater.com/last-reloaded-from";
in
{
  # Opt-in marker for the workload's OWN metadata.annotations. It does not touch
  # spec.template, so adding it restarts nothing; a rollout happens only when a
  # referenced Secret/ConfigMap's data actually changes.
  autoAnnotation."reloader.stakater.com/auto" = "true";

  # Assign to applications.<name>.ignoreDifferences so ArgoCD does not count the
  # reload annotation as drift. `~1` is the JSON-Pointer escape for `/`.
  ignoreDifferences.Deployment = {
    group = "apps";
    jsonPointers = [
      "/spec/template/metadata/annotations/${lib.replaceStrings [ "/" ] [ "~1" ] lastReloadedFrom}"
    ];
  };
}
