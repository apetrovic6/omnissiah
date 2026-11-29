# Runs a slot guest's real push-to-ncps hook against a stub nix (HOM-28).
# Usage: bash _forgejo-ephemeral-push-log-test.sh <hook> <guest nix package>
# The guest's fixed paths and timeouts are swapped for sandbox ones; every swap must match.
set -euo pipefail
hook=$1
nixBin=$2/bin/nix
work=$PWD/push-log-$(basename "$hook")
rm -rf "$work"
mkdir -p "$work/trust" "$work/bin"
h=$work/hook
uid=$(id -u)
cacheHost=$(grep -oE "'machine [^']+'" "$hook" | head -n1 | sed -E "s/^'machine //; s/'$//")
[[ -n $cacheHost ]] || { echo "no cache host in $hook" >&2; exit 1; }

script=$(<"$hook")
swap() {
  [[ $script == *"$1"* ]] || { echo "hook text changed: no '$1' in $hook" >&2; exit 1; }
  script=${script//"$1"/"$2"}
}
swap /run/ci-trust "$work/trust"
swap spool=/nix/.rw-store/upload-tmp "spool=$work/spool"
swap '"0 700"' "\"$uid 700\""
swap "$nixBin" "$work/bin/nix"
swap limit=1800 limit=2
swap '-k 30 "$limit"' '-k 1 "$limit"'
swap console=/dev/console 'console=$CONSOLE'
swap consoleOff=/run/push-to-ncps.console-off "consoleOff=$work/console-off"
swap '-k 2 5 ' '-k 1 1 '
# The sandbox has no console device to read back; the check greps the hook for `-c`.
swap '[[ -c $1 ]]' '[[ -e $1 ]]'
printf '%s\n' "$script" >"$h"
chmod +x "$h"

# The stub: path-info prints i MiB for the i-th path (or fails, or prints garbage);
# copy records its TMPDIR, then succeeds, fails (echoing its argv like a real Nix
# error), hangs, or hangs ignoring TERM.
cat >"$work/bin/nix" <<EOF
#!$BASH
set -u
for a in "\$@"; do
  case \$a in
    path-info)
      case \${STUB_SIZE-ok} in
        fail) exit 1 ;;
        garbage) echo "x y z"; exit 0 ;;
      esac
      i=0
      for p in "\$@"; do
        [[ \$p == /nix/store/* ]] || continue
        i=\$((i + 1))
        printf '%s\t%s\n' "\$p" \$((i * 1048576))
      done
      exit 0 ;;
    copy)
      printf '%s\n' "\${TMPDIR-unset}" >"$work/copy-tmpdir"
      [[ \${TMPDIR-} != "" && -d \${TMPDIR-} ]] && echo yes >"$work/copy-tmpdir-existed"
      case \${STUB_COPY-ok} in
        ok) exit 0 ;;
        fail) echo "error: stub upload failure: nix \$*" >&2; exit 1 ;;
        hang) exec sleep 30 ;;
        stubborn) trap '' TERM; exec sleep 30 ;;
      esac ;;
  esac
done
echo "stub nix: unexpected call: \$*" >&2
exit 2
EOF
chmod +x "$work/bin/nix"

key='ci.test-1:QUFBQVNFQ1JFVA=='
netrc="machine $cacheHost"
creds() {
  printf '%s\n' "$1" >"$work/trust/ci-signing-key"
  printf '%s\npassword s3cr3tpw\n' "$2" >"$work/trust/ncps-netrc"
}
creds "$key" "$netrc"

p1=/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-one
p2=/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-two
five="$p1 $p2 /nix/store/c-3 /nix/store/d-4 /nix/store/e-5"
spoolMode=0700
offPreset=

fail() {
  echo "$*" >&2
  exit 1
}
# run <name> <OUT_PATHS> [VAR=value...]: runs the hook, which must exit 0.
run() {
  local name=$1 out=$2
  shift 2
  rm -rf "$work/spool" "$work/copy-tmpdir" "$work/copy-tmpdir-existed" "$work/console-off"
  mkdir -m "$spoolMode" "$work/spool"
  : >"$work/console"
  [[ -z $offPreset ]] || touch "$work/console-off"
  echo "== $name"
  env -i PATH="$PATH" OUT_PATHS="$out" CONSOLE="$work/console" "$@" "$h" 2>"$work/$name.err" \
    || fail "$name: hook exited $?"
  cat "$work/$name.err"
  # Never the key or the netrc, wherever they would come from (the hook or Nix's own errors).
  ! grep -qF -e "${key#*:}" -e s3cr3tpw "$work/$name.err" "$work/console" \
    || fail "$name: a secret reached the log"
  # The hook's own line never carries the upload URL or the credential paths.
  local lines
  lines=$(grep -h '^push-to-ncps:' "$work/$name.err" "$work/console" || true)
  ! grep -qF -e 'secret-key=' -e '/upload?' -e "$work/trust" <<<"$lines" \
    || fail "$name: the push line carries the upload URL or a credential path"
}
pushLines() { grep -c '^push-to-ncps: [A-Za-z]* ' "$work/$1.err" || true; }
# expect <name> <ERE> [console]: exactly one push line, matching the whole ERE, on stderr
# (and on the console unless the third argument is `noconsole`).
expect() {
  local name=$1 re=$2 console=${3-console}
  [[ $(pushLines "$name") == 1 ]] || fail "$name: not exactly one push line"
  grep -qxE "$re" "$work/$name.err" || fail "$name: no line matching $re"
  if [[ $console == console ]]; then
    grep -qxE "$re" "$work/console" || fail "$name: line not on the console"
  fi
}
# silent <name>: the hook exited before uploading, without a word.
silent() {
  run "$1" "$p1"
  [[ ! -s $work/$1.err && ! -e $work/copy-tmpdir && ! -s $work/console ]] \
    || fail "$1: the hook logged or uploaded without usable credentials"
}

run success "$p1 $p2"
expect success "push-to-ncps: ok exit=0 elapsed=[0-9]+s paths=2 nar=3\.0MiB spool=disk $p1 $p2"
[[ $(<"$work/copy-tmpdir") == "$work/spool/push."* && -f $work/copy-tmpdir-existed ]] \
  || fail "success: nix copy did not spool on the disk"
[[ -z "$(find "$work/spool" -mindepth 1 -print -quit)" ]] || fail "success: spool not cleaned"
[[ $(wc -l <"$work/success.err") == 1 ]] || fail "success: extra stderr"

run many "$five"
expect many "push-to-ncps: ok exit=0 elapsed=[0-9]+s paths=5 nar=15\.0MiB spool=disk $p1 \+4 more"

run garbage "$p1" STUB_SIZE=garbage
expect garbage "push-to-ncps: ok exit=0 elapsed=[0-9]+s paths=1 nar=\? spool=disk $p1"

# The spool fallback, a failed size probe, a failed upload and a missing console.
spoolMode=0755
run failure "$p1" STUB_COPY=fail STUB_SIZE=fail CONSOLE="$work/missing/console"
spoolMode=0700
expect failure "push-to-ncps: FAILED exit=1 elapsed=[0-9]+s paths=1 nar=\? spool=tmp $p1, continuing" noconsole
grep -qF 'push-to-ncps: warning: ' "$work/failure.err" || fail "failure: no spool warning"
grep -q '^error: stub upload failure: ' "$work/failure.err" || fail "failure: Nix's error not passed through"
[[ $(wc -l <"$work/failure.err") == 3 ]] || fail "failure: stderr is not warning, Nix error, push line"
[[ $(<"$work/copy-tmpdir") == unset ]] || fail "failure: TMPDIR set without a spool"
[[ ! -e $work/missing && ! -e $work/console-off ]] || fail "failure: a missing console was created or tripped the breaker"

run timeout "$p1" STUB_COPY=hang
expect timeout "push-to-ncps: TIMEOUT after 2s exit=124 elapsed=[2-9]s paths=1 nar=1\.0MiB spool=disk $p1, continuing"

run killed "$p1" STUB_COPY=stubborn
expect killed "push-to-ncps: TIMEOUT after 2s exit=137 elapsed=[3-9]s paths=1 nar=1\.0MiB spool=disk $p1, continuing"

# A console nobody drains: bounded, then off for the rest of the boot.
rm -f "$work/fifo"
mkfifo "$work/fifo"
run wedged "$p1" CONSOLE="$work/fifo"
expect wedged "push-to-ncps: ok exit=0 elapsed=[0-9]+s paths=1 nar=1\.0MiB spool=disk $p1" noconsole
[[ -e $work/console-off ]] || fail "wedged: the console breaker did not trip"
offPreset=1
run breaker "$p1"
offPreset=
expect breaker "push-to-ncps: ok exit=0 elapsed=[0-9]+s paths=1 nar=1\.0MiB spool=disk $p1" noconsole
[[ ! -s $work/console ]] || fail "breaker: wrote to the console after it was turned off"

rm "$work/trust/ci-signing-key"
silent nokey
creds 'not a key' "$netrc"
silent badkey
creds "$key" "machine other.example"
silent otherhost
echo "push-to-ncps log: all cases pass"
