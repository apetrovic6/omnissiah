#!/usr/bin/env bash
# Delete CNPG Backup CRs older than 35 days (HOM-136), except:
#   - the newest 7 `completed` backups of each cluster (.spec.cluster.name),
#   - any backup whose phase is running, started, pending or empty.
# Backups live in every database's namespace, so this lists cluster-wide (-A)
# and deletes per namespace. Prints what it deletes; exits 0 when nothing to do.
set -euo pipefail

BACKUP_RESOURCE="backups.postgresql.cnpg.io"
MAX_AGE_DAYS=35
KEEP_COMPLETED_PER_CLUSTER=7

backups_json=$(kubectl get "$BACKUP_RESOURCE" --all-namespaces -o json)

# One jq program decides the whole delete list:
#   protected = per cluster, the 7 newest backups with phase "completed"
#               (creationTimestamp is RFC3339, so a string sort is a time sort)
#   delete    = older than MAX_AGE_DAYS days, phase not running/started/
#               pending/empty, and not protected
# Emits one "namespace<TAB>name" line per backup to delete.
to_delete=$(
  printf '%s' "$backups_json" |
    jq -r --argjson maxAgeDays "$MAX_AGE_DAYS" --argjson keep "$KEEP_COMPLETED_PER_CLUSTER" '
      def protected_names:
        [ .items[]
          | select((.status.phase // "") == "completed")
        ]
        | group_by(.spec.cluster.name // "")
        | map(sort_by(.metadata.creationTimestamp) | reverse | .[0:$keep] | map(.metadata.name))
        | flatten;

      protected_names as $protected
      | [ .items[]
          | (.status.phase // "") as $phase
          | .metadata.name as $name
          | select(
              (.metadata.creationTimestamp | fromdateiso8601) < (now - ($maxAgeDays * 86400))
              and ((["running", "started", "pending", ""] | index($phase)) == null)
              and (($protected | index($name)) == null)
            )
          | "\(.metadata.namespace)\t\(.metadata.name)"
        ]
      | .[]
    '
)

if [ -z "$to_delete" ]; then
  echo "nothing to prune: no ${BACKUP_RESOURCE} older than ${MAX_AGE_DAYS} days"
  exit 0
fi

echo "deleting the following ${BACKUP_RESOURCE} objects:"
printf '%s\n' "$to_delete" | tr '\t' ' '

while IFS=$'\t' read -r namespace name; do
  kubectl delete "$BACKUP_RESOURCE" --namespace "$namespace" "$name" --ignore-not-found
done <<<"$to_delete"