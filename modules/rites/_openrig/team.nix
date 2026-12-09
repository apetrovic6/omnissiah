# One declared team (`teams.<name>`, README "OpenRig", teams), rendered at
# build time, no IFD (render-team.py does the work):
#
#   $out/spec/       the team's folder, copied to ~/.openrig/specs/<name>/
#                    before every daemon start: rig.yaml, and with `from`
#                    the shipped team's culture and guidance files.
#   $out/seats.json  each seat's session name, runtime, agent_ref and, for
#                    Claude Code, its claude_permissions (openrig-reconcile
#                    compares the live team with it).
#
# The agents are named as path:/etc/openrig/package/daemon/specs/agents/…,
# a stable link to the running package (guest.nix), so a package bump
# changes no spec; each must exist in this package. OpenRig's own offline
# check (`rig spec validate`) passes the result.
{ lib, pkgs }:
{
  name,
  team,
  # The package the guest runs (overlay.nix), whose agents the spec names.
  package,
  # The Claude Code allow rules of the instance (rosters, Forgejo, extra).
  allow,
  refRoot ? "/etc/openrig/package",
  pins ? lib.importJSON ./pins.json,
}:
let
  fromRel = "daemon/specs/rigs/launch/${toString team.from}";
  pinKey = "${fromRel}/rig.yaml";
  input = pkgs.writeText "openrig-team-${name}.json" (
    builtins.toJSON {
      inherit name pinKey refRoot;
      inherit (team)
        spec
        runtime
        cwd
        keepAlive
        permissionPolicy
        culture
        ;
      inherit allow;
      cliRoot = package.cliRoot;
      from = if team.from == null then null else "${package.cliRoot}/${fromRel}";
      pin = if team.from == null then null else pins.${pinKey} or null;
      seats = lib.mapAttrs (
        _:
        lib.mapAttrs (
          _: s: {
            inherit (s)
              runtime
              model
              keepAlive
              claudeAllow
              ;
          }
        )
      ) team.seats;
      files = lib.mapAttrs (_: p: "${p}") team.files;
    }
  );
  python = pkgs.python3.withPackages (p: [ p.pyyaml ]);
in
pkgs.runCommand "openrig-team-${name}"
  {
    nativeBuildInputs = [
      python
      package
      pkgs.jq
    ];
  }
  ''
    python3 -I ${./render-team.py} ${input} $out

    # OpenRig's offline check, on a copy whose agents point at this build's
    # package (the link exists only in the guest).
    export HOME=$TMPDIR/home
    mkdir -p "$HOME" "$TMPDIR/check"
    cp -r "$out/spec/." "$TMPDIR/check"
    chmod -R u+w "$TMPDIR/check"
    substituteInPlace "$TMPDIR/check/rig.yaml" --replace-quiet "path:${refRoot}/" "path:${package.cliRoot}/"
    rig spec validate "$TMPDIR/check/rig.yaml" --json > "$TMPDIR/validate.json" || true
    if ! jq -e .valid "$TMPDIR/validate.json" > /dev/null; then
      echo "openrig team ${name}: rig spec validate refused the spec:" >&2
      cat "$TMPDIR/validate.json" "$out/spec/rig.yaml" >&2
      exit 1
    fi
  ''
