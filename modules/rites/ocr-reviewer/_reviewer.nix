# Automated PR review runner (`ocr-reviewer`, stdlib-only Go). Runs as a
# systemd oneshot on a timer to poll Forgejo PRs, invoke `ocr`, and post
# advisory pull-request reviews.
{
  lib,
  buildGoModule,
  git,
}:
buildGoModule {
  pname = "ocr-reviewer";
  version = "0.1.0";

  src = ./reviewer;
  vendorHash = null;

  # Tests exercise real local git repositories alongside fake Forgejo and fake ocr.
  nativeCheckInputs = [ git ];

  preCheck = ''
    go vet ./...
  '';

  ldflags = [
    "-s"
    "-w"
  ];

  meta = {
    description = "Automated Forgejo PR review runner for open-code-review";
    mainProgram = "ocr-reviewer";
  };
}
