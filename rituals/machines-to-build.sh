#!/usr/bin/env bash
# Which machines a master push must build so their closures are in ncps
# (HOM-202). The Machines workflow (.forgejo/workflows/machines.yml) runs it on
# every push to master and turns its output into the build matrix.
#
# A machine is every `checks.x86_64-linux` entry that is also a
# nixosConfiguration (its check is the system toplevel, checks.nix), minus the
# NixOS VM tests (`ciVmChecks`). The other checks are tests, not deploys: the
# Machines cron still builds them, a push does not.
#
# Each machine's toplevel is evaluated once, at this commit, and kept if ncps
# has no narinfo for it. ncps is the source of truth rather than a diff against
# the previous master tip, because:
#   - a superseded push run is cancelled (machines.yml concurrency), and a diff
#     against `before` would then never build what the cancelled run missed;
#   - merging the cron's flake.lock pull request changes every toplevel, but
#     that run already put them all in ncps, so nothing needs a slot;
#   - an all-zero `before` (new branch), a force push, or an ncps eviction
#     needs no special case: whatever is missing gets built.
# A toplevel that did change but is already in ncps (the same tree built
# elsewhere) is skipped, which a diff would not do. A machine that is broken
# on master is retried by every push until it is fixed (it never reaches ncps).
#
# One `nix eval` per machine: a slot guest has 4 GiB of memory, and evaluating
# every machine in one process is what `ci-vm-checks` and
# `forgejo-ephemeral-takeover` showed it can't hold. A machine that fails to
# evaluate is listed, so its build job shows the error.
#
# Usage:  ./rituals/machines-to-build.sh [FLAKE]     (default: .)
# stdout: a JSON array of check names to build, e.g. ["cerberus","ryza"]
# stderr: one line per machine: name, status, drvPath
# With GITHUB_STEP_SUMMARY set, a Markdown table is appended to it.
# NCPS_URL overrides the cache (default https://ncps.noosphere.uk).
set -euo pipefail

flake=${1:-.}
ncps=${NCPS_URL:-https://ncps.noosphere.uk}
system=x86_64-linux

# HTTP status of a URL. The slot PATH (slotToolset) has curl; the shared
# minimum (_ci-toolset.nix) does not, so ask node when curl is missing.
# 0 means no answer.
http_code() {
  if command -v curl >/dev/null 2>&1; then
    curl -sS -o /dev/null --max-time 30 -w '%{http_code}' "$1" || echo 0
  else
    node -e 'fetch(process.argv[1], { method: "HEAD" }).then(r => console.log(r.status)).catch(() => console.log(0))' "$1"
  fi
}

# Names only: attrNames evaluates no check and no machine.
checks=$(nix eval --json "$flake#checks.$system" --apply builtins.attrNames)
hosts=$(nix eval --json "$flake#nixosConfigurations" --apply builtins.attrNames)
vm=$(nix eval --json "$flake#legacyPackages.$system.ciVmChecks")
machines=$(jq -r -n --argjson c "$checks" --argjson h "$hosts" --argjson vm "$vm" \
  '$c - ($c - $h) - $vm | .[]')

summary=${GITHUB_STEP_SUMMARY:-/dev/null}
{
  echo "### Machines to build"
  echo
  echo "| machine | ncps | drvPath |"
  echo "| --- | --- | --- |"
} >>"$summary"

build=()
for m in $machines; do
  if ! paths=$(nix eval --json "$flake#checks.$system.$m" \
    --apply 'd: { drv = d.drvPath; out = d.outPath; }' 2>/dev/null); then
    status="eval failed: build"
    drv="-"
    build+=("$m")
  else
    drv=$(jq -r .drv <<<"$paths")
    out=$(jq -r .out <<<"$paths")
    hash=$(basename "$out" | cut -c1-32)
    code=$(http_code "$ncps/$hash.narinfo")
    case "$code" in
      200) status="cached: skip" ;;
      404) status="missing: build" ;;
      # Anything else (ncps down, a 5xx): build. The build substitutes what
      # ncps does have, and its last step checks the narinfo again.
      *) status="HTTP $code: build" ;;
    esac
    [ "$code" = 200 ] || build+=("$m")
  fi
  printf '%-12s %-18s %s\n' "$m" "$status" "$drv" >&2
  echo "| $m | $status | \`$drv\` |" >>"$summary"
done

jq -c -n '$ARGS.positional' --args "${build[@]}"
