# Ephemeral Forgejo CI job dispatcher (`forgejo-dispatcher`, stdlib-only Go)
# for disposable microVM CI slots (HOM-30..32, HOM-62).
{
  lib,
  buildGoModule,
  callPackage,
  forgejo-slotctl ? callPackage ../forgejo-slotctl/_package.nix { },
}:
let
  testRoot = "/build/slotctl-test";
  testSlotctl = forgejo-slotctl.overrideAttrs (_: {
    doCheck = false;
    ldflags = [
      "-X main.defaultSystemctlPath=${testRoot}/systemctl"
      "-X main.defaultSystemdRunPath=${testRoot}/systemd-run"
      "-X main.defaultLockRoot=${testRoot}/locks"
    ];
  });
in
buildGoModule {
  pname = "forgejo-dispatcher";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.difference (lib.fileset.unions [
      ./go.mod
      (lib.fileset.fileFilter (file: file.hasExt "go") ./.)
    ]) (lib.fileset.maybeMissing ./harness);
  };

  vendorHash = null;

  env.CGO_ENABLED = 0;

  # The suite takes ~6 min on a CI slot; Go's default 10 min test timeout killed it
  # on a loaded slot (Machines run 337, 2026-12-10).
  checkFlags = [ "-timeout=30m" ];

  preCheck = ''
    export SLOTCTL_TEST_BINARY=${lib.getExe testSlotctl}
    export SLOTCTL_TEST_ROOT=${testRoot}
    go vet ./...
  '';

  ldflags = [
    "-s"
    "-w"
  ];

  meta = {
    description = "Targeted Forgejo ephemeral runner dispatcher for microVM CI slots";
    mainProgram = "forgejo-dispatcher";
    platforms = lib.platforms.linux;
  };
}
