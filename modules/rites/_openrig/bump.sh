# `nix run .#openrig-bump -- <version>` from the repository: point the OpenRig
# package (modules/rites/_openrig) at another @openrig/cli release. It
# rewrites source.json and package-lock.json, then builds the package, whose
# postPatch re-checks every mode-patch site and whose installCheck runs
# `rig --version` and opens SQLite. A moved site fails that build: read the
# CHANGELOG, re-read the site, update modePatch in package.nix.
version=${1:?usage: openrig-bump <version>}
root=$(git rev-parse --show-toplevel)
dir=$root/modules/rites/_openrig
url=https://registry.npmjs.org/@openrig/cli/-/cli-$version.tgz

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

echo "fetching $url" >&2
curl -fsSL -o "$work/cli.tgz" "$url"
mkdir "$work/pkg"
tar -xzf "$work/cli.tgz" -C "$work/pkg" --strip-components=1 package/package.json
got=$(jq -r .version "$work/pkg/package.json")
[ "$got" = "$version" ] || {
  echo "the tarball says version $got, not $version" >&2
  exit 1
}

# fetchzip's hash: the unpacked tree, single top-level dir stripped.
hash=$(nix-prefetch-url --unpack --type sha256 "file://$work/cli.tgz" 2>/dev/null)
hash=$(nix hash convert --hash-algo sha256 --to sri "$hash")

# npm 11: npm 10 (node 22's) dies building this lock ("Cannot read properties
# of null (reading 'edgesOut')", on vitest's optional peers). npm 10 reads it.
(cd "$work/pkg" && npm install --package-lock-only --ignore-scripts --no-audit --no-fund >&2)
npmDepsHash=$(prefetch-npm-deps "$work/pkg/package-lock.json")

cp "$work/pkg/package-lock.json" "$dir/package-lock.json"
jq -n --arg version "$version" --arg hash "$hash" --arg npmDepsHash "$npmDepsHash" \
  '{version: $version, hash: $hash, npmDepsHash: $npmDepsHash}' >"$dir/source.json"
echo "source.json: $(jq -c . "$dir/source.json")" >&2

# The shipped files the instance overlay changes (overlay.nix) or the
# declared teams start from (team.nix): each pinned to its sha256 in
# pins.json. A file this release changed is re-pinned here and named, so the
# bump PR says so; re-read it (the rules are appended to the culture file;
# the MCP fragments are replaced; tmux.js gets the store's rm at two sites,
# count-checked; a team spec is rewritten) before merging.
pins=$dir/pins.json
moved=()
for path in $(jq -r 'keys[]' "$pins"); do
  tar -xzf "$work/cli.tgz" -C "$work/pkg" --strip-components=1 "package/$path"
  sum=$(sha256sum "$work/pkg/$path" | cut -d' ' -f1)
  if [ "$sum" != "$(jq -r --arg p "$path" '.[$p]' "$pins")" ]; then
    moved+=("$path")
    jq --arg p "$path" --arg s "$sum" '.[$p] = $s' "$pins" >"$pins.tmp"
    mv "$pins.tmp" "$pins"
  fi
done
if [ ${#moved[@]} -gt 0 ]; then
  echo "CHANGED in $version, re-pinned in pins.json; re-read before merging:" >&2
  printf '  %s\n' "${moved[@]}" >&2
fi

# The flake sees only tracked files' contents as they are in the tree; both
# files are tracked, so their new contents are already visible.
cd "$root"
nix build --no-link -L .#packages.x86_64-linux.openrig .#checks.x86_64-linux.openrig-doctor
echo "openrig $version builds, the mode patch applies, doctor's dist checks pass." >&2
echo "The instances' rules overlay builds with checks.x86_64-linux.openrig-guest and .stygies." >&2
echo "Review: git diff -- modules/rites/_openrig" >&2
