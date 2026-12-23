#!/usr/bin/env bash
# Usage: bash rituals/dependency-checks.sh <base commit>, with the committed
# merge result checked out. No rebuild or eval for unrelated PRs.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
base=$(git rev-parse --verify "${1:?expected the PR base commit}^{commit}")

manifests=modules/noosphere/taghmata/nixidy/manifests/prod
nixidy=modules/taghmata/nixidy
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

git diff --no-renames --name-only -z "$base" HEAD -- flake.lock "$nixidy" "$manifests" \
  machines/phalanx/vllm.nix machines/cerberus/nopresh.nix \
  modules/taghmata/tofunix.nix .terraform.lock.hcl >"$scratch/paths"

drift=0
lock=0
tofu=0
changed_yaml=0
images=()
while IFS= read -r -d '' path; do
  case "$path" in
    flake.lock) lock=1; drift=1 ;;
    "$manifests"/*)
      drift=1
      [[ "$path" != *.yml && "$path" != *.yaml ]] || changed_yaml=1
      ;;
    "$nixidy"/*.md) ;;
    "$nixidy"/*) drift=1 ;;
    machines/phalanx/vllm.nix) images+=(--host phalanx) ;;
    machines/cerberus/nopresh.nix) images+=(--host cerberus) ;;
    modules/taghmata/tofunix.nix | .terraform.lock.hcl) tofu=1 ;;
  esac
done <"$scratch/paths"
if (( changed_yaml )); then images+=(--manifests); fi

if (( drift == 0 && tofu == 0 && ${#images[@]} == 0 )); then
  echo 'No applicable dependency changes.'
  exit 0
fi

if (( lock )); then
  nix run --no-update-lock-file .#flake-ancestry -- "$base" HEAD
  bash rituals/check-locked-render.sh
elif (( drift )); then
  echo 'Checking the committed production manifests against the Nixidy render'
  nix build --no-update-lock-file --no-link .#nixidyChecks.x86_64-linux.prod
fi

if (( ${#images[@]} )); then
  checker=$(nix build --no-update-lock-file --no-link --print-out-paths .#dependency-images)
  "$checker/bin/dependency-images" "$base" "${images[@]}"
fi

if (( tofu )); then
  echo 'Verifying the OpenTofu lock using the exact pinned local providers'
  offline=$(nix build --no-update-lock-file --no-link --print-out-paths .#tofunix.offline)
  "$offline/bin/tofunix-offline" verify "$PWD/.terraform.lock.hcl"
fi
