# checks.secret-scan: exercise the pre-push hook and PR dependency checks with
# real commits and a local remote. Replace only Nix, so no build or eval runs.
set -euo pipefail

src=$1
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=selftest GIT_AUTHOR_EMAIL=selftest@example.invalid
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
unset SECRET_SCAN_SKIP

fail() {
  printf 'FAIL %s\n' "$1" >&2
  if [[ -s $scratch/output ]]; then cat "$scratch/output" >&2; fi
  exit 1
}

export FIXTURE_LOG=$scratch/nix.log
mkdir -p "$scratch/bin"
export PATH="$scratch/bin:$PATH"
{
  printf '#!%s\n' "$(command -v bash)"
  cat <<'EOF'
set -euo pipefail
case "$*" in
  'run --no-update-lock-file .#gen-crd')
    echo gen-crd >>"$FIXTURE_LOG"
    if [[ -n ${FIXTURE_RENDER_COMMIT:-} ]]; then
      [[ $(git rev-parse HEAD) == "$FIXTURE_RENDER_COMMIT" ]]
      git diff --quiet "$FIXTURE_RENDER_COMMIT" -- flake.lock
    fi
    case "${FIXTURE_MODE:-}" in
      stale-crd) printf '{ missing = true; }\n' >modules/taghmata/nixidy/_generated/missing.nix ;;
      dirty-lock) printf 'not a lock\n' >flake.lock ;;
    esac
    ;;
  'fmt --no-update-lock-file -- modules/taghmata/nixidy/_generated') echo fmt >>"$FIXTURE_LOG" ;;
  'build --no-update-lock-file --no-link .#nixidyChecks.x86_64-linux.prod')
    echo render >>"$FIXTURE_LOG"
    if [[ ${FIXTURE_MODE:-} == render-fails ]]; then
      echo 'fixture: production render mismatch' >&2
      exit 1
    fi
    ;;
  'run --no-update-lock-file .#flake-ancestry -- '*)
    echo ancestry >>"$FIXTURE_LOG"
    if [[ ${FIXTURE_MODE:-} == ancestry-fails ]]; then
      echo 'fixture: lock ancestry failed' >&2
      exit 1
    fi
    ;;
  *) printf 'Unexpected Nix invocation: %s\n' "$*" >&2; exit 1 ;;
esac
EOF
} >"$scratch/bin/nix"
chmod +x "$scratch/bin/nix"

expect_calls() {
  local actual
  actual=$(cat "$FIXTURE_LOG")
  [[ $actual == "$1" ]] || fail "expected Nix calls [$1], got [$actual]"
}

repo=$scratch/repo
remote=$scratch/remote
mkdir "$repo"
cd "$repo"
git init --quiet -b master
mkdir -p rituals modules/taghmata/nixidy/_generated
cp "$src/.gitleaks.toml" .
cp "$src/rituals/"{check-locked-render,dependency-checks}.sh rituals/
printf '{}\n' >modules/taghmata/nixidy/_generated/options.nix
printf 'base\n' >conflict.txt
printf '{"version":7,"root":"root","nodes":{"root":{}}}\n' >flake.lock
git add -- .gitleaks.toml conflict.txt flake.lock \
  modules/taghmata/nixidy/_generated/options.nix \
  rituals/{check-locked-render,dependency-checks}.sh
git commit -qm base
base=$(git rev-parse HEAD)

printf 'master\n' >conflict.txt
git commit -qam master
master=$(git rev-parse HEAD)
git clone --quiet --bare . "$remote"
git remote add fixture "$remote"
git update-ref refs/remotes/fixture/master "$base"

zero=0000000000000000000000000000000000000000
hook() { # push-url destination before after
  : >"$FIXTURE_LOG"
  printf 'refs/heads/outgoing %s %s %s\n' "$4" "$2" "$3" |
    secret-scan pre-push fixture "$1" >"$scratch/output" 2>&1
}

git switch -qc outgoing "$base"
printf 'outgoing\n' >conflict.txt
git commit -qam unrelated
hook "$scratch/nonexistent" refs/for/master "$zero" "$(git rev-parse HEAD)" ||
  fail 'a push with no outgoing lock edits tried to contact the remote'

# The outgoing lock changes, but only conflict.txt conflicts with master.
printf '\n' >>flake.lock
git commit -qam 'update lock'
changed=$(git rev-parse HEAD)
hook "$remote" refs/for/master "$zero" "$changed" || fail 'an unrelated merge conflict rejected an AGit lock update'
expect_calls ''

# Both tips exist in a shallow clone, but their fork is cut off. The hook
# should still compare their locks without eagerly deepening the repository.
git -C "$remote" fetch -q "$repo" "$changed:refs/heads/outgoing"
git clone --quiet --depth=1 --no-single-branch "file://$remote" "$scratch/shallow"
(
  cd "$scratch/shallow"
  git update-ref refs/remotes/fixture/master "$master"
  hook "$remote" refs/for/master "$zero" "$changed" || fail 'a hidden shallow fork prevented lock comparison'
  [[ $(git rev-parse --is-shallow-repository) == true ]] || fail 'ordinary lock comparison deepened the clone'
)

# The cached master misses an outgoing edit that real master already includes.
# The final lock is identical to the cache, but it does change real master.
git switch -qc intermediate "$master"
printf 'not a lock\n' >flake.lock
git commit -qam 'intermediate lock edit'
git -C "$remote" fetch -q "$repo" refs/heads/intermediate:refs/heads/master
git restore --source="$base" -- flake.lock
git commit -qam 'revert intermediate edit'
if hook "$remote" refs/for/master "$zero" "$(git rev-parse HEAD)"; then
  fail 'change/revert hid the change against real master'
fi
grep -q 'base flake.lock' "$scratch/output" || fail 'failed for a reason other than the real master lock'

# In contrast, the same net-zero edit on an older fork leaves the merge lock alone.
git switch -q outgoing
git restore --source="$base" -- flake.lock
git commit -qam 'undo lock edit on the old fork'
hook "$remote" refs/for/master "$zero" "$(git rev-parse HEAD)" || fail 'an unchanged stale lock was treated as a rollback'

# Direct master must render the exact pushed commit, not the current checkout.
printf 'dirty caller lock\n' >flake.lock
FIXTURE_RENDER_COMMIT=$changed hook "$remote" refs/heads/master "$base" "$changed" ||
  fail 'direct-master render did not use the committed candidate'
expect_calls $'gen-crd\nfmt\nrender'
[[ $(cat flake.lock) == 'dirty caller lock' ]] || fail 'render changed the invoking checkout'
if FIXTURE_MODE=render-fails hook "$remote" refs/heads/master "$base" "$changed"; then
  fail 'direct-master push ignored render failure'
fi
grep -q 'production render mismatch' "$scratch/output" || fail 'direct-master push failed before checking the render'

# The production render check rejects both missing generated options and a
# changed lock, before building the manifest render.
git restore -- flake.lock
git switch -q --detach "$changed"
render() {
  : >"$FIXTURE_LOG"
  bash rituals/check-locked-render.sh >"$scratch/output" 2>&1
}
if FIXTURE_MODE=stale-crd render; then fail 'render accepted an uncommitted CRD option'; fi
grep -q 'missing.nix' "$scratch/output" || fail 'the report did not identify the missing CRD option'
expect_calls $'gen-crd\nfmt'
rm modules/taghmata/nixidy/_generated/missing.nix
if FIXTURE_MODE=dirty-lock render; then fail 'render accepted a generated change to the lock'; fi
grep -q 'flake.lock' "$scratch/output" || fail 'the report did not identify the changed lock'
expect_calls $'gen-crd\nfmt'
git restore -- flake.lock

# PR dependency checks must leave unrelated changes alone, and enforce ancestry
# before regenerating CRD options or validating the render on a lock change.
dependency() {
  : >"$FIXTURE_LOG"
  bash rituals/dependency-checks.sh "$base" >"$scratch/output" 2>&1
}
git switch -q --detach "$changed^"
dependency || fail 'unrelated PR failed dependency checks'
expect_calls ''
printf '# modified generated options\n' >>modules/taghmata/nixidy/_generated/options.nix
git commit -qam 'nixidy change without lock change'
dependency || fail 'nixidy-only PR failed dependency checks'
expect_calls render

git switch -q --detach "$changed"
if FIXTURE_MODE=ancestry-fails dependency; then fail 'PR dependency checks ignored failed ancestry'; fi
grep -q 'lock ancestry failed' "$scratch/output" || fail 'PR dependency checks failed before ancestry'
expect_calls ancestry
dependency || fail 'valid lock update failed PR dependency checks'
expect_calls $'ancestry\ngen-crd\nfmt\nrender'
printf 'lock guard self-test passed\n'
