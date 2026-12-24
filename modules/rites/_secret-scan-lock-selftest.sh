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
    case "${FIXTURE_MODE:-}" in
      render-fails)
        echo 'fixture: production render mismatch' >&2
        exit 3
        ;;
      render-drift)
        echo 'fixture: the drift check failed' >&2
        exit 1
        ;;
      tty-probe) if [[ -t 2 ]]; then : >"$FIXTURE_TTY"; fi ;;
    esac
    ;;
  'log --no-update-lock-file .#nixidyChecks.x86_64-linux.prod')
    echo log >>"$FIXTURE_LOG"
    if [[ ${FIXTURE_MODE:-} != render-drift ]]; then
      echo 'error: build log of the check is not available' >&2
      exit 1
    fi
    # The drift check's summary, then more log: a reader that stops at the
    # first match must not turn a stale render into a build failure.
    echo 'Render them with: nix run .#render-prod'
    seq 200000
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

hook "$scratch/nonexistent" refs/heads/topic "$base" "$changed" || fail 'lock checks rejected a different destination'
expect_calls ''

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
grep -q 'needs a source fix' "$scratch/output" || fail 'a render build failure did not ask for a source fix'
git replace "$changed" "$base"
FIXTURE_RENDER_COMMIT=$changed hook "$remote" refs/heads/master "$base" "$changed" ||
  fail 'a replacement hid the pushed lock'
expect_calls $'gen-crd\nfmt\nrender'
git replace -d "$changed" >/dev/null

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
grep -qF 'nix run .#gen-crd && nix fmt -- modules/taghmata/nixidy/_generated && git add -- modules/taghmata/nixidy/_generated &&' "$scratch/output" ||
  fail 'the CRD drift report did not give the regeneration commands, staging before the render'
grep -qF 'nix run .#render-prod && git add -- modules/noosphere/taghmata/nixidy/manifests/prod' "$scratch/output" ||
  fail 'the CRD drift report did not render after staging the options'
grep -qF 'nix run .#flake-bump' "$scratch/output" || fail 'the CRD drift report did not mention flake-bump'
expect_calls $'gen-crd\nfmt'
rm modules/taghmata/nixidy/_generated/missing.nix
if FIXTURE_MODE=dirty-lock render; then fail 'render accepted a generated change to the lock'; fi
grep -q 'flake.lock' "$scratch/output" || fail 'the report did not identify the changed lock'
expect_calls $'gen-crd\nfmt'
git restore -- flake.lock
if FIXTURE_MODE=render-drift render; then fail 'render accepted stale manifests'; fi
grep -qF 'nix run .#render-prod && git add' "$scratch/output" || fail 'a stale render did not ask for render-prod'
if grep -q 'source fix' "$scratch/output"; then fail 'a stale render was reported as a build failure'; fi
expect_calls $'gen-crd\nfmt\nrender\nlog'
# A render that does not build: the check has no log of its own. The
# build's exit status is the script's.
status=0
FIXTURE_MODE=render-fails render || status=$?
[[ $status == 3 ]] || fail "a failed render exited $status, not the build's 3"
grep -q 'needs a source fix' "$scratch/output" || fail 'a render build failure did not ask for a source fix'
if grep -qF 'nix run .#render-prod && git add' "$scratch/output"; then fail 'a build failure asked for a re-render'; fi
expect_calls $'gen-crd\nfmt\nrender\nlog'
# On a terminal, nix keeps its progress output: stderr reaches it untouched.
export FIXTURE_TTY=$scratch/tty
FIXTURE_MODE=tty-probe render || fail 'the terminal probe failed without a terminal'
[[ ! -e $FIXTURE_TTY ]] || fail 'the terminal probe saw a terminal in a plain run'
: >"$FIXTURE_LOG"
FIXTURE_MODE=tty-probe SHELL=$(command -v bash) script -qec 'bash rituals/check-locked-render.sh' "$scratch/typescript" >"$scratch/output" 2>&1 ||
  fail 'the check failed under a terminal'
[[ -e $FIXTURE_TTY ]] || fail 'the prod check build did not get the terminal as stderr'
expect_calls $'gen-crd\nfmt\nrender'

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
archive=https://forge.noosphere.uk/fixture/input/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz
pins() {
  cat >flake.lock <<EOF
{
  "version": 7,
  "root": "root",
  "nodes": {
    "root": {"inputs": {"master-pin":"master-pin","outgoing-pin":"outgoing-pin"}},
     "master-pin": {"locked":{"type":"tarball","url":"$archive","narHash":"$1"}},
 
     "outgoing-pin": {"locked":{"type":"tarball","url":"$archive","narHash":"$2"}}
  }
}
EOF
}
pin_tuple() {
  local sum
  sum=$(printf '["%s","%s"]' "$archive" "$1" | sha256sum)
  printf 'https://forge.noosphere.uk/fixture/input@-#tarball:%s' "${sum%% *}"
}

git switch -qc pin-base "$base"
pins master-old outgoing-old
git commit -qam 'initial pins'
pin_base=$(git rev-parse HEAD)
git switch -qc pin-master
pins master-new outgoing-old
git commit -qam 'advance master pin'
pin_master=$(git rev-parse HEAD)
git init -q --bare -b master "$scratch/pins"
git -C "$scratch/pins" fetch -q "$repo" "$pin_master:refs/heads/master"

git switch -qc pin-outgoing "$pin_base"
pins master-old outgoing-new
git commit -qam 'advance outgoing pin' -m \
  "Flake-Ancestry-Exception: outgoing-pin $(pin_tuple outgoing-old) $(pin_tuple outgoing-new) fixture approval"
pin_outgoing=$(git rev-parse HEAD)
hook "$scratch/pins" refs/for/master "$zero" "$pin_outgoing" ||
  fail 'an independent lock bump on a stale branch was treated as a rollback'
expect_calls ''

git switch -qc pin-rollback "$pin_master"
pins master-old outgoing-old
git commit -qam 'roll back master pin'
rollback=$(git rev-parse HEAD)
if hook "$scratch/pins" refs/for/master "$zero" "$rollback"; then
  fail 'a real pin rollback was accepted'
fi
grep -q 'master-pin:.*requires an exception' "$scratch/output" ||
  fail 'the real rollback did not require a master-pin exception'
hook "$scratch/nonexistent" refs/heads/topic "$pin_master" "$rollback" ||
  fail 'a rollback was checked for a different destination'
expect_calls ''

git -C "$scratch/pins" fetch -q "$repo" "$rollback:refs/heads/outgoing"
git clone --quiet --depth=1 --no-single-branch "file://$scratch/pins" "$scratch/shallow"
(
  cd "$scratch/shallow"
  git update-ref refs/remotes/fixture/master "$pin_master"
  if git merge-base "$pin_master" "$rollback" >/dev/null; then
    fail 'the shallow fixture exposed the fork'
  fi
  cp .git/shallow "$scratch/shallow-before"
  if hook "$scratch/pins" refs/for/master "$zero" "$rollback"; then
    fail 'a hidden shallow fork skipped the rollback check'
  fi
  grep -q 'master-pin:.*requires an exception' "$scratch/output" ||
    fail 'the hidden fork was not recovered for the rollback check'
  cmp .git/shallow "$scratch/shallow-before" || fail 'lock comparison changed the shallow boundary'
)

joined=$(git merge-tree --write-tree "$pin_master" "$pin_outgoing")
cross_master=$(git commit-tree "$joined" -p "$pin_master" -p "$pin_outgoing" -m 'merge master side')
cross_outgoing=$(git commit-tree "$pin_outgoing^{tree}" -p "$pin_outgoing" -p "$pin_master" -m 'merge outgoing side and roll back master pin')
[[ $(git merge-base --all "$cross_master" "$cross_outgoing" | wc -l) == 2 ]] ||
  fail 'the criss-cross fixture did not produce two merge bases'
git -C "$scratch/pins" fetch -q "$repo" "$cross_master:refs/heads/master"
if hook "$scratch/pins" refs/for/master "$zero" "$cross_outgoing"; then
  fail 'a criss-cross merge hid the master pin rollback'
fi
grep -q 'master-pin:.*requires an exception' "$scratch/output" ||
  fail 'the criss-cross merge did not check the actual lock'

# AGit also takes a topic in the destination: refs/for/master/<topic>.
if hook "$scratch/pins" refs/for/master/fixture-topic "$zero" "$rollback"; then
  fail 'an AGit push with a topic in its destination skipped the lock check'
fi
grep -q 'master-pin:.*requires an exception' "$scratch/output" ||
  fail 'the topic push was not checked against master'

# A merge can take real master's lock bump and revert it in its own tree.
# Only --full-history shows that the outgoing range touches the lock.
git switch -qc side-work "$pin_master"
printf 'side\n' >side.txt
git add side.txt
git commit -qm 'side work'
git switch -qc master-bump "$pin_master"
pins master-new outgoing-new
git commit -qam 'real master advances the outgoing pin'
bumped=$(git rev-parse HEAD)
reverting=$(git commit-tree "side-work^{tree}" -p side-work -p "$bumped" -m 'merge master, keep the old lock')
git init -q --bare -b master "$scratch/bumped"
git -C "$scratch/bumped" fetch -q "$repo" "$bumped:refs/heads/master"
git update-ref refs/remotes/fixture/master "$pin_master"
if hook "$scratch/bumped" refs/for/master "$zero" "$reverting"; then
  fail 'a merge that reverts the real master lock was not checked'
fi
grep -q 'outgoing-pin:.*requires an exception' "$scratch/output" ||
  fail 'the reverting merge was not checked against real master'

# A forced direct master push: the old remote tip is not in this clone, and
# the check fetches it from the push target.
git clone --quiet "$scratch/pins" "$scratch/force"
git switch -q --detach "$cross_master"
printf 'ahead\n' >ahead.txt
git add ahead.txt
git commit -qm 'remote master moves on'
ahead=$(git rev-parse HEAD)
git -C "$scratch/pins" fetch -q "$repo" "$ahead:refs/heads/master"
(
  cd "$scratch/force"
  git switch -q --detach "$cross_master"
  pins master-old outgoing-new
  git commit -qam 'force master back to the old pin'
  forced=$(git rev-parse HEAD)
  if git cat-file -e "$ahead^{commit}" 2>/dev/null; then
    fail 'the force fixture already has the remote tip'
  fi
  if hook "$scratch/pins" refs/heads/master "$ahead" "$forced"; then
    fail 'a forced master rollback was accepted'
  fi
  grep -q 'master-pin:.*requires an exception' "$scratch/output" ||
    fail 'the missing remote tip was not fetched for the check'
)

printf 'lock guard self-test passed\n'

