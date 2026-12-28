# manifest-diff (stdlib-only Go): compares the committed renders of two
# commits with git alone and prints or posts the result (default.nix).
{
  lib,
  buildGoModule,
  makeWrapper,
  gitMinimal,
}:
buildGoModule {
  pname = "manifest-diff";
  version = "0.1.0";

  src = ./diff;
  vendorHash = null;
  env.CGO_ENABLED = 0;

  nativeBuildInputs = [ makeWrapper ];
  nativeCheckInputs = [ gitMinimal ];

  preCheck = ''
    go vet ./...
  '';

  postInstall = ''
    wrapProgram "$out/bin/manifest-diff" --prefix PATH : ${lib.makeBinPath [ gitMinimal ]}
  '';

  meta = {
    description = "Summarise how the rendered cluster manifests change between two commits";
    mainProgram = "manifest-diff";
    platforms = lib.platforms.unix;
  };
}
