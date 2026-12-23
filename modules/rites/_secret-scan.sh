# secret-scan: gitleaks plus the structural checks gitleaks cannot express.
# Packaged by modules/rites/secret-scan.nix (writeShellApplication: strict mode,
# gitleaks, git, jq and yq-go on PATH). docs/manual.md "Secret scanning".
#
#   secret-scan range <base> <head>      the commits in base..head (pull requests)
#   secret-scan push-range <before> <after>
#                                        a push; the whole history if `before` is
#                                        unknown (a new branch, a fresh clone)
#   secret-scan tree [dir]               files only, no history (the flake check)
#   secret-scan history [report.json]    the whole history, gitleaks only
#   secret-scan pre-push <remote> <url>  git hook: scan and check master lock updates
#   secret-scan install-hook [--quiet]   (re)install that hook; the devshell runs it
#
# Never prints a secret: gitleaks runs with --redact and only rule, file, line
# and commit are shown. The structural checks print the reason, not content.
#
# The config is read from the scanned checkout itself (.gitleaks.toml,
# .gitleaksignore, modules/rites/_secret-scan-reviewed.json), so a change to it
# is part of the diff being reviewed. `range` warns when one is touched.

zero=0000000000000000000000000000000000000000
reviewed_rel=modules/rites/_secret-scan-reviewed.json
manifests_rel=modules/noosphere/taghmata/nixidy/manifests/
enc_re='^ENC\[AES256_GCM,data:[A-Za-z0-9+/=]*,iv:[A-Za-z0-9+/=]+,tag:[A-Za-z0-9+/=]+,type:[a-z]+\]$'

annotate=0
[ -n "${GITHUB_ACTIONS:-}${FORGEJO_ACTIONS:-}${CI:-}" ] && annotate=1

say() { printf 'secret-scan: %s\n' "$*" >&2; }

# One finding or lint failure, as a CI annotation when running in Actions.
report() { # file line message
  if [ "$annotate" = 1 ]; then
    printf '::error file=%s,line=%s::secret-scan: %s\n' "$1" "${2:-1}" "$3"
  fi
  printf 'secret-scan: FOUND %s:%s %s\n' "$1" "${2:-1}" "$3"
}

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

# --- gitleaks ------------------------------------------------------------------

# gitleaks <root> <git|dir> [extra args...]; returns 1 on findings, exits on errors.
run_gitleaks() {
  local root=$1 mode=$2
  shift 2
  local rep="$workdir/gitleaks.json" ignore=() target=.
  [ -f "$root/.gitleaks.toml" ] || {
    say "no .gitleaks.toml in $root"
    exit 2
  }
  [ -f "$root/.gitleaksignore" ] && ignore=(--gitleaks-ignore-path "$root/.gitleaksignore")
  rm -f "$rep"
  # From the root, so `dir` reports repository-relative paths, which the
  # allowlists' path patterns are written against.
  if ! (cd "$root" && gitleaks "$mode" "$target" \
    --config "$root/.gitleaks.toml" "${ignore[@]}" \
    --redact --no-banner --log-level error --exit-code 0 \
    --report-format json --report-path "$rep" "$@"); then
    say "gitleaks failed (not a finding: the scan itself did not complete)"
    exit 2
  fi
  local n
  n=$(jq length "$rep")
  [ "$n" = 0 ] && return 0
  local rule file line commit date
  while IFS=$'\t' read -r rule file line commit date; do
    if [ -n "$commit" ]; then
      report "$file" "$line" "$rule (commit ${commit:0:12}, $date)"
    else
      report "$file" "$line" "$rule"
    fi
  done < <(jq -r '.[] | [.RuleID, .File, (.StartLine|tostring), (.Commit // ""), ((.Date // "")[0:10])] | @tsv' "$rep")
  say "$n gitleaks finding(s); the values are redacted. A false positive goes in .gitleaks.toml or .gitleaksignore (fingerprint: gitleaks --report-format json)"
  return 1
}

# --- structural lint -------------------------------------------------------------

lint_failed=0
lint_fail() { # where path message
  lint_failed=1
  report "$2" 1 "$3${1:+ ($1)}"
}

is_enc() { [[ $1 =~ $enc_re ]]; }

# A clan var secret (vars/**/secret) or a machine age key (sops/secrets/**/secret):
# sops JSON whose value and MAC are encrypted.
check_sops_json() { # where path file
  if ! jq -e --arg re "$enc_re" '
      (.data | type == "string" and test($re))
      and (.sops.mac | type == "string" and startswith("ENC[AES256_GCM,"))
      and ((.sops.age // []) | length > 0)' "$3" >/dev/null 2>&1; then
    lint_fail "$1" "$2" "clan var secret is not sops-encrypted (needs .data = ENC[...], .sops.mac, .sops.age); generate it with clan vars, never write it by hand"
  fi
}

# sops/{machines,users}/*/key.json: public age recipients only.
check_pubkeys() { # where path file
  if ! jq -e 'def keys_of: if type == "array" then .[] else . end;
      [keys_of | (.type == "age") and (.publickey | type == "string" and test("^age1[02-9ac-hj-np-z]{58}$"))] | all' \
    "$3" >/dev/null 2>&1; then
    lint_fail "$1" "$2" "sops key.json must hold only age public keys (age1...)"
  fi
}

# Every SopsSecret document must be encrypted: a MAC, and each stringData/data
# leaf an ENC[...] string (an empty string is what sops leaves unencrypted).
check_sopssecret() { # where path file
  local docs
  if ! docs=$(yq ea -o=json -I0 'select(.kind == "SopsSecret")' "$3" 2>/dev/null); then
    lint_fail "$1" "$2" "file mentions kind: SopsSecret but is not valid YAML"
    return
  fi
  [ -z "$docs" ] && return 0
  if ! printf '%s\n' "$docs" | jq -e -s --arg re "$enc_re" '
      all(.[];
        ((.sops.mac // "") | startswith("ENC[AES256_GCM,"))
        and ([(.spec.secretTemplates // [])[] | ((.stringData // {}), (.data // {})) | .. | scalars]
             | all(type == "string" and (. == "" or test($re)))))' >/dev/null; then
    lint_fail "$1" "$2" "SopsSecret with an unencrypted value or no sops MAC; encrypt it (clan vars / sops), never commit it decrypted"
  fi
}

# A plaintext `kind: Secret` in the rendered manifests must be one the reviewed
# list knows, with no key it doesn't list.
check_secret_manifest() { # where path file reviewed
  local docs
  if ! docs=$(yq ea -o=json -I0 'select(.kind == "Secret")' "$3" 2>/dev/null); then
    lint_fail "$1" "$2" "manifest is not valid YAML"
    return
  fi
  [ -z "$docs" ] && return 0
  local extra
  extra=$(printf '%s\n' "$docs" | jq -r -s --arg p "$2" --slurpfile r "$4" '
      ($r[0].secrets[$p]) as $entry
      | if $entry == null then "UNREVIEWED"
        else [.[] | ((.data // {}) | keys) + ((.stringData // {}) | keys)] | add // []
             | map(select(. as $k | $entry.keys | index($k) | not)) | unique | join(", ")
        end')
  if [ "$extra" = UNREVIEWED ]; then
    lint_fail "$1" "$2" "plaintext kind: Secret in the rendered manifests; use a SopsSecret, or review it and list it in $reviewed_rel"
  elif [ -n "$extra" ]; then
    lint_fail "$1" "$2" "Secret has keys $reviewed_rel does not list: $extra (review the values, then list the keys)"
  fi
}

lint_blob() { # where path file reviewed
  local where=$1 path=$2 file=$3 reviewed=$4
  case "$path" in
    vars/*/secret | sops/secrets/*/secret) check_sops_json "$where" "$path" "$file" ;;
    sops/machines/*/key.json | sops/users/*/key.json) check_pubkeys "$where" "$path" "$file" ;;
  esac
  case "$path" in
    *.yaml | *.yml | vars/*/value)
      if grep -qE '^[[:space:]]*kind:[[:space:]]*["'\'']?SopsSecret' "$file"; then
        check_sopssecret "$where" "$path" "$file"
      fi
      ;;
  esac
  case "$path" in
    "$manifests_rel"*.yaml | "$manifests_rel"*.yml)
      if grep -qE '^[[:space:]]*kind:[[:space:]]*["'\'']?Secret["'\'']?[[:space:]]*$' "$file"; then
        check_secret_manifest "$where" "$path" "$file" "$reviewed"
      fi
      ;;
  esac
}

interesting() { # path
  case "$1" in
    vars/* | sops/* | *.yaml | *.yml) return 0 ;;
  esac
  return 1
}

reviewed_file() { # root
  if [ -f "$1/$reviewed_rel" ]; then
    printf '%s\n' "$1/$reviewed_rel"
  else
    printf '{"secrets":{}}\n' >"$workdir/reviewed.json"
    printf '%s\n' "$workdir/reviewed.json"
  fi
}

# Files of a tree (a checkout or the flake source). Symlinks are skipped: the
# vars tree links machines and users to their secrets.
lint_tree() { # root
  local root=$1 reviewed path
  reviewed=$(reviewed_file "$root")
  while IFS= read -r -d '' path; do
    path=${path#./}
    interesting "$path" || continue
    lint_blob "" "$path" "$root/$path" "$reviewed"
  done < <(cd "$root" && find . -path ./.git -prune -o -type f -print0)
}

# Every file a commit in the range added or changed, as that commit has it: a
# secret added and removed again inside the range is still caught.
lint_commits() { # root rev-list-args...
  local root=$1
  shift
  local reviewed commit path blob="$workdir/blob"
  reviewed=$(reviewed_file "$root")
  while read -r commit; do
    while IFS= read -r -d '' path; do
      interesting "$path" || continue
      git -C "$root" cat-file blob "$commit:$path" >"$blob" 2>/dev/null || continue
      lint_blob "commit ${commit:0:12}" "$path" "$blob" "$reviewed"
    done < <(git -C "$root" diff-tree -r -z --root --no-commit-id --no-renames \
      --diff-filter=AM --name-only -m --first-parent "$commit")
  done < <(git -C "$root" rev-list "$@")
}

# --- scans -----------------------------------------------------------------------

toplevel() { git rev-parse --show-toplevel; }

have_commit() { git cat-file -e "$1^{commit}" 2>/dev/null; }

# gitleaks and the lint over one set of commits (rev-list arguments).
scan_commits() { # root rev-list-args...
  local root=$1
  shift
  local status=0 count
  count=$(git -C "$root" rev-list --count "$@")
  say "scanning $count commit(s): $*"
  [ "$count" = 0 ] && return 0
  run_gitleaks "$root" git --log-opts "$*" || status=1
  lint_commits "$root" "$@"
  [ "$lint_failed" = 0 ] || status=1
  return "$status"
}

finish() { # status
  if [ "$1" = 0 ]; then
    say "clean"
  else
    say "secrets or unencrypted secret files found (values redacted above)"
  fi
  exit "$1"
}

cmd_range() { # base head
  [ $# = 2 ] || {
    say "usage: secret-scan range <base> <head>"
    exit 2
  }
  local root base=$1 head=$2
  root=$(toplevel)
  for sha in "$base" "$head"; do
    have_commit "$sha" || {
      say "commit $sha is not in this clone (fetch-depth: 0?)"
      exit 2
    }
  done
  local touched
  touched=$(git diff --name-only "$base...$head" -- .gitleaks.toml .gitleaksignore \
    'modules/rites/_secret-scan*' modules/rites/secret-scan.nix .forgejo/workflows/secret-scan.yml)
  if [ -n "$touched" ]; then
    # Read from this same head, so review them like code.
    say "this range changes the scanner's own config: $(printf '%s' "$touched" | tr '\n' ' ')"
    [ "$annotate" = 1 ] && printf '::warning::secret-scan config changed in this pull request: %s\n' "$(printf '%s' "$touched" | tr '\n' ' ')"
  fi
  local status=0
  scan_commits "$root" "$base..$head" || status=1
  finish "$status"
}

cmd_push_range() { # before after
  [ $# = 2 ] || {
    say "usage: secret-scan push-range <before> <after>"
    exit 2
  }
  local root before=$1 after=$2 status=0
  root=$(toplevel)
  have_commit "$after" || {
    say "commit $after is not in this clone"
    exit 2
  }
  if [ -n "$before" ] && [ "$before" != "$zero" ] && have_commit "$before"; then
    scan_commits "$root" "$before..$after" || status=1
  else
    # Unknown starting point: gitleaks over all history (seconds), the lint over
    # the tree (history holds Secrets that were rotated long ago).
    say "no usable 'before' commit; scanning the whole history and the tree"
    run_gitleaks "$root" git --log-opts "$after" || status=1
    lint_tree "$root"
    [ "$lint_failed" = 0 ] || status=1
  fi
  finish "$status"
}

cmd_tree() { # [dir]
  local root=${1:-}
  [ -n "$root" ] || root=$(toplevel)
  root=$(cd "$root" && pwd)
  local status=0
  say "scanning the files under $root"
  run_gitleaks "$root" dir || status=1
  lint_tree "$root"
  [ "$lint_failed" = 0 ] || status=1
  finish "$status"
}

cmd_history() { # [report]
  local root out=${1:-}
  root=$(toplevel)
  local status=0
  run_gitleaks "$root" git || status=1
  if [ -n "$out" ]; then
    cp "$workdir/gitleaks.json" "$out"
    say "redacted report: $out"
  fi
  finish "$status"
}

check_push_lock() ( # repository remote remote-url destination before after
  local root=$1 remote=$2 url=$3 dest=$4 before=$5 after=$6
  local cached touched forks fork outgoing=0 checkout
  cd "$root" || return
  export GIT_NO_REPLACE_OBJECTS=1
  case "$dest" in
    refs/for/master)
      # AGit advertises a fresh ref. Avoid a second connection if the outgoing
      # commits don't touch the lock. Look at history, not just the net diff:
      # real master might already include an edit that the outgoing tip reverts.
      if cached=$(git rev-parse --verify "refs/remotes/$remote/master^{commit}" 2>/dev/null); then
        touched=$(git rev-list -1 --full-history "$cached..$after" -- flake.lock) || return
        [ -n "$touched" ] || return 0
      fi
      before=$(git ls-remote --exit-code -- "$url" refs/heads/master) || return
      before=${before%%$'\t'*}
      ;;
    refs/heads/master) ;;
    *) return 0 ;;
  esac
  if ! have_commit "$before"; then
    git fetch --no-tags --no-write-fetch-head -- "$url" "$before" || return
  fi
  if [ "$dest" = refs/for/master ]; then
    # Don't interpret a stale but unchanged lock as a rollback. When the push
    # does change it, compare against real master without merging other files.
    if forks=$(git merge-base --all "$before" "$after"); then
      while IFS= read -r fork; do
        if ! git diff --quiet "$fork" "$after" -- flake.lock; then
          outgoing=1
          break
        fi
      done <<<"$forks"
    elif [ "$?" = 1 ]; then
      # In a shallow clone the fork may not be visible. Check the two lock
      # blobs directly; the checker deepens only to read a needed trailer.
      outgoing=1
    else
      return 1
    fi
    [ "$outgoing" = 1 ] || return 0
  fi
  if git diff --quiet "$before" "$after" -- flake.lock; then
    return 0
  fi
  flake-ancestry "$before" "$after" || return
  [ "$dest" = refs/heads/master ] || return 0

  # Verify the exact commit being pushed, not an edited or unrelated worktree.
  checkout=$(mktemp -d "$workdir/lock-check.XXXXXX") || return
  git worktree add --quiet --detach "$checkout" "$after" || return
  trap 'git -C "$root" worktree remove --force "$checkout"' EXIT
  (
    mapfile -t git_env < <(git rev-parse --local-env-vars)
    unset "${git_env[@]}"
    cd "$checkout" || exit
    bash "$lock_render_check"
  )
)

# git pre-push: "<local ref> <local sha> <remote ref> <remote sha>" per line.
cmd_pre_push() { # remote url
  if [ -n "${SECRET_SCAN_SKIP:-}" ]; then
    say "skipped (SECRET_SCAN_SKIP is set)"
    exit 0
  fi
  local root status=0 lref lsha rref rsha
  root=$(toplevel)
  while read -r lref lsha rref rsha; do
    [ -n "$lsha" ] && [ "$lsha" != "$zero" ] || continue # a deletion
    if [ "$rsha" != "$zero" ] && have_commit "$rsha"; then
      scan_commits "$root" "$rsha..$lsha" || status=1
    else
      # A new ref (an AGit refs/for/... push included): whatever no remote has.
      scan_commits "$root" "$lsha" --not --remotes || status=1
    fi
    if ! check_push_lock "$root" "$1" "$2" "$rref" "$rsha" "$lsha"; then
      say "flake lock checks failed for $rref"
      status=1
    fi
    : "$lref"
  done
  if [ "$status" != 0 ]; then
    say "push refused. Review the findings above. To bypass the hook: SECRET_SCAN_SKIP=1 git push ... (or --no-verify)"
  fi
  exit "$status"
}

hook_marker="# secret-scan pre-push hook v1"

cmd_install_hook() { # [--quiet]
  # --quiet: say nothing when the hook is already current (the default anyway).
  [ "${1:-}" = --quiet ] && shift
  command -v git >/dev/null 2>&1 || exit 0
  local root
  root=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0
  # Only in this repository: `nix develop /path/to/omnissiah` from another
  # repository must not touch that repository's hooks.
  [ -f "$root/.gitleaks.toml" ] && [ -f "$root/modules/rites/secret-scan.nix" ] || exit 0
  local hooks hook self
  hooks=$(git rev-parse --path-format=absolute --git-path hooks)
  hook="$hooks/pre-push"
  self=$(command -v secret-scan || true)
  case "$self" in /nix/store/*) ;; *) self="" ;; esac
  local want="$workdir/pre-push"
  cat >"$want" <<EOF
#!/bin/sh
$hook_marker
# Installed by the omnissiah devshell (modules/rites/secret-scan.nix); it is
# rewritten on every shell entry. Skip one push: SECRET_SCAN_SKIP=1 git push ...
# or git push --no-verify. Skip installing: SECRET_SCAN_NO_HOOK=1.
if [ -n "\${SECRET_SCAN_SKIP:-}" ]; then
  echo "secret-scan: skipped (SECRET_SCAN_SKIP is set)" >&2
  exit 0
fi
bin="$self"
[ -x "\$bin" ] || bin=\$(command -v secret-scan 2>/dev/null)
if [ -n "\$bin" ]; then
  exec "\$bin" pre-push "\$@"
fi
# The store path was collected and no devshell is active: build it.
exec nix run "\$(git rev-parse --show-toplevel)#secret-scan" -- pre-push "\$@"
EOF
  if [ -f "$hook" ] && cmp -s "$want" "$hook"; then
    return 0
  fi
  if [ -e "$hook" ] && ! grep -qF "$hook_marker" "$hook"; then
    say "pre-push hook not installed: $hook exists and is not ours"
    return 0
  fi
  mkdir -p "$hooks"
  install -m 0755 "$want" "$hook.secret-scan.tmp"
  mv -f "$hook.secret-scan.tmp" "$hook"
  say "pre-push hook installed: $hook"
}

cmd=${1:-}
[ $# -gt 0 ] && shift
case "$cmd" in
  range) cmd_range "$@" ;;
  push-range) cmd_push_range "$@" ;;
  tree) cmd_tree "$@" ;;
  history) cmd_history "$@" ;;
  pre-push) cmd_pre_push "$@" ;;
  install-hook) cmd_install_hook "$@" ;;
  *)
    say "usage: secret-scan range <base> <head> | push-range <before> <after> | tree [dir] | history [report.json] | pre-push <remote> <url> | install-hook [--quiet]"
    exit 2
    ;;
esac
