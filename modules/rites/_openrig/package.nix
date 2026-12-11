# @openrig/cli from its npm tarball (docs/manual.md "OpenRig"). The recipe follows
# nixpkgs PR #589554 (buildNpmPackage over the published tarball, a vendored
# lockfile, no build step), with node 22 (what the guest runs, and the node
# path OpenRig records) and one source patch, below.
#
# Version and hashes live in source.json; `nix run .#openrig-bump -- <ver>`
# rewrites it and package-lock.json, then builds this package, so a bump fails
# loudly if a patched site moved.
{
  lib,
  buildNpmPackage,
  fetchzip,
  nodejs_22,
  tmux,
  gitMinimal,
  openssh,
  rsync,
  lsof,
  coreutils,
  procps,
  versionCheckHook,
}:
let
  source = lib.importJSON ./source.json;
  cliRel = "lib/node_modules/@openrig/cli";

  # The mode patch. OpenRig copies files out of its install dir into
  # rig-writable places (vendored plugins, per-seat runtime projections, the
  # reference docs) and gives each copy its source's mode. From the read-only
  # store that is 0444/0555, so the next rewrite of a copy fails with EACCES,
  # and OpenRig swallows the error. Each reapplied mode gets the owner's write
  # bit back; the reference docs are replaced instead of overwritten.
  #
  # Not patched on purpose: the skill catalog (skill-catalog.js) stages a new
  # dir and renames it, and its digest includes the modes, so normalising them
  # would make every projection read as an operator edit; the builtin policy
  # copies are 0444 by contract and unlinked before a rewrite.
  #
  # `count` is how often `from` appears in `file` before the patch. A release
  # that moves, duplicates or rewrites a site changes a count and fails the
  # build; so does a new copy of a pattern anywhere else in daemon/dist
  # (`treeCounts`).
  modePatch = [
    {
      file = "daemon/dist/domain/plugin-vendor-service.js";
      from = "const srcMode = this.fs.statMode(src) & 0o777;";
      to = "const srcMode = (this.fs.statMode(src) & 0o777) | 0o200;";
    }
    {
      file = "daemon/dist/adapters/claude-code-adapter.js";
      from = "const srcMode = this.fs.statMode(src) & 0o777;";
      to = "const srcMode = (this.fs.statMode(src) & 0o777) | 0o200;";
    }
    {
      file = "daemon/dist/adapters/codex-runtime-adapter.js";
      from = "const srcMode = this.fs.statMode(src) & 0o777;";
      to = "const srcMode = (this.fs.statMode(src) & 0o777) | 0o200;";
    }
    {
      file = "daemon/dist/adapters/omp-tui-runtime-adapter.js";
      from = "this.fs.chmod(target, this.fs.statMode(source) & 0o777);";
      to = "this.fs.chmod(target, (this.fs.statMode(source) & 0o777) | 0o200);";
    }
    {
      file = "daemon/dist/adapters/pi-runtime-adapter.js";
      from = "this.fs.chmod(target, this.fs.statMode(source) & 0o777);";
      to = "this.fs.chmod(target, (this.fs.statMode(source) & 0o777) | 0o200);";
    }
    {
      file = "daemon/dist/startup.js";
      from = "fs.copyFileSync(nodePath.join(bundledDocsDir, file), nodePath.join(referenceDir, file));";
      to = "{ const dest = nodePath.join(referenceDir, file); fs.rmSync(dest, { force: true }); fs.copyFileSync(nodePath.join(bundledDocsDir, file), dest); fs.chmodSync(dest, 0o644); }";
    }
  ];
  # Every match of each pattern across daemon/dist's .js files.
  treeCounts = {
    "this.fs.statMode(src) & 0o777;" = 3;
    "this.fs.chmod(target, this.fs.statMode(source) & 0o777);" = 2;
    "fs.copyFileSync(nodePath.join(bundledDocsDir, file), nodePath.join(referenceDir, file));" = 1;
  };

  q = lib.escapeShellArg;
in
buildNpmPackage (finalAttrs: {
  __structuredAttrs = true;

  pname = "openrig";
  inherit (source) version npmDepsHash;

  nodejs = nodejs_22;

  src = fetchzip {
    url = "https://registry.npmjs.org/@openrig/cli/-/cli-${finalAttrs.version}.tgz";
    inherit (source) hash;
  };

  # The tarball ships no lockfile; ours is generated from its package.json.
  postPatch = ''
    cp ${./package-lock.json} package-lock.json

    count() { grep -cF -- "$2" "$1" || true; }
    treeCount() {
      find daemon/dist -name '*.js' -exec grep -cF -- "$1" {} + \
        | awk -F: '{ n += $NF } END { print n + 0 }'
    }
    expect() {
      if [ "$1" != "$2" ]; then
        echo "openrig mode patch: $3: expected $2, found $1" >&2
        echo "The upstream code moved: re-read the site and update modePatch in package.nix." >&2
        exit 1
      fi
    }

    # Before: each pattern exactly where expected, and nowhere else.
    ${lib.concatStrings (
      lib.mapAttrsToList (pattern: n: ''
        expect "$(treeCount ${q pattern})" ${toString n} ${q "daemon/dist matches of `${pattern}`"}
      '') treeCounts
    )}
    ${lib.concatMapStrings (p: ''
      expect "$(count ${q p.file} ${q p.from})" 1 ${q "${p.file}: matches of `${p.from}` before"}
      substituteInPlace ${q p.file} --replace-fail ${q p.from} ${q p.to}
    '') modePatch}
    # After: every site rewritten once, no original left, still valid JS.
    ${lib.concatMapStrings (p: ''
      expect "$(count ${q p.file} ${q p.from})" 0 ${q "${p.file}: matches of `${p.from}` after"}
      expect "$(count ${q p.file} ${q p.to})" 1 ${q "${p.file}: matches of `${p.to}` after"}
      ${lib.getExe nodejs_22} --check ${q p.file}
    '') modePatch}
    ${lib.concatStrings (
      lib.mapAttrsToList (pattern: _: ''
        expect "$(treeCount ${q pattern})" 0 ${q "daemon/dist matches of `${pattern}` after"}
      '') treeCounts
    )}
  '';

  # Runtime only: the lock also lists the dev dependencies (npm ci wants the
  # lock to match package.json), which are fetched but never installed.
  npmInstallFlags = [ "--omit=dev" ];
  dontNpmBuild = true;
  dontNpmPrune = true;

  # Appended, so the guest's own tools come first.
  makeWrapperArgs = [
    "--suffix"
    "PATH"
    ":"
    (lib.makeBinPath [
      nodejs_22
      tmux
      gitMinimal
      openssh
      rsync
      lsof
      coreutils
      procps
    ])
  ];

  doInstallCheck = true;
  nativeInstallCheckInputs = [ versionCheckHook ];
  # versionCheckHook runs `rig --version`. Then the native SQLite binding,
  # with the packaged node: a prebuild that can't load or open a database
  # fails the build here, not at the daemon's first start. check-abi.mjs is
  # upstream's own postinstall check (npm never runs the root package's
  # postinstall here); the explicit open below doesn't depend on it.
  installCheckPhase = ''
    runHook preInstallCheck

    cli=$out/${cliRel}
    ${lib.getExe nodejs_22} $cli/scripts/check-abi.mjs
    ${lib.getExe nodejs_22} --input-type=module -e "
      import { createRequire } from 'node:module';
      const require = createRequire('$cli/package.json');
      const Database = require('better-sqlite3');
      const db = new Database(':memory:');
      db.exec('create table t (x integer); insert into t values (41);');
      const row = db.prepare('select x + 1 as x, sqlite_version() as v from t').get();
      if (row.x !== 42) throw new Error('unexpected row ' + JSON.stringify(row));
      db.close();
      console.log('better-sqlite3 ' + require('better-sqlite3/package.json').version + ': :memory: opened, SQLite ' + row.v);
    "

    runHook postInstallCheck
  '';

  passthru = {
    nodejs = nodejs_22;
    # Absolute paths into this package, for the guest's units.
    cliRoot = "${finalAttrs.finalPackage}/${cliRel}";
    daemonEntry = "${finalAttrs.finalPackage}/${cliRel}/daemon/dist/index.js";
    betterSqlite3 = "${finalAttrs.finalPackage}/${cliRel}/node_modules/better-sqlite3";
  };

  meta = {
    description = "Coordination layer for coding agents: shared context, messaging, and long-running seats";
    homepage = "https://openrig.dev";
    downloadPage = "https://www.npmjs.com/package/@openrig/cli";
    changelog = "https://github.com/mvschwarz/openrig/releases";
    license = lib.licenses.asl20;
    mainProgram = "rig";
    # better-sqlite3 13.2 ships glibc/musl prebuilds for x64 and arm64, but only
    # x86_64-linux is built and checked.
    platforms = [ "x86_64-linux" ];
  };
})
