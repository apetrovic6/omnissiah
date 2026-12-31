# The OpenRig guest (_openrig/guest.nix, without the microVM, network and
# credentials) on the store package, with no kernel rig (OPENRIG_NO_KERNEL=1)
# and the lingering rig user's daemon:
#
#   - Two daemon starts: the second re-vendors over the first's copies from
#     the read-only store. No file under ~/.openrig may lack the owner's
#     write bit (except the builtin policy references, 0444 by contract), and
#     the journal has no vendor/skill setup warning and no "conflicting" skill
#     projection: the mode patch works, and leaves the skill catalog alone.
#     Also exempt: the Codex activity relay that OpenRig stages under
#     runtime/assets (stageCodexActivityRelay). It keeps the store's mode on
#     purpose and replaces a copy by rename, so the mode never blocks a
#     rewrite; the test changes a read-only copy and sees it replaced.
#   - `rig doctor` finds the daemon and UI dist; `rig` and the recorded
#     rigCommand are the store package's.
#   - The version gate: a home without a record (the npm install's) is backed
#     up once; an older package is refused and touches nothing; with
#     allowDowngradeFrom it starts after a backup; back on the current package
#     it is backed up again, and old backups are pruned to the newest per
#     from-version, five from-versions.
#   - rig-secrets: /run/rig and the Forgejo token file are rig's alone
#     (0700/0600); no credential, an empty one and a valid one each end in a
#     working unit, a malformed one fails it and leaves the file empty.
#   - `rig config`: the declared keys read back with source `file`, a value
#     changed in the guest is put back at the next start, a key set by hand
#     is left alone, junk lines in the state file are skipped, and a key
#     dropped from the declaration (the `changed` specialisation) is reset
#     to its default. A set config.json makes fail (`badpair`) doesn't keep
#     the daemon down: it is logged, config-failed is written and
#     openrig-reconcile fails, until a start applies it.
#   - People: a declared person is added by the run the daemon's start
#     pulls in, again is a no-op, a changed one gets `human set` (display
#     name, delivery class) and keeps its availability, a new default is
#     chosen, and a person added by hand is left alone.
#   - Git excludes: the declared lines are merged once each, and a line that
#     was in ~/.config/git/ignore before stays.
#   - tmux: a server started as rig has OpenRig's mouse and history-limit,
#     and neither a login shell nor the daemon has TMUX_TMPDIR, so both use
#     /tmp/tmux-1000.
#   - The rules (phase 4): the guest runs the overlay copy, whose culture
#     file is the pristine text plus the rules once (a stale pin fails the
#     overlay's build); just, typos, jq, fj and the rig-pr-* helpers are on
#     rig's PATH; rig-fj-login skips without a token, writes the login and
#     the SSH-port alias offline, keeps other logins, replaces a rotated token
#     and never prints one; from a checkout whose origin is
#     ssh://forgejo@forge.test:2222/o/r.git, `fj pr view 1 comments`, `fj pr
#     comment` and rig-pr-edit reach a stub Forgejo (https, test CA) with the
#     token, and fail without the alias; Claude Code's managed settings are a
#     root-owned file that `claude doctor` reads (one rule made wrong on
#     purpose is flagged, nothing else); `claude -p --permission-mode
#     acceptEdits` (the seats' mode) against a stub Messages API: `gh` denied,
#     git add/commit/fetch origin and rig-pr-open/update run (one AGit push,
#     its options checked at a bare origin), a bad topic or extra refspec is
#     refused by the helper, any raw push, `--force`, `git fetch
#     --upload-pack` (also abbreviated), `--output=` and curl are refused, a
#     roster write is allowed; the git excludes hide OpenRig's files in a
#     checkout; a `stub`-runtime seat gets the rules inside its managed
#     culture block, again after a relaunch; the `mcp` specialisation's copy
#     carries only the declared MCP servers and denies exa.
#   - Teams (phase 5): `starter` renders from the shipped spec with every
#     member on Claude Code, keep_alive, builtin:standard, the allowances as
#     claude_permissions and agents that exist under /etc/openrig/package;
#     `mixed` keeps a Codex reviewer (no rules there, its model kept) and a
#     seat's own rule. The folders are Nix's copies, put back at a start; a
#     folder without the marker is left alone (and reconcile says so). The
#     terminal team `term` (autoUp) came up at boot; a `tmux kill-session`
#     of its seat is relaunched (keep_alive); a stopped rig stays down, a
#     deleted one comes back. Its pane never says /bin/rm and leaves no
#     staging script; stale scripts are cleaned at a start, fresh ones and
#     other names kept. Drift: a `starter` made from a spec with other agent
#     refs (the live migration case) is reported and left alone, with the
#     warning about its install path; one with a seat missing is reported
#     by `rig doctor --spec`; the Nix spec's own matches, and a seat whose
#     rules were changed gets the declared ones back (and only once).
#
# The older package is the same build with a lower version attribute: the
# gate reads the version from Nix, so nothing needs rebuilding.
{
  self,
  pkgs,
  lib,
}:
let
  package = self.packages.${pkgs.stdenv.hostPlatform.system}.openrig;
  current = package.version;
  older = "0.7.29";
  olderPackage = package // {
    version = older;
  };
  home = "/home/rig/.openrig";
  relay = "runtime/assets/plugins/openrig-core/hooks/scripts";
  backups = "${home}/backups/nix";
  node = lib.getExe package.nodejs;
  # Opens a backup (a copy of it, so no -wal/-shm lands next to it) and
  # requires the daemon's schema in it.
  checkBackup = pkgs.writeShellScript "openrig-check-backup" ''
    set -eu
    tmp=$(mktemp -d)
    cp "$1" "$tmp/db.sqlite"
    ${node} -e '
      const Database = require(process.argv[1]);
      const db = new Database(process.argv[2], { fileMustExist: true });
      const n = db.prepare("select count(*) as n from sqlite_master where type = ?").get("table").n;
      db.close();
      if (n < 10) throw new Error("only " + n + " tables");
      console.log(n + " tables");
    ' ${package.betterSqlite3} "$tmp/db.sqlite"
    rm -rf "$tmp"
  '';

  # Phase 4 (docs/manual.md "OpenRig", rules).
  overlay = import ./_openrig/overlay.nix { inherit lib pkgs; };
  # The forge the guest's `fj` logs in to: the stub below, over https on
  # 443 as forge.test (fj trusts the system's CAs, here with the test's),
  # with SSH remotes on port 2222 as on cerberus.
  forgeHost = "forge.test";
  forgeSshPort = 2222;
  account = "rig-test";
  # A CA and forge.test's certificate, for the stub. Test-only.
  forgeTls = pkgs.runCommand "forge-test-tls" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    cd $out
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 36500 \
      -subj /CN=openrig-test-ca -keyout ca.key -out ca.pem \
      -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -subj /CN=${forgeHost} -keyout key.pem -out req.csr
    printf '%s\n' "subjectAltName=DNS:${forgeHost}" "basicConstraints=critical,CA:FALSE" \
      "keyUsage=critical,digitalSignature" "extendedKeyUsage=serverAuth" > ext
    openssl x509 -req -in req.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 36500 \
      -extfile ext -out cert.pem
  '';
  # A pin that no longer matches the shipped culture file fails the build.
  stalePin = pkgs.testers.testBuildFailure (overlay {
    inherit package;
    name = "stale-pin";
    culture = "## Probe\n";
    pins = lib.importJSON ./_openrig/pins.json // {
      "daemon/assets/guidance/CULTURE-default.md" = lib.fixedWidthString 64 "0" "";
    };
  });
  stalePinCheck = pkgs.runCommand "openrig-overlay-stale-pin" { } ''
    grep -F "is not the file pinned in pins.json" ${stalePin}/testBuildFailure.log
    touch $out
  '';
  # Phase 5: a shipped team spec that no longer matches its pin fails the
  # team's build too.
  staleTeam = pkgs.testers.testBuildFailure (
    import ./_openrig/team.nix { inherit lib pkgs; } {
      name = "stale";
      inherit package;
      team = {
        from = "starter";
        spec = { };
        runtime = "claude-code";
        seats = { };
        cwd = null;
        files = { };
        culture = "";
        permissionPolicy = null;
        allowYolo = false;
        keepAlive = true;
      };
      pins = lib.importJSON ./_openrig/pins.json // {
        "daemon/specs/rigs/launch/starter/rig.yaml" = lib.fixedWidthString 64 "0" "";
      };
    }
  );
  # What OpenRig itself would pass a Claude seat at launch (its own
  # launch-permission decision and argv code, from the package, over the
  # daemon's database): per seat, whether it gets the team default, and the
  # --settings it launches with.
  launchSettings = pkgs.writeText "openrig-launch-settings.mjs" ''
    import { createRequire } from "node:module";
    const [cli, dbPath, rigName] = process.argv.slice(2);
    const require = createRequire(cli + "/package.json");
    const Database = require("better-sqlite3");
    const { NativePermissionStore } = await import(cli + "/daemon/dist/domain/native-permission-store.js");
    const { operationalLaunchArgs } = await import(cli + "/daemon/dist/adapters/kernel-authority.js");
    const db = new Database(dbPath, { readonly: true, fileMustExist: true });
    const rows = db.prepare(
      "SELECT n.id, n.logical_id, n.runtime FROM nodes n JOIN rigs r ON r.id = n.rig_id WHERE r.name = ?",
    ).all(rigName);
    const store = new NativePermissionStore(db);
    const out = {};
    for (const row of rows) {
      const choice = store.launchOverride(row.id, row.runtime);
      const args = operationalLaunchArgs(row.runtime, choice);
      const at = args.indexOf("--settings");
      out[row.logical_id] = { team: choice.teamPermissionDefault, settings: at < 0 ? null : JSON.parse(args[at + 1]) };
    }
    console.log(JSON.stringify(out));
  '';
  staleTeamCheck = pkgs.runCommand "openrig-team-stale-pin" { } ''
    grep -F "daemon/specs/rigs/launch/starter/rig.yaml is not the file pinned in pins.json" \
      ${staleTeam}/testBuildFailure.log
    touch $out
  '';
  # The parts of Forgejo's API fj uses here, for one token (401 for any
  # other): GET /user (`fj whoami`), the comments of pull request 1 of o/r
  # (`fj pr view 1 comments`), a new comment on it (`fj pr comment`), and
  # its title/body (`fj pr edit`, via rig-pr-edit). Anything else is a 404.
  # Each request goes to the log (method, path, token ok, body), so a call
  # that went elsewhere, or without the token, fails the test.
  forgeStub = pkgs.writeText "forge-stub.py" ''
    import http.server, json, ssl, sys

    token, log = sys.argv[1], sys.argv[2]
    user = {"id": 7, "login": "${account}", "username": "${account}", "email": "", "full_name": ""}
    comment = {"id": 1, "body": "stub comment on o/r#1", "user": {"id": 1, "login": "owner"},
               "assets": [], "created_at": "2026-12-09T00:00:00Z", "updated_at": "2026-12-09T00:00:00Z",
               "html_url": "https://${forgeHost}/o/r/pulls/1#issuecomment-1"}
    issue = {"id": 1, "number": 1, "title": "Probe PR", "body": "", "state": "open",
             "user": {"id": 7, "login": "${account}"}, "html_url": "https://${forgeHost}/o/r/pulls/1"}

    class H(http.server.BaseHTTPRequestHandler):
        def handle_one(self, method):
            n = int(self.headers.get("content-length") or 0)
            body = self.rfile.read(n).decode() if n else ""
            ok = self.headers.get("Authorization") == "token " + token
            path = self.path.split("?")[0]
            with open(log, "a") as f:
                f.write(json.dumps({"method": method, "path": path, "ok": ok, "body": body}) + "\n")
            routes = {
                ("GET", "/api/v1/user"): (200, user),
                ("GET", "/api/v1/repos/o/r/issues/1/comments"): (200, [comment]),
                ("POST", "/api/v1/repos/o/r/issues/1/comments"): (201, comment),
                ("PATCH", "/api/v1/repos/o/r/issues/1"): (201, issue),
            }
            status, out = routes.get((method, path), (404, {"message": "not found"}))
            if not ok:
                status, out = 401, {"message": "token is required"}
            data = json.dumps(out).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            self.handle_one("GET")

        def do_POST(self):
            self.handle_one("POST")

        def do_PATCH(self):
            self.handle_one("PATCH")

    srv = http.server.HTTPServer(("127.0.0.1", 443), H)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain("${forgeTls}/cert.pem", "${forgeTls}/key.pem")
    srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    srv.serve_forever()
  '';
  # Just enough of the Anthropic Messages API for `claude -p "RUN: <cmd>"`:
  # the first turn asks for one Bash call, the next ends. Each tool result
  # Claude Code sends back (the command's output, or why it was refused) is
  # appended to the log, one JSON line each.
  apiPort = 18555;
  fakeAnthropic = pkgs.writeText "fake-anthropic.py" ''
    import http.server, json, sys

    port, log = int(sys.argv[1]), sys.argv[2]

    def text_of(c):
        if isinstance(c, str):
            return c
        return " ".join(b.get("text", "") for b in c if isinstance(b, dict))

    class H(http.server.BaseHTTPRequestHandler):
        def reply(self, ctype, data):
            self.send_response(200)
            self.send_header("content-type", ctype)
            self.end_headers()
            self.wfile.write(data)

        def do_HEAD(self):
            self.send_response(200)
            self.end_headers()

        def do_GET(self):
            self.reply("application/json", b"{}")

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
            if not self.path.startswith("/v1/messages") or "count_tokens" in self.path:
                return self.reply("application/json", b'{"input_tokens": 1}')
            msgs = body.get("messages", [])
            results = [b for m in msgs if isinstance(m.get("content"), list) for b in m["content"]
                       if isinstance(b, dict) and b.get("type") == "tool_result"]
            prompt = " ".join(text_of(m.get("content")) for m in msgs if m.get("role") == "user")
            if results:
                with open(log, "a") as f:
                    for r in results:
                        f.write(json.dumps({"is_error": r.get("is_error", False),
                                            "content": text_of(r.get("content"))}) + "\n")
                block, delta, stop = {"type": "text", "text": ""}, {"type": "text_delta", "text": "done"}, "end_turn"
            elif "RUN:" in prompt:
                cmd = prompt.split("RUN:", 1)[1].strip().splitlines()[0]
                block = {"type": "tool_use", "id": "toolu_01", "name": "Bash", "input": {}}
                delta = {"type": "input_json_delta", "partial_json": json.dumps({"command": cmd, "description": "probe"})}
                stop = "tool_use"
            elif "WRITE:" in prompt:
                path = prompt.split("WRITE:", 1)[1].strip().splitlines()[0]
                block = {"type": "tool_use", "id": "toolu_01", "name": "Write", "input": {}}
                delta = {"type": "input_json_delta", "partial_json": json.dumps({"file_path": path, "content": "{}\n"})}
                stop = "tool_use"
            else:
                block, delta, stop = {"type": "text", "text": ""}, {"type": "text_delta", "text": "ok"}, "end_turn"
            usage = {"input_tokens": 1, "output_tokens": 1}
            start = {"id": "msg_01", "type": "message", "role": "assistant", "model": body.get("model", "x"),
                     "content": [], "stop_reason": None, "stop_sequence": None, "usage": usage}
            if not body.get("stream"):
                content = dict(block)
                if block["type"] == "tool_use":
                    content["input"] = json.loads(delta["partial_json"])
                else:
                    content["text"] = delta["text"]
                return self.reply("application/json", json.dumps(dict(start, content=[content], stop_reason=stop)).encode())
            events = [
                {"type": "message_start", "message": start},
                {"type": "content_block_start", "index": 0, "content_block": block},
                {"type": "content_block_delta", "index": 0, "delta": delta},
                {"type": "content_block_stop", "index": 0},
                {"type": "message_delta", "delta": {"stop_reason": stop, "stop_sequence": None}, "usage": {"output_tokens": 1}},
                {"type": "message_stop"},
            ]
            self.reply("text/event-stream", "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events).encode())

        def log_message(self, *a):
            pass

    http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
  '';
in
assert lib.assertMsg (
  builtins.compareVersions older current < 0
) "openrig-guest: the fake older version must be lower than ${current}";
pkgs.testers.runNixOSTest {
  name = "openrig-guest";
  nodes.machine = {
    imports = [
      (import ./_openrig/guest.nix {
        inherit self;
        claudeEnv = "/run/rig/claude.env";
      })
    ];
    virtualisation.memorySize = 3072;
    virtualisation.diskSize = 4096;
    # Python's HTML documentation comes with its package and doesn't build here.
    documentation.doc.enable = false;
    environment.systemPackages = [
      pkgs.curl
      pkgs.jq
      # The forge and Anthropic API stubs.
      pkgs.python3
      # Reads the teams' YAML.
      pkgs.yq-go
    ];
    # The stub forge answers as forge.test, with the test CA's certificate.
    networking.hosts."127.0.0.1" = [ forgeHost ];
    security.pki.certificateFiles = [ "${forgeTls}/ca.pem" ];
    services.imperium.openrigGuest = {
      inherit package;
      identity = {
        inherit account forgeHost forgeSshPort;
      };
      # A rule `claude doctor` flags on purpose, so its report shows that it
      # read the managed settings, and that it flags nothing else.
      allowances.extra = [
        "Bash(just --list)"
        "Bash(typos)"
        "Bash(typos -w)"
        "Write(//tmp/openrig-canary/**)"
      ];
      settings."snapshots.periodic.retention_keep" = 20;
      # As rig-personal: the serialised order must read back "claude,codex".
      providers = [
        "claude"
        "codex"
      ];
      humans.manjo = {
        displayName = "manjo";
        default = true;
      };
      # Phase 5. Neither Claude team is started (no model here); `term` is.
      teams = {
        starter = {
          from = "starter";
          cwd = "/home/rig/starter-work";
          # One seat with rules of its own; the reviewer keeps OpenRig's
          # team default.
          seats.dev.build.claudeAllow = [ "Bash(make check)" ];
        };
        mixed = {
          from = "starter";
          cwd = "/home/rig/starter-work";
          keepAlive = false;
          seats.dev = {
            review.runtime = "codex";
            build = {
              keepAlive = true;
              claudeAllow = [ "Bash(make check)" ];
            };
          };
          culture = "## Mixed team\n- probe line\n";
        };
        term = {
          autoUp = true;
          spec = {
            version = "0.2";
            pods = [
              {
                id = "main";
                label = "Shell";
                members = [
                  {
                    id = "shell";
                    agent_ref = "builtin:terminal";
                    profile = "none";
                    runtime = "terminal";
                    cwd = "/home/rig";
                  }
                ];
                edges = [ ];
              }
            ];
            edges = [ ];
          };
        };
      };
    };
    # No kernel rig: it would launch Claude seats.
    systemd.user.services.openrig-daemon.environment.OPENRIG_NO_KERNEL = "1";

    specialisation = {
      # retention_keep no longer declared; manjo changed; a second person,
      # now the default.
      changed.configuration.services.imperium.openrigGuest = {
        settings = lib.mkForce { };
        humans = lib.mkForce {
          manjo = {
            displayName = "Manjo P";
            deliveryClass = "A";
          };
          ops = {
            displayName = "Ops";
            default = true;
          };
        };
      };
      # A declared key the guest's config.json makes `rig config set` refuse
      # (the test writes criticalPercent 40; 50 >= 40 breaks the pair rule).
      badpair.configuration.services.imperium.openrigGuest.settings = {
        "health.context_pressure.warning_percent" = 50;
      };
      older.configuration.services.imperium.openrigGuest.package = lib.mkForce olderPackage;
      allowed.configuration.services.imperium.openrigGuest = {
        package = lib.mkForce olderPackage;
        allowDowngradeFrom = current;
      };
      # The MCP overlay: only its files are checked (never switched to).
      mcp.configuration.services.imperium.openrigGuest.mcpServers = {
        context7 = "https://mcp.context7.com/mcp";
        local = "http://127.0.0.1:9/mcp";
      };
    };
  };

  testScript =
    { nodes, ... }:
    let
      toplevel = nodes.machine.system.build.toplevel;
      guest = nodes.machine.services.imperium.openrigGuest;
      # What the guest runs: the package with the rules (overlay.nix).
      final = guest.finalPackage;
      mcp = nodes.machine.specialisation.mcp.configuration;
      # The bare origin's pre-receive hook: each push's refs and push
      # options (what Forgejo's AGit reads), then "--".
      agitHook = pkgs.writeShellScript "agit-pre-receive" ''
        {
          while read -r _old _new ref; do
            echo "ref=$ref"
          done
          i=0
          while [ "$i" -lt "''${GIT_PUSH_OPTION_COUNT:-0}" ]; do
            eval "echo \"opt=\''${GIT_PUSH_OPTION_$i}\""
            i=$((i + 1))
          done
          echo --
        } >> /tmp/agit.log
      '';
      # One seat on OpenRig's `stub` runtime (its deterministic test harness:
      # the normal launch, projection and startup-file path, no model), so
      # the culture block lands in the seat's AGENTS.md as it would in a
      # Claude seat's CLAUDE.md. JSON is YAML.
      probeSpec = pkgs.writeText "probe-rig.yaml" (
        builtins.toJSON {
          version = "0.2";
          name = "probe";
          pods = [
            {
              id = "dev";
              label = "Probe";
              members = [
                {
                  id = "seat";
                  agent_ref = "path:${final.cliRoot}/daemon/specs/agents/development/implementer";
                  runtime = "stub";
                  profile = "default";
                  cwd = "/home/rig/probe-seat";
                }
              ];
              edges = [ ];
            }
          ];
          edges = [ ];
        }
      );
    in
    ''
      import shlex

      H = "${home}"
      B = "${backups}"

      def rig(cmd):
          return machine.succeed(
              "runuser -l rig -c "
              + shlex.quote("export XDG_RUNTIME_DIR=/run/user/1000; " + cmd)
          )

      def rig_fail(cmd):
          machine.fail(
              "runuser -l rig -c "
              + shlex.quote("export XDG_RUNTIME_DIR=/run/user/1000; " + cmd)
          )

      def ready():
          machine.wait_until_succeeds("curl -sf http://127.0.0.1:7433/healthz", timeout=180)

      def journal():
          return machine.succeed("journalctl _SYSTEMD_USER_UNIT=openrig-daemon.service --no-pager -o cat")

      def record():
          return machine.succeed(f"cat {H}/nix-version").strip()

      # Also exempt: the context collector a Claude seat's launch stages
      # (claude-code-adapter.js stageContextCollector), like the relay
      # copied with the store's mode and replaced only by an atomic copy.
      def modes_ok(label):
          bad = machine.succeed(
              f"find {H} \\( -path '{H}/reference/policies/builtin/*' -o -path '{H}/${relay}/*'"
              + f" -o -path '{H}/state/claude-context-collector/*' \\) -prune"
              + " -o ! -type l ! -perm -u+w -print"
          )
          assert bad.strip() == "", f"{label}: files without u+w:\n{bad}"

      def switch(path):
          machine.succeed(f"{path}/bin/switch-to-configuration test")
          rig("systemctl --user daemon-reload")

      def backups():
          return sorted(machine.succeed(f"ls {B} 2>/dev/null || true").split())

      machine.wait_for_unit("multi-user.target")
      machine.wait_for_unit("openrig-daemon.service", user="rig")
      # The boot's openrig-reconcile starts the `term` team (phase 5): let it
      # finish before the subtests below restart the daemon (a `rig up` cut
      # off half-way leaves a stopped rig, which autoUp then leaves alone).
      machine.wait_until_succeeds(
          "journalctl _SYSTEMD_USER_UNIT=openrig-reconcile.service -o cat"
          + " | grep -q 'team term: no snapshot yet; taking one'", timeout=240
      )

      with subtest("first start: the store package, copies keep the owner's write bit"):
          ready()
          assert record() == "${current}", record()
          # A fresh home: nothing to back up.
          machine.succeed(f"test ! -e {B}")
          machine.succeed(f"test -d {H}/plugins")
          # The exclusion is real: the builtin references are 0444.
          machine.succeed(
              f"find {H}/reference/policies/builtin -type f ! -perm -u+w | grep -q ."
          )
          modes_ok("first start")

      with subtest("second start re-vendors over the first's copies"):
          rig("systemctl --user stop openrig-daemon")
          # A stale, read-only relay copy: OpenRig must replace it anyway.
          machine.succeed(
              f"stat -c %a {H}/${relay}/activity-relay.cjs | grep -qv '^[67]'"
          )
          rig(
              f"chmod u+w {H}/${relay}/activity-relay.cjs"
              + f" && echo stale > {H}/${relay}/activity-relay.cjs"
              + f" && chmod a-w {H}/${relay}/activity-relay.cjs"
          )
          rig("systemctl --user start openrig-daemon")
          ready()
          machine.succeed(
              f"cmp {H}/${relay}/activity-relay.cjs"
              + " ${final.cliRoot}/daemon/assets/plugins/openrig-core/hooks/scripts/activity-relay.cjs"
          )
          modes_ok("second start")
          j = journal()
          assert j.count("OpenRig daemon listening") == 2, j
          assert "setup warning" not in j, j
          assert "conflicting" not in j.lower(), j
          assert backups() == [], backups()

      with subtest("rig and the recorded rigCommand are the store package's"):
          assert rig("command -v rig").strip() == "/etc/profiles/per-user/rig/bin/rig"
          assert rig("echo $OPENRIG_RIG_BIN").strip() == "/etc/profiles/per-user/rig/bin/rig"
          machine.succeed(
              f"jq -e --arg c ${final.cliRoot} '.rigCommand | tostring | contains($c)' {H}/activity-endpoint.json"
          )
          rig("rig doctor --json > /tmp/doctor.json || true")
          print(machine.succeed("jq -r '.checks[] | \"\\(.status)\\t\\(.name)\"' /tmp/doctor.json"))
          machine.succeed(
              "jq -e '[.checks[] | select(.name == \"daemon_dist\" or .name == \"ui_dist\") | .status]"
              + " | length == 2 and all(. == \"pass\")' /tmp/doctor.json"
          )

      with subtest("a home without a record (the npm install's) is backed up once; the belt"):
          rig("systemctl --user stop openrig-daemon")
          machine.succeed(f"rm {H}/nix-version")
          # A copy left without the write bit (as by an unpatched release):
          # the belt gives it back before the daemon starts.
          stale = machine.succeed(f"find {H}/plugins -type f -name '*.md' | head -n1").strip()
          assert stale, "no vendored plugin file"
          rig(f"chmod a-w {stale}")
          rig("systemctl --user start openrig-daemon")
          ready()
          machine.succeed(f"test -w {stale} || stat -c %a {stale} | grep -q '^[67]'")
          assert stale in journal(), "the belt did not log its fix"
          assert record() == "${current}", record()
          [b] = backups()
          assert b.startswith("unrecorded-to-${current}-"), b
          print(machine.succeed(f"${checkBackup} {B}/{b}"))

      with subtest("an older package is refused and touches nothing"):
          rig("systemctl --user stop openrig-daemon")
          before = backups()
          db = machine.succeed(f"sha256sum {H}/openrig.sqlite")
          switch("${toplevel}/specialisation/older")
          rig_fail("systemctl --user start openrig-daemon")
          machine.wait_until_succeeds(
              "systemctl --user -M rig@ show -P ActiveState openrig-daemon | grep -qx failed"
          )
          j = journal()
          assert "refusing to start OpenRig ${older}" in j, j
          # Retried up to the start limit, each time refused.
          assert "recorded OpenRig ${older}" not in j, j
          assert record() == "${current}", record()
          assert backups() == before, backups()
          assert machine.succeed(f"sha256sum {H}/openrig.sqlite") == db

      with subtest("allowDowngradeFrom: started after a backup"):
          # Old backups, for the retention below: two of one from-version,
          # and more from-versions than are kept.
          for name in [
              "0.6.0-to-0.7.0-20200101T000000Z",
              "0.6.0-to-0.7.0-20200102T000000Z",
              "0.1.0-to-0.2.0-20190101T000000Z",
              "0.2.0-to-0.3.0-20190102T000000Z",
              "0.3.0-to-0.4.0-20190103T000000Z",
              "0.4.0-to-0.5.0-20190104T000000Z",
          ]:
              rig(f"cp {B}/{before[0]} {B}/{name}.sqlite")
          switch("${toplevel}/specialisation/allowed")
          rig("systemctl --user reset-failed openrig-daemon")
          rig("systemctl --user start openrig-daemon")
          ready()
          assert record() == "${older}", record()
          down = [b for b in backups() if b.startswith("${current}-to-${older}-")]
          assert len(down) == 1, backups()
          print(machine.succeed(f"${checkBackup} {B}/{down[0]}"))

      with subtest("back on the current package: backed up, old backups pruned"):
          rig("systemctl --user stop openrig-daemon")
          switch("${toplevel}")
          rig("systemctl --user start openrig-daemon")
          ready()
          assert record() == "${current}", record()
          names = backups()
          froms = sorted(n.split("-to-")[0] for n in names)
          assert froms == sorted(["${older}", "${current}", "unrecorded", "0.6.0", "0.4.0"]), names
          assert "0.6.0-to-0.7.0-20200102T000000Z.sqlite" in names, names
          up = [b for b in names if b.startswith("${older}-to-${current}-")]
          assert len(up) == 1, names
          print(machine.succeed(f"${checkBackup} {B}/{up[0]}"))
          modes_ok("after the round trip")

      # Phase 3 (docs/manual.md "OpenRig"): secrets, settings, people, excludes, tmux.
      import json

      T = "/run/rig/forgejo-token"
      STATE = "/home/rig/.local/state/openrig-nix/config-keys"
      FAILED = "/home/rig/.local/state/openrig-nix/config-failed"
      IGNORE = "/home/rig/.config/git/ignore"
      EXCLUDES = json.loads('${builtins.toJSON nodes.machine.services.imperium.openrigGuest.gitExcludes}')

      def config(key):
          return json.loads(rig(f"rig config get {key} --json"))

      def people():
          return {h["entityId"]: h for h in json.loads(rig("rig gateway human list --json"))["humans"]}

      def default_person():
          return json.loads(rig("rig gateway default"))

      def reconcile_log():
          return machine.succeed(
              "journalctl _SYSTEMD_USER_UNIT=openrig-reconcile.service --no-pager -o cat"
          )

      # The reconcile log from a mark on: what the runs after it printed.
      def mark():
          return len(reconcile_log())

      def since(m):
          return reconcile_log()[m:]

      def restart():
          rig("systemctl --user restart openrig-daemon")
          ready()
          # Already pulled in by the start; this waits for that run (or
          # makes one more, which must change nothing).
          rig("systemctl --user start openrig-reconcile")

      def secret(content):
          machine.succeed("mkdir -p /run/credstore")
          if content is None:
              machine.succeed("rm -f /run/credstore/forgejo-token")
          else:
              machine.succeed(
                  f"printf %s {shlex.quote(content)} > /run/credstore/forgejo-token"
                  + " && chmod 0600 /run/credstore/forgejo-token"
              )

      def token_file():
          assert machine.succeed(f"stat -c '%a %U %G' {T}").strip() == "600 rig users"
          return machine.succeed(f"cat {T}")

      with subtest("the daemon's start pulled in openrig-reconcile"):
          # Nothing has started it by hand yet.
          machine.wait_until_succeeds(
              "journalctl _SYSTEMD_USER_UNIT=openrig-reconcile.service --no-pager -o cat"
              + " | grep -q 'openrig-reconcile: adding manjo'"
          )
          assert "manjo" in people()

      with subtest("rig-secrets: rig's alone; none, empty and valid work; malformed fails"):
          machine.succeed("systemctl is-active rig-secrets")
          assert machine.succeed("stat -c '%a %U %G' /run/rig").strip() == "700 rig users"
          # Booted without a credential.
          assert token_file() == ""
          token = "a" * 40
          secret(token + "\n")
          machine.succeed("systemctl restart rig-secrets")
          assert token_file() == token
          rig(f"test -r {T}")
          secret("")
          machine.succeed("systemctl restart rig-secrets")
          assert token_file() == ""
          secret(token)
          machine.succeed("systemctl restart rig-secrets")
          secret("not-a-token")
          machine.fail("systemctl restart rig-secrets")
          assert token_file() == ""
          assert "not a Forgejo token" in machine.succeed("journalctl -u rig-secrets --no-pager -o cat")
          secret(None)
          machine.succeed("systemctl restart rig-secrets")
          assert token_file() == ""

      with subtest("rig config: declared keys from the file, re-applied, others left alone"):
          for key, value in [("provider.selected", "claude,codex"), ("snapshots.periodic.retention_keep", 20)]:
              c = config(key)
              assert c["source"] == "file" and c["value"] == value, (key, c)
          print(rig("rig config --with-source"))
          assert machine.succeed(f"cat {STATE}").split() == [
              "provider.selected", "snapshots.periodic.retention_keep"
          ], machine.succeed(f"cat {STATE}")
          rig("rig config set snapshots.periodic.retention_keep 7")
          rig("rig config set output.compact true")
          # Junk in the state file: never handed to `rig config reset`.
          rig(f"printf '%s\\n' 'Bad Key' -- '--all' >> {STATE}")
          restart()
          assert config("snapshots.periodic.retention_keep")["value"] == 20
          c = config("output.compact")
          assert c["source"] == "file" and c["value"] is True, c
          assert machine.succeed(f"cat {STATE}").split() == [
              "provider.selected", "snapshots.periodic.retention_keep"
          ], machine.succeed(f"cat {STATE}")
          j = journal()
          assert "skipping 'Bad Key'" in j and "skipping '--all'" in j, j
          machine.succeed(f"test ! -e {FAILED}")

      with subtest("people: added once after a start, then a no-op; others left alone"):
          p = people()
          assert p["manjo"]["displayName"] == "manjo" and p["manjo"]["deliveryClass"] == "B", p
          # The only person: the default without a recorded choice.
          assert default_person()["default"] == "manjo", default_person()
          rig("rig gateway human add guest --display-name Guest --delivery-class C")
          restart()
          log = reconcile_log()
          assert log.count("openrig-reconcile: adding manjo") == 1, log
          assert "display-name" not in log and "delivery-class" not in log, log
          p = people()
          assert p["guest"]["displayName"] == "Guest", p
          # Two people now; manjo was made the default on purpose.
          assert default_person()["default"] == "manjo", default_person()

      with subtest("git excludes: merged once each, a line already there stays"):
          before = machine.succeed(f"cat {IGNORE}")
          for line in EXCLUDES:
              assert before.splitlines().count(line) == 1, (line, before)
          rig(f"printf 'mine.log' > {IGNORE}")
          restart()
          lines = machine.succeed(f"cat {IGNORE}").splitlines()
          assert lines == ["mine.log"] + EXCLUDES, lines
          same = machine.succeed(f"sha256sum {IGNORE}")
          restart()
          assert machine.succeed(f"sha256sum {IGNORE}") == same
          assert rig("cd /tmp && git config --get core.excludesFile || echo unset").strip() == "unset"

      with subtest("tmux: OpenRig's mouse and history-limit"):
          rig("tmux -L phase3 new-session -d")
          assert rig("tmux -L phase3 show -gv mouse").strip() == "on"
          assert rig("tmux -L phase3 show -gv history-limit").strip() == "10000"
          assert rig("tmux -L phase3 show -gv default-terminal").strip() == "tmux-256color"
          rig("tmux -L phase3 kill-server")
          # The daemon starts its server on the default socket of an
          # environment without TMUX_TMPDIR; a login shell must look there.
          assert rig("echo ''${TMUX_TMPDIR:-unset}").strip() == "unset"
          pid = machine.succeed(
              "systemctl --user -M rig@ show -P MainPID openrig-daemon"
          ).strip()
          machine.fail(f"tr '\\0' '\\n' < /proc/{pid}/environ | grep -q '^TMUX_TMPDIR='")
          rig("tmux new-session -d -s probe")
          machine.succeed("test -S /tmp/tmux-1000/default")
          rig("tmux kill-session -t probe")

      with subtest("a dropped key is reset; a changed person gets human set; a new default"):
          # Set in the guest, not declared: human set must keep it.
          rig("rig gateway human set manjo availability focus")
          rig("systemctl --user stop openrig-daemon")
          switch("${toplevel}/specialisation/changed")
          restart()
          c = config("snapshots.periodic.retention_keep")
          assert c["source"] == "default", c
          assert config("provider.selected")["source"] == "file"
          assert config("output.compact")["source"] == "file"
          assert machine.succeed(f"cat {STATE}").split() == ["provider.selected"]
          p = people()
          assert p["manjo"]["displayName"] == "Manjo P" and p["manjo"]["deliveryClass"] == "A", p
          assert p["ops"]["displayName"] == "Ops", p
          assert p["guest"]["displayName"] == "Guest", p
          assert default_person()["default"] == "ops", default_person()
          log = reconcile_log()
          assert "manjo display-name 'manjo' -> 'Manjo P'" in log, log
          assert "manjo delivery-class B -> A" in log, log
          assert p["manjo"]["availability"] == "focus", p

      with subtest("back: the key is set again, manjo restored and the default"):
          rig("systemctl --user stop openrig-daemon")
          switch("${toplevel}")
          restart()
          c = config("snapshots.periodic.retention_keep")
          assert c["source"] == "file" and c["value"] == 20, c
          p = people()
          assert p["manjo"]["displayName"] == "manjo" and p["manjo"]["deliveryClass"] == "B", p
          # No longer declared, but never removed.
          assert "ops" in p, p
          assert default_person()["default"] == "manjo", default_person()
          assert p["manjo"]["availability"] == "focus", p

      with subtest("a set config.json refuses doesn't keep the daemon down"):
          rig("systemctl --user stop openrig-daemon")
          cfgfile = "${home}/config.json"
          rig(
              f"jq '.health.contextPressure.criticalPercent = 40' {cfgfile} > {cfgfile}.new"
              + f" && mv {cfgfile}.new {cfgfile}"
          )
          switch("${toplevel}/specialisation/badpair")
          rig("systemctl --user start openrig-daemon")
          ready()
          machine.succeed("systemctl --user -M rig@ is-active openrig-daemon")
          assert "1 setting(s) not applied" in journal(), journal()
          failed = machine.succeed(f"cat {FAILED}")
          assert "set health.context_pressure.warning_percent" in failed, failed
          # Shows as a failed unit (after doing the people).
          rig_fail("systemctl --user start openrig-reconcile")
          assert "health.context_pressure.warning_percent" in machine.succeed(f"cat {STATE}")
          # Fixed in the guest: the next start applies it and clears the marker.
          rig(
              f"jq 'del(.health.contextPressure.criticalPercent)' {cfgfile} > {cfgfile}.new"
              + f" && mv {cfgfile}.new {cfgfile}"
          )
          restart()
          c = config("health.context_pressure.warning_percent")
          assert c["source"] == "file" and c["value"] == 50, c
          machine.succeed(f"test ! -e {FAILED}")

      with subtest("back again: the pair key is reset"):
          rig("systemctl --user stop openrig-daemon")
          switch("${toplevel}")
          restart()
          assert config("health.context_pressure.warning_percent")["source"] == "default"
          assert machine.succeed(f"cat {STATE}").split() == [
              "provider.selected", "snapshots.periodic.retention_keep"
          ]
          modes_ok("after phase 3")

      # Phase 4 (docs/manual.md "OpenRig", rules): the rules in the package, fj,
      # Claude Code's managed settings, the seats' tools.
      FJKEYS = "/home/rig/.local/share/forgejo-cli/keys.json"
      MS = "/etc/claude-code/managed-settings.json"
      CULTURE = "daemon/assets/guidance/CULTURE-default.md"
      RULES_HEAD = "## Forge: Forgejo, not GitHub"
      FORGE = "${forgeHost}"
      ALIAS = "${forgeHost}:${toString forgeSshPort}"
      FORGE_LOG = "/tmp/forge-stub.log"
      REPO = "/home/rig/probe-repo"
      ORIGIN = "/home/rig/probe-origin.git"
      AGIT_LOG = "/tmp/agit.log"
      FJREPO = "/home/rig/fj-repo"
      SEAT = "/home/rig/probe-seat"
      API_LOG = "/tmp/fake-anthropic.log"

      def fj_login_log():
          return machine.succeed("journalctl -u rig-fj-login --no-pager -o cat")

      def fj_keys():
          return json.loads(machine.succeed(f"cat {FJKEYS}"))

      def login(token):
          return {"type": "Application", "token": token}

      def forge_calls():
          out = machine.succeed(f"cat {FORGE_LOG} 2>/dev/null || true")
          return [json.loads(l) for l in out.splitlines()]

      with subtest("the rules: appended once to the pinned culture file; rig runs the copy"):
          # Built with the test: a stale pin fails the overlay's build.
          machine.succeed("test -e ${stalePinCheck}")
          culture = machine.succeed("cat ${final.cliRoot}/" + CULTURE)
          pristine = machine.succeed("cat ${package.cliRoot}/" + CULTURE)
          assert culture.startswith(pristine + "\n" + RULES_HEAD + "\n"), culture
          assert culture.count(RULES_HEAD) == 1, culture
          for part in [
              "You are `${account}`",
              "rig-pr-open --topic <topic> --title \"<title>\" --description-file <file>",
              "rig-pr-update --topic <topic>",
              "rig-pr-edit --pr <n> --description-file <file>",
              "fj pr comment <n> --body-file <file>",
              "bare commands from the checkout's root",
              "check with `fj whoami`",
              "Always give `fj` the text or a file",
              "Stage explicit paths only",
              "never use `gh`",
              "`claude auth status`",
              "Never type `exit`",
          ]:
              assert part in culture, part
          # No raw push taught any more.
          assert "git push" not in culture, culture
          assert rig("readlink -f $(command -v rig)").strip() == "${final}/bin/rig"
          pid = machine.succeed("systemctl --user -M rig@ show -P MainPID openrig-daemon").strip()
          assert "${final.daemonEntry}" in machine.succeed(f"tr '\\0' ' ' < /proc/{pid}/cmdline")

      with subtest("seat tools on PATH, fj's version"):
          for tool in ["just", "typos", "jq", "fj", "rig-pr-open", "rig-pr-update", "rig-pr-edit"]:
              assert rig(f"command -v {tool}").strip() == f"/etc/profiles/per-user/rig/bin/{tool}", tool
          rig_fail("command -v devenv")
          rig("just --version && typos --version")
          assert rig("fj version").strip() == "fj v${pkgs.forgejo-cli.version}", rig("fj version")

      with subtest("rig-fj-login without a token: skipped, nothing written"):
          machine.succeed("systemctl is-active rig-fj-login")
          assert "no Forgejo token" in fj_login_log(), fj_login_log()
          machine.succeed(f"test ! -e {FJKEYS}")

      with subtest("rig-fj-login: offline, keeps other logins, writes the SSH alias, never prints a token"):
          # A login for another forge, made by hand: kept.
          rig(
              "mkdir -p ~/.local/share/forgejo-cli && printf '%s' "
              + shlex.quote(json.dumps({
                  "hosts": {"other.example": login("o" * 40)},
                  "aliases": {"other.example:22": "other.example"},
                  "default_ssh": [],
              }))
              + f" > {FJKEYS}"
          )
          token = "d" * 40
          secret(token)
          machine.succeed("systemctl restart rig-secrets")
          # The forge isn't up yet: the login needs no network.
          machine.succeed("systemctl restart rig-fj-login")
          assert machine.succeed(f"stat -c '%a %U' {FJKEYS}").strip() == "600 rig"
          keys = fj_keys()
          assert keys == {
              "hosts": {"other.example": login("o" * 40), FORGE: login(token)},
              "aliases": {"other.example:22": "other.example", ALIAS: FORGE},
              "default_ssh": [],
          }, keys
          machine.succeed(f"test ! -e {FJKEYS}.tmp")
          log = fj_login_log()
          assert f"fj logged in to {FORGE} as ${account} ({ALIAS} -> {FORGE})" in log, log
          assert token not in log, log

      with subtest("fj from a checkout with an ssh://…:2222 remote reaches the forge, with the token"):
          machine.succeed(
              f"systemd-run --unit=forge-stub python3 ${forgeStub} {token} {FORGE_LOG}"
          )
          machine.wait_for_open_port(443)
          who = rig(f"fj -H {FORGE} whoami")
          assert f"${account}@{FORGE}" in who, who
          rig(
              f"mkdir -p {FJREPO} && cd {FJREPO} && git init -q -b master"
              + f" && git remote add origin ssh://forgejo@{ALIAS}/o/r.git"
              + " && printf 'looks good\\n' > /home/rig/comment.md"
          )
          before = len(forge_calls())
          out = rig(f"cd {FJREPO} && fj pr view 1 comments")
          assert "stub comment on o/r#1" in out, out
          rig(f"cd {FJREPO} && fj pr comment 1 --body-file /home/rig/comment.md")
          rig(f"cd {FJREPO} && printf 'New\\ndescription\\n' > /home/rig/desc.md")
          rig(f"cd {FJREPO} && rig-pr-edit --pr 1 --title 'Better title' --description-file /home/rig/desc.md")
          calls = forge_calls()[before:]
          print(calls)
          assert [(c["method"], c["path"], c["ok"]) for c in calls] == [
              ("GET", "/api/v1/repos/o/r/issues/1/comments", True),
              ("POST", "/api/v1/repos/o/r/issues/1/comments", True),
              ("PATCH", "/api/v1/repos/o/r/issues/1", True),
              ("PATCH", "/api/v1/repos/o/r/issues/1", True),
          ], calls
          assert json.loads(calls[1]["body"])["body"] == "looks good\n", calls[1]
          assert json.loads(calls[2]["body"])["title"] == "Better title", calls[2]
          assert json.loads(calls[3]["body"])["body"] == "New\ndescription", calls[3]
          # Without the alias fj goes to the SSH port, and gets nowhere.
          rig(f"jq 'del(.aliases[\"{ALIAS}\"])' {FJKEYS} > /tmp/keys && cp /tmp/keys {FJKEYS}")
          rig_fail(f"cd {FJREPO} && fj pr view 1 comments")
          machine.succeed("systemctl restart rig-fj-login")
          assert fj_keys()["aliases"][ALIAS] == FORGE

      with subtest("rig-fj-login: a rotated token replaces the old one; no token keeps it"):
          token2 = "e" * 40
          secret(token2)
          machine.succeed("systemctl restart rig-secrets")
          machine.succeed("systemctl restart rig-fj-login")
          assert fj_keys()["hosts"][FORGE] == login(token2), fj_keys()
          # The stub knows only the first token.
          rig_fail(f"fj -H {FORGE} whoami")
          machine.succeed("systemctl restart rig-fj-login")
          assert fj_keys()["hosts"][FORGE] == login(token2), fj_keys()
          assert len(fj_keys()["hosts"]) == 2
          log = fj_login_log()
          assert token not in log and token2 not in log, log
          secret(None)
          machine.succeed("systemctl restart rig-secrets")
          machine.succeed("systemctl restart rig-fj-login")
          assert fj_keys()["hosts"][FORGE] == login(token2), fj_keys()
          assert fj_login_log().count("no Forgejo token") == 2, fj_login_log()
          assert machine.succeed("systemctl show -P TimeoutStartUSec rig-fj-login").strip() == "30s"

      with subtest("managed settings: a root-owned file Claude Code reads, gh denied"):
          assert machine.succeed(f"stat -c '%a %U %F' {MS}").strip() == "444 root regular file"
          ms = json.loads(machine.succeed(f"cat {MS}"))
          assert ms["permissions"]["deny"] == ["Bash(gh)", "Bash(gh *)"], ms
          allow = ms["permissions"]["allow"]
          for rule in [
              "Edit(//home/rig/.openrig/workspace/rosters/**)",
              "Bash(git switch *)",
              "Bash(git add *)",
              "Bash(git commit *)",
              "Bash(git fetch)",
              "Bash(git fetch origin)",
              "Bash(git fetch origin master)",
              "Bash(rig-pr-open *)",
              "Bash(rig-pr-update *)",
              "Bash(rig-pr-edit *)",
              "Bash(just --list)",
              "Bash(typos -w)",
          ]:
              assert rule in allow, (rule, allow)
          # No push rule at all, no fetch with free arguments, no git read rules.
          assert not [r for r in allow if r.startswith("Bash(git push")], allow
          assert not [r for r in allow if r.startswith("Bash(git fetch") and "*" in r], allow
          for verb in ["status", "diff", "log", "show"]:
              assert not [r for r in allow if r.startswith(f"Bash(git {verb}")], allow
          assert "deniedMcpServers" not in ms, ms
          doctor = rig("cd /tmp && timeout 120 claude doctor < /dev/null 2>&1 || true")
          print(doctor)
          # It read the file: the one rule the test made wrong on purpose is
          # flagged, as managed policy, and nothing else is.
          section = doctor.split("Permission rules that may not work as written", 1)[1].split("\n\n", 1)[0]
          flagged = [l for l in section.splitlines() if l.startswith("- ")]
          assert len(flagged) == 1, section
          assert "(managed policy settings): Write(//tmp/openrig-canary/**)" in flagged[0], section
          assert "leads outside /etc/claude-code" not in doctor, doctor

      with subtest("managed rules in claude -p, in the seats' mode (acceptEdits)"):
          machine.succeed(
              f"systemd-run --unit=fake-anthropic python3 ${fakeAnthropic} ${toString apiPort} {API_LOG}"
          )
          machine.wait_for_open_port(${toString apiPort})
          # origin: a bare repository that takes push options and logs each
          # push's refs and options (what Forgejo's AGit would read).
          rig(
              f"git init -q --bare {ORIGIN} && git -C {ORIGIN} config receive.advertisePushOptions true"
              + f" && ln -s ${agitHook} {ORIGIN}/hooks/pre-receive"
              + f" && mkdir -p {REPO} && cd {REPO} && git init -q -b master"
              + f" && git remote add origin {ORIGIN}"
              + " && git config user.name probe && git config user.email probe@localhost"
              + " && echo hi > probe.txt"
              + " && printf 'What changed\\n\\nVerified: nothing\\n' > /home/rig/probe-pr.md"
          )

          def claude_run(cmd, verb="RUN"):
              before = machine.succeed(f"cat {API_LOG} 2>/dev/null || true").splitlines()
              out = rig(
                  f"cd {REPO} && ANTHROPIC_BASE_URL=http://127.0.0.1:${toString apiPort}"
                  + " ANTHROPIC_API_KEY=sk-ant-probe CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"
                  + " timeout 180 claude -p --permission-mode acceptEdits"
                  + f" {shlex.quote(verb + ': ' + cmd)} < /dev/null 2>&1"
              )
              lines = machine.succeed(f"cat {API_LOG}").splitlines()
              assert len(lines) == len(before) + 1, (cmd, out, lines)
              result = json.loads(lines[-1])
              print(cmd, "->", result)
              return result

          def allowed(cmd, verb="RUN"):
              r = claude_run(cmd, verb)
              assert not r["is_error"], (cmd, r)
              return r

          def refused(cmd, verb="RUN"):
              r = claude_run(cmd, verb)
              assert r["is_error"], (cmd, r)
              return r

          def refs():
              return rig(f"git -C {ORIGIN} for-each-ref --format='%(refname)'").split()

          r = refused("gh pr list")
          assert "denied" in r["content"], r
          allowed("git add probe.txt")
          assert rig(f"cd {REPO} && git diff --cached --name-only").strip() == "probe.txt"
          r = allowed("git commit -m probe")
          assert rig(f"cd {REPO} && git log --format=%s").strip() == "probe"
          allowed("git fetch origin")

          # The pull request, through the helper only.
          allowed("rig-pr-open --topic t1 --title 'Probe PR' --description-file /home/rig/probe-pr.md")
          assert refs() == ["refs/for/master"], refs()
          push = machine.succeed(f"cat {AGIT_LOG}").split("--\n")[0].splitlines()
          assert push == [
              "ref=refs/for/master",
              "opt=topic=t1",
              "opt=title=Probe PR",
              "opt=description={base64}"
              + machine.succeed("base64 -w0 < /home/rig/probe-pr.md").strip(),
          ], push
          rig(f"cd {REPO} && echo more > second.txt && git add second.txt && git commit -qm second")
          allowed("rig-pr-update --topic t1")
          push = machine.succeed(f"cat {AGIT_LOG}").split("--\n")[1].splitlines()
          assert push == ["ref=refs/for/master", "opt=topic=t1"], push
          r = refused("rig-pr-open --topic 'bad topic' --title x --description-file /home/rig/probe-pr.md")
          assert "topic 'bad topic'" in r["content"], r
          r = refused(
              "rig-pr-open --topic t2 --title x --description-file /home/rig/probe-pr.md HEAD:refs/heads/evil"
          )
          assert "unknown argument" in r["content"], r

          # Every other push, and the old holes, ask (so -p refuses).
          refused("git push origin HEAD:refs/for/master -o topic=raw")
          refused("git push origin HEAD:refs/for/master HEAD:refs/heads/evil")
          refused("git push --force origin HEAD:refs/heads/master")
          assert refs() == ["refs/for/master"], refs()
          refused("git fetch --upload-pack='touch /tmp/pwn-upload-pack; git-upload-pack' .")
          refused("git fetch --upload-pa='touch /tmp/pwn-upload-pa; git-upload-pack' .")
          machine.fail("test -e /tmp/pwn-upload-pack || test -e /tmp/pwn-upload-pa")
          refused("git diff --output=/tmp/pwn-diff HEAD")
          refused("git log -1 --output=/tmp/pwn-log")
          machine.fail("test -e /tmp/pwn-diff || test -e /tmp/pwn-log")
          refused("curl -s http://127.0.0.1:${toString apiPort}/")
          # Read-only git still runs without a rule.
          allowed("git status --short")
          allowed("git log -1 --oneline")

          # The rosters allowance (an absolute `//` Edit rule) covers a new
          # file there, outside the session's directory; a sibling isn't.
          rosters = "${home}/workspace/rosters"
          rig(f"mkdir -p {rosters}")
          allowed(f"{rosters}/probe.json", verb="WRITE")
          machine.succeed(f"test -s {rosters}/probe.json")
          refused("${home}/workspace/probe.json", verb="WRITE")
          machine.fail("test -e ${home}/workspace/probe.json")

      with subtest("git excludes hold in a checkout; the line that was there before stays"):
          rig(
              f"cd {REPO} && mkdir -p .openrig .claude/plugins .codex sub/.claude"
              + " && echo '{}' > .mcp.json"
              + " && touch .openrig/x .claude/settings.local.json .claude/plugins/x .codex/x"
              + " sub/.claude/settings.local.json mine.log visible.txt"
          )
          status = rig(f"cd {REPO} && git status --porcelain --untracked-files=all")
          assert [l[3:] for l in status.splitlines()] == ["visible.txt"], status
          assert machine.succeed(f"cat {IGNORE}").splitlines()[0] == "mine.log"

      with subtest("a seat's managed culture block carries the rules, again after a relaunch"):
          begin = "<!-- BEGIN OpenRig MANAGED BLOCK: CULTURE-default.md -->"
          end = "<!-- END OpenRig MANAGED BLOCK: CULTURE-default.md -->"

          def seat_block():
              machine.wait_until_succeeds(f"grep -qF '{RULES_HEAD}' {SEAT}/AGENTS.md", timeout=180)
              text = machine.succeed(f"cat {SEAT}/AGENTS.md")
              assert text.count(begin) == 1 and text.count(RULES_HEAD) == 1, text
              inner = text.split(begin, 1)[1].split(end, 1)[0]
              assert RULES_HEAD in inner and "You are `${account}`" in inner, inner

          rig(f"mkdir -p {SEAT} /home/rig/probe-spec && cp ${probeSpec} /home/rig/probe-spec/rig.yaml")
          print(rig("rig up /home/rig/probe-spec/rig.yaml 2>&1 || true"))
          seat_block()
          print(rig("rig ps --nodes -A 2>&1 || true"))
          rig(f"printf 'stale\\n' > {SEAT}/AGENTS.md")
          print(rig("rig seat launch dev-seat@probe --fresh --stop --reason phase4-test 2>&1 || true"))
          seat_block()
          print(rig("rig down probe --delete 2>&1 || true"))

      with subtest("the MCP overlay (mcp specialisation): fragments and the managed deny"):
          cli = "${mcp.services.imperium.openrigGuest.finalPackage.cliRoot}"
          runtime = cli + "/daemon/specs/agents/shared/runtime"
          frag = json.loads(machine.succeed(f"cat {runtime}/claude-mcp.fragment.json"))
          assert frag == {"mcpServers": {
              "context7": {"type": "http", "url": "https://mcp.context7.com/mcp"},
              "local": {"type": "http", "url": "http://127.0.0.1:9/mcp"},
          }}, frag
          toml = machine.succeed(f"cat {runtime}/codex-config.fragment.toml")
          assert "[mcp_servers.local]" in toml and "exa" not in toml, toml
          ms = json.loads(machine.succeed(
              "cat ${mcp.environment.etc."claude-code/managed-settings.json".source}"
          ))
          assert ms["deniedMcpServers"] == [{"serverName": "exa"}], ms
          assert machine.succeed(f"cat {cli}/" + CULTURE).count(RULES_HEAD) == 1
          # Without mcpServers the shipped fragments stay.
          assert "[mcp_servers.exa]" in machine.succeed(
              "cat ${final.cliRoot}/daemon/specs/agents/shared/runtime/codex-config.fragment.toml"
          )
          modes_ok("after phase 4")

      # Phase 5 (docs/manual.md "OpenRig", teams).
      SPECS = "${home}/specs"
      STAGING = "${home}/run/tmux-staging"
      PKG = "/etc/openrig/package"
      # The instance's allowances, as the managed settings carry them.
      ALLOW = json.loads(machine.succeed(f"cat {MS}"))["permissions"]["allow"]

      def yaml_json(path):
          return json.loads(machine.succeed(f"yq -o=json . {path}"))

      def members(spec):
          return {f"{p['id']}.{m['id']}": m for p in spec["pods"] for m in p["members"]}

      def rigs():
          return {r["name"]: r for r in json.loads(rig("rig ps --json"))}

      def term_up():
          machine.wait_until_succeeds(
              "runuser -l rig -c 'tmux has-session -t main-shell@term'", timeout=120
          )

      with subtest("teams: starter rendered all on Claude Code, from the package"):
          # Built with the test: a stale pin fails the team's build.
          machine.succeed("test -e ${staleTeamCheck}")
          machine.succeed(f"test -e {SPECS}/starter/.nix-owned")
          spec = yaml_json(f"{SPECS}/starter/rig.yaml")
          assert spec["name"] == "starter" and spec["permission_policy"] == "builtin:standard", spec
          ms = members(spec)
          assert sorted(ms) == ["dev.build", "dev.review"], ms
          for mid, m in ms.items():
              assert m["runtime"] == "claude-code", (mid, m)
              assert m["keep_alive"] is True, (mid, m)
              assert m["cwd"] == "/home/rig/starter-work", (mid, m)
              assert m["agent_ref"].startswith(f"path:{PKG}/daemon/specs/agents/"), (mid, m)
              machine.succeed(f"test -f {m['agent_ref'][len('path:'):]}/agent.yaml")
          # No rules of its own: the reviewer keeps OpenRig's team default.
          assert "claude_permissions" not in ms["dev.review"], ms
          # The builder asked for one more rule: its rules lead with the team
          # default's allow and ask lists.
          rules = ms["dev.build"]["claude_permissions"]
          assert "Bash(rig:*)" in rules["allow"] and rules["allow"][-1] == "Bash(make check)", rules
          assert "Bash(rig up:*)" in rules["ask"] and rules["deny"] == [], rules
          # The shipped reviewer's Codex model went with its runtime.
          assert "model" not in ms["dev.review"], ms
          raw = machine.succeed(f"cat {SPECS}/starter/rig.yaml")
          assert "/nix/store" not in raw and "npm-global" not in raw, raw
          # The shipped culture and guidance came along.
          machine.succeed(f"cmp {SPECS}/starter/CULTURE.md {PKG}/daemon/specs/rigs/launch/starter/CULTURE.md")
          machine.succeed(f"test -s {SPECS}/starter/guidance/lead-first-move.md")
          assert machine.succeed(f"readlink -f {PKG}").strip() == "${final.cliRoot}"
          # autoUp is off: nothing started it.
          assert "starter" not in rigs(), rigs()
          assert "team starter: no rig of that name (autoUp is off" in reconcile_log(), reconcile_log()

      with subtest("teams: a Codex seat gets no rules and keeps its model; a seat's own rule"):
          ms = members(yaml_json(f"{SPECS}/mixed/rig.yaml"))
          assert ms["dev.review"]["runtime"] == "codex", ms
          assert "claude_permissions" not in ms["dev.review"], ms
          assert ms["dev.review"]["model"] == "gpt-6-astra", ms
          assert ms["dev.review"]["keep_alive"] is False, ms
          assert ms["dev.build"]["keep_alive"] is True, ms
          assert ms["dev.build"]["claude_permissions"]["allow"][-1] == "Bash(make check)", ms
          culture = machine.succeed(f"cat {SPECS}/mixed/CULTURE.md")
          assert culture.endswith("\n## Mixed team\n- probe line\n"), culture

      with subtest("team folders: Nix's put back at a start, a guest-made one left alone"):
          rig(f"echo junk >> {SPECS}/starter/rig.yaml && touch {SPECS}/starter/extra.txt")
          rig(f"mkdir -p {SPECS}/mine && echo 'name: mine' > {SPECS}/mine/note.txt")
          rig(f"rm {SPECS}/mixed/.nix-owned && echo mine >> {SPECS}/mixed/CULTURE.md")
          rig("systemctl --user restart openrig-daemon")
          ready()
          rig_fail("systemctl --user start openrig-reconcile")
          assert "junk" not in machine.succeed(f"cat {SPECS}/starter/rig.yaml")
          machine.succeed(f"test ! -e {SPECS}/starter/extra.txt")
          machine.succeed(f"test -e {SPECS}/mine/note.txt && test ! -e {SPECS}/mine/.nix-owned")
          assert machine.succeed(f"tail -n1 {SPECS}/mixed/CULTURE.md").strip() == "mine"
          assert "team mixed not written" in journal(), journal()
          assert "team mixed: " in reconcile_log() and "isn't Nix's" in reconcile_log(), reconcile_log()
          rig(f"rm -rf {SPECS}/mixed")
          restart()
          machine.succeed(f"test -e {SPECS}/mixed/.nix-owned")

      with subtest("autoUp: term came up at boot; its pane never ran /bin/rm"):
          term_up()
          assert rigs()["term"]["status"] == "running", rigs()
          assert "team term: no rig of that name; rig up" in reconcile_log(), reconcile_log()
          # Taken right after, so keep_alive has something to relaunch from.
          snaps = rig("rig snapshot list term")
          assert "No snapshots" not in snaps and "team term: no snapshot yet; taking one" in reconcile_log(), snaps
          assert "team term: pods and seats: Spec matches the running rig" in reconcile_log(), reconcile_log()

      with subtest("staging: a send leaves no script, the pane has no /bin/rm error"):
          rig("rig send main-shell@term 'echo phase5-$((6*7))'")
          machine.wait_until_succeeds(
              "runuser -l rig -c 'tmux capture-pane -p -t main-shell@term' | grep -q phase5-42", timeout=60
          )
          pane = rig("tmux capture-pane -p -S - -t main-shell@term")
          print(pane)
          assert "/bin/rm" not in pane and "No such file" not in pane, pane
          machine.wait_until_succeeds(
              f"test -z \"$(find {STAGING} -mindepth 1 2>/dev/null)\"", timeout=60
          )

      def term_state():
          return rig(
              "rig ps --nodes --rig term --full --json | jq -c '.[] | {sessionStatus, storedSessionStatus,"
              + " lifecycleState, keepAlive, keepAliveIncident, intentionallyStopped, stopRequested, latestError}'"
          )

      with subtest("keep_alive: a killed seat is relaunched"):
          print(term_state())
          rig("tmux kill-session -t main-shell@term")
          rig_fail("tmux has-session -t main-shell@term")
          try:
              term_up()
          except Exception:
              print(term_state())
              print(machine.succeed("journalctl --since -3min --no-pager -o cat | tail -n 80"))
              raise
          machine.wait_until_succeeds(
              "runuser -l rig -c 'XDG_RUNTIME_DIR=/run/user/1000 rig ps --json'"
              + " | jq -e '.[] | select(.name == \"term\") | .status == \"running\"'", timeout=90
          )
          pane = rig("tmux capture-pane -p -S - -t main-shell@term")
          assert "/bin/rm" not in pane, pane
          machine.wait_until_succeeds(
              f"test -z \"$(find {STAGING} -mindepth 1 2>/dev/null)\"", timeout=60
          )

      with subtest("staging: scripts an hour old are cleaned at a start, nothing else"):
          rig(
              f"mkdir -p {STAGING} && cd {STAGING}"
              + " && touch -d '-2 hours' openrig-tmux-send-1-old.txt other-old.txt"
              + " && touch openrig-tmux-send-1-new.txt"
          )
          restart()
          left = sorted(machine.succeed(f"ls {STAGING}").split())
          assert left == ["openrig-tmux-send-1-new.txt", "other-old.txt"], left
          assert "removed 1 stale staging script(s)" in journal(), journal()
          rig(f"rm {STAGING}/openrig-tmux-send-1-new.txt {STAGING}/other-old.txt")

      with subtest("autoUp: a stopped rig stays down, a deleted one comes back"):
          rig("rig down term --yes")
          machine.wait_until_succeeds(
              "runuser -l rig -c 'XDG_RUNTIME_DIR=/run/user/1000 rig ps --json'"
              + " | jq -e '.[] | select(.name == \"term\") | .status != \"running\"'", timeout=60
          )
          m = mark()
          restart()
          assert rigs()["term"]["status"] != "running", rigs()
          rig_fail("tmux has-session -t main-shell@term")
          log = since(m)
          assert "team term: the rig exists (stopped); left as it is" in log, log
          # Stopped on purpose: no hint to bring it back.
          assert "none of its seats was stopped on purpose" not in log, log
          rig("rig down term --delete --yes")
          assert "term" not in rigs(), rigs()
          ups = reconcile_log().count("team term: no rig of that name; rig up")
          restart()
          term_up()
          assert rigs()["term"]["status"] == "running", rigs()
          # Once more (the boot's run may have been cut short by the test's
          # first restarts, and tried again).
          assert reconcile_log().count("team term: no rig of that name; rig up") == ups + 1, reconcile_log()

      with subtest("drift: a starter from another spec is reported and left alone"):
          rig("mkdir -p /home/rig/starter-work ${home}/workspace/adapted/starter")
          # As live: the shipped agents named by an install path.
          rig(
              f"sed 's#path:{PKG}/#path:${final.cliRoot}/#' {SPECS}/starter/rig.yaml"
              + " > ${home}/workspace/adapted/starter/rig.yaml"
          )
          print(rig("cat ${home}/workspace/adapted/starter/rig.yaml"))
          rig("cp -r " + f"{SPECS}/starter/CULTURE.md {SPECS}/starter/guidance ${home}/workspace/adapted/starter/")
          print(rig("rig import ${home}/workspace/adapted/starter/rig.yaml --materialize-only 2>&1"))
          assert "starter" in rigs(), rigs()
          before = rig("rig export starter -o /tmp/before.yaml >/dev/null && cat /tmp/before.yaml")
          restart()
          log = reconcile_log()
          assert "team starter: DRIFT, the rig doesn't run the Nix spec's agents" in log, log
          assert "dev-build@starter: path:${final.cliRoot}/daemon/specs/agents/development/implementer" in log, log
          assert "adapted/starter/rig.yaml names an install path" in log, log
          assert rig("rig export starter -o /tmp/after.yaml >/dev/null && cat /tmp/after.yaml") == before
          rig("rig down starter --delete --yes")

      with subtest("drift: a seat missing from the rig"):
          # As JSON (also YAML): yq-go writes a multi-line string unindented,
          # which OpenRig's YAML parser refuses.
          # The builder also works elsewhere.
          rig(
              "yq -o=json 'del(.pods[0].members[1]) | del(.pods[0].edges) | .pods[0].members[0].cwd = \"/home/rig\"'"
              + f" {SPECS}/starter/rig.yaml > /home/rig/starter-one.yaml"
          )
          rig("cp -r " + f"{SPECS}/starter/CULTURE.md {SPECS}/starter/guidance /home/rig/")
          print(rig("rig import /home/rig/starter-one.yaml --materialize-only 2>&1"))
          m = mark()
          restart()
          log = since(m)
          assert "team starter: DRIFT (warn)" in log, log
          assert "team starter: DRIFT: dev-review@starter is declared but not in the rig" in log, log
          assert 'team starter: DRIFT: dev-build@starter cwd is "/home/rig", Nix says "/home/rig/starter-work"' in log, log
          rig("rig down starter --delete --yes")

      def export_rules(seat):
          rig("rig export starter -o /tmp/x.yaml > /dev/null 2>&1")
          return [
              m.get("claude_permissions")
              for p in yaml_json("/tmp/x.yaml")["pods"] for m in p["members"]
              if f"{p['id']}-{m['id']}@starter" == seat
          ][0]

      with subtest("the Nix spec's own rig: OpenRig's team default kept, fields match"):
          print(rig(f"rig import {SPECS}/starter/rig.yaml --materialize-only 2>&1"))
          declared = members(yaml_json(f"{SPECS}/starter/rig.yaml"))
          assert export_rules("dev-build@starter") == declared["dev.build"]["claude_permissions"]
          assert export_rules("dev-review@starter") is None
          # What OpenRig would launch each Claude seat with (its own code).
          planned = json.loads(rig(f"node ${launchSettings} ${final.cliRoot} {H}/openrig.sqlite starter"))
          print(planned)
          review, build = planned["dev.review"], planned["dev.build"]
          assert review["team"] is True, review
          assert "Bash(rig:*)" in review["settings"]["permissions"]["allow"], review
          hook = review["settings"]["hooks"]["PreToolUse"][0]["hooks"][0]["command"]
          assert "claude-team-permissions.cjs" in hook, review
          # The builder has rules of its own: no team default, but its rules
          # keep the default's allow list.
          assert build["team"] is False, build
          assert {"Bash(rig:*)", "Bash(make check)"} <= set(build["settings"]["permissions"]["allow"]), build
          m = mark()
          restart()
          log = since(m)
          assert "team starter: pods and seats: Spec matches the running rig 'starter' (1 pods/2 seats)" in log, log
          assert "DRIFT" not in log and "recording" not in log, log

      with subtest("a real Claude seat from the Nix spec: team default and hook in its argv, no staging left"):
          # No model here: the launch itself is what's checked. Claude Code's
          # launch command is long, so OpenRig stages it as a script, the
          # second patched rm site.
          print(rig("timeout 150 rig launch starter dev.review 2>&1 || true"))
          machine.wait_until_succeeds("pgrep -u rig -f -- 'claude-team-permissions' > /dev/null", timeout=120)
          pid = machine.succeed("pgrep -u rig -f -- 'claude-team-permissions' | head -n1").strip()
          argv = machine.succeed(f"tr '\\0' ' ' < /proc/{pid}/cmdline")
          print(argv)
          assert "Bash(rig:*)" in argv and "--settings" in argv, argv
          pane = rig("tmux capture-pane -p -S - -t dev-review@starter")
          assert "/bin/rm" not in pane, pane
          machine.wait_until_succeeds(
              f"test -z \"$(find {STAGING} -mindepth 1 2>/dev/null)\"", timeout=60
          )
          print(rig("rig seat stop dev-review@starter --reason phase5-test 2>&1 || true"))

      with subtest("changed seat rules: declared ones put back once; undeclared ones reported"):
          rig("printf '%s' '{\"allow\":[\"Bash(echo hand)\"],\"deny\":[]}' > /tmp/hand.json")
          for seat in ["dev-build@starter", "dev-review@starter"]:
              rig(f"rig seat set-permissions {seat} --rules /tmp/hand.json --reason test --operator test@probe")
              assert export_rules(seat)["allow"] == ["Bash(echo hand)"]
          m = mark()
          restart()
          log = since(m)
          assert log.count("dev-build@starter: recording the declared Claude Code rules") == 1, log
          assert "DRIFT: dev-review@starter records Claude Code rules of its own" in log, log
          assert "dev-review@starter: recording" not in log, log
          assert export_rules("dev-build@starter") == declared["dev.build"]["claude_permissions"]
          assert export_rules("dev-review@starter")["allow"] == ["Bash(echo hand)"]
          m = mark()
          restart()
          assert "recording" not in since(m), since(m)
          # Materialized only; nothing but the test launched a seat.
          rig_fail("tmux has-session -t dev-build@starter")
          modes_ok("after phase 5")
    '';
}
