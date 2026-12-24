#!/usr/bin/env bash
# The one place for the nixidy regeneration commands, shared by the pre-push
# hook, the PR and master checks, the Machines update bot
# (render-manifests-pr.sh) and `nix run .#flake-bump`.
# docs/manual.md "Bumping the flake by hand".
#
#   check-locked-render.sh [verify]      check the committed candidate: its CRD
#                                        options and prod manifests match its
#                                        lock. The hook runs it in a disposable
#                                        checkout of the pushed commit.
#   check-locked-render.sh crd           regenerate and format the CRD options
#                                        in place
#   check-locked-render.sh render [env]  render an environment (default prod)
#                                        into the checkout
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
generated=modules/taghmata/nixidy/_generated
manifests=modules/noosphere/taghmata/nixidy/manifests/prod
guide='docs/manual.md "Bumping the flake by hand"'

regenerate_crds() {
  nix run --no-update-lock-file .#gen-crd
  # The generator writes nixfmt-style output, but not necessarily what this
  # nixfmt version prints; `nix fmt` keeps the committed files stable.
  nix fmt --no-update-lock-file -- "$generated"
}

annotate() {
  if [ "${GITHUB_ACTIONS:-}" = true ]; then
    printf '::error::%s\n' "$1"
  fi
}

verify() {
  regenerate_crds
  local lock options status=0
  lock=$(git status --porcelain --untracked-files=all -- flake.lock)
  options=$(git status --porcelain --untracked-files=all -- "$generated")
  if [ -n "$lock" ]; then
    {
      echo 'check-locked-render: regenerating the CRD options changed flake.lock, so the committed lock is incomplete.'
      echo 'Run: nix flake lock, commit flake.lock, then run this check again.'
    } >&2
    annotate 'flake.lock is incomplete: run nix flake lock and commit it'
  fi
  if [ -n "$options" ]; then
    {
      echo "check-locked-render: the committed CRD options in $generated do not match flake.lock."
      echo 'Files that differ:'
      printf '%s\n' "$options" | sed 's/^/  /'
      echo
      echo 'To fix, regenerate on top of this commit and commit the result:'
      # A Git flake ignores untracked files: stage new option files before
      # rendering, as render-manifests-pr.sh commits them first.
      echo "  nix run .#gen-crd && nix fmt -- $generated && git add -- $generated &&"
      echo "    nix run .#render-prod && git add -- $manifests"
      echo "  git commit -m 'chore(nixidy): regenerate CRD options and render prod'"
      echo 'or redo the bump end to end, from a clean tree before it:'
      echo '  nix run .#flake-bump -- [input ...]'
      echo "See $guide."
    } >&2
    annotate "CRD options in $generated do not match flake.lock: nix run .#gen-crd && nix fmt -- $generated && git add -- $generated && nix run .#render-prod && git add -- $manifests, then commit"
  fi
  if [ -n "$lock$options" ]; then
    return 1
  fi

  # stderr stays untouched, so nix shows its progress on a terminal. To tell
  # a stale render from a render that does not build, read the check's own
  # build log afterwards: only the drift check prints this line, and a
  # failed dependency leaves the check without a log.
  local check=.#nixidyChecks.x86_64-linux.prod
  nix build --no-update-lock-file --no-link "$check" || status=$?
  [ "$status" = 0 ] && return 0
  # Not grep -q: closing the pipe early would fail nix log under pipefail.
  if nix log --no-update-lock-file "$check" 2>/dev/null | grep -F 'Render them with: nix run .#render-' >/dev/null; then
    {
      echo
      echo "check-locked-render: the committed manifests in $manifests are not what this lock renders."
      echo 'To fix, render them on top of this commit and commit the result:'
      echo "  nix run .#render-prod && git add -- $manifests"
      echo "  git commit -m 'chore(nixidy): render prod'"
      echo 'or redo the bump end to end, from a clean tree before it:'
      echo '  nix run .#flake-bump -- [input ...]'
      echo "See $guide."
    } >&2
    annotate "the committed prod manifests are stale: nix run .#render-prod, then commit $manifests"
  else
    {
      echo
      echo 'check-locked-render: the production render itself failed to build (see the log above).'
      echo 'That needs a source fix for the new inputs, not a re-render.'
      echo "See $guide."
    } >&2
    annotate 'the production render failed to build with this lock: it needs a source fix'
  fi
  return "$status"
}

case "${1:-verify}" in
  verify) verify ;;
  crd) regenerate_crds ;;
  render) nix run --no-update-lock-file ".#render-${2:-prod}" ;;
  *)
    echo 'usage: check-locked-render.sh [verify | crd | render [env]]' >&2
    exit 2
    ;;
esac
