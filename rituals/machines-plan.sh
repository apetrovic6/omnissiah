#!/usr/bin/env bash
set -euo pipefail

takeover='[]'

if [ "$EVENT" = push ]; then
  # Only build machines whose toplevel the cache does not have yet.
  machines=$(./rituals/machines-to-build.sh)
else
  # Names only: evaluating the fixtures together would exhaust runner memory.
  all=$(nix eval --no-update-lock-file --json .#checks.x86_64-linux \
    --apply 'cs: builtins.attrNames (builtins.removeAttrs cs ["treefmt" "ci-vm-checks" "secret-scan" "incus-reconcile-vm"])')
  vm=$(nix eval --no-update-lock-file --json .#legacyPackages.x86_64-linux.ciVmChecks)
  exported=$(jq -c '[.[] | select(startswith("forgejo-ephemeral-takeover"))] | sort' <<<"$all")
  if [ "$EVENT" = schedule ]; then
    # Compare against an independent manifest: discovery alone silently drops
    # deleted checks. Reject an empty manifest and VM-excluded checks too.
    if ! takeover=$(jq -ce --argjson exported "$exported" --argjson vm "$vm" '
      if length > 0 and sort == $exported and (. - $vm) == .
      then . else error("takeover manifest does not match scheduled fixture exports: \($exported)") end
    ' rituals/machines-takeover-checks.json); then
      echo "::error::Scheduled takeover checks are missing, duplicated, unexpected, or VM-excluded"
      exit 1
    fi
  fi
  # These checks only run on the scheduled nix-planner job, never in the
  # nix-machines matrix (not even for manual dispatch).
  all=$(jq -cn --argjson all "$all" --argjson exported "$exported" '$all - $exported')
  # The remaining VM tests are listed by name, and run only when requested.
  if [ -n "${REQUESTED:-}" ]; then
    read -r -a requested <<<"$REQUESTED"
    machines=$(jq -cn --argjson all "$all" \
      '[$ARGS.positional[] | select(. as $n | $all | index($n))] | unique' \
      --args "${requested[@]}")
    if [ "$machines" = '[]' ]; then
      echo "::error::none of '$REQUESTED' is in .#checks.x86_64-linux ($all)"
      exit 1
    fi
  else
    machines=$(jq -cn --argjson all "$all" --argjson vm "$vm" '$all - $vm')
  fi
fi

{
  echo "machines=$machines"
  echo "takeover=$takeover"
} >>"$GITHUB_OUTPUT"
echo "building: $machines"
echo "scheduled takeover: $takeover"
