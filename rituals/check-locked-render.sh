#!/usr/bin/env bash
# Verify a changed lock in a disposable checkout of the committed candidate.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
generated=modules/taghmata/nixidy/_generated

nix run --no-update-lock-file .#gen-crd
nix fmt --no-update-lock-file -- "$generated"
changed=$(git status --porcelain --untracked-files=all -- "$generated" flake.lock)
if [ -n "$changed" ]; then
  echo 'The committed CRD options do not match the candidate lock. Regenerate and format the options, then render prod.' >&2
  printf '%s\n' "$changed" >&2
  exit 1
fi

nix build --no-update-lock-file --no-link .#nixidyChecks.x86_64-linux.prod
