#!/usr/bin/env bash
set -euo pipefail

if [ "$EVENT" = push ]; then
  # Only build machines whose toplevel the cache does not have yet.
  machines=$(./rituals/machines-to-build.sh)
else
  # Exclude formatter and scan gates, a fleet-wide evaluation that exhausts
  # runner memory, and incus-reconcile-vm (which boots QEMU; use a workstation).
  all=$(nix eval --no-update-lock-file --json .#checks.x86_64-linux \
    --apply 'cs: builtins.attrNames (builtins.removeAttrs cs ["treefmt" "ci-vm-checks" "secret-scan" "forgejo-ephemeral-takeover" "incus-reconcile-vm"])')
  # The remaining VM tests are listed by name, and run only when requested.
  vm=$(nix eval --no-update-lock-file --json .#legacyPackages.x86_64-linux.ciVmChecks)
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

echo "machines=$machines" >>"$GITHUB_OUTPUT"
echo "building: $machines"
