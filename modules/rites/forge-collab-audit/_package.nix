# forge-collab-audit (stdlib-only Go): fails when an account other than the expected ones can write to a
# forge repository it does not own (machines/cerberus/forge-collab-audit.nix).
{ buildGoModule }:
buildGoModule {
  pname = "forge-collab-audit";
  version = "0.1.0";

  src = ./audit;
  vendorHash = null;

  env.CGO_ENABLED = 0;

  preCheck = ''
    go vet ./...
  '';

  ldflags = [
    "-s"
    "-w"
  ];

  meta = {
    description = "Reports unexpected write access on a Forgejo instance";
    mainProgram = "forge-collab-audit";
  };
}
