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
# One `nix eval` per machine, but bounded in parallel: a slot guest has
# limited memory, and evaluating every machine in one process is what
# the old aggregate VM and takeover checks showed it can't hold. A
# machine that fails to evaluate is listed, so its build job shows the error.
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

# Concurrency, sized for the planner slot (ryza-eph-2, 8 GiB guest;
# modules/rites/_ci-slots.nix `planner`, HOM-215). Measured peak RSS of one
# fresh `nix eval` of each machine's toplevel, on a workstation (HOM-215):
#
#   enginseer ~5.3 GiB      phalanx ~4.1 GiB      stygies/ryza ~2.2 GiB
#   the other nine ~1.3-1.7 GiB
#
# Two concurrent evals must stay under ~6 GiB, leaving ~2 GiB of the 8 GiB
# guest for the nix daemon, the rest of this script and the OS. Measured
# concurrently (not the sum of the isolated peaks above): enginseer plus any
# peer is ~6.5 GiB (too much), phalanx plus one peer is ~5.7 GiB, and three
# small machines are ~5.0 GiB. So enginseer is evaluated alone first, then
# the rest `parallel` at a time (phalanx overlaps at most one peer).
#
# parallel=1 on the slot (2026-12-14). Sampled on ryza, both two-at-a-time and
# one-at-a-time runs took ~45 min with the guest's disk writing ~12 GiB at
# ~8 MB/s and CPU at ~70-140 % of two vCPUs: the evals were waiting on the
# slot's capped disk, writing every instantiated .drv into the guest store.
# The in-memory store below removes those writes. Re-measure before raising this.
parallel=1
# The one machine whose eval must not overlap another (see above). If a
# machine ever grows a bigger toplevel than enginseer's, it belongs here too.
alone=enginseer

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

# Evaluate one machine's toplevel and write its result (OK<tab>drv<tab>out,
# or FAIL) to $tmp/$m. `nix eval` fails (set -e is off here) for a broken
# machine; the result file records that so the machine is still listed.
eval_one() {
  local m=$1
  # A store in memory: the evaluation writes no .drv files to the slot's capped
  # disk (nothing here builds them; the build jobs instantiate their own).
  # `--read-only` can't replace it: it fails on a slot's empty store, because
  # reading a clan var needs the var's copy in the store.
  # An evaluation that has to build something (the workstations' colour scheme)
  # can't use a store in memory, so it gets the real one.
  local expr=("$flake#checks.$system.$m" --apply 'd: { drv = d.drvPath; out = d.outPath; }')
  if paths=$(nix eval --store 'dummy://?read-only=false' --json "${expr[@]}" 2>"$tmp/$m.err") ||
    paths=$(nix eval --json "${expr[@]}" 2>"$tmp/$m.err"); then
    printf 'OK\t%s\t%s\n' "$(jq -r .drv <<<"$paths")" "$(jq -r .out <<<"$paths")" >"$tmp/$m"
  else
    printf 'FAIL\n' >"$tmp/$m"
  fi
}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export flake system tmp
export -f eval_one

# enginseer first, alone; then the rest in parallel. The order of `machines`
# (alphabetical, from the checks attrset) is preserved for the output below.
rest=()
for m in $machines; do
  if [ "$m" = "$alone" ]; then
    eval_one "$m" # too big to share a slot: run it before the parallel pool
  else
    rest+=("$m")
  fi
done
if [ ${#rest[@]} -gt 0 ]; then
  printf '%s\n' "${rest[@]}" |
    xargs -P "$parallel" -n1 bash -c 'eval_one "$1"' _
fi

summary=${GITHUB_STEP_SUMMARY:-/dev/null}
{
  echo "### Machines to build"
  echo
  echo "| machine | ncps | drvPath |"
  echo "| --- | --- | --- |"
} >>"$summary"

build=()
for m in $machines; do
  IFS=$'\t' read -r ok drv out <"$tmp/$m" || true
  if [ "$ok" != OK ]; then
    status="eval failed: build"
    # The build job shows the error too, but only if it fails there as well.
    echo "$m did not evaluate:" >&2
    grep -vE '^(unpacking|copying path) ' "$tmp/$m.err" | tail -n 15 >&2 || true
    drv="-"
    build+=("$m")
  else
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
