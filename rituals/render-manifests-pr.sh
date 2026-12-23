#!/usr/bin/env bash
# Render the taghmata manifests and, when they differ from what is committed,
# open (or update) a pull request with the result.
#
# The manifests ArgoCD applies are a rendered copy committed under
# modules/noosphere/taghmata/nixidy/manifests. They go stale whenever a chart
# version moves (every flake input update) or a source change is not rendered.
# This puts the re-render in front of a human as a pull request: merging it is
# the deploy, and until then nothing reaches the cluster.
#
# One commit per application, so each can be reviewed and reverted alone, plus
# one for the regenerated CRD option modules.
#
# The pull request is created by pushing to refs/for/<branch> (Forgejo's AGit
# flow), which needs read access and no API token; in CI it pushes as ci-bot.
# The topic is fixed, so a pull request that is still open is updated in
# place, not duplicated.
#
# Usage:  ./rituals/render-manifests-pr.sh [--no-push]
#   --no-push   make the commits and print the description, push nothing
#
# With NTFY_URL (the topic's address) and NTFY_TOKEN (a token allowed to
# publish there) set, a notification with the summary and a link to the pull
# request follows the push.
#
# Expects a clean checkout of the target branch with git identity configured.
set -euo pipefail

ENV_NAME=${ENV_NAME:-prod}
TARGET=${TARGET:-master}
TOPIC=${TOPIC:-manual-rendered-manifests}
MANIFESTS=modules/noosphere/taghmata/nixidy/manifests/$ENV_NAME
GENERATED=modules/taghmata/nixidy/_generated

push=1
[ "${1:-}" = "--no-push" ] && push=0

cd "$(git rev-parse --show-toplevel)"

if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  echo "error: the checkout has uncommitted changes; refusing to mix them into the render" >&2
  exit 1
fi
base=$(git rev-parse HEAD)
short_base=$(git rev-parse --short "$base")

summary=$(mktemp)
trap 'rm -f "$summary"' EXIT

echo "::group::regenerate CRD option modules"
nix run --no-update-lock-file .#gen-crd
# The generator writes nixfmt-style output, but not necessarily what this
# nixfmt version prints; `nix fmt` keeps the committed files stable.
nix fmt --no-update-lock-file -- "$GENERATED"
# New option files are invisible to Git flakes until tracked. Commit them
# before rendering so it evaluates the exact sources that will be published.
if [ -n "$(git status --porcelain -- "$GENERATED")" ]; then
  git add -- "$GENERATED"
  files=$(git diff --cached --name-only | wc -l)
  git commit -q -m "chore(nixidy): regenerate CRD options"
  echo "- CRD option modules: $files file(s)" >>"$summary"
fi
echo "::endgroup::"

if [ -n "${RENDER_STAGE_FILE:-}" ]; then
  printf '%s\n' render >"$RENDER_STAGE_FILE"
fi
echo "::group::render $ENV_NAME"
nix run --no-update-lock-file ".#render-$ENV_NAME"
echo "::endgroup::"

if [ ! -s "$summary" ] && [ -z "$(git status --porcelain -- "$MANIFESTS" "$GENERATED")" ]; then
  unchanged="The committed manifests and CRD options match the updated inputs; no render changes."
  if [ -n "${RENDER_DESCRIPTION_FILE:-}" ]; then
    printf '%s\n' "$unchanged" >"$RENDER_DESCRIPTION_FILE"
  fi
  echo "the committed manifests and CRD options match the sources at $short_base; nothing to do"
  exit 0
fi

# Applications are the first-level directories of the manifests.
apps=$(git status --porcelain -- "$MANIFESTS" \
  | sed -E 's/^.{3}//; s/^.* -> //' \
  | sed "s#^$MANIFESTS/##" | cut -d/ -f1 | sort -u)

for app in $apps; do
  git add -- "$MANIFESTS/$app"
  git diff --cached --quiet && continue
  changed=$(git diff --cached --name-only --diff-filter=M | wc -l)
  added=$(git diff --cached --name-only --diff-filter=A | wc -l)
  removed=$(git diff --cached --name-only --diff-filter=D | wc -l)
  git commit -q -m "chore($app): render manifests"
  line="- \`$app\`: $changed changed"
  [ "$added" -gt 0 ] && line="$line, $added added"
  [ "$removed" -gt 0 ] && line="$line, **$removed removed**"
  echo "$line" >>"$summary"
done

if [ -n "$(git status --porcelain -- "$MANIFESTS" "$GENERATED")" ]; then
  echo "error: changes left uncommitted after the per-application commits:" >&2
  git status --porcelain -- "$MANIFESTS" "$GENERATED" >&2
  exit 1
fi

# Compare committed output so added files count as well as deleted or modified
# files. Only list charts with a version on both sides.
charts=$(git diff -U0 "$base..HEAD" -- "$MANIFESTS" \
  | grep -E '^[-+][[:space:]]+(helm\.sh/chart|chart): ' \
  | sed -E 's/^([-+])[[:space:]]+(helm\.sh\/chart|chart): /\1 /' \
  | sort -u \
  | awk '{
      sign = $1; label = $2; name = label; sub(/-v?[0-9][0-9A-Za-z.+-]*$/, "", name)
      version = substr(label, length(name) + 2)
      if (sign == "-") old[name] = version; else new[name] = version
    }
    END { for (n in old) if (n in new && old[n] != new[n]) print n ": " old[n] " -> " new[n] }' \
  | sort || true)

description=$(
  echo "Regenerated output for the sources at $short_base (\`$MANIFESTS\`)."
  echo
  echo "Merging deploys it: ArgoCD syncs from \`$TARGET\`, with auto-sync and prune. Removed files are objects ArgoCD will prune."
  echo
  echo "Generated changes:"
  echo
  cat "$summary"
  if [ -n "$charts" ]; then
    echo
    echo "Chart versions:"
    echo
    echo "$charts" | sed 's/^/- /'
  fi
)
if [ -n "${RENDER_DESCRIPTION_FILE:-}" ]; then
  printf '%s\n' "$description" >"$RENDER_DESCRIPTION_FILE"
fi
echo
echo "$description"
echo
git log --oneline "$base..HEAD"

if [ "$push" = 0 ]; then
  echo
  echo "--no-push: nothing pushed"
  exit 0
fi

# force-push: every run starts from the current tip of the target branch, so
# an open pull request from an earlier run is replaced, not appended to.
# The description is base64: git refuses a push option with a newline in it
# ("push options must not have new line characters"), and Forgejo decodes the
# {base64} prefix.
push_log=$(mktemp)
git push origin "HEAD:refs/for/$TARGET" \
  -o "topic=$TOPIC" \
  -o "title=chore(taghmata): render manifests" \
  -o "description={base64}$(printf %s "$description" | base64 -w0)" \
  -o force-push=true 2>&1 | tee "$push_log"

# Forgejo answers the push with the pull request's address.
pr_url=$(grep -oE 'https?://[^[:space:]]+/pulls/[0-9]+' "$push_log" | head -1 || true)
rm -f "$push_log"
echo "pull request: ${pr_url:-(address not found in the push output)}"

# Tell a human there is something to review. Optional: without NTFY_URL and
# NTFY_TOKEN the pull request is simply there to be found.
if [ -n "${NTFY_URL:-}" ] && [ -n "${NTFY_TOKEN:-}" ]; then
  app_count=$(grep -c '^- `' "$summary" || true)
  notice=$(
    sed -e 's/^- //' -e 's/[`*]//g' "$summary"
    if [ -n "$charts" ]; then
      echo
      echo "$charts"
    fi
  )
  notify_args=(
    --silent --show-error --fail --max-time 20
    -H "Authorization: Bearer $NTFY_TOKEN"
    -H "Title: Manifests to review: $app_count application(s)"
    -H "Tags: package"
  )
  [ -n "$pr_url" ] && notify_args+=(-H "Click: $pr_url")
  if curl "${notify_args[@]}" --data-binary "$notice" "$NTFY_URL" >/dev/null; then
    echo "notification sent"
  else
    # The pull request exists either way; a failed notification is not a failed run.
    echo "::warning::could not send the ntfy notification"
  fi
else
  echo "NTFY_URL or NTFY_TOKEN not set; no notification"
fi
