{
  lib,
  buildGoModule,
  fetchFromGitLab,
}:
buildGoModule rec {
  pname = "davical-go";
  version = "1.0.6";

  src = fetchFromGitLab {
    owner = "davical-project";
    repo = "davical-go";
    rev = "v${version}";
    hash = "sha256-SiSCIZb1z7VWRPyN8DKWLxP7V4Y56EYLRsorMXNk7ro=";
  };

  # Update both hashes with `nix-update davical-go` (or `nix build` prints the
  # expected value on a mismatch).
  vendorHash = "sha256-3tx1C6tHRYc58RYzsQCrXh7gi56vXH3LVN2gD2NO3/A=";

  # The server, the maintenance runner and the admin CLI. cmd/davical-test and
  # cmd/fbtest are the upstream regression harness / free-busy probe and need a
  # live DAViCal database, so they are not packaged.
  subPackages = [
    "cmd/davicald"
    "cmd/davical-cron"
    "cmd/davical-admin"
    "cmd/davical-cfg2env"
  ];

  # Fully static binaries (pure-Go postgres driver, tzdata embedded via
  # `import _ "time/tzdata"`), which is what upstream ships in its FROM scratch
  # image too: no libc, no /etc/localtime, no zoneinfo volume.
  # buildGoModule reads CGO_ENABLED from `env`, not from the derivation args.
  env.CGO_ENABLED = 0;

  # Same as upstream's Dockerfile: -trimpath (added by buildGoModule) + -s -w,
  # and the version stamp `-version` prints.
  ldflags = [
    "-s"
    "-w"
    "-X gitlab.com/davical-project/davical-go/internal/version.Version=${version}"
  ];

  # Upstream `make test` / `davical-test run` replays the regression suite
  # against a real PostgreSQL DAViCal schema, so there is nothing unit-testable
  # to run in the sandbox.
  doCheck = false;

  postInstall = ''
    mkdir -p $out/share/licenses/davical-go
    install -m 0644 $src/LICENSE $out/share/licenses/davical-go/LICENSE
    install -m 0644 $src/LICENSE-APACHE $out/share/licenses/davical-go/LICENSE-APACHE
    install -m 0644 -D $src/CONFIGURATION.md $out/share/doc/davical-go/CONFIGURATION.md
  '';

  meta = {
    description = "CalDAV/CardDAV server - Go rewrite of DAViCal, using the existing DAViCal PostgreSQL schema";
    homepage = "https://gitlab.com/davical-project/davical-go";
    changelog = "https://gitlab.com/davical-project/davical-go/-/blob/v${version}/CHANGES.md";
    # dual-licensed upstream: CC0-1.0 OR Apache-2.0
    license = [
      lib.licenses.cc0
      lib.licenses.asl20
    ];
    mainProgram = "davicald";
    platforms = lib.platforms.all;
    maintainers = [ ];
  };
}
