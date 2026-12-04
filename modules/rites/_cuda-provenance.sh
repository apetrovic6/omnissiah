# cuda-provenance MACHINE...  (nix run .#cuda-provenance -- phalanx enginseer)
#
# For each machine: every derivation in its closure that takes a CUDA
# redistributable (nixpkgs' cudaX.Y-<name>) as a direct input must be one that
# cuda-packages builds, and its `out` must be in ncps WITH ITS WHOLE CLOSURE:
# the redistributables (cuBLAS, NVRTC, cudart, ...) are about 90 % of the bytes
# and only ncps has them. Otherwise the machine build compiles CUDA from
# source (hours, past a CI slot's job limit) or depends on NVIDIA still
# serving old archives. A machine that sets services.imperium.cuda.arch must
# have at least one such consumer: finding none means the detection below no
# longer matches nixpkgs' naming, not that the machine is clean.
# Evaluation only: the closure is instantiated, not built.
#
# Exit 0 all good, 1 a finding, 2 ncps could not be asked (never reported as
# "missing"). Run from omnissiah's checkout; nix comes from PATH.
# CUDA_PROVENANCE_FLAKE and CUDA_PROVENANCE_CACHE override the flake (.) and
# the cache.
flake=${CUDA_PROVENANCE_FLAKE:-.}
cache=${CUDA_PROVENANCE_CACHE:-https://ncps.noosphere.uk}
system=x86_64-linux
export LC_ALL=C

if [ $# -eq 0 ]; then
  echo "usage: cuda-provenance MACHINE..." >&2
  exit 2
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

nix eval --json "$flake#legacyPackages.$system.cudaAllowed" >"$tmp/allowed.json"

# writeShellApplication runs this with errexit: no `cmd; case $?` and no
# function that ends in a failing `&&`.
status=0
missing_member=
finding() {
  echo "::error::$*"
  if [ "$status" = 0 ]; then
    status=1
  fi
}

# Is PATH's whole closure in ncps? 0 yes, 1 missing (a 404 somewhere in the
# closure: Nix's "path '...' is not valid"), 2 ncps failed ("unable to
# download": DNS, 5xx, timeout). The same rule as cuda-packages'
# ci/ncps-closure.sh.
in_ncps() {
  local err
  if err=$(nix path-info --recursive --store "$cache" \
    --option narinfo-cache-negative-ttl 0 \
    --option narinfo-cache-positive-ttl 0 \
    "$1" 2>&1 >/dev/null); then
    return 0
  elif [[ $err == *"is not valid"* && $err != *"unable to download"* ]]; then
    missing_member=
    if [[ $err =~ path\ \'(/nix/store/[^\']+)\'\ is\ not\ valid ]]; then
      missing_member=${BASH_REMATCH[1]}
    fi
    return 1
  else
    printf '%s\n' "$err" >&2
    return 2
  fi
}

redist='^/nix/store/[0-9a-z]{32}-cuda[0-9]+\.[0-9]+-[^/]*\.drv$'
for machine in "$@"; do
  # Machines' build matrix also holds checks that are not machines
  # (forgejo-ephemeral-*, hermes-delegation-tiers, ...). cudaArch only has
  # nixosConfigurations, so a plain attribute path fails evaluation for them;
  # they have no arch, and their closure is still scanned below.
  arch=$(nix eval --json "$flake#legacyPackages.$system.cudaArch" \
    --apply "a: a.\"$machine\" or null" | jq -r '. // empty')
  drv=$(nix path-info --derivation "$flake#checks.$system.$machine")
  nix-store --query --requisites "$drv" | sort >"$tmp/closure"
  grep -E "$redist" "$tmp/closure" >"$tmp/redist" || true

  # The derivations taking a redistributable as a direct input. The store's
  # referrers span every closure instantiated on this machine: keep ours.
  : >"$tmp/referrers"
  while read -r r; do
    nix-store --query --referrers "$r" >>"$tmp/referrers"
  done <"$tmp/redist"
  sort -u "$tmp/referrers" | comm -12 - "$tmp/closure" | { grep -vE "$redist" || true; } >"$tmp/consumers"

  if [ ! -s "$tmp/consumers" ]; then
    if [ -n "$arch" ]; then
      finding "$machine: sets services.imperium.cuda.arch = \"$arch\", but no CUDA consumer was found in its closure ($(wc -l <"$tmp/redist") redistributables matched). Has nixpkgs renamed its CUDA redistributables (cudaX.Y-<name>)? Update the pattern in modules/rites/_cuda-provenance.sh."
    else
      echo "$machine: no CUDA in the closure"
    fi
    continue
  fi

  while read -r consumer; do
    out=$(jq -r --arg d "$consumer" '.[] | select(.drv == $d) | .out' "$tmp/allowed.json")
    if [ -z "$out" ]; then
      finding "$machine: $consumer uses CUDA but cuda-packages does not build it. Take it from services.imperium.cuda.packages (modules/rites/cuda.nix), or add it to cuda-packages first."
      continue
    fi
    rc=0
    in_ncps "$out" || rc=$?
    case $rc in
      0) echo "$machine: ${out#/nix/store/} (cuda-packages) is in ncps with its closure" ;;
      1)
        if [ "$missing_member" = "$out" ]; then
          finding "$machine: $out (cuda-packages) is not in ncps. Run cuda-packages' CI first (workflow_dispatch on master)."
        else
          finding "$machine: $out (cuda-packages) is in ncps, but its closure lacks ${missing_member:-a path} (evicted?). Run cuda-packages' CI (workflow_dispatch on master): it rebuilds only what is missing."
        fi
        ;;
      *)
        echo "::error::could not ask ncps ($cache) about $out; see the error above. This says nothing about the cache's contents."
        status=2
        ;;
    esac
  done <"$tmp/consumers"
done
exit "$status"
