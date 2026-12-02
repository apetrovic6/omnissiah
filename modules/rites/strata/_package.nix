# Strata as Nix packages, replacing the imperative ~/programming/Strata checkout
# that ./setup.sh compiled and pip-installed into.
#
#   engine -- the CUDA binaries (`strata`, `strata-inkling`, `strata-hy4`),
#             built by the cuda-packages flake for this host's GPU and passed
#             in (services.imperium.cuda.packages.strata-engine, ../cuda.nix):
#             compiled in its CI and substituted from ncps, never here.
#   server -- terminal/serve/server.py run straight out of the source in the
#             store, with a Python whose packages come from nixpkgs instead of
#             a venv.
#   src    -- the Strata release both were made from (cuda-packages'
#             lib.strataSrc), so engine, server and data files always match.
#             Bump Strata in cuda-packages, then `nix flake update cuda-packages`.
#
# Model data (GGUFs, prepared packs and MTP heads) stays outside the Nix store.
{
  python3,
  writeShellApplication,
  engine,
  src,
}:
let
  # terminal/requirements.txt + requirements-monitor.txt, from nixpkgs. The
  # exact pins there are upstream's reproducibility for pip; nixpkgs is ours.
  # jsonschema (+ referencing) is an optional import of serve/structured.py,
  # used to validate structured-output schemas; without it that path degrades.
  python = python3.withPackages (
    ps: with ps; [
      numpy
      jinja2
      regex
      pyyaml
      tqdm
      requests
      pillow
      psutil
      truststore
      textual
      jsonschema
      referencing
    ]
  );
in
{
  inherit engine src;

  # The server needs nothing built: it runs from the source tree, which it only
  # reads (ROOT = terminal/, the parent of serve/). It writes next to its
  # --config and in the config's `cwd`/`log`, all of which the service points
  # at a state dir.
  server = writeShellApplication {
    name = "strata-server";
    runtimeInputs = [ python ];
    text = ''
      # The store is read-only; without this every import tries to write a .pyc.
      export PYTHONDONTWRITEBYTECODE=1
      exec python ${src}/terminal/serve/server.py "$@"
    '';
  };
}
