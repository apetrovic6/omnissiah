#!/usr/bin/env bash
# Compare every machine's build (its toplevel drvPath) between two git refs,
# and show `nix-diff` for each machine whose drvPath changed (HOM-47 tooling).
#
#   rituals/drv-compare.sh <base-ref> [<head-ref>] [--hosts a,b] [--quiet] [--json]
#
# head defaults to HEAD (the commit, never the working tree). Both refs are
# resolved to commits and evaluated through `git+file://<repo>?rev=<sha>`, so
# a dirty tree cannot leak in: an uncommitted flake.lock in the checkout made
# a hand comparison misleading on 2026-12-14, and this refuses to repeat it.
#
# For every `nixosConfigurations.<host>` the compared value is
# `config.system.build.toplevel.drvPath`; for `darwinConfigurations.genetor`
# it is `system.drvPath` (reported "skipped (darwin)" when that output does
# not evaluate on this system). Each drvPath is evaluated in its own
# `nix eval` process, serially, to bound memory the same way
# machines-to-build.sh does (it now evaluates one machine at a time on
# purpose).
#
# Output: one line per host, `same` / `DIFF` / `eval-failed:<ref>`, then for
# each DIFF the first NIX_DIFF_LINES lines of `nix-diff <base> <head>`.
# `--quiet` prints only the summary line; `--json` prints a JSON summary for
# CI.
#
# Exit: 0 all same, 1 any DIFF, 2 any eval failure (eval failure wins).
# Needs `nix-diff` (provided by the dev shell) and falls back to
# `nix run nixpkgs#nix-diff`. Read-only: it evaluates committed refs only.
set -euo pipefail

NIX_DIFF_LINES=40

usage() {
  echo "usage: ${0##*/} <base-ref> [<head-ref>] [--hosts a,b] [--quiet] [--json]" >&2
  exit 2
}

base_ref=""
head_ref="HEAD"
hosts_filter=""
quiet=0
json=0
while (($#)); do
  case "$1" in
    --quiet) quiet=1; shift ;;
    --json) json=1; shift ;;
    --hosts)
      (($# >= 2)) || usage
      hosts_filter="$2"
      shift 2
      ;;
    -h | --help) usage ;;
    -*)
      echo "${0##*/}: unknown option: $1" >&2
      usage
      ;;
    *)
      if [[ -z "$base_ref" ]]; then base_ref="$1"; else head_ref="$1"; fi
      shift
      ;;
  esac
done
[[ -n "$base_ref" ]] || usage

# Locate the repository and resolve both refs to commits. `git rev-parse
# --show-toplevel` makes this work from any cwd inside the repo; `?rev=<sha>`
# makes the evaluation read the committed tree, not the working one.
repo=$(git rev-parse --show-toplevel 2>/dev/null) || {
  echo "${0##*/}: not inside a git repository" >&2
  exit 2
}
base_sha=$(git rev-parse --verify "$base_ref^{commit}" 2>/dev/null) || {
  echo "${0##*/}: bad base ref: $base_ref" >&2
  exit 2
}
head_sha=$(git rev-parse --verify "$head_ref^{commit}" 2>/dev/null) || {
  echo "${0##*/}: bad head ref: $head_ref" >&2
  exit 2
}
fl_base="git+file://$repo?rev=$base_sha"
fl_head="git+file://$repo?rev=$head_sha"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# attrNames evaluates no machine and no check; the union of both refs catches
# a machine added or removed between them.
nixos_base=$(nix eval --json "$fl_base#nixosConfigurations" --apply builtins.attrNames 2>/dev/null || echo '[]')
nixos_head=$(nix eval --json "$fl_head#nixosConfigurations" --apply builtins.attrNames 2>/dev/null || echo '[]')
darwin_base=$(nix eval --json "$fl_base#darwinConfigurations" --apply builtins.attrNames 2>/dev/null || echo '[]')
darwin_head=$(nix eval --json "$fl_head#darwinConfigurations" --apply builtins.attrNames 2>/dev/null || echo '[]')

nixos_hosts=$(jq -r -n --argjson a "$nixos_base" --argjson b "$nixos_head" '($a + $b | unique)[]')
darwin_hosts=$(jq -r -n --argjson a "$darwin_base" --argjson b "$darwin_head" '($a + $b | unique)[]')

# --hosts a,b limits the comparison to the named machines.
if [[ -n "$hosts_filter" ]]; then
  tr ',' '\n' <<<"$hosts_filter" | sed '/^[[:space:]]*$/d' >"$tmp/allowed"
  nixos_hosts=$(printf '%s\n' "$nixos_hosts" | grep -xFf "$tmp/allowed" || true)
  darwin_hosts=$(printf '%s\n' "$darwin_hosts" | grep -xFf "$tmp/allowed" || true)
fi

# drvPath of one machine, printed as a bare store path on stdout; nonzero and
# silent on failure.
nixos_drv() {
  nix eval --raw "$1#nixosConfigurations.$2.config.system.build.toplevel.drvPath" 2>/dev/null
}
darwin_drv() {
  nix eval --raw "$1#darwinConfigurations.$2.system.drvPath" 2>/dev/null
}

nixdiff() {
  if command -v nix-diff >/dev/null 2>&1; then
    nix-diff "$@"
  else
    nix run nixpkgs#nix-diff -- "$@"
  fi
}

declare -a order=() same=() diff=() failed=() skipped=()
declare -A status_of=() base_of=() head_of=()

# --- NixOS machines ----------------------------------------------------------
for host in $nixos_hosts; do
  order+=("$host")
  if ! b=$(nixos_drv "$fl_base" "$host"); then
    failed+=("$host:base")
    status_of[$host]="eval-failed:base"
  elif [[ "$base_sha" != "$head_sha" ]] && ! h=$(nixos_drv "$fl_head" "$host"); then
    failed+=("$host:head")
    status_of[$host]="eval-failed:head"
    base_of[$host]="$b"
  else
    [[ "$base_sha" == "$head_sha" ]] && h="$b"
    base_of[$host]="$b"
    head_of[$host]="$h"
    if [[ "$b" == "$h" ]]; then
      same+=("$host")
      status_of[$host]="same"
    else
      diff+=("$host")
      status_of[$host]="DIFF"
    fi
  fi
done

# --- Darwin machines ---------------------------------------------------------
for host in $darwin_hosts; do
  order+=("$host")
  if ! b=$(darwin_drv "$fl_base" "$host"); then
    skipped+=("$host")
    status_of[$host]="skipped (darwin)"
  elif [[ "$base_sha" != "$head_sha" ]] && ! h=$(darwin_drv "$fl_head" "$host"); then
    skipped+=("$host")
    status_of[$host]="skipped (darwin)"
    base_of[$host]="$b"
  else
    [[ "$base_sha" == "$head_sha" ]] && h="$b"
    base_of[$host]="$b"
    head_of[$host]="$h"
    if [[ "$b" == "$h" ]]; then
      same+=("$host")
      status_of[$host]="same"
    else
      diff+=("$host")
      status_of[$host]="DIFF"
    fi
  fi
done

# --- Output ------------------------------------------------------------------
if [[ $json -eq 1 ]]; then
  jq -n \
    --arg base "$base_sha" \
    --arg head "$head_sha" \
    --argjson same "$(jq -nc '$ARGS.positional' --args "${same[@]}")" \
    --argjson diff "$(jq -nc '$ARGS.positional' --args "${diff[@]}")" \
    --argjson failed "$(jq -nc '$ARGS.positional' --args "${failed[@]}")" \
    --argjson skipped "$(jq -nc '$ARGS.positional' --args "${skipped[@]}")" \
    '{
       base: $base,
       head: $head,
       same: $same,
       diff: $diff,
       evalFailed: $failed,
       skipped: $skipped,
       summary: {
         same: ($same | length),
         diff: ($diff | length),
         evalFailed: ($failed | length),
         skipped: ($skipped | length)
       }
     }'
else
  if [[ $quiet -eq 0 ]]; then
    for host in "${order[@]}"; do
      printf '%-14s %s\n' "$host" "${status_of[$host]}"
    done
    if ((${#diff[@]})); then
      echo
      for host in "${diff[@]}"; do
        echo "=== nix-diff $host (${base_of[$host]} -> ${head_of[$host]}) ==="
        nixdiff "${base_of[$host]}" "${head_of[$host]}" 2>/dev/null | head -n "$NIX_DIFF_LINES" || true
        echo
      done
    fi
  fi
  printf 'same=%d diff=%d eval-failed=%d skipped=%d\n' \
    "${#same[@]}" "${#diff[@]}" "${#failed[@]}" "${#skipped[@]}"
fi

# --- Exit code ---------------------------------------------------------------
((${#failed[@]} == 0)) || exit 2
((${#diff[@]} == 0)) || exit 1
exit 0
