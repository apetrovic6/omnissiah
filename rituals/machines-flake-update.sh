#!/usr/bin/env bash
set -euo pipefail

case "$1" in
  update)
    # update [input ...]: the named root inputs (flake-bump), or by default
    # every one but CUDA, which is moved manually after its upstream CI
    # uploads the new builds.
    shift
    if [ $# -gt 0 ]; then
      inputs=$(printf '%s\n' "$@")
    else
      inputs=$(jq -r '. as $lock | .nodes[$lock.root].inputs | keys[] | select(. != "cuda-packages")' flake.lock)
    fi
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      # Resolve inputs separately to retry transient GitHub API errors without
      # redoing earlier updates. A permanent failure must not publish a subset.
      for attempt in 1 2 3; do
        if nix flake update --option max-connection-attempts 3 "$name"; then
          break
        fi
        if [ "$attempt" = 3 ]; then
          echo "::error::could not update $name after $attempt attempts"
          exit 1
        fi
        sleep 30
      done
    done <<<"$inputs"
    ;;
  commit)
    other_changes=$(git status --porcelain -- . ':!flake.lock')
    if [ -n "$other_changes" ]; then
      echo '::error::input update changed files other than flake.lock'
      exit 1
    fi
    git add -- flake.lock
    if git diff --cached --quiet -- flake.lock; then
      echo 'flake.lock did not change; nothing to publish'
    else
      git config user.name 'Forgejo CI'
      git config user.email 'ci@noosphere.uk'
      git commit -m 'chore(flake): update inputs (Forgejo CI)'
      echo 'changed=true' >>"$GITHUB_OUTPUT"
    fi
    ;;
  ancestry)
    base=$2
    candidate=$(git rev-parse HEAD)
    # The checkout started at base, which contains this producer and the app.
    # Use its lock to build the checker, not the unverified candidate lock.
    nix run --no-update-lock-file "git+file://$PWD?rev=$base#flake-ancestry" -- "$base" "$candidate"
    ;;
  publish)
    dirty=$(git status --porcelain)
    if [ -n "$dirty" ]; then
      echo '::error::candidate is not clean; refusing to publish'
      exit 1
    fi
    if [ -z "${CI_PUSH_TOKEN:-}" ]; then
      echo '::error::CI_PUSH_TOKEN is not set; cannot publish the candidate'
      exit 1
    fi
    description=$(
      echo 'The Machines workflow updated flake inputs and verified the resulting CRDs and manifests together.'
      echo 'Merging deploys this tree: ArgoCD syncs and prunes from master. The workflow warms ncps using this exact commit.'
      echo
      cat "$RENDER_DESCRIPTION_FILE"
    )
    ref=$(git rev-parse HEAD)
    # AGit needs the read-only bot's repository token, not the Actions token.
    # Pass the helper only to this push; never put the password in the URL or
    # the process arguments. The fixed topic replaces an open update PR.
    git -c credential.helper= -c credential.helper='!f() { echo "username=ci-bot"; echo "password=$CI_PUSH_TOKEN"; }; f' \
      push origin "$ref:refs/for/master" \
      -o topic=ci-flake-update \
      -o 'title=chore(flake): update inputs (Forgejo CI)' \
      -o "description={base64}$(printf '%s' "$description" | base64 -w0)" \
      -o force-push=true
    echo "ref=$ref" >>"$GITHUB_OUTPUT"
    ;;
  changes)
    # Read the working lock, not HEAD: a failed update can leave revisions
    # changed before there is a commit. Match logical input paths, not node
    # IDs that can be renumbered, and resolve follows from the lock root.
    jq -ers '
      def resolve($nodes; $root; $visited):
        if type == "string" then .
        elif . as $path | $visited | index($path) then error("cyclic follows")
        else . as $path | reduce $path[] as $part ($root;
          $nodes[.].inputs[$part] | resolve($nodes; $root; $visited + [$path]))
        end;
      def revisions:
        .nodes as $nodes | .root as $root |
        def walk($id; $path; $visited):
          ($nodes[$id].inputs // {} | to_entries[]) as $edge |
          ($edge.value | resolve($nodes; $root; [])) as $child |
          ($path + [$edge.key]) as $next |
          {key: ($next | join("/")), value: ($nodes[$child].locked.rev // "(no Git revision)")},
          (if $visited | index($child) then empty else walk($child; $next; $visited + [$child]) end);
        [walk($root; []; [$root])] | from_entries;
      def safe_revision: if type == "string" and test("\\A[a-fA-F0-9]{7,64}\\z") then . else "(no Git revision)" end;
      if length != 2 then error("lock unavailable") else . end |
      (.[0] | revisions | map_values(safe_revision)) as $old |
      (.[1] | revisions | map_values(safe_revision)) as $new |
      [($old + $new | keys[]) as $path |
        select($path | test("\\A[A-Za-z0-9_./+-]+\\z")) |
        select($old[$path] != $new[$path]) |
        "\($path): \($old[$path] // "(absent)") -> \($new[$path] // "(absent)")"] |
      if length == 0 then "No input revision changes detected." else .[] end
    ' <(git show "$2:flake.lock") flake.lock
    ;;
  *)
    echo 'usage: machines-flake-update.sh update [INPUT...]|commit|ancestry BASE|publish|changes BASE' >&2
    exit 2
    ;;
esac
