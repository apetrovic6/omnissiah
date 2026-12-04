# Root slot controller (`forgejo-slotctl`, stdlib-only Go) for ephemeral
# Forgejo microVM CI slots (HOM-32, HOM-61).
{
  lib,
  buildGoModule,
  systemd,
}:
buildGoModule {
  pname = "forgejo-slotctl";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      (lib.fileset.fileFilter (file: file.hasExt "go") ./.)
    ];
  };

  vendorHash = null;

  env.CGO_ENABLED = 0;

  preCheck = ''
    go vet ./...
  '';

  ldflags = [
    "-s"
    "-w"
    "-X main.defaultSystemctlPath=${lib.getExe' systemd "systemctl"}"
    "-X main.defaultSystemdRunPath=${lib.getExe' systemd "systemd-run"}"
  ];

  meta = {
    description = "Root slot controller for ephemeral Forgejo microVM CI slots";
    mainProgram = "forgejo-slotctl";
    platforms = lib.platforms.linux;
  };
}
