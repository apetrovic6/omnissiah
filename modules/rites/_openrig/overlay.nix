# A per-instance copy of the OpenRig package with some of its shipped files
# changed (docs/manual.md "OpenRig", rules; OpenRig plan §3.4):
#
# - daemon/dist/adapters/tmux.js, always: the scripts it stages for a seat's
#   tmux pane (~/.openrig/run/tmux-staging/) delete themselves with
#   `/bin/rm`, which NixOS doesn't have, so every seat launch printed
#   "/bin/rm: No such file or directory" in its pane and left its script
#   (the seat's environment, exported) behind. They call the store's rm
#   instead: the first runs under `env -i`, so no PATH would find a bare rm.
# - daemon/assets/guidance/CULTURE-default.md, with `culture` appended. The
#   daemon merges this file into every seat's CLAUDE.md or AGENTS.md as a
#   managed block, the kernel's seats included; nothing else reaches those.
# - the MCP fragments the builtin agents (the kernel's too) project into
#   each seat (daemon/specs/agents/shared/runtime/), rewritten to
#   `mcpServers`, only when that is set.
#
# A real copy, not a symlink farm: node loads modules by their real path,
# and the daemon finds its assets from its own modules' directory, so the
# whole tree must be one store path. The copy keeps the layout
# lib/node_modules/@openrig/cli, which OpenRig needs to re-anchor the
# shipped paths it stored for each seat to the running install
# (builtin-startup-files.js). The wrappers in bin/ are rewritten to it, and
# the build fails if anything still names the base package.
#
# Each changed file must match its pristine sha256 (pins.json) first: a
# release that changes one fails the build here until it is re-read and the
# pin updated (`nix run .#openrig-bump` prints which moved). Afterwards the
# culture file is the pristine bytes, a blank line and `culture`, exactly;
# the fragments parse to exactly the declared servers.
{ lib, pkgs }:
{
  package,
  # A name for the copy (the instance's account, say).
  name,
  # Appended to CULTURE-default.md; "" leaves it as shipped.
  culture ? "",
  # A line of `culture` that must appear exactly once in the result (the
  # rules' heading); null checks only that the shipped text is kept.
  marker ? null,
  # null leaves the MCP fragments as shipped; else { <id> = url; }.
  mcpServers ? null,
  # Replaced only by the VM test, to see a stale pin fail the build.
  pins ? lib.importJSON ./pins.json,
}:
let
  cliRel = "lib/node_modules/@openrig/cli";
  culturePath = "daemon/assets/guidance/CULTURE-default.md";
  tmuxPath = "daemon/dist/adapters/tmux.js";
  # Each self-deleting staging script's first command (two sites).
  binRm = "/bin/rm -f -- ";
  storeRm = "${pkgs.coreutils}/bin/rm -f -- ";
  claudeMcpPath = "daemon/specs/agents/shared/runtime/claude-mcp.fragment.json";
  codexMcpPath = "daemon/specs/agents/shared/runtime/codex-config.fragment.toml";

  cultureFile = pkgs.writeText "openrig-culture-addition.md" culture;
  claudeMcp = pkgs.writeText "claude-mcp.fragment.json" (
    builtins.toJSON {
      mcpServers = lib.mapAttrs (_: url: {
        type = "http";
        inherit url;
      }) mcpServers;
    }
    + "\n"
  );
  codexMcp = pkgs.writeText "codex-config.fragment.toml" (
    lib.concatStringsSep "\n" (
      lib.mapAttrsToList (id: url: ''
        [mcp_servers.${id}]
        url = ${builtins.toJSON url}
      '') mcpServers
    )
  );
  declaredMcp = pkgs.writeText "openrig-mcp-declared.json" (builtins.toJSON mcpServers);

  pinCheck = path: ''
    got=$(sha256sum "$cli/${path}" | cut -d' ' -f1)
    if [ "$got" != ${pins.${path}} ]; then
      echo "openrig overlay: ${path} is not the file pinned in pins.json (sha256 $got)." >&2
      echo "A release changed it: re-read it, then update the pin." >&2
      exit 1
    fi
  '';

  final =
    pkgs.runCommand "openrig-${package.version}-${name}"
      {
        inherit (package) version;
        nativeBuildInputs = [
          pkgs.jq
          pkgs.python3
        ];
        passthru = package.passthru // {
          base = package;
          cliRoot = "${final}/${cliRel}";
          daemonEntry = "${final}/${cliRel}/daemon/dist/index.js";
          betterSqlite3 = "${final}/${cliRel}/node_modules/better-sqlite3";
        };
        inherit (package) meta;
      }
      ''
        base=${package}
        cp -a "$base" "$out"
        chmod -R u+w "$out"
        cli=$out/${cliRel}

        for f in "$out"/bin/*; do
          substituteInPlace "$f" --replace-fail "$base/" "$out/"
        done
        if left=$(grep -rlF "$base" "$out") || [ -n "$(find "$out" -type l -lname "$base*")" ]; then
          echo "openrig overlay: still names $base: $left $(find "$out" -type l -lname "$base*")" >&2
          exit 1
        fi

        ${pinCheck tmuxPath}
        n=$(grep -oF -- ${lib.escapeShellArg binRm} "$cli/${tmuxPath}" | wc -l)
        if [ "$n" != 2 ]; then
          echo "openrig overlay: ${tmuxPath} has '${binRm}' $n times, not 2" >&2
          exit 1
        fi
        substituteInPlace "$cli/${tmuxPath}" --replace-fail ${lib.escapeShellArg binRm} ${lib.escapeShellArg storeRm}
        # Every rm call left is the store's.
        all=$(grep -oF -- ${lib.escapeShellArg binRm} "$cli/${tmuxPath}" | wc -l)
        store=$(grep -oF -- ${lib.escapeShellArg storeRm} "$cli/${tmuxPath}" | wc -l)
        if [ "$all" != 2 ] || [ "$store" != 2 ]; then
          echo "openrig overlay: ${tmuxPath} still calls /bin/rm ($all rm calls, $store the store's)" >&2
          exit 1
        fi

        ${lib.optionalString (culture != "") ''
          ${pinCheck culturePath}
          pristine=$TMPDIR/culture-pristine.md
          cp "$cli/${culturePath}" "$pristine"
          { cat "$pristine"; printf '\n'; cat ${cultureFile}; } > "$cli/${culturePath}"
          # The shipped text is kept byte for byte.
          cmp -n "$(stat -c %s "$pristine")" "$pristine" "$cli/${culturePath}"
          ${lib.optionalString (marker != null) ''
            n=$(grep -cxF -- ${lib.escapeShellArg marker} "$cli/${culturePath}" || true)
            if [ "$n" != 1 ]; then
              echo "openrig overlay: '${marker}' appears $n times in CULTURE-default.md, not once" >&2
              exit 1
            fi
          ''}
        ''}

        ${lib.optionalString (mcpServers != null) ''
          ${pinCheck claudeMcpPath}
          ${pinCheck codexMcpPath}
          cp ${claudeMcp} "$cli/${claudeMcpPath}"
          cp ${codexMcp} "$cli/${codexMcpPath}"
          jq -e --slurpfile want ${declaredMcp} \
            '(.mcpServers | map_values(.url)) == $want[0] and all(.mcpServers[]; .type == "http")' \
            "$cli/${claudeMcpPath}" > /dev/null
          python3 -I -c '
          import json, sys, tomllib
          got = {k: v["url"] for k, v in tomllib.load(open(sys.argv[1], "rb")).get("mcp_servers", {}).items()}
          want = json.load(open(sys.argv[2]))
          if got != want:
              sys.exit(f"openrig overlay: the Codex fragment has {got}, declared {want}")
          ' "$cli/${codexMcpPath}" ${declaredMcp}
        ''}

        # Still runs from its new place.
        "$out/bin/rig" --version
      '';
in
final
