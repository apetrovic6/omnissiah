{
  lib,
  buildGoModule,
  makeWrapper,
  gitMinimal,
}:
buildGoModule {
  pname = "flake-ancestry";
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

  nativeBuildInputs = [ makeWrapper ];
  nativeCheckInputs = [ gitMinimal ];

  postInstall = ''
    wrapProgram "$out/bin/flake-ancestry" --prefix PATH : ${lib.makeBinPath [ gitMinimal ]}
  '';

  meta = {
    description = "Require forward Git ancestry for changed flake inputs";
    mainProgram = "flake-ancestry";
    platforms = lib.platforms.unix;
  };
}
