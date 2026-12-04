# alibaba/open-code-review: the `ocr` AI code review CLI (Go, Apache-2.0).
# Upstream ships it through npm (a prebuilt binary); this builds the same
# command from the tagged source instead. Bump: `version`, then both hashes
# (set them to lib.fakeHash and copy what the build reports).
{
  lib,
  buildGoModule,
  fetchFromGitHub,
  git,
}:
buildGoModule (finalAttrs: {
  pname = "open-code-review";
  version = "1.14.9";

  src = fetchFromGitHub {
    owner = "alibaba";
    repo = "open-code-review";
    tag = "v${finalAttrs.version}";
    hash = "sha256-HGtOb2CQbKgl1GKKt1SI42ErIHc95+oWL5HqSf683e8=";
  };

  vendorHash = "sha256-60Z3sPZEW4ELAS5KjtJZ9QaR5oekmnqe1PSLz7hOwkY=";

  subPackages = [ "cmd/opencodereview" ];

  # As upstream's Makefile stamps them; `ocr --version` says "dev" without.
  ldflags = [
    "-s"
    "-w"
    "-X main.Version=v${finalAttrs.version}"
  ];

  # The binary is `opencodereview`; upstream's npm package installs it as `ocr`.
  postInstall = ''
    ln -s opencodereview $out/bin/ocr
  '';

  # Reviews shell out to git (Git >= 2.41, per upstream).
  nativeCheckInputs = [ git ];
  doCheck = false;

  meta = {
    description = "AI code review CLI by Alibaba (OpenAI- and Anthropic-compatible)";
    homepage = "https://github.com/alibaba/open-code-review";
    license = lib.licenses.asl20;
    mainProgram = "ocr";
  };
})
