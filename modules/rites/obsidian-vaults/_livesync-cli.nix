# livesync-cli: Self-hosted LiveSync's headless client (src/apps/cli in the
# plugin repository), released in lockstep with the plugin as `<version>-cli`.
# Pin the tag that matches the plugin on the devices (docs/manual.md "Obsidian sync").
#
# Built the way upstream's Dockerfile builds it: `npm install` over the root
# workspace's lockfile, then `vite build` in src/apps/cli, giving one bundle
# (dist/index.cjs) that leaves only its runtime dependencies (PouchDB's leveldb
# adapter, chokidar, werift, ...) and Node built-ins external. Those come from
# the same lockfile here, pruned to production, instead of the image's second,
# unlocked `npm install`.
#
# Also `livesync-cli-setup-uri` (_livesync-setup-uri.mjs), which the daemon
# module uses to write the CLI's settings.
{
  lib,
  buildNpmPackage,
  fetchFromGitHub,
  nodejs_22,
  python3,
  makeWrapper,
}:
buildNpmPackage (finalAttrs: {
  pname = "livesync-cli";
  version = "1.0.53";

  src = fetchFromGitHub {
    owner = "vrtmrz";
    repo = "obsidian-livesync";
    tag = "${finalAttrs.version}-cli";
    hash = "sha256-NBGH8NmEKovJgSWRIH7Of7qf/VkJOOcEh9W27VMaMm0=";
  };

  npmDepsHash = "sha256-teAYnLMgljXRY5rzocfvtkjFeh2ctbdzVytTRDT//0g=";
  # >= 22.22 (src/apps/cli/package.json engines); upstream's image is node:22.
  nodejs = nodejs_22;

  # leveldown (PouchDB's leveldb adapter) is a native addon. It ships prebuilt
  # binaries; build it from source with node-gyp instead (node-gyp-build reads
  # this variable during npm's rebuild) and drop the prebuilds.
  nativeBuildInputs = [
    python3
    makeWrapper
  ];
  env.npm_config_build_from_source = "true";

  # The plugin's own build (esbuild, svelte-check) is not needed for the CLI.
  dontNpmBuild = true;
  buildPhase = ''
    runHook preBuild
    (cd src/apps/cli && npm run build)
    runHook postBuild
  '';

  # The tree keeps the workspace layout, because npm puts a workspace's own
  # versions (chokidar 6, for one) in src/apps/cli/node_modules and the shared
  # ones in the root node_modules; the bundle resolves them from its own place.
  installPhase = ''
    runHook preInstall
    npm prune --omit=dev --no-save
    # The workspace links point back into the build tree.
    find node_modules -maxdepth 2 -type l -lname '../src/*' -delete
    test -f node_modules/leveldown/build/Release/leveldown.node
    rm -r node_modules/leveldown/prebuilds
    lib=$out/lib/livesync-cli
    mkdir -p $lib/src/apps/cli
    cp -r node_modules $lib/
    cp -r src/apps/cli/dist $lib/src/apps/cli/
    if [ -d src/apps/cli/node_modules ]; then
      cp -r src/apps/cli/node_modules $lib/src/apps/cli/
    fi
    makeWrapper ${lib.getExe finalAttrs.nodejs} $out/bin/livesync-cli \
      --add-flags $lib/src/apps/cli/dist/index.cjs
    # The daemon's Setup URI (see the script), next to the Commonlib it imports.
    cp ${./_livesync-setup-uri.mjs} $lib/setup-uri.mjs
    makeWrapper ${lib.getExe finalAttrs.nodejs} $out/bin/livesync-cli-setup-uri \
      --add-flags $lib/setup-uri.mjs
    runHook postInstall
  '';

  meta = {
    description = "Self-hosted LiveSync headless client";
    homepage = "https://github.com/vrtmrz/obsidian-livesync/tree/main/src/apps/cli";
    license = lib.licenses.mit;
    mainProgram = "livesync-cli";
    platforms = lib.platforms.linux;
  };
})
