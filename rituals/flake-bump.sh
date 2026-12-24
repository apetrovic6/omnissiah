#!/usr/bin/env bash
# nix run .#flake-bump -- [input ...]
#
# A manual flake bump that leaves the branch ready to push: the lock, the
# regenerated CRD options and the prod render as separate commits, checked the
# way the pre-push hook and the PR job check them. The scheduled Machines bot
# does the same steps (machines-flake-update.sh, render-manifests-pr.sh); the
# commands are shared through check-locked-render.sh and
# machines-flake-update.sh. docs/manual.md "Bumping the flake by hand".
set -euo pipefail

# The package sets both to its own store copies; from a checkout, use the
# scripts beside this one.
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
lock_render_check=${lock_render_check:-$here/check-locked-render.sh}
flake_update=${flake_update:-$here/machines-flake-update.sh}

# Where check-locked-render.sh's crd and render modes write. Anything else
# changing is an error, so a move of these paths stops the bump, never
# commits the wrong files.
generated=modules/taghmata/nixidy/_generated
manifests=modules/noosphere/taghmata/nixidy/manifests/prod

say() { printf 'flake-bump: %s\n' "$*"; }
die() {
  printf 'flake-bump: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF2'
usage: flake-bump [--ancestry-exception '<input/path> <old> <new> <reason>'] ... [input ...]

Update the named root inputs of flake.lock (by default every root input but
cuda-packages, which moves only when named), check their ancestry, and commit:
  1. chore(flake): bump ...                                   the lock
  2. chore(nixidy): regenerate CRD options for the flake bump  if gen-crd changed them
  3. chore(nixidy): render prod for the flake bump             if the manifests changed
then run the pre-push hook's lock check on the result. Needs a clean tree on a
branch. Nothing is pushed. docs/manual.md "Bumping the flake by hand".

--ancestry-exception VALUE   approve one move the ancestry check refuses (an
                             intended rollback or source change): adds the
                             trailer `Flake-Ancestry-Exception: VALUE` to the
                             lock commit. VALUE is the pin tuple the checker
                             printed, then a reason. Repeat for each move.
EOF2
}

exceptions=()
inputs=()
while [ $# -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --ancestry-exception)
      [ $# -ge 2 ] || die '--ancestry-exception needs a value'
      exceptions+=("$2")
      shift 2
      ;;
    --ancestry-exception=*)
      exceptions+=("${1#*=}")
      shift
      ;;
    --)
      shift
      inputs+=("$@")
      break
      ;;
    -*)
      usage >&2
      die "unknown option: $1"
      ;;
    *)
      inputs+=("$1")
      shift
      ;;
  esac
done
set -- "${inputs[@]}"

# flake-ancestry reads `Flake-Ancestry-Exception: <path> <old> <new> <reason>`
# trailers (modules/rites/flake-ancestry/main.go). Accept the trailer as the
# checker prints it, with or without its key and backticks.
trailers=()
for value in "${exceptions[@]}"; do
  case "$value" in *$'\n'*) die 'an --ancestry-exception value must be one line' ;; esac
  value=${value#\`}
  value=${value%\`}
  value=${value#Flake-Ancestry-Exception:}
  read -r -a fields <<<"$value"
  if [ "${#fields[@]}" -lt 4 ] || [ "${fields[*]:3}" = '<reason>' ]; then
    die "--ancestry-exception needs '<input/path> <old> <new> <reason>', got: $value"
  fi
  trailers+=("Flake-Ancestry-Exception: ${fields[*]}")
done

cd "$(git rev-parse --show-toplevel)"
[ -f flake.lock ] || die "no flake.lock in $PWD"

branch=$(git symbolic-ref -q --short HEAD) ||
  die 'HEAD is detached; switch to the branch to commit the bump on'
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  git status --short --untracked-files=no >&2
  die 'the tree has uncommitted changes; commit or stash them first'
fi
stray=$(git status --porcelain --untracked-files=all -- "$generated" "$manifests")
if [ -n "$stray" ]; then
  printf '%s\n' "$stray" >&2
  die "untracked files under $generated or $manifests would go into the bump commits; remove them first"
fi

roots=$(jq -r '.nodes[.root].inputs | keys[]' flake.lock)
for name in "$@"; do
  grep -qxF -- "$name" <<<"$roots" ||
    die "$name is not a root input of flake.lock (inputs: $(tr '\n' ' ' <<<"$roots"))"
done

before=$(git rev-parse HEAD)
say "committing on branch $branch (from $(git rev-parse --short HEAD))"
if [ $# -gt 0 ]; then
  label=$(printf '%s, ' "$@")
  label=${label%, }
else
  label='all inputs'
  say 'no inputs named: moving every root input except cuda-packages (name it to move it)'
fi

undo="To undo every commit flake-bump made: git reset --hard $before"

# 1. Update, the way the bot does (one input at a time, with retries).
bash "$flake_update" update "$@" ||
  die 'nix flake update failed; flake.lock may be partly updated. Discard it with: git checkout -- flake.lock'
other=$(git status --porcelain --untracked-files=no -- . ':(exclude)flake.lock')
if [ -n "$other" ]; then
  printf '%s\n' "$other" >&2
  die 'the update changed files other than flake.lock; stopping'
fi
if git diff --quiet -- flake.lock; then
  say 'flake.lock did not change; nothing to commit'
  exit 0
fi

# Root inputs only: inputs that follow another would repeat its move.
mapfile -t moved < <(bash "$flake_update" changes "$before" | grep -v '^[^:]*/' || true)
message="chore(flake): bump $label"$'\n\n'"Inputs moved:"$'\n'"$(printf -- '- %s\n' "${moved[@]}")"
if [ $# = 0 ]; then
  message+=$'\n\n'"cuda-packages is not moved unless named (flake-bump cuda-packages)."
fi
# Trailers last, in a paragraph of their own, where Git reads them.
if [ ${#trailers[@]} -gt 0 ]; then
  message+=$'\n\n'"$(printf '%s\n' "${trailers[@]}")"
fi

# 2. Ancestry, on a commit built beside the branch: a failure leaves no commit.
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
GIT_INDEX_FILE=$scratch/index git read-tree "$before"
GIT_INDEX_FILE=$scratch/index git update-index --add -- flake.lock
tree=$(GIT_INDEX_FILE=$scratch/index git write-tree)
candidate=$(git commit-tree "$tree" -p "$before" -F - <<<"$message")
if ! flake-ancestry "$before" "$candidate"; then
  {
    echo 'flake-bump: the lock change failed the ancestry check above; nothing is committed.'
    echo 'Discard the update with: git checkout -- flake.lock'
    echo 'If a refused move is intended (a rollback or a source change), discard it and'
    echo 'rerun with the pin tuple the checker printed for each one, and a reason:'
    echo "  nix run .#flake-bump -- --ancestry-exception '<input/path> <old> <new> <reason>' $*"
    echo 'The tuple names exact revisions: if the input moves again before the rerun,'
    echo 'the checker asks for a new one. docs/manual.md "Bumping the flake by hand".'
  } >&2
  exit 1
fi

# 3. Commit the lock: move the branch to the checked commit.
git update-ref -m "flake-bump: $label" HEAD "$candidate" "$before"
git reset -q
say "committed the lock: $(git log -1 --format='%h %s')"

# Stage what a step wrote under $1, or stop if it wrote anywhere else:
# tracked files anywhere, or new files under the other nixidy directory
# (both had none untracked at the start).
stage_only() { # dir step
  local outside
  outside=$(
    git status --porcelain --untracked-files=no -- . ":(exclude)$1"
    git status --porcelain --untracked-files=all -- "$generated" "$manifests" ":(exclude)$1"
  )
  if [ -n "$outside" ]; then
    printf '%s\n' "$outside" >&2
    die "$2 changed files outside $1; stopping. $undo"
  fi
  [ -n "$(git status --porcelain --untracked-files=all -- "$1")" ] || return 1
  git add -A -- "$1" || die "could not stage $1. $undo"
}

# 4. CRD options, exactly as the hook regenerates them.
bash "$lock_render_check" crd ||
  die "gen-crd or nix fmt failed; the lock commit is made. $undo"
crds=0
if stage_only "$generated" gen-crd; then
  git commit -q -m 'chore(nixidy): regenerate CRD options for the flake bump'
  crds=1
  say "committed the CRD options: $(git log -1 --format='%h %s')"
fi

# 5. Render prod.
if ! bash "$lock_render_check" render prod; then
  made='The lock commit is made'
  [ "$crds" = 0 ] || made='The lock and CRD option commits are made'
  die "the prod render failed (above). $made; the render needs a source fix for the new inputs (as in #536), see docs/manual.md \"Bumping the flake by hand\". Fix it on top and commit, or: $undo"
fi
if stage_only "$manifests" render-prod; then
  git commit -q -m 'chore(nixidy): render prod for the flake bump'
  say "committed the render: $(git log -1 --format='%h %s')"
fi

# 6. The pre-push hook's check of a direct master push, on the result.
say 'verifying the result as the pre-push hook will'
bash "$lock_render_check" verify ||
  die "the lock check failed on the result (above). $undo"

echo
say "done. Commits on $branch:"
git log --format='  %h %s' "$before..HEAD"
echo
echo 'Inputs moved:'
printf '  %s\n' "${moved[@]}"
echo
echo 'Next:'
if [ "$branch" = master ]; then
  echo '  git push            (the pre-push hook checks the ancestry and render again)'
  echo '  or as a pull request: git push origin HEAD:refs/for/master -o topic=flake-bump'
else
  echo "  git push origin HEAD:refs/for/master -o topic=${branch##*/}"
fi
