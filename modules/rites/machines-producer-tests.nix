{ ... }:
{
  perSystem =
    { pkgs, config, ... }:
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
            # The packaged form (writeShellApplication: shellcheck, store
            # copies of the shared scripts), which the Go tests do not run.
            flakeBump = config.packages.flake-bump;
          }
          ''
            export HOME="$TMPDIR" GOCACHE="$TMPDIR/go-cache" GOTOOLCHAIN=local CGO_ENABLED=0
            mkdir -p rituals .forgejo/workflows
            cp ${../../.forgejo/workflows/machines.yml} .forgejo/workflows/machines.yml
            cp ${../../rituals/machines-flake-update.sh} rituals/machines-flake-update.sh
            cp ${../../rituals/render-manifests-pr.sh} rituals/render-manifests-pr.sh
            cp ${../../rituals/check-locked-render.sh} rituals/check-locked-render.sh
            cp ${../../rituals/flake-bump.sh} rituals/flake-bump.sh
            cp ${../../rituals/flake-bump_test.go} rituals/flake-bump_test.go
            cp ${../../rituals/machines-flake-update_test.go} rituals/machines-flake-update_test.go
            cp ${../../rituals/go.mod} rituals/go.mod
            cd rituals
            go test -count=1 ./...
            help=$("$flakeBump/bin/flake-bump" --help)
            [[ $help == *--ancestry-exception* ]]
            touch "$out"
          '';
    };
}
