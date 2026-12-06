# renovate-mirror (stdlib-only Go): Renovate works in renovate-bot's own fork;
# this mirrors its pull requests upstream as cross-repository pull requests
# and keeps the fork's default branch fast-forwarded (machines/ryza/renovate.nix).
{ buildGoModule }:
buildGoModule {
  pname = "renovate-mirror";
  version = "0.1.0";

  src = ./mirror;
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
    description = "Mirrors Renovate's fork pull requests upstream on Forgejo";
    mainProgram = "renovate-mirror";
  };
}
