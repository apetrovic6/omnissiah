#!/usr/bin/env bash
# Usage: bash rituals/dependency-checks.sh <base commit>, with the committed
# merge result checked out. No rebuild or eval for unrelated PRs (including
# flake.lock updates alone, which remain the responsibility of machines.yml).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
base=$(git rev-parse --verify "${1:?expected the PR base commit}^{commit}")

manifests=modules/noosphere/taghmata/nixidy/manifests/prod
nixidy=modules/taghmata/nixidy
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

git diff --no-renames --name-only -z "$base" HEAD -- "$nixidy" "$manifests" \
  machines/phalanx/vllm.nix machines/cerberus/nopresh.nix \
  modules/taghmata/tofunix.nix .terraform.lock.hcl >"$scratch/paths"

drift=0
tofu=0
changed_yaml=0
images=()
while IFS= read -r -d '' path; do
  case "$path" in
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

if (( drift )); then
  echo 'Checking the committed production manifests against the Nixidy render'
  nix build --no-update-lock-file --no-link .#nixidyChecks.x86_64-linux.prod
fi

if (( ${#images[@]} )); then
  nix shell --no-update-lock-file --inputs-from . nixpkgs#python3 nixpkgs#yq-go nixpkgs#skopeo \
    -c python3 rituals/dependency-images.py "$base" "${images[@]}"
fi

if (( tofu )); then
  echo 'Verifying the OpenTofu lock using the exact pinned local providers'
  offline=$(nix build --no-update-lock-file --no-link --print-out-paths .#tofunix.offline)
  "$offline/bin/tofunix-offline" verify "$PWD/.terraform.lock.hcl"
fi
