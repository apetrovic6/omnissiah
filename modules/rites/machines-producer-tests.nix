{ ... }:
{
  perSystem =
    { pkgs, ... }:
    {
      packages.machines-producer-tests =
        pkgs.runCommand "machines-producer-tests"
          {
            nativeBuildInputs = with pkgs; [
              bash
              coreutils
              gawk
              gitMinimal
              gnugrep
              gnused
              go
              jq
              yq-go
            ];
          }
          ''
            export HOME="$TMPDIR" GOCACHE="$TMPDIR/go-cache" GOTOOLCHAIN=local CGO_ENABLED=0
            mkdir -p rituals .forgejo/workflows
            cp ${../../.forgejo/workflows/machines.yml} .forgejo/workflows/machines.yml
            cp ${../../rituals/machines-flake-update.sh} rituals/machines-flake-update.sh
            cp ${../../rituals/render-manifests-pr.sh} rituals/render-manifests-pr.sh
            cp ${../../rituals/machines-flake-update_test.go} rituals/machines-flake-update_test.go
            cp ${../../rituals/go.mod} rituals/go.mod
            cd rituals
            go test -count=1 ./...
            touch "$out"
          '';
    };
}
