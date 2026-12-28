{ self, config, ... }: {
  perSystem =
    {
      pkgs,
      lib,
      self',
      system,
      ...
    }:
    let
      largeNodes = [
        "luna"
        "sol"
        "terra"
      ];
      initial = import ../rites/_ci-slots.nix {
        takeover = false;
        nodes = { };
      };
      historical = initial // {
        hosts = lib.recursiveUpdate initial.hosts { ryza.egress.trusted = null; };
      };
      # machines.yml before PR 11 moved it to nix-machines. Fleets without a
      # large node slot (the historical ones) use it: the dispatcher refuses
      # nix-machines with no node slot to serve it.
      machinesWorkflow = builtins.readFile ../../.forgejo/workflows/machines.yml;
      preLargeMachines =
        builtins.replaceStrings [ "runs-on: nix-machines\n" ] [ "runs-on: nix\n" ]
          machinesWorkflow;
      noLargeSlot = "machines.yml uses nix-machines but no node slot is enabled";
      # The pre-takeover fleet (one Ryza slot, nix-eph only). Since HOM-32 PR 14
      # no persistent runner or nix-vm guest comes back with the gate off.
      fixtureRyza = self.nixosConfigurations.ryza.extendModules {
        specialArgs = {
          ciSlots = historical.hosts;
          ciNodes = historical.nodes;
          ciMachinesWorkflow = preLargeMachines;
        };
      };
      nodeData =
        name: state:
        import ../rites/_ci-slots.nix {
          takeover = true;
          ryzaSlots = 2;
          nodes.${name} = state;
        };
      nodeEval =
        machine: data: trustedJobs:
        (self.nixosConfigurations.${machine}.extendModules {
          specialArgs = {
            ciDispatcher = data.dispatcher // {
              inherit trustedJobs;
            };
            ciSlots = data.hosts;
            ciNodes = data.nodes;
          };
        }).config;
      nodeOn =
        name:
        nodeData name {
          slotsEnabled = true;
          trustedEgress = true;
        };
      nodeHosts = lib.genAttrs largeNodes (node: nodeEval node (nodeOn node) true);
      nodeDispatchers = lib.genAttrs largeNodes (
        node: nodeEval self.lib.ciDispatcher.host (nodeOn node) true
      );
      # The checks that boot NixOS VMs (testers.runNixOSTest). The Machines
      # workflow's default matrix leaves them out: it runs on the large node
      # slots, where the VM's disk and nested virtualisation sit under the
      # slot's own caps (40 MB/s writes) and the timing tests' absolute bounds
      # were never measured. Build them locally or name them in a manual
      # Machines run. checks.ci-vm-checks keeps this list exact.
      vmChecks = [
        "borgbackup"
        "forgejo-ephemeral-node-firewall"
        "forgejo-ephemeral-sccache"
        "forgejo-ephemeral-slot-io"
        "incus-reconcile-vm"
        "journal-fluent-bit"
        "obsidian-vaults"
        "offsite-monitoring-vm"
        "openrig-guest"
        "renovate-artifact-worker-boundary"
        "systemd-hardening"
      ];
    in
    {
      # Read by the Machines workflow without evaluating any check.
      legacyPackages.ciVmChecks = vmChecks;
      # Every NixOS machine built for this system, so a new machine is
      # covered without being listed here. The Machines workflow
      # (.forgejo/workflows/machines.yml) builds `checks.x86_64-linux`, minus
      # `vmChecks`. A machine's check is its real system: every input is fetchable
      # without credentials, nautili included since it is a github: input
      # (flake.nix).
      checks =
        lib.mapAttrs (_: machine: machine.config.system.build.toplevel) (
          lib.filterAttrs (
            _: machine: machine.pkgs.stdenv.hostPlatform.system == system
          ) self.nixosConfigurations
        )
        // lib.optionalAttrs (system == "x86_64-linux") {
          incus-reconcile = self'.packages.incus-reconcile;
          # Nested KVM: run locally on phalanx, not inside a Machines slot.
          incus-reconcile-vm = import ../rites/_incus-test.nix { inherit self pkgs lib; };
          systemd-hardening = import ../rites/_systemd-hardening-test.nix { inherit self pkgs; };
        }
        // lib.optionalAttrs (system == "x86_64-linux" && self.nixosConfigurations ? ryza) {
          renovate-omnissiah-managers =
            self.nixosConfigurations.ryza.config.services.imperium.renovateOmnissiah.managerTest;
          renovate-artifact-worker-boundary =
            self.nixosConfigurations.ryza.config.services.imperium.renovateOmnissiah.boundaryTest;
          renovate-artifacts-tests = pkgs.callPackage ../rites/renovate-artifacts/_package.nix { };
          dependency-images-tests = self'.packages.dependency-images;
          longhorn-restore-tests = self'.packages.longhorn-restore;
          journal-fluent-bit = import ../rites/_journal-fluent-bit-test.nix { inherit self pkgs; };
          cnpg-restore-test = self'.packages.cnpg-restore-test;

          # Fails at eval if a Forgejo one-job slot unit names a mandatory
          # path the installer doesn't create first (HOM-30), or class deadlines,
          # pool packaging and per-forge credentials regress. Discard context so the check
          # never builds the test's enabled variant.
          forgejo-ephemeral-jobdir = pkgs.writeText "forgejo-ephemeral-jobdir.json" (
            builtins.unsafeDiscardStringContext (
              builtins.toJSON (
                import ../rites/_forgejo-ephemeral-jobdir-test.nix {
                  ryza = fixtureRyza;
                  inherit nodeHosts;
                }
              )
            )
          );
          # Trusted slot guests spool their ncps uploads on the overlay volume,
          # not on the RAM-backed root tmpfs (docs/manual.md "Lessons from the luna
          # canary"), and the Machines build job ends before the large slot's
          # runner timeout, with room for the runner's own reporting.
          forgejo-ephemeral-upload-spool =
            let
              spool = "/nix/.rw-store/upload-tmp";
              guestsOf =
                cfg:
                lib.mapAttrs (_: vm: vm.config.config) (
                  lib.filterAttrs (name: _: lib.hasInfix "-eph-" name) cfg.microvm.vms
                );
              guests =
                guestsOf self.nixosConfigurations.ryza.config
                // lib.foldl' (acc: node: acc // guestsOf node) { } (builtins.attrValues nodeHosts);
              hooks = lib.mapAttrs (
                slot: guest:
                assert lib.assertMsg (
                  guest.microvm.writableStoreOverlay == "/nix/.rw-store"
                ) "${slot}: the overlay moved; update the spool path";
                assert lib.assertMsg (builtins.elem "d ${spool} 0700 root root - -" guest.systemd.tmpfiles.rules)
                  "${slot}: no root-only upload spool directory";
                {
                  hook = guest.nix.settings.post-build-hook;
                  nix = guest.nix.package;
                }
              ) guests;
              # Most slots share one hook store path: test each distinct hook once.
              uniqueHooks =
                lib.mapAttrsToList
                  (_: group: {
                    inherit (lib.head group) hook nix;
                    slots = map (h: h.slot) group;
                  })
                  (
                    lib.groupBy (h: builtins.unsafeDiscardStringContext h.hook) (
                      lib.mapAttrsToList (slot: h: h // { inherit slot; }) hooks
                    )
                  );
              largeSlot = nodeHosts.luna.services.imperium.forgejoEphemeral.internal.slots.luna-eph-1;
              workflow = builtins.path {
                path = self + "/.forgejo/workflows/machines.yml";
                name = "machines.yml";
              };
            in
            assert lib.assertMsg (lib.all (slot: builtins.hasAttr slot hooks) [
              "ryza-eph-1"
              "luna-eph-1"
            ]) "upload-spool: expected ryza-eph-1 and luna-eph-1 among the trusted guests";
            # The hook parses `nix path-info --size` as verified on Nix 2.35 (one
            # `<path>\t<bytes>` line per path, both space-padded). A Nix bump fails here:
            # re-check that format against the real binary, then widen the prefix.
            assert lib.all (
              h:
              lib.assertMsg (lib.hasPrefix "2.35." h.nix.version) "upload-spool: ${lib.concatStringsSep " " h.slots} run Nix ${h.nix.version}; re-verify the path-info --size format push-to-ncps parses"
            ) uniqueHooks;
            # Each hook also runs against a stub nix: one log line per push for success,
            # failure and timeout, and never a secret (HOM-28).
            pkgs.runCommand "forgejo-ephemeral-upload-spool" { nativeBuildInputs = [ pkgs.yq-go ]; } ''
              set -euo pipefail
              ${lib.concatMapStrings (h: ''
                echo "${lib.concatStringsSep " " h.slots}: ${h.hook}"
                grep -qxF 'spool=${spool}' ${h.hook}
                grep -qF 'export TMPDIR=$tmp' ${h.hook}
                grep -qF 'rm -rf -- "$tmp"' ${h.hook}
                grep -qF 'push-to-ncps: warning: $spool is unusable' ${h.hook}
                grep -qxF 'limit=1800' ${h.hook}
                grep -qF 'sizes=$("$t" -k 2 10 ${h.nix}/bin/nix ' ${h.hook}
                grep -qF '"$t" -k 30 "$limit" \' ${h.hook}
                grep -qF 'upload?compression=zstd&parallel-compression=true&secret-key=$key' ${h.hook}
                grep -qxF 'console=/dev/console' ${h.hook}
                grep -qF '"$t" -k 2 5 ' ${h.hook}
                grep -qF -e "-c '[[ -c \$1 ]] && printf \"%s\\n\" \"\$2\" >>\"\$1\"'" ${h.hook}
                bash ${../rites/_forgejo-ephemeral-push-log-test.sh} ${h.hook} ${h.nix}
              '') uniqueHooks}
              timeout=$(yq '.jobs.build."timeout-minutes"' ${workflow})
              runsOn=$(yq '.jobs.build."runs-on"' ${workflow})
              echo "machines.yml build: timeout-minutes=$timeout runs-on=$runsOn large runnerMinutes=${toString largeSlot.runnerMinutes}"
              [[ $runsOn == nix-machines ]]
              (( timeout <= ${toString largeSlot.runnerMinutes} - 10 ))
              touch "$out"
            '';
          # Slow slot readers vs. ncps (docs/manual.md "Lessons from the luna canary"):
          # Cerberus's rendered Caddyfile, adapted by its own Caddy (with the
          # DNS plugin), gives every HTTP server the write_idle set in
          # machines/cerberus/proxy.nix (whole minutes, at least 30), not
          # Caddy's 1-minute default. Dummy env values: adapt only parses.
          cerberus-caddy-write-idle =
            let
              caddy = self.nixosConfigurations.cerberus.config.services.caddy;
              minutes = builtins.match ".*write_idle ([0-9]+)m\n.*" caddy.globalConfig;
              nanoseconds = lib.toInt (lib.head minutes) * 60 * 1000 * 1000 * 1000;
            in
            assert lib.assertMsg (
              minutes != null
            ) "cerberus-caddy-write-idle: no `write_idle <n>m` line in Cerberus's Caddy globalConfig";
            assert lib.assertMsg (lib.toInt (lib.head minutes) >= 30)
              "cerberus-caddy-write-idle: write_idle below 30m (docs/manual.md \"Lessons from the luna canary\")";
            pkgs.runCommand "cerberus-caddy-write-idle" { nativeBuildInputs = [ pkgs.jq ]; } ''
              set -euo pipefail
              export CLOUDFLARE_API_TOKEN=x CLOUDFLARE_API_TOKEN_KEKSIC=x LAB_DOMAIN=example.org
              ${lib.getExe caddy.package} adapt --adapter caddyfile --config ${caddy.configFile} > adapted.json
              jq -c '.apps.http.servers | map_values({listen, write_idle_timeout})' adapted.json
              jq -e '.apps.http.servers | length > 0 and all(.[]; .write_idle_timeout == ${toString nanoseconds})' adapted.json
              touch "$out"
            '';
          # HOM-65 step 3: Cerberus's Caddy guard with sccacheCiRo enabled. Adapts
          # Cerberus's real Caddyfile and sends real raw HTTP requests (no client
          # path normalization) from distinct loopback source IPs representing
          # trusted CI, untrusted CI, and non-CI clients.
          cerberus-caddy-sccache-ro =
            let
              roKeyId = "GK" + lib.concatStrings (lib.replicate 12 "11");
              rwKeyId = "GK" + lib.concatStrings (lib.replicate 12 "22");
              roFleet = self.lib.ciDispatcher // {
                sccacheCi = true;
                sccacheCiRo = true;
                trustedJobs = true;
              };
              roCerberus =
                (self.nixosConfigurations.cerberus.extendModules {
                  specialArgs = {
                    ciDispatcher = roFleet;
                    ciSccacheRoKeyId = roKeyId;
                  };
                }).config;
              missingKeyCerberus =
                (self.nixosConfigurations.cerberus.extendModules {
                  specialArgs = {
                    ciDispatcher = roFleet;
                    ciSccacheRoKeyId = null;
                  };
                }).config;
              badKeyCerberus =
                (self.nixosConfigurations.cerberus.extendModules {
                  specialArgs = {
                    ciDispatcher = roFleet;
                    ciSccacheRoKeyId = "NOT_A_GARAGE_KEY";
                  };
                }).config;
              caddy = roCerberus.services.caddy;
              testScript = pkgs.writeText "caddy-sccache-ro-test.py" ''
                import http.client, http.server, json, os, socket, socketserver, subprocess, sys, threading, time

                caddy_bin, sccache_bin, adapted_path, trusted_src, untrusted_src, traefik_vip, ro_key, rw_key = sys.argv[1:]

                backend_hits = []
                class Backend(http.server.BaseHTTPRequestHandler):
                    def parse_request(self):
                        if not super().parse_request():
                            return False
                        backend_hits.append((self.command, self.headers.get("Host", ""), self.path))
                        return True

                    def _ok(self, method):
                        self.send_response(200)
                        self.send_header("Content-Length", "2")
                        self.end_headers()
                        if method != "HEAD":
                            self.wfile.write(b"ok")
                    def do_GET(self): self._ok("GET")
                    def do_HEAD(self): self._ok("HEAD")
                    def do_PUT(self): self._ok("PUT")
                    def do_POST(self): self._ok("POST")
                    def do_DELETE(self): self._ok("DELETE")
                    def log_message(self, *args): pass

                backend = socketserver.TCPServer(("127.0.0.1", 0), Backend)
                backend_port = backend.server_address[1]
                threading.Thread(target=backend.serve_forever, daemon=True).start()

                probe_sock = socket.socket()
                probe_sock.bind(("127.0.0.1", 0))
                caddy_port = probe_sock.getsockname()[1]
                probe_sock.close()

                with open(adapted_path) as f:
                    cfg = json.load(f)

                # Verify rule ordering on the s3 vhost: invoke stygies-access MUST run before handle routes.
                servers = cfg["apps"]["http"]["servers"]
                s3_host = "s3.main.garage.noosphere.uk"
                capture_host = "127.0.0.1"
                found_s3 = False
                for srv in servers.values():
                    for route in srv.get("routes", []):
                        hosts = [h for m in route.get("match", []) for h in m.get("host", [])]
                        if s3_host in hosts:
                            found_s3 = True
                            subroutes = route["handle"][0]["routes"]
                            assert subroutes[0]["handle"][0] == {"handler": "invoke", "name": "stygies-access"}, subroutes[0]
                            assert len(subroutes) == 4, subroutes
                assert found_s3, "s3 vhost not found in adapted Caddy config"

                TRUSTED_IP = "127.0.0.10"
                UNTRUSTED_IP = "127.0.0.20"
                NON_CI_IP = "127.0.0.30"

                def rewrite(node):
                    if isinstance(node, list):
                        return [rewrite(x) for x in node]
                    if isinstance(node, dict):
                        out = {}
                        for k, v in node.items():
                            if k == "ranges" and isinstance(v, list):
                                out[k] = [
                                    TRUSTED_IP if x == trusted_src else (UNTRUSTED_IP if x == untrusted_src else x)
                                    for x in v
                                ]
                            elif k == "host" and s3_host in v:
                                # Let the signed loopback request keep its original Host and all other bytes.
                                out[k] = [*v, capture_host]
                            elif k == "dial" and v == f"{traefik_vip}:443":
                                out[k] = f"127.0.0.1:{backend_port}"
                            elif k == "transport" and isinstance(v, dict) and v.get("protocol") == "http":
                                out[k] = {"protocol": "http"}
                            else:
                                out[k] = rewrite(v)
                        return out
                    return node

                cfg = rewrite(cfg)
                cfg["admin"] = {"disabled": True}
                cfg.pop("logging", None)
                cfg["apps"].pop("tls", None)
                for srv in cfg["apps"]["http"]["servers"].values():
                    srv["listen"] = [f"127.0.0.1:{caddy_port}"]
                    srv["automatic_https"] = {"disable": True}
                    srv.pop("tls_connection_policies", None)
                    srv.pop("logs", None)

                run_cfg = os.path.join(os.environ["TMPDIR"], "caddy-run.json")
                with open(run_cfg, "w") as f:
                    json.dump(cfg, f)

                caddy_env = os.environ.copy()
                caddy_env["HOME"] = os.environ["TMPDIR"]
                caddy_env["XDG_DATA_HOME"] = os.environ["TMPDIR"]
                caddy_env["XDG_CONFIG_HOME"] = os.environ["TMPDIR"]
                proc = subprocess.Popen(
                    [caddy_bin, "run", "--config", run_cfg],
                    env=caddy_env,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                )
                try:
                    for _ in range(50):
                        if proc.poll() is not None:
                            raise RuntimeError(f"caddy exited {proc.returncode}: {proc.stderr.read()}")
                        try:
                            with socket.create_connection(("127.0.0.1", caddy_port), timeout=0.2):
                                break
                        except OSError:
                            time.sleep(0.1)
                    else:
                        proc.terminate()
                        raise RuntimeError(f"caddy did not start listening: {proc.stderr.read()}")

                    def send_request(src_ip, req):
                        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
                            s.bind((src_ip, 0))
                            s.settimeout(3)
                            s.connect(("127.0.0.1", caddy_port))
                            s.sendall(req)
                            with http.client.HTTPResponse(s) as resp:
                                resp.begin()
                                return resp.status

                    def raw_request(src_ip, method, raw_target, host, auth_headers, extra_headers=()):
                        lines = [
                            f"{method} {raw_target} HTTP/1.1",
                            f"Host: {host}",
                            "Connection: close",
                        ]
                        lines.extend(f"Authorization: {h}" for h in auth_headers)
                        lines.extend(extra_headers)
                        req = ("\r\n".join(lines) + "\r\n\r\n").encode("ascii")
                        return send_request(src_ip, req)

                    ro_auth = f"AWS4-HMAC-SHA256 Credential={ro_key}/20261207/main/s3/aws4_request, SignedHeaders=host, Signature={'0'*64}"
                    rw_auth = f"AWS4-HMAC-SHA256 Credential={rw_key}/20261207/main/s3/aws4_request, SignedHeaders=host, Signature={'0'*64}"

                    cases = [
                        # Untrusted CI with RO key: narrow GET/HEAD /sccache-ci/<object> allowed
                        (UNTRUSTED_IP, "GET", "/sccache-ci/.sccache_check", s3_host, [ro_auth], {200}),
                        (UNTRUSTED_IP, "GET", "/sccache-ci/a/b/c/deadbeef", s3_host, [ro_auth], {200}),
                        (UNTRUSTED_IP, "HEAD", "/sccache-ci/.sccache_check", s3_host, [ro_auth], {200}),
                        # Untrusted CI listing, traversal, encoding, other buckets, write methods -> DENIED
                        (UNTRUSTED_IP, "GET", "/sccache-ci?list-type=2", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "GET", "/sccache-ci/?list-type=2", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "GET", "/sccache-ci/", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "HEAD", "/sccache-ci", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "HEAD", "/sccache-ci/", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "GET", "/sccache-ci//a", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "GET", "//sccache-ci/a", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "GET", "/sccache-ci/%2fa", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "GET", "/sccache-ci/./a", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "GET", "/sccache-ci/x/../a", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "GET", "/sccache-ci/%2e%2e/sccache/a", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "GET", "/other/../sccache-ci/x", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "GET", "/sccache/a/b/c/deadbeef", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "PUT", "/sccache-ci/a/b/c/deadbeef", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "POST", "/sccache-ci/a/b/c/deadbeef", s3_host, [ro_auth], {403}),
                        (UNTRUSTED_IP, "DELETE", "/sccache-ci/a/b/c/deadbeef", s3_host, [ro_auth], {403}),
                        # Untrusted CI auth & host checks: missing auth, RW key, duplicate auth, other hosts -> 403
                        (UNTRUSTED_IP, "GET", "/sccache-ci/.sccache_check", s3_host, [], {403}),
                        (UNTRUSTED_IP, "GET", "/sccache-ci/.sccache_check", s3_host, [rw_auth], {403}),
                        (UNTRUSTED_IP, "GET", "/sccache-ci/.sccache_check", s3_host, [ro_auth, rw_auth], {403}),
                        (UNTRUSTED_IP, "GET", "/sccache-ci/.sccache_check", "harbor.noosphere.uk", [ro_auth], {403}),
                        (UNTRUSTED_IP, "GET", "/sccache-ci/.sccache_check", "ntfy.ugalabugala.org", [ro_auth], {403}),
                        (UNTRUSTED_IP, "GET", "/v2/", "zot.noosphere.uk", [], {403}),
                        # Trusted CI: full S3, Harbor and zot still allowed
                        (TRUSTED_IP, "GET", "/sccache-ci/.sccache_check", s3_host, [rw_auth], {200}),
                        (TRUSTED_IP, "PUT", "/sccache-ci/a/b/c/deadbeef", s3_host, [rw_auth], {200}),
                        (TRUSTED_IP, "GET", "/sccache-ci?list-type=2", s3_host, [rw_auth], {200}),
                        (TRUSTED_IP, "GET", "/v2/", "harbor.noosphere.uk", [], {200}),
                        (TRUSTED_IP, "GET", "/v2/", "zot.noosphere.uk", [], {200}),
                        # Non-CI source (LAN/VPN/Stygies): still 403 on S3 vhost
                        (NON_CI_IP, "GET", "/sccache-ci/.sccache_check", s3_host, [ro_auth], {403}),
                        (NON_CI_IP, "GET", "/sccache-ci/.sccache_check", s3_host, [rw_auth], {403}),
                    ]

                    expected_200 = sum(1 for c in cases if 200 in c[5])
                    for src_ip, method, path, host, auths, want in cases:
                        code = raw_request(src_ip, method, path, host, auths)
                        assert code in want, f"{src_ip} {method} {host}{path} auth={len(auths)}: got {code}, want {want}"
                    assert len(backend_hits) == expected_200, f"backend saw {len(backend_hits)} hits, expected {expected_200}: {backend_hits}"
                    print(f"cerberus-caddy-sccache-ro: all {len(cases)} HTTP cases passed ({expected_200} proxied, {len(cases) - expected_200} denied)")

                    obj = "/sccache-ci/a/b/c/x"
                    presigned = (
                        f"{obj}?X-Amz-Algorithm=AWS4-HMAC-SHA256"
                        f"&X-Amz-Credential={ro_key}/20261207/main/s3/aws4_request&X-Amz-Signature={'0'*64}"
                    )
                    denied = [
                        (f"{obj}?versionId=1", [ro_auth]),
                        (f"{obj}?acl", [ro_auth]),
                        (f"{obj}?uploads", [ro_auth]),
                        (presigned, []),
                        (presigned, [ro_auth]),
                        (f"https://{s3_host}/sccache-ci/x", [ro_auth]),
                    ]
                    for target, auth in denied:
                        before = len(backend_hits)
                        code = raw_request(UNTRUSTED_IP, "GET", target, s3_host, auth)
                        hits = backend_hits[before:]
                        assert (code, hits) == (403, []), f"{target} auth={len(auth)}: {code}, {hits}"
                    print(f"cerberus-caddy-sccache-ro: {len(denied)} query and absolute-form cases denied with no backend hits")

                    neutralized = [
                        (f"{s3_host}:443", (), {200}),
                        (s3_host.upper(), (), {200}),
                        (s3_host, ("X-HTTP-Method-Override: PUT",), {200, 403}),
                    ]
                    for host, headers, want in neutralized:
                        before = len(backend_hits)
                        code = raw_request(UNTRUSTED_IP, "GET", obj, host, [ro_auth], headers)
                        hits = [(method, path) for method, _, path in backend_hits[before:]]
                        expected = [("GET", obj)] if code == 200 else []
                        assert code in want and hits == expected, f"{host} {headers}: {code}, {hits}; expected {want}, {expected}"
                        print(f"cerberus-caddy-sccache-ro: {host} {headers}: {code}, backend {hits}")

                    captured = []
                    class Capture(socketserver.StreamRequestHandler):
                        def handle(self):
                            lines = []
                            while line := self.rfile.readline():
                                lines.append(line)
                                if line == b"\r\n":
                                    captured.append(b"".join(lines))
                                    self.wfile.write(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                                    return

                    # Capture sccache's real S3 startup GET, then replay it without
                    # reserializing any headers and from the untrusted source address.
                    with socketserver.TCPServer((capture_host, 0), Capture) as capture:
                        threading.Thread(target=capture.serve_forever, daemon=True).start()
                        try:
                            for mode, key, secret, want in (("RO", ro_key, "1"*64, 200), ("RW", rw_key, "2"*64, 403)):
                                captured.clear()
                                env = {
                                    "HOME": os.environ["TMPDIR"],
                                    "TMPDIR": os.environ["TMPDIR"],
                                    "SCCACHE_SERVER_UDS": os.path.join(os.environ["TMPDIR"], f"sccache-{mode}.sock"),
                                    "SCCACHE_BUCKET": "${self.lib.sccacheCiKey.bucket}",
                                    "SCCACHE_ENDPOINT": f"http://{capture_host}:{capture.server_address[1]}",
                                    "SCCACHE_REGION": "${self.lib.sccacheCiKey.region}",
                                    "SCCACHE_S3_ENABLE_VIRTUAL_HOST_STYLE": "false",
                                    "SCCACHE_S3_RW_MODE": "READ_ONLY",
                                    "AWS_ACCESS_KEY_ID": key,
                                    "AWS_SECRET_ACCESS_KEY": secret,
                                }
                                subprocess.run([sccache_bin, "--start-server"], env=env, check=True, timeout=15)
                                try:
                                    assert len(captured) == 1, f"{mode}: expected one sccache startup request, got {len(captured)}"
                                    req = captured[0]
                                    assert req.startswith(b"GET /sccache-ci/.sccache_check HTTP/1.1\r\n"), f"{mode}: {req!r}"
                                    assert f"Credential={key}/".encode("ascii") in req, f"{mode}: wrong signing key"
                                    before = len(backend_hits)
                                    code = send_request(UNTRUSTED_IP, req)
                                    hits = backend_hits[before:]
                                    expected = [("GET", capture_host, "/sccache-ci/.sccache_check")] if want == 200 else []
                                    assert (code, hits) == (want, expected), f"{mode} sccache request: {code}, {hits}; expected {want}, {expected}"
                                    print(f"cerberus-caddy-sccache-ro: sccache {mode} startup GET: {code}, backend {hits}")
                                finally:
                                    subprocess.run([sccache_bin, "--stop-server"], env=env, check=True, timeout=5, stdout=subprocess.DEVNULL)
                        finally:
                            capture.shutdown()
                finally:
                    proc.terminate()
                    proc.wait(timeout=5)
                    backend.shutdown()
              '';
            in
            assert lib.all (a: a.assertion) roCerberus.assertions;
            assert lib.any (
              a: !a.assertion && lib.hasInfix "cerberus proxy: dispatcher.sccacheCiRo requires" a.message
            ) missingKeyCerberus.assertions;
            assert lib.any (
              a: !a.assertion && lib.hasInfix "cerberus proxy: dispatcher.sccacheCiRo requires" a.message
            ) badKeyCerberus.assertions;
            pkgs.runCommand "cerberus-caddy-sccache-ro"
              {
                nativeBuildInputs = [
                  pkgs.python3
                  pkgs.jq
                ];
              }
              ''
                set -euo pipefail
                export CLOUDFLARE_API_TOKEN=x CLOUDFLARE_API_TOKEN_KEKSIC=x LAB_DOMAIN=ugalabugala.org
                ${lib.getExe caddy.package} adapt --adapter caddyfile --config ${caddy.configFile} > adapted.json
                python3 ${testScript} ${lib.getExe caddy.package} ${lib.getExe pkgs.sccache} adapted.json \
                  ${self.lib.lan.ryza-eph-trusted} ${self.lib.lan.ryza-eph} ${self.lib.vips.traefik} \
                  ${roKeyId} ${rwKeyId}
                touch "$out"
              '';
          # Every lab Caddy vhost (`<sub>.{$LAB_DOMAIN}`, on any machine) is on
          # a tile on the Glance Services page: some machine's `imperium.dashboard` entry
          # (modules/rites/dashboard.nix) or a device entry (glances/_devices.nix)
          # links to that host, or it is listed in `ignoredVhosts`. Checked at
          # eval; the derivation only marks success.
          homelab-dashboard-coverage =
            let
              cartographa = import ../cartographa/_cartographa.nix;
              labDomain = cartographa.lab.domain;
              labPlaceholder = "{$LAB_DOMAIN}";

              # Redirects or aliases with no page of their own.
              ignoredVhosts = [
                # The cluster ingress lists Tautulli.
                "tautulli"
                # 307 to kaneo.noosphere.uk, which the Services page lists.
                "kaneo"
                # The cluster ingress lists Memos.
                "memos"
                # The cluster ingress lists DAViCal; this is its legacy proxy.
                "dav"
              ];

              machines = lib.attrValues self.nixosConfigurations;

              # Same parsing as modules/rites/blocky.nix.
              stripScheme = n: lib.removePrefix "https://" (lib.removePrefix "http://" n);
              labVhosts = lib.unique (
                map (n: lib.removeSuffix ".${labPlaceholder}" (stripScheme n)) (
                  lib.filter (n: lib.hasSuffix ".${labPlaceholder}" (stripScheme n)) (
                    lib.concatMap (m: lib.attrNames (m.config.services.caddy.virtualHosts or { })) machines
                  )
                )
              );

              urlHost = url: lib.head (builtins.match "https?://([^/:]+).*" url);
              entries =
                lib.concatMap (m: lib.attrValues (m.config.imperium.dashboard or { })) machines
                ++ lib.attrValues (
                  import ../taghmata/nixidy/apps/augur/glances/_devices.nix { inherit cartographa; }
                );
              covered = map (e: urlHost e.url) entries;

              missing = lib.filter (
                sub: !(lib.elem sub ignoredVhosts) && !(lib.elem "${sub}.${labDomain}" covered)
              ) labVhosts;
            in
            assert lib.assertMsg (missing == [ ])
              "homelab-dashboard-coverage: lab vhosts with no Glance Services tile: ${lib.concatStringsSep ", " missing}. Declare `imperium.dashboard.<name>` next to the vhost (modules/rites/dashboard.nix), or add it to ignoredVhosts here.";
            pkgs.runCommand "homelab-dashboard-coverage" { } ''
              echo "lab vhosts: ${lib.concatStringsSep " " labVhosts}"
              touch "$out"
            '';
          # Garage joins a matching rule's AllowedOrigins into one header.
          # Kaneo's attachment bucket must allow only its serving origin.
          kaneo-cors-one-origin-per-rule =
            let
              origin = "https://kaneo.${config.noosphere.domain}";
              job = "${self}/modules/noosphere/taghmata/nixidy/manifests/prod/kaneo/Job-kaneo-s3-cors.yaml";
            in
            pkgs.runCommand "kaneo-cors-one-origin-per-rule"
              {
                nativeBuildInputs = [
                  pkgs.jq
                  pkgs.yq-go
                ];
              }
              ''
                set -euo pipefail
                yq -r '.spec.template.spec.containers[0].args as $a
                  | $a[($a | to_entries | map(select(.value == "--cors-configuration")) | .[0].key) + 1]' \
                  ${job} | jq -e --arg origin ${lib.escapeShellArg origin} \
                  '.CORSRules | map(.AllowedOrigins) == [[$origin]]'
                touch "$out"
              '';
          # SABnzbd's init script, as rendered, under busybox like the init
          # container: the keys it owns are replaced in place when present,
          # inserted under [misc] when absent, a second run changes nothing, and
          # with no INI it does nothing (docs/manual.md "SABnzbd behind Traefik
          # (HOM-261)").
          sabnzbd-init-config =
            let
              host = "sab.${config.noosphere.domain}";
              configMap = "${self}/modules/noosphere/taghmata/nixidy/manifests/prod/sabnzbd/ConfigMap-sabnzbd-init.yaml";
              key = "fixture-key";
            in
            pkgs.runCommand "sabnzbd-init-config" { nativeBuildInputs = [ pkgs.yq-go ]; } ''
              set -euo pipefail
              yq -r '.data["init-config.sh"]' ${configMap} > init.sh

              # Like the init container: busybox sh, grep and sed only.
              run() {
                env -i PATH=${pkgs.busybox}/bin SABNZBD_INI="$1" SABNZBD_API_KEY=${key} \
                  ${pkgs.busybox}/bin/sh init.sh
              }
              # Patch $1.ini, compare with $1.expected, then again after a second run.
              case_() {
                run "$PWD/$1.ini"
                diff -u "$1.expected" "$1.ini"
                run "$PWD/$1.ini"
                diff -u "$1.expected" "$1.ini"
              }

              # An INI from an older SABnzbd: every key present, XFF off, the
              # empty list as configobj writes it.
              cat > present.ini <<'EOF'
              __version__ = 19
              [misc]
              host_whitelist = old.example,
              verify_xff_header = 0
              api_key = minted-in-the-ui
              xff_trusted_hosts = ,
              port = 8080
              [servers]
              [[news.example]]
              host = news.example
              EOF
              cat > present.expected <<'EOF'
              __version__ = 19
              [misc]
              host_whitelist = ${host}
              verify_xff_header = 1
              api_key = ${key}
              xff_trusted_hosts = 10.42.0.0/16
              port = 8080
              [servers]
              [[news.example]]
              host = news.example
              EOF
              case_ present

              # None of the keys: each goes in right after [misc], so the last
              # patch comes first; the next section is untouched.
              cat > absent.ini <<'EOF'
              __version__ = 19
              [misc]
              port = 8080
              [servers]
              [[news.example]]
              host = news.example
              EOF
              cat > absent.expected <<'EOF'
              __version__ = 19
              [misc]
              xff_trusted_hosts = 10.42.0.0/16
              verify_xff_header = 1
              api_key = ${key}
              host_whitelist = ${host}
              port = 8080
              [servers]
              [[news.example]]
              host = news.example
              EOF
              case_ absent

              # First start: SABnzbd has not written its INI yet.
              mkdir fresh
              run "$PWD/fresh/sabnzbd.ini"
              [ -z "$(ls -A fresh)" ]

              touch "$out"
            '';
          # The backups (docs/manual.md "Backups"): client job, staging helpers, the NAS's
          # forced command and the Koofr sync, in VMs.
          borgbackup = import ../rites/_borgbackup-test.nix { flake = self; };
          # terra's garage-backup metadata staging (HOM-251) on fake local-path trees.
          garage-meta-stage = import ../rites/_garage-meta-stage-test.nix { inherit pkgs; };
          # Also: the slot traffic limits (tc on the tap, both ways) and
          # forgejo.slice's CPU weight on every slot host (2026-11-30 incident).
          forgejo-ephemeral-node-firewall = import ../rites/_forgejo-ephemeral-node-firewall-test.nix {
            inherit
              self
              pkgs
              lib
              nodeHosts
              ;
          };
          # The node slot write limit (io.max) on a node's ext4 storage, and a
          # live switch applying it and forgejo.slice's weight (none on Ryza).
          forgejo-ephemeral-slot-io = import ../rites/_forgejo-ephemeral-slot-io-test.nix {
            inherit self pkgs lib;
          };
          # The Obsidian agent vault daemons (HOM-53), against a CouchDB set up
          # like the cluster's, with a second livesync-cli as the devices.
          obsidian-vaults = import ../rites/obsidian-vaults/_test.nix {
            inherit self pkgs lib;
          };
          # The OpenRig guest on the store package: two daemon starts over
          # read-only sources, `rig doctor`, and the version gate's refusal,
          # override and backups (docs/manual.md "OpenRig").
          openrig-guest = import ../rites/_openrig-test.nix {
            inherit self pkgs lib;
          };
          # The shared duplicate-address probe against scripted arping output
          # (iputils' format): only this host's physical NICs (luna's enp2s0,
          # any state) are excused, and only while the address is configured
          # here; a blind second probe is inconclusive; anything else or
          # anything unreadable is a conflict.
          forgejo-ephemeral-address-probe =
            let
              address = self.lib.lan.luna-eph;
              fakeArping = pkgs.writeShellScript "fake-arping" ''
                printf 'arping %s\n' "$*" >> "$PROBE_LOG"
                if [[ "$1" == -D ]]; then stage=1; else stage=2; fi
                out=PROBE_OUT$stage
                status=PROBE_STATUS$stage
                [[ -z "''${!out:-}" ]] || printf '%s\n' "''${!out}"
                exit "''${!status:-0}"
              '';
              # Luna's shape: two physical NICs (one down, one a bridge port),
              # the dummy, a Calico veth and a slot tap.
              links = builtins.toJSON [
                {
                  ifname = "lo";
                  link_type = "loopback";
                  address = "00:00:00:00:00:00";
                }
                {
                  ifname = "enp1s0";
                  link_type = "ether";
                  address = "78:55:36:05:35:86";
                }
                {
                  ifname = "enp2s0";
                  link_type = "ether";
                  address = "78:55:36:05:35:8a";
                }
                {
                  ifname = "enp3s0";
                  link_type = "ether";
                  address = "78:55:36:05:35:8b";
                  operstate = "DOWN";
                }
                {
                  ifname = "enp4s0";
                  link_type = "ether";
                  address = "78:55:36:05:35:8c";
                  linkinfo.info_slave_kind = "bridge";
                }
                {
                  ifname = "dummy-ci-snat";
                  link_type = "ether";
                  address = "9a:3c:5e:11:22:33";
                  linkinfo.info_kind = "dummy";
                }
                {
                  ifname = "cali0";
                  link_type = "ether";
                  address = "ee:ee:ee:ee:ee:ee";
                  linkinfo.info_kind = "veth";
                }
                {
                  ifname = "vm-eph-1";
                  link_type = "ether";
                  address = "02:00:00:c1:00:02";
                  linkinfo.info_kind = "tun";
                }
              ];
              fakeIp = pkgs.writeShellScript "fake-ip" ''
                printf 'ip %s\n' "$*" >> "$PROBE_LOG"
                case "$*" in
                  "-d -j link show")
                    [[ -z "''${PROBE_LINKS_FAIL:-}" ]] || exit 1
                    printf '%s\n' ${lib.escapeShellArg links}
                    ;;
                  "-4 -o address show to ${address}/32")
                    [[ -z "''${PROBE_ADDRESS_FAILS:-}" ]] || exit 1
                    [[ -n "''${PROBE_NOT_CONFIGURED:-}" ]] || echo "5: dummy-ci-snat    inet ${address}/32 scope global dummy-ci-snat"
                    ;;
                  *) exit 2 ;;
                esac
              '';
              probe = lib.getExe (
                import ../rites/_address-probe.nix {
                  inherit lib pkgs;
                  tools = {
                    arping = "${fakeArping}";
                    ip = "${fakeIp}";
                  };
                }
              );
            in
            pkgs.runCommand "forgejo-ephemeral-address-probe" { } ''
              set -euo pipefail
              export PROBE_LOG="$TMPDIR/probe.log"
              stage1="arping -D -c 2 -w 3 -I enp1s0 ${address}"
              lookup=$'ip -d -j link show\nip -4 -o address show to ${address}/32'
              stage2="arping -b -w 3 -s 0.0.0.0 -I enp1s0 ${address}"
              reply() { printf 'Unicast reply from ${address} [%s]  0.612ms\n' "$@"; }
              # output [-s SENT] MAC...: arping's report of these replies.
              output() {
                local sent=3
                if [[ "''${1:-}" == -s ]]; then
                  sent=$2
                  shift 2
                fi
                printf 'ARPING ${address} from 0.0.0.0 enp1s0\n'
                (( $# == 0 )) || reply "$@"
                printf 'Sent %d probes (%d broadcast(s))\nReceived %d response(s)\n' "$sent" "$sent" "$#"
              }
              flux=78:55:36:05:35:8A
              foreign=11:22:33:44:55:66
              # expect STATUS LOG-LINES...: run the probe with the PROBE_* env set;
              # the tool calls must be exactly these.
              expect() {
                local want=$1 status=0
                shift
                : > "$PROBE_LOG"
                ${probe} enp1s0 ${address} 2> err || status=$?
                if [[ $status != "$want" ]]; then
                  echo "expected exit $want, got $status" >&2
                  cat err >&2
                  exit 1
                fi
                printf '%s\n' "$@" | diff - "$PROBE_LOG"
              }
              # local_first MAC STATUS [OUTPUT...]: stage 1 answered by MAC, stage 2 by OUTPUT.
              local_first() {
                local first=$1 want=$2
                shift 2
                PROBE_STATUS1=1 PROBE_OUT1=$(output "$first") PROBE_STATUS2=''${PROBE_STATUS2:-0} PROBE_OUT2=$(output "$@") \
                  expect "$want" "$stage1" "$lookup" "$stage2"
              }
              unset PROBE_OUT1 PROBE_OUT2 PROBE_STATUS1 PROBE_STATUS2

              # No reply: free after the single RFC 5227 probe, silently.
              PROBE_STATUS1=0 expect 0 "$stage1"
              [[ ! -s err ]]
              # A foreign reply: conflict at once.
              PROBE_STATUS1=1 PROBE_OUT1=$(output $foreign) expect 1 "$stage1" "$lookup"
              grep -F "duplicate-address probe for ${address} on enp1s0: reply from foreign $foreign; conflict" err
              # The incident: enp2s0 answers (upper-case hex, as arping prints),
              # then only it answers the exhaustive probe. Free, and logged.
              local_first $flux 0 $flux $flux $flux
              grep -F "reply from this host's own enp2s0 (78:55:36:05:35:8a), ARP flux; probing for other replies" err
              grep -F "only this host's own interfaces answer enp2s0 (78:55:36:05:35:8a); address free" err
              # A down NIC and a bridge port are physical too.
              local_first 78:55:36:05:35:8b 0 78:55:36:05:35:8b 78:55:36:05:35:8c
              grep -F "only this host's own interfaces answer enp3s0 (78:55:36:05:35:8b) enp4s0 (78:55:36:05:35:8c); address free" err
              # enp2s0 answers first, a foreign holder answers the second probe: conflict.
              local_first $flux 1 $flux $foreign $flux
              grep -F "reply from foreign $foreign; conflict" err
              if grep -F "address free" err; then exit 1; fi
              # Virtual interfaces are not excused: the dummy, Calico's shared
              # MAC, a slot tap. Nor is a physical NIC for an address not here.
              for mac in 9a:3c:5e:11:22:33 ee:ee:ee:ee:ee:ee 02:00:00:c1:00:02; do
                PROBE_STATUS1=1 PROBE_OUT1=$(output $mac) expect 1 "$stage1" "$lookup"
                grep -F "reply from $mac on this host's virtual" err
              done
              PROBE_NOT_CONFIGURED=1 PROBE_STATUS1=1 PROBE_OUT1=$(output $flux) expect 1 "$stage1" "$lookup"
              grep -F "reply from this host's own enp2s0 (78:55:36:05:35:8a), but ${address} is not configured here; conflict" err
              # A blind second probe is inconclusive (2), never free: nothing
              # sent, no reply at all, or not the stage-1 NIC again.
              local_first $flux 2 -s 0 $flux
              grep -F "the second probe sent nothing; inconclusive" err
              PROBE_STATUS2=1 local_first $flux 2
              grep -F "this host's 78:55:36:05:35:8a answered the first probe but not the second; inconclusive" err
              local_first $flux 2 78:55:36:05:35:8b
              grep -F "answered the first probe but not the second; inconclusive" err
              # Unreadable: a reply without a MAC, one for another address, or more
              # responses counted than printed. Each is a conflict.
              PROBE_STATUS1=1 PROBE_OUT1=$(output "?" | sed 's/\[?\]/[incomplete]/') expect 1 "$stage1" "$lookup"
              grep -F "unreadable reply (received 1, 1 reply line(s), 0 MAC(s)); conflict" err
              PROBE_STATUS1=1 PROBE_OUT1=$(output $flux | sed 's/from ${lib.escapeRegex address} /from 192.168.1.9 /') expect 1 "$stage1" "$lookup"
              grep -F "unreadable reply" err
              PROBE_STATUS1=1 PROBE_OUT1=$(output $flux) PROBE_STATUS2=0 PROBE_OUT2=$(output $flux $flux | sed 's/Received 2/Received 3/') \
                expect 1 "$stage1" "$lookup" "$stage2"
              grep -F "unreadable reply (received 3, 2 reply line(s), 2 MAC(s)); conflict" err
              # A failing probe or lookup is an error (2), never "free" or "conflict".
              PROBE_STATUS1=2 expect 2 "$stage1"
              grep -F "arping failed (exit 2)" err
              PROBE_STATUS1=1 PROBE_OUT1=$(output $flux) PROBE_STATUS2=2 expect 2 "$stage1" "$lookup" "$stage2"
              grep -F "arping failed (exit 2)" err
              PROBE_LINKS_FAIL=1 PROBE_STATUS1=1 PROBE_OUT1=$(output $flux) expect 2 "$stage1" "ip -d -j link show"
              grep -F "cannot list this host's interfaces" err
              PROBE_ADDRESS_FAILS=1 PROBE_STATUS1=1 PROBE_OUT1=$(output $flux) expect 2 "$stage1" "$lookup"
              grep -F "cannot list this host's addresses" err
              status=0
              ${probe} enp1s0 2> err || status=$?
              [[ $status == 2 ]] && grep -F usage err
              touch "$out"
            '';
          forgejo-ephemeral-ssh =
            let
              inherit (self.nixosConfigurations) ryza cerberus;
              inherit (self.lib) ciDispatcher;
              local = fixtureRyza.extendModules {
                specialArgs.ciDispatcher = ciDispatcher // {
                  remote = false;
                  trustedJobs = false;
                  takeover = false;
                };
              };
              fixture =
                fleet: slots:
                let
                  inherit (fleet) host trustedJobs;
                  specialArgs = {
                    ciDispatcher = fleet;
                    ciSlots = slots;
                    ciNodes = historical.nodes;
                    ciMachinesWorkflow = preLargeMachines;
                  };
                  egressOn = slots.ryza.egress.trusted != null;
                  # The guard's Caddy, wherever the dispatcher runs (docs/manual.md "Trusted slot egress").
                  guard =
                    (self.nixosConfigurations.${self.lib.ciGuard}.extendModules { inherit specialArgs; }).config;
                  caddy = guard.services.caddy.extraConfig;
                  pins = [
                    "forge.ugalabugala.org"
                    "ncps.noosphere.uk"
                    "forge.noosphere.uk"
                  ];
                  trustedPins = [
                    "s3.main.garage.noosphere.uk"
                    "harbor.noosphere.uk"
                    "zot.noosphere.uk"
                    "ntfy.ugalabugala.org"
                  ];
                  untrustedMatcher = lib.concatStringsSep "\n" [
                    "  @blockedEphemeral {"
                    "    remote_ip ${self.lib.lan.ryza-eph}"
                    "    not host forge.{$LAB_DOMAIN} ncps.noosphere.uk forge.noosphere.uk"
                    "  }"
                    "  respond @blockedEphemeral 403"
                  ];
                  trustedMatcher = lib.concatStringsSep "\n" [
                    "  @blockedEphemeralTrusted {"
                    "    remote_ip ${self.lib.lan.ryza-eph-trusted}"
                    "    not host forge.{$LAB_DOMAIN} ncps.noosphere.uk forge.noosphere.uk s3.main.garage.noosphere.uk harbor.noosphere.uk zot.noosphere.uk ntfy.{$LAB_DOMAIN}"
                    "  }"
                    "  respond @blockedEphemeralTrusted 403"
                  ];
                  caddyNames = builtins.filter (name: name != "") (
                    lib.splitString " " (
                      builtins.replaceStrings [ "{$LAB_DOMAIN}" ] [ "ugalabugala.org" ] (
                        lib.removePrefix "    not host " (builtins.elemAt (lib.splitString "\n" trustedMatcher) 2)
                      )
                    )
                  );
                  egressName = "forgejo-ephemeral-trusted-egress@ryza-eph-1";
                  egressUnit = sc.systemd.services.${egressName} or null;
                  egressRule = "POSTROUTING -s 10.99.2.2/32 -d ${self.lib.hosts.cerberus.ip}/32 -p tcp --dport 443 -o ens18 -j SNAT --to-source ${self.lib.lan.ryza-eph-trusted}";
                  vmPre = sc.systemd.services."microvm@ryza-eph-1".serviceConfig.ExecStartPre;
                  # Every name a guest pins must be a site on the guard, with Caddy's
                  # one-label wildcards: `*.noosphere.uk` never serves s3.main.garage.….
                  vhosts = guard.services.caddy.virtualHosts;
                  siteNames = builtins.filter (name: name != "") (
                    lib.concatMap (
                      name:
                      map (
                        address:
                        let
                          bare = lib.removePrefix "https://" (lib.removePrefix "http://" address);
                        in
                        builtins.replaceStrings [ "{$LAB_DOMAIN}" ] [ "ugalabugala.org" ] (
                          builtins.head (lib.splitString ":" bare)
                        )
                      ) (lib.splitString " " (builtins.replaceStrings [ "," ] [ " " ] name))
                    ) (builtins.attrNames vhosts)
                  );
                  served =
                    pin:
                    lib.any (
                      site:
                      let
                        rest = lib.removePrefix "*" site;
                        label = lib.removeSuffix rest pin;
                      in
                      site == pin
                      || (lib.hasPrefix "*." site && lib.hasSuffix rest pin && label != "" && !(lib.hasInfix "." label))
                    ) siteNames;
                  s3Site = vhosts."s3.main.garage.noosphere.uk" or null;
                  egressInternal = internal.egress.ryza-eph-1;
                  client = self.nixosConfigurations.${host}.extendModules {
                    inherit specialArgs;
                    # Unenrolled Clan vars otherwise report /no-such-path. Use the
                    # deployed SOPS path shape without creating any secret files.
                    modules = [
                      {
                        clan.core.vars.generators = {
                          forgejo-ephemeral-ugalabugala.files.token.path = lib.mkForce "/run/secrets/vars/forgejo-ephemeral-ugalabugala/token";
                          forgejo-ephemeral-noosphere.files.token.path = lib.mkForce "/run/secrets/vars/forgejo-ephemeral-noosphere/token";
                          forgejo-slotctl-ssh.files.id_ed25519.path = lib.mkForce "/run/secrets/vars/forgejo-slotctl-ssh/id_ed25519";
                        };
                      }
                    ];
                  };
                  address = self.lib.hosts.${host}.ip;
                  # Only a public key is needed for eval; never generate a fixture var.
                  public = self.lib.vars.machine host "openssh" "ssh.id_ed25519.pub";
                  server = ryza.extendModules {
                    inherit specialArgs;
                    modules = [ { services.imperium.forgejoEphemeral.dispatcherPublicKeyFile = public; } ];
                  };
                  cc = client.config;
                  sc = server.config;
                  internal = sc.services.imperium.forgejoEphemeral.internal;
                  dispatcherVars = [
                    "forgejo-ephemeral-ugalabugala"
                    "forgejo-ephemeral-noosphere"
                    "forgejo-slotctl-ssh"
                  ];
                  keys = lib.subtractLists local.config.users.users.root.openssh.authorizedKeys.keys sc.users.users.root.openssh.authorizedKeys.keys;
                  loads = lib.concatMap (unit: lib.toList (unit.serviceConfig.LoadCredential or [ ])) (
                    builtins.attrValues sc.systemd.services
                  );
                  sopsNames = cfg: builtins.attrNames cfg.sops.secrets;
                  template = cc.systemd.services."forgejo-ephemeral-dispatcher@";
                  sandbox = template.serviceConfig;
                  unit = cc.systemd.services."forgejo-ephemeral-dispatcher@ryza-eph-1";
                  wrapper = cc.services.imperium.forgejoEphemeral.internal.sshClients.ryza;
                  vars = cc.clan.core.vars.generators;
                  cred = pattern: lib.any (lib.hasPrefix "${pattern}:");
                  guest = sc.microvm.vms.ryza-eph-1.config.config;
                  trustShare = lib.findFirst (share: share.tag == "ci-trust") null guest.microvm.shares;
                in
                # The persistent runner options are gone everywhere (HOM-32 PR 14).
                assert
                  !cc.microvm.host.enable
                  && lib.all (m: !(m.options.services.imperium ? forgejoRunner)) [
                    client
                    server
                    (cerberus.extendModules { inherit specialArgs; })
                  ];
                assert builtins.isString cc.system.build.toplevel.drvPath;
                assert cc.services.imperium.forgejoEphemeral.remoteDispatcher == fleet;
                assert sc.services.imperium.forgejoEphemeral.remoteDispatcher == fleet;
                assert
                  (cerberus.extendModules { inherit specialArgs; }).config.clan.core.vars.generators
                    ? ncps-signing-key;
                assert lib.all (var: builtins.hasAttr var vars) dispatcherVars;
                assert (vars ? nix-ci-signing-key) == trustedJobs && (vars ? ncps-upload-auth) == trustedJobs;
                assert lib.all (id: cred id sandbox.LoadCredential == trustedJobs) [
                  "trusted-ci-signing-key"
                  "trusted-ncps-netrc"
                ];
                assert lib.all (path: builtins.elem path sandbox.InaccessiblePaths) [
                  "-/run/secrets"
                  "-/run/secrets.d"
                  "-/var/lib/sops-nix"
                  "-/etc/ssh"
                ];
                assert
                  sandbox.PrivateDevices
                  && sandbox.ProtectKernelTunables
                  && sandbox.ProtectKernelModules
                  && sandbox.ProtectKernelLogs
                  && sandbox.ProtectControlGroups
                  && sandbox.SystemCallFilter == [ "@system-service" ];
                # Sources stay under the masked tree; PID 1 supplies private
                # copies via LoadCredential. Neither daemon opens the source paths.
                assert lib.all (entry: lib.hasInfix ":/run/secrets/" entry) (
                  sandbox.LoadCredential ++ unit.serviceConfig.LoadCredential
                );
                assert lib.all (id: cred id sandbox.LoadCredential) [
                  "forgejo-pat-ugalabugala"
                  "forgejo-pat-noosphere"
                ];
                assert cred "slotctl-ssh-key" unit.serviceConfig.LoadCredential;
                assert lib.all
                  (g: lib.hasInfix "read:repository" vars.${g}.prompts.token.description == trustedJobs)
                  [
                    "forgejo-ephemeral-ugalabugala"
                    "forgejo-ephemeral-noosphere"
                  ];
                assert builtins.elem "multi-user.target" unit.wantedBy;
                assert builtins.elem "forgejo-ephemeral-dispatcher@ryza-eph-1.service" template.aliases;
                assert lib.hasInfix (builtins.unsafeDiscardStringContext "--ssh-command ${wrapper} ") (
                  builtins.unsafeDiscardStringContext unit.serviceConfig.ExecStart
                );
                assert builtins.isString sc.system.build.toplevel.drvPath;
                assert !(sc.systemd.services ? "forgejo-ephemeral-dispatcher@ryza-eph-1");
                assert !(sc.services.imperium.sccache.enable or false);
                assert builtins.attrNames sc.microvm.vms == builtins.attrNames local.config.microvm.vms;
                assert lib.all (var: !(builtins.hasAttr var sc.clan.core.vars.generators)) dispatcherVars;
                assert
                  sopsNames sc
                  == builtins.filter (name: !(lib.hasInfix "forgejo-ephemeral-" name)) (sopsNames local.config);
                assert
                  server.options.services.imperium.forgejoEphemeral.dispatcherPublicKeyFile.default
                  == self.lib.vars.machine host "forgejo-slotctl-ssh" "id_ed25519.pub";
                assert
                  !(lib.any (
                    load:
                    builtins.match ".*(forgejo-pat|ci-signing-key|ncps-upload-auth|ncps-netrc|slotctl-ssh-key).*" load
                    != null
                  ) loads);
                assert internal.slotctlSlots.ryza-eph-1.deliver == trustedJobs;
                assert (trustShare != null) == trustedJobs;
                assert
                  !trustedJobs
                  || (
                    trustShare.readOnly
                    && trustShare.source == internal.slotctlSlots.ryza-eph-1.trust_dir
                    && builtins.elem "ro" guest.fileSystems."/run/ci-trust".options
                  );
                assert
                  lib.length keys == 1
                  && lib.hasPrefix ''command="'' (lib.head keys)
                  && lib.hasInfix ''",restrict,from="${address}" ssh-ed25519 '' (lib.head keys);
                # Trusted egress (PR 8). Off: no address, unit, rule, matcher or extra pins.
                assert (egressUnit != null) == egressOn;
                assert (internal.slotctlSlots.ryza-eph-1 ? trusted_egress) == egressOn;
                assert internal.slotctlSlots.ryza-eph-1.trusted_egress or true;
                assert (internal.egress.ryza-eph-1 != { }) == egressOn;
                assert
                  sc.services.imperium.forgejoEphemeral.egressTrustedAddress
                  == (if egressOn then self.lib.lan.ryza-eph-trusted else null);
                assert
                  sc.systemd.network.networks."10-lan".address
                  == local.config.systemd.network.networks."10-lan".address;
                assert
                  sc.systemd.network.networks."10-lan".addresses == lib.optional egressOn {
                    Address = "${self.lib.lan.ryza-eph-trusted}/32";
                    DuplicateAddressDetection = "ipv4";
                  };
                assert lib.hasInfix " --trusted-egress" unit.serviceConfig.ExecStart == egressOn;
                assert lib.hasSuffix (
                  " --vm-deadline 11820"
                  + lib.optionalString trustedJobs " --trusted-jobs"
                  + lib.optionalString egressOn " --trusted-egress"
                ) unit.serviceConfig.ExecStart;
                assert lib.hasInfix untrustedMatcher caddy;
                assert lib.hasInfix "@blockedEphemeralTrusted" caddy == egressOn;
                assert !egressOn || lib.hasInfix "respond @blockedEphemeral 403\n\n${trustedMatcher}\n}" caddy;
                assert
                  guest.networking.hosts.${self.lib.hosts.cerberus.ip} == pins ++ lib.optionals egressOn trustedPins;
                assert lib.sort builtins.lessThan caddyNames == lib.sort builtins.lessThan (pins ++ trustedPins);
                assert lib.any (lib.hasInfix "trusted-egress-preflight") vmPre == egressOn;
                assert lib.all served (pins ++ lib.optionals egressOn trustedPins);
                # S3 on the guard only with trusted egress, and only for the trusted sources.
                assert (s3Site != null) == egressOn;
                assert
                  !egressOn
                  || (
                    lib.hasPrefix "invoke stygies-access\n" s3Site.extraConfig
                    && lib.hasInfix "@notTrustedCI not remote_ip ${self.lib.lan.ryza-eph-trusted}\nrespond @notTrustedCI 403\nreverse_proxy https://${self.lib.vips.traefik} {" s3Site.extraConfig
                    && lib.hasInfix "tls_server_name {http.request.host}" s3Site.extraConfig
                  );
                assert (sc.systemd.services ? "forgejo-ephemeral-trusted-egress-cleanup@ryza-eph-1") == egressOn;
                assert
                  !egressOn
                  ||
                    sc.systemd.services."forgejo-ephemeral-trusted-egress-cleanup@ryza-eph-1".unitConfig.StartLimitIntervalSec
                    == 0;
                assert
                  builtins.elem "conntrack-tools" (map (p: p.pname or "") sc.environment.systemPackages) == egressOn;
                assert
                  (sc.systemd.network.networks."10-lan".networkConfig ? IPv4DuplicateAddressDetectionTimeoutSec)
                  == egressOn;
                assert
                  !egressOn
                  || (
                    egressUnit.bindsTo == [ "microvm@ryza-eph-1.service" ]
                    && egressUnit.partOf == [ "forgejo-ephemeral-firewall.service" ]
                    && egressUnit.unitConfig.ReloadPropagatedFrom == [ "forgejo-ephemeral-firewall.service" ]
                    &&
                      egressUnit.after == [
                        "microvm@ryza-eph-1.service"
                        "forgejo-ephemeral-firewall.service"
                      ]
                    && egressUnit.wantedBy == [ ]
                    && egressUnit.requiredBy == [ ]
                    && egressUnit.serviceConfig.Type == "notify"
                    && egressUnit.serviceConfig.NotifyAccess == "all"
                    && egressUnit.serviceConfig.ExecStopPost == egressUnit.serviceConfig.ExecStop
                    && egressInternal.unit == egressName
                    && egressInternal.cleanupUnit == "forgejo-ephemeral-trusted-egress-cleanup@ryza-eph-1"
                    && egressInternal.rule == egressRule
                    && lib.hasInfix "trusted-egress-preflight" (lib.last vmPre)
                  );
                {
                  inherit address wrapper egressOn;
                  rule = egressRule;
                  launcher = internal.remoteActions.ryza-eph-1;
                  inherit (internal) forcedCommand;
                  egress = lib.optionalAttrs egressOn egressInternal.scripts;
                  tools = {
                    iptables = lib.getExe' sc.networking.firewall.package "iptables";
                    conntrack = lib.getExe' server.pkgs.conntrack-tools "conntrack";
                    ip = lib.getExe' server.pkgs.iproute2 "ip";
                    probe = lib.getExe (
                      import ../rites/_address-probe.nix {
                        inherit (server) pkgs;
                        inherit lib;
                      }
                    );
                    systemctl = lib.getExe' server.pkgs.systemd "systemctl";
                    notify = lib.getExe' server.pkgs.systemd "systemd-notify";
                    grep = lib.getExe' server.pkgs.gnugrep "grep";
                  };
                  ssh = lib.getExe' client.pkgs.openssh "ssh";
                  systemdRun = lib.getExe' server.pkgs.systemd "systemd-run";
                };
              # The pre-takeover fleet (one Ryza slot) in every fixture here; the
              # takeover has its own check.
              cutover = ciDispatcher // {
                remote = true;
                trustedJobs = false;
                takeover = false;
              };
              ciSlots = historical.hosts;
              egressSlots = lib.recursiveUpdate ciSlots { ryza.egress.trusted = "ryza-eph-trusted"; };
              default = fixture cutover ciSlots;
              moved = fixture (cutover // { host = "terra"; }) ciSlots;
              trusted = fixture (cutover // { trustedJobs = true; }) ciSlots;
              # Trusted egress set, with trust off as live, on, and with the dispatcher on Terra.
              egress = fixture cutover egressSlots;
              egressTrusted = fixture (cutover // { trustedJobs = true; }) egressSlots;
              egressMoved = fixture (cutover // { host = "terra"; }) egressSlots;
              egressRun = "eph-${lib.fixedWidthString 12 "0" "0"}-ryza-${lib.fixedWidthString 32 "a" "a"}";
              inherit (default) ssh;
              # Stand-ins for the egress scripts' tools, substituted for their
              # store paths. iptables keeps the NAT rules in a file, one per line
              # as -I stored them; conntrack keeps flows in another.
              fakeTools = pkgs.runCommand "trusted-egress-fake-tools" { } ''
                mkdir -p "$out/bin"
                cat > "$out/bin/iptables" <<'EOF'
                #!${pkgs.runtimeShell}
                printf 'iptables %s\n' "$*" >> "$EGRESS_LOG"
                [[ "$1 $2 $3 $4" == "-w 5 -t nat" ]] || exit 2
                op=$5
                shift 5
                case "$op" in
                  -C)
                    [[ -z "''${EGRESS_CHECK_FAILS:-}" ]] || exit 4
                    grep -qxF -- "$*" "$EGRESS_RULES"
                    ;;
                  -I)
                    chain=$1
                    shift 2
                    printf '%s\n' "$chain $*" >> "$EGRESS_RULES"
                    ;;
                  -D)
                    [[ -z "''${EGRESS_DELETE_FAILS:-}" ]] || exit 4
                    line=$(grep -nxF -- "$*" "$EGRESS_RULES" | head -n 1 | cut -d: -f1)
                    [[ -n "$line" ]] || exit 1
                    sed -i "''${line}d" "$EGRESS_RULES"
                    ;;
                  -S)
                    echo "-P POSTROUTING ACCEPT"
                    sed 's/^/-A /' "$EGRESS_RULES"
                    ;;
                  *) exit 2 ;;
                esac
                EOF
                cat > "$out/bin/ip" <<'EOF'
                #!${pkgs.runtimeShell}
                if [[ "$*" == *monitor* ]]; then
                  # Not logged: it runs beside the script.
                  [[ -z "''${EGRESS_MONITOR:-}" ]] || printf '%s\n' "$EGRESS_MONITOR"
                  exit 0
                fi
                printf 'ip %s\n' "$*" >> "$EGRESS_LOG"
                [[ -n "''${EGRESS_NO_ADDRESS:-}" ]] || echo "2: ens18    inet ${self.lib.lan.ryza-eph-trusted}/32 scope global ens18"
                EOF
                cat > "$out/bin/ci-address-probe" <<'EOF'
                #!${pkgs.runtimeShell}
                printf 'probe %s\n' "$*" >> "$EGRESS_LOG"
                exit "''${EGRESS_PROBE:-0}"
                EOF
                cat > "$out/bin/conntrack" <<'EOF'
                #!${pkgs.runtimeShell}
                printf 'conntrack %s\n' "$*" >> "$EGRESS_LOG"
                case "$1" in
                  -D)
                    [[ -n "''${EGRESS_FLUSH_FAILS:-}" ]] || rm -f "$EGRESS_FLOWS"
                    exit 1
                    ;;
                  -L)
                    [[ -z "''${EGRESS_LIST_FAILS:-}" ]] || exit 1
                    [[ ! -e "$EGRESS_FLOWS" ]] || cat "$EGRESS_FLOWS"
                    ;;
                esac
                EOF
                cat > "$out/bin/systemctl" <<'EOF'
                #!${pkgs.runtimeShell}
                printf 'systemctl %s\n' "$*" >> "$EGRESS_LOG"
                case "$1 $2" in
                  "show --property=ActiveState") echo "''${EGRESS_UNIT_STATE:-inactive}" ;;
                  "show --property=Job") echo "''${EGRESS_UNIT_JOB:-}" ;;
                  "stop "* | "reset-failed "*) ;;
                  *) exit 2 ;;
                esac
                EOF
                cat > "$out/bin/notify" <<'EOF'
                #!${pkgs.runtimeShell}
                printf 'notify %s\n' "$*" >> "$EGRESS_LOG"
                EOF
                cat > "$out/bin/grep-broken" <<'EOF'
                #!${pkgs.runtimeShell}
                exit 2
                EOF
                cat > "$out/bin/launcher" <<'EOF'
                #!${pkgs.runtimeShell}
                printf '%s\n' "$@"
                EOF
                chmod +x "$out"/bin/*
              '';
              # The guard moved to Terra: guests' DNS, pins, filter exceptions and
              # the trusted rule follow; Cerberus's Caddy guard then refuses to evaluate.
              guardArgs = {
                ciDispatcher = cutover;
                ciSlots = egressSlots;
                ciGuard = "terra";
              };
              movedGuard = (ryza.extendModules { specialArgs = guardArgs; }).config;
              movedGuest = movedGuard.microvm.vms.ryza-eph-1.config.config;
              movedCerberus = (cerberus.extendModules { specialArgs = guardArgs; }).config;
              # Change only the executable in a throwaway copy of the deployed
              # wrapper. -G runs OpenSSH's real parser without connecting.
              offlineSsh = pkgs.writeShellScript "slotctl-ssh-offline" ''
                set -eu
                ${ssh} -G "$@"
                if [[ $# != 10 || $8 != slot-host || $9 != -- || ''${10} != "$SLOTCTL_TEST_COMMAND" ]]; then
                  printf 'unexpected wrapper argument: %q\n' "$@" >&2
                  exit 1
                fi
              '';
              # Exercise the generated launcher without handing a job to PID 1.
              offlineSystemdRun = pkgs.writeShellScript "slotctl-systemd-run-offline" ''
                printf '%s\n' "$@"
              '';
              ryzaHostKey = lib.concatStringsSep " " (
                lib.take 2 (
                  lib.splitString " " (
                    lib.trim (builtins.readFile (self.lib.vars.machine "ryza" "openssh" "ssh.id_ed25519.pub"))
                  )
                )
              );
            in
            assert trusted.wrapper == default.wrapper;
            assert
              egress.wrapper == default.wrapper
              && egress.egressOn
              && egressTrusted.egressOn
              && egressMoved.egressOn;
            assert !(default.egressOn || moved.egressOn || trusted.egressOn);
            assert movedGuest.systemd.network.networks."10-uplink".dns == [ self.lib.hosts.terra.ip ];
            assert
              movedGuest.networking.hosts ? ${self.lib.hosts.terra.ip}
              && !(movedGuest.networking.hosts ? ${self.lib.hosts.cerberus.ip});
            assert lib.hasInfix " -d ${self.lib.hosts.terra.ip}/32 "
              movedGuard.services.imperium.forgejoEphemeral.internal.egress.ryza-eph-1.rule;
            assert lib.hasInfix "-d ${self.lib.hosts.terra.ip} -p udp --dport 53 -j ACCEPT"
              movedGuard.systemd.services.forgejo-ephemeral-firewall.script;
            assert lib.any (
              check:
              !check.assertion
              && lib.hasPrefix ''The nix-eph egress guard (_ci-slots.nix guard = "terra")'' check.message
            ) movedCerberus.assertions;
            assert lib.all (
              node:
              let
                server = nodeHosts.${node};
                client = nodeDispatchers.${node};
                slot = "${node}-eph-1";
                ssh = client.services.imperium.forgejoEphemeral.internal.sshClients.${node};
                exec = client.systemd.services."forgejo-ephemeral-dispatcher@${slot}".serviceConfig.ExecStart;
                authorized = server.users.users.root.openssh.authorizedKeys.keys;
                serverInternal = server.services.imperium.forgejoEphemeral.internal;
              in
              lib.hasInfix (builtins.unsafeDiscardStringContext "--ssh-command ${ssh} ") (
                builtins.unsafeDiscardStringContext exec
              )
              # The forced command is the stable /etc path, never a store path
              # (a multiplexed session keeps the string it authenticated with),
              # and that /etc entry is the current wrapper.
              && lib.any (lib.hasPrefix ''command="/etc/${serverInternal.forcedCommandEtc}",restrict,from="${self.lib.hosts.${self.lib.ciDispatcher.host}.ip}" ssh-ed25519 '') authorized
              && !(lib.any (lib.hasInfix ''command="/nix/store/'') authorized)
              && server.environment.etc.${serverInternal.forcedCommandEtc}.source == serverInternal.forcedCommand
              && !(server.clan.core.vars.generators ? forgejo-slotctl-ssh)
            ) largeNodes;
            pkgs.runCommand "forgejo-ephemeral-ssh" { } ''
              export CREDENTIALS_DIRECTORY="$TMPDIR/credentials"
              export RUNTIME_DIRECTORY="$TMPDIR/runtime"
              export SLOTCTL_TEST_COMMAND='--slot ryza-eph-1 observe'
              mkdir -p "$CREDENTIALS_DIRECTORY" "$RUNTIME_DIRECTORY"
              touch "$CREDENTIALS_DIRECTORY/slotctl-ssh-key"
              ${lib.concatMapStringsSep "\n"
                (client: ''
                  substitute ${client.wrapper} ./slotctl-ssh \
                    --replace-fail ${client.ssh} ${offlineSsh}
                  chmod +x ./slotctl-ssh
                  ./slotctl-ssh "$SLOTCTL_TEST_COMMAND" > ssh-config
                  grep -Fx 'hostname ${self.lib.hosts.ryza.ip}' ssh-config
                  grep -Fx 'bindaddress ${client.address}' ssh-config
                  grep -Fx 'user root' ssh-config
                  grep -Fx 'batchmode yes' ssh-config
                  grep -Fx 'stricthostkeychecking true' ssh-config
                  known_hosts=$(awk '$1 == "userknownhostsfile" { print $2 }' ssh-config)
                  grep -Fx '${self.lib.hosts.ryza.ip} ${ryzaHostKey}' "$known_hosts"
                '')
                [
                  default
                  moved
                ]
              }
              substitute ${default.launcher} ./slotctl-launch \
                --replace-fail ${default.systemdRun} ${offlineSystemdRun} \
                --replace-fail /run/forgejo-slotctl "$TMPDIR"
              chmod +x ./slotctl-launch
              ./slotctl-launch --slot ryza-eph-1 observe > "$out"
              grep -Fx -- '--property=ReadWritePaths=/run/microvm-credentials/forgejo-ryza-eph-1 /var/lib/microvms/ryza-eph-1/job' "$out"
              grep -Fx -- '--property=Requires=install-microvm-ryza-eph-1.service forgejo-ephemeral-firewall.service' "$out"
              grep -Fx -- '--property=RestrictAddressFamilies=AF_UNIX' "$out"
              printf '%s\n' --slot ryza-eph-1 observe | diff - <(tail -n 3 "$out")
              ./slotctl-launch --slot ryza-eph-1 egress trusted ${egressRun} > launch.out
              printf '%s\n' --slot ryza-eph-1 egress trusted ${egressRun} | diff - <(tail -n 5 launch.out)

              # The real forced command admits `egress trusted RUN`, and only that, under the new verb.
              ${lib.concatMapStringsSep "\n"
                (fixture: ''
                  substitute ${fixture.forcedCommand} ./forced --replace-fail ${fixture.launcher} ${fakeTools}/bin/launcher
                  chmod +x ./forced
                  SSH_ORIGINAL_COMMAND='--slot ryza-eph-1 egress trusted ${egressRun}' ./forced > forced.out
                  printf '%s\n' --slot ryza-eph-1 egress trusted ${egressRun} | diff - forced.out
                  for command in 'egress ${egressRun}' 'egress untrusted ${egressRun}' 'egress trusted' \
                    'egress trusted none' 'egress trusted ${egressRun} x' 'expire ${egressRun}'; do
                    status=0
                    SSH_ORIGINAL_COMMAND="--slot ryza-eph-1 $command" ./forced > forced.out 2> forced.err || status=$?
                    if [[ $status != 2 || -s forced.out ]]; then
                      echo "forced command accepted: $command" >&2
                      exit 1
                    fi
                    grep -Fx invalid-request forced.err
                  done
                '')
                [
                  default
                  egress
                ]
              }

              # The egress unit's real scripts, their tools replaced by logging
              # stand-ins: the shared DAD probe's call (its arping use is
              # forgejo-ephemeral-address-probe's), NAT rule, deletes and flushes.
              tool() {
                substitute "$1" "$2" \
                  --replace-fail ${egress.tools.iptables} ${fakeTools}/bin/iptables \
                  --replace-fail ${egress.tools.conntrack} ${fakeTools}/bin/conntrack \
                  --replace-fail ${egress.tools.ip} ${fakeTools}/bin/ip \
                  --replace-fail ${egress.tools.probe} ${fakeTools}/bin/ci-address-probe \
                  --replace-fail ${egress.tools.systemctl} ${fakeTools}/bin/systemctl \
                  --replace-fail ${egress.tools.notify} ${fakeTools}/bin/notify
                chmod +x "$2"
              }
              tool ${egress.egress.egressStart} ./egress-start
              tool ${egress.egress.egressReload} ./egress-reload
              tool ${egress.egress.egressStop} ./egress-stop
              tool ${egress.egress.egressCleanup} ./egress-cleanup
              tool ${egress.egress.egressPreflight} ./egress-preflight
              export EGRESS_LOG="$TMPDIR/egress.log" EGRESS_RULES="$TMPDIR/egress.rules" EGRESS_FLOWS="$TMPDIR/egress.flows"
              fresh() {
                : > "$EGRESS_LOG"
                : > "$EGRESS_RULES"
                rm -f "$EGRESS_FLOWS"
              }
              refused() {
                if "$@" 2> refused.err; then
                  echo "allowed: $*" >&2
                  exit 1
                fi
              }
              rule='${egress.rule}'
              tail='${lib.removePrefix "POSTROUTING " egress.rule}'
              fresh
              ./egress-start 2> start.err
              ./egress-reload
              ./egress-stop
              cat > expected <<EOF
              ip -4 -o address show dev ens18 to ${self.lib.lan.ryza-eph-trusted}/32
              probe ens18 ${self.lib.lan.ryza-eph-trusted}
              iptables -w 5 -t nat -C $rule
              iptables -w 5 -t nat -S POSTROUTING
              iptables -w 5 -t nat -I POSTROUTING 1 $tail
              notify --ready
              iptables -w 5 -t nat -C $rule
              iptables -w 5 -t nat -D $rule
              iptables -w 5 -t nat -C $rule
              iptables -w 5 -t nat -S POSTROUTING
              iptables -w 5 -t nat -I POSTROUTING 1 $tail
              iptables -w 5 -t nat -C $rule
              iptables -w 5 -t nat -D $rule
              iptables -w 5 -t nat -C $rule
              iptables -w 5 -t nat -S POSTROUTING
              conntrack -D --orig-src 10.99.2.2 --reply-dst ${self.lib.lan.ryza-eph-trusted}
              conntrack -L --orig-src 10.99.2.2 --reply-dst ${self.lib.lan.ryza-eph-trusted}
              EOF
              diff expected "$EGRESS_LOG"
              [[ ! -s "$EGRESS_RULES" ]]
              # With no monitor output the watch ends at once, and with it the unit.
              grep -F 'trusted egress for ryza-eph-1 ends: ${self.lib.lan.ryza-eph-trusted} left ens18' start.err
              # The address leaving (a conflict after binding) ends it; others don't.
              fresh
              EGRESS_MONITOR='Deleted 2: ens18    inet ${self.lib.lan.ryza-eph}/32 scope global ens18
              Deleted 2: ens18    inet ${self.lib.lan.ryza-eph-trusted}/32 scope global ens18' ./egress-start 2> start.err
              [[ $(grep -c 'ends:' start.err) == 1 ]]
              # A duplicate address is a fixed refusal (exit 10), and nothing is inserted.
              fresh
              status=0
              EGRESS_PROBE=1 ./egress-start 2> conflict.err || status=$?
              [[ $status == 10 ]]
              grep -F 'another host answers ARP for ${self.lib.lan.ryza-eph-trusted} on ens18' conflict.err
              if grep -q -e '^iptables' -e '^notify' "$EGRESS_LOG"; then exit 1; fi
              status=0
              EGRESS_PROBE=2 ./egress-start 2> /dev/null || status=$?
              [[ $status == 1 && ! -s "$EGRESS_RULES" ]]
              # So is an address networkd dropped (exit 11), before any probe.
              fresh
              status=0
              EGRESS_NO_ADDRESS=1 ./egress-start 2> /dev/null || status=$?
              [[ $status == 11 ]]
              if grep -q -e '^probe' -e '^iptables' "$EGRESS_LOG"; then exit 1; fi

              # Fail closed. A clean table and an inactive unit boot; a failed,
              # active or queued unit doesn't, whatever its state.
              fresh
              ./egress-preflight
              for state in failed:"" active:"" activating:"" deactivating:"" inactive:42; do
                EGRESS_UNIT_STATE=''${state%%:*} EGRESS_UNIT_JOB=''${state#*:} refused ./egress-preflight
              done
              # ExecStop fails and leaves the rule: the next preflight refuses
              # even with the unit inactive; the cleanup removes it, then it boots.
              ./egress-start 2> /dev/null
              refused env EGRESS_DELETE_FAILS=1 ./egress-stop
              [[ -s "$EGRESS_RULES" ]]
              refused ./egress-preflight
              grep -F 'trusted NAT rule present' refused.err
              refused env EGRESS_DELETE_FAILS=1 ./egress-cleanup
              grep -F 'the slot stays unusable' refused.err
              ./egress-cleanup
              [[ ! -s "$EGRESS_RULES" ]]
              grep -Fx 'systemctl stop forgejo-ephemeral-trusted-egress@ryza-eph-1.service' "$EGRESS_LOG"
              grep -Fx 'systemctl reset-failed forgejo-ephemeral-trusted-egress@ryza-eph-1.service' "$EGRESS_LOG"
              ./egress-preflight
              # A rule in another form (an older generation's) is found by -S and removed.
              printf '%s\n' 'POSTROUTING -s 10.99.2.2/32 -o ens18 -j SNAT --to-source ${self.lib.lan.ryza-eph-trusted}' > "$EGRESS_RULES"
              refused ./egress-preflight
              grep -F 'a trusted NAT rule for 10.99.2.2 is present' refused.err
              ./egress-cleanup
              [[ ! -s "$EGRESS_RULES" ]]
              # A flow still NATed to the trusted source refuses the boot too.
              echo 'tcp 6 431999 ESTABLISHED src=10.99.2.2 dst=${self.lib.hosts.cerberus.ip} sport=40000 dport=443' > "$EGRESS_FLOWS"
              refused env EGRESS_FLUSH_FAILS=1 ./egress-stop
              refused ./egress-preflight
              grep -F 'flows from 10.99.2.2 via ${self.lib.lan.ryza-eph-trusted} remain' refused.err
              refused env EGRESS_FLUSH_FAILS=1 ./egress-cleanup
              ./egress-cleanup
              ./egress-preflight
              # An unreadable table is never "absent": -C errors and -L failures refuse.
              EGRESS_CHECK_FAILS=1 refused ./egress-preflight
              EGRESS_LIST_FAILS=1 refused ./egress-preflight
              ./egress-start 2> /dev/null
              EGRESS_CHECK_FAILS=1 refused ./egress-stop
              [[ -s "$EGRESS_RULES" ]]
              ./egress-cleanup
              ./egress-preflight
              # A grep error is never "no other form present".
              for script in preflight cleanup; do
                substitute ./egress-$script ./egress-$script-badgrep --replace-fail ${egress.tools.grep} ${fakeTools}/bin/grep-broken
                chmod +x ./egress-$script-badgrep
                refused ./egress-$script-badgrep
              done
              ./egress-preflight
            '';
          # Fails at eval if a Hermes delegation guard rail stops firing: a work
          # subagent able to reach a personal provider, a meta provider id, a
          # tier outside its allowlist (docs/manual.md "Hermes delegation tiers").
          hermes-delegation-tiers = pkgs.writeText "hermes-delegation-tiers.json" (
            builtins.unsafeDiscardStringContext (
              builtins.toJSON (
                import ../rites/_hermes-delegation-tiers-test.nix { inherit (self.nixosConfigurations) ryza; }
              )
            )
          );
          hermes-cron-policy =
            let
              ryza = self.nixosConfigurations.ryza.config;
              inherit (ryza.services.imperium.hermes) profiles;
              inherit (profiles) coder work;
              sshProfiles = lib.filterAttrs (
                _: profile: (profile.settings.terminal.backend or null) == "ssh"
              ) profiles;
              home = "${ryza.users.users.hermes.home}/.hermes";
              pinned = name: builtins.hasAttr "${home}/profiles/${name}" ryza.system.build.hermesCronPolicy.homes;
            in
            assert lib.assertMsg (
              lib.all pinned (lib.attrNames sshProfiles) && pinned "coder" && pinned "work"
            ) "Every SSH-backed Hermes profile (including coder and work) must have a pinned cron restriction.";
            assert lib.assertMsg (
              !(lib.elem "cronjob" (coder.settings.agent.disabled_toolsets or [ ]))
            ) "The coder profile must allow prompt-only cron jobs.";
            assert lib.assertMsg (lib.elem "cronjob" work.settings.agent.disabled_toolsets)
              "The work profile must keep the cron tool disabled.";
            pkgs.writeText "hermes-cron-policy" "coder: prompt-only; work: cron tool disabled\n";
          # Fails at eval if the HOM-64 review loop's security-relevant config drifts: listener
          # routes and bind, the firewall sources, autoApprove, the pause dir, the ntfy ACL
          # (docs/manual.md "Hermes review loop").
          hermes-review-loop = pkgs.writeText "hermes-review-loop.json" (
            builtins.unsafeDiscardStringContext (
              builtins.toJSON (
                import ../rites/_hermes-review-loop-test.nix {
                  inherit (self.nixosConfigurations) ryza cerberus;
                  machines = self.nixosConfigurations;
                }
              )
            )
          );
          forgejo-ephemeral-sccache =
            let
              inherit (self.lib) ciDispatcher sccacheCiKey;
              ciSlots = historical.hosts;
              fleet = ciDispatcher // {
                sccacheCi = true;
                sccacheCiRo = false;
                trustedJobs = true;
                takeover = false;
              };
              roFleet = fleet // {
                sccacheCiRo = true;
              };
              slots = lib.recursiveUpdate ciSlots { ryza.egress.trusted = "ryza-eph-trusted"; };
              activate.services.imperium.forgejoEphemeral.pools.ugalabugala.sccache.enable = true;
              withSecondPool =
                firstUsers: secondUsers:
                fixture fleet slots [
                  activate
                  {
                    services.imperium.forgejoEphemeral.pools = {
                      ugalabugala.trust.users = lib.mkForce firstUsers;
                      noosphere-user = {
                        sccache.enable = true;
                        trust.users = secondUsers;
                        trust.repos."221" = {
                          owner = "manjo";
                          name = "auspex";
                        };
                      };
                    };
                  }
                ] fleet.host;
              fixture =
                fleet: slots: modules: host:
                (self.nixosConfigurations.${host}.extendModules {
                  specialArgs = {
                    ciDispatcher = fleet;
                    ciSlots = slots;
                    ciNodes = historical.nodes;
                    ciMachinesWorkflow = preLargeMachines;
                  }
                  // lib.optionalAttrs (fleet.sccacheCiRo or false) {
                    ciSccacheRoKeyId = "GK" + lib.concatStrings (lib.replicate 12 "11");
                  };
                  inherit modules;
                }).config;
              source = "/run/secrets/vars/${sccacheCiKey.generatorName}/credentials";
              roSource = "/run/secrets/vars/${sccacheCiKey.roGeneratorName}/credentials";
              cc = fixture fleet slots [
                activate
                {
                  clan.core.vars.generators.${sccacheCiKey.generatorName}.files.credentials.path = lib.mkForce source;
                }
              ] fleet.host;
              ccRo = fixture roFleet slots [
                activate
                {
                  clan.core.vars.generators.${sccacheCiKey.generatorName}.files.credentials.path = lib.mkForce source;
                  clan.core.vars.generators.${sccacheCiKey.roGeneratorName}.files.credentials.path =
                    lib.mkForce roSource;
                }
              ] roFleet.host;
              nonPublicRw = fixture roFleet slots [
                {
                  clan.core.vars.generators.${sccacheCiKey.generatorName}.files.credentials.path = lib.mkForce source;
                  clan.core.vars.generators.${sccacheCiKey.roGeneratorName}.files.credentials.path =
                    lib.mkForce roSource;
                  services.imperium.forgejoEphemeral.pools.noosphere-org = {
                    sccache.enable = true;
                    trust = {
                      repos."42" = {
                        owner = "monolith-softworks";
                        name = "inanna";
                      };
                      users = [ "manjo" ];
                    };
                  };
                }
              ] roFleet.host;
              sameSourcePath = fixture roFleet slots [
                activate
                {
                  clan.core.vars.generators.${sccacheCiKey.generatorName}.files.credentials.path = lib.mkForce source;
                  clan.core.vars.generators.${sccacheCiKey.roGeneratorName}.files.credentials.path =
                    lib.mkForce source;
                }
              ] roFleet.host;
              # The pool opts in whenever the fleet provisions the cache (HOM-65);
              # "prepared" is the provisioned state with the opt-in off.
              prepared = fixture fleet slots [
                { services.imperium.forgejoEphemeral.pools.ugalabugala.sccache.enable = lib.mkForce false; }
              ] fleet.host;
              sc = fixture fleet slots [ ] "ryza";
              scRo = fixture roFleet slots [ ] "ryza";
              guest = sc.microvm.vms.ryza-eph-1.config.config;
              guestRo = scRo.microvm.vms.ryza-eph-1.config.config;
              ordinaryGuest = self.nixosConfigurations.ryza.config.microvm.vms.ryza-eph-1.config.config;
              unit = "forgejo-ephemeral-dispatcher@";
              slotUnit = "${unit}ryza-eph-1";
              load = cfg: cfg.systemd.services.${unit}.serviceConfig.LoadCredential;
              exec = cfg: cfg.systemd.services.${slotUnit}.serviceConfig.ExecStart;
              generator = cfg: cfg.clan.core.vars.generators.${sccacheCiKey.generatorName} or null;
              roGenerator = cfg: cfg.clan.core.vars.generators.${sccacheCiKey.roGeneratorName} or null;
              config = cfg: cfg.services.imperium.forgejoEphemeral;
              vars = generator cc;
              roVars = roGenerator ccRo;
              failures = cfg: map (a: a.message) (builtins.filter (a: !a.assertion) cfg.assertions);
              expects =
                reason: cfg:
                lib.any (lib.hasInfix "sccache for pool ugalabugala requires ${reason}") (failures cfg);
              refusesSharedCache =
                cfg: lib.any (lib.hasInfix "sccache-enabled pools must have identical trust.users") (failures cfg);
              cache = import ../rites/_forgejo-ephemeral-sccache.nix { inherit lib pkgs; };
              cacheRo = import ../rites/_forgejo-ephemeral-sccache.nix {
                inherit lib pkgs;
                roCredentialsFile = "/run/credentials/forgejo-one-job.service/sccache-ro-credentials";
              };
              mockS3Script = pkgs.writeText "mock-s3.py" ''
                import http.server, json, os, re, socketserver, sys
                from pathlib import Path

                port = int(sys.argv[1])
                state_dir = Path(sys.argv[2])
                log_file = state_dir / "reqs.jsonl"
                allow_rw_flag = state_dir / "allow-rw"
                ro_key = sys.argv[3]
                rw_key = sys.argv[4]

                def extract_key(auth):
                    m = re.search(r"Credential=(GK[0-9a-f]{24})/", auth or "")
                    return m.group(1) if m else ""

                class Handler(http.server.BaseHTTPRequestHandler):
                    def _handle(self, method):
                        key = extract_key(self.headers.get("Authorization", ""))
                        with open(log_file, "a") as f:
                            f.write(json.dumps({"method": method, "path": self.path, "key": key}) + "\n")
                        if key == ro_key:
                            if method in ("GET", "HEAD"):
                                self.send_response(404)
                            else:
                                self.send_response(403)
                            self.end_headers()
                            return
                        if key == rw_key and allow_rw_flag.exists():
                            if method == "PUT":
                                length = int(self.headers.get("Content-Length", "0"))
                                if length > 0:
                                    self.rfile.read(length)
                                self.send_response(200)
                                self.end_headers()
                                return
                            self.send_response(404)
                            self.end_headers()
                            return
                        self.send_response(403)
                        self.end_headers()

                    def do_GET(self): self._handle("GET")
                    def do_HEAD(self): self._handle("HEAD")
                    def do_PUT(self): self._handle("PUT")
                    def log_message(self, *args): pass

                class ReuseTCPServer(socketserver.TCPServer):
                    allow_reuse_address = True

                with ReuseTCPServer(("127.0.0.1", port), Handler) as srv:
                    (state_dir / "ready").touch()
                    srv.serve_forever()
              '';
            in
            assert
              builtins.isString cc.system.build.toplevel.drvPath
              && builtins.isString sc.system.build.toplevel.drvPath
              && builtins.isString ccRo.system.build.toplevel.drvPath
              && builtins.isString scRo.system.build.toplevel.drvPath;
            assert lib.subtractLists (load prepared) (load cc) == [ "sccache-credentials:${source}" ];
            assert lib.subtractLists (load cc) (load prepared) == [ ];
            # Gate on: dispatcher loads BOTH distinct RW and RO credentials; all three pools get RO;
            # only ugalabugala gets RW; non-public noosphere-org is refused RW even with trust config.
            assert lib.subtractLists (load cc) (load ccRo) == [ "sccache-ro-credentials:${roSource}" ];
            assert source != roSource;
            assert sccacheCiKey.generatorName != sccacheCiKey.roGeneratorName;
            assert sccacheCiKey.importSecret != sccacheCiKey.roImportSecret;
            assert lib.all (pool: (config ccRo).pools.${pool}.sccache.readOnly.enable) [
              "ugalabugala"
              "noosphere-user"
              "noosphere-org"
            ];
            assert lib.all (pool: !(config cc).pools.${pool}.sccache.readOnly.enable) [
              "ugalabugala"
              "noosphere-user"
              "noosphere-org"
            ];
            assert (config ccRo).pools.ugalabugala.sccache.enable;
            assert lib.all (pool: !(config ccRo).pools.${pool}.sccache.enable) [
              "noosphere-user"
              "noosphere-org"
            ];
            assert !(config ccRo).pools.noosphere-org.publicRepos;
            # Fail closed: only a pool that declares it is public (noosphere-user does not yet).
            assert (config ccRo).pools.ugalabugala.publicRepos;
            assert !(config ccRo).pools.noosphere-user.publicRepos;
            assert lib.any (lib.hasInfix "sccache for pool noosphere-org requires publicRepos = true") (
              failures nonPublicRw
            );
            assert lib.any (lib.hasInfix "sccache-ci RW and RO LoadCredential source paths must differ") (
              failures sameSourcePath
            );
            assert
              roVars.share
              && roVars.files.credentials.secret
              && roVars.files.credentials.owner == "root"
              && roVars.files.credentials.mode == "0400"
              && !(roVars.files.access-key-id.secret);
            assert roGenerator cc == null && roGenerator sc == null && roGenerator scRo == null;
            assert (config scRo).internal.slotctlSlots.ryza-eph-1.sccache_ro;
            assert !((config sc).internal.slotctlSlots.ryza-eph-1 ? sccache_ro);
            assert builtins.elem "sccache-ro-credentials"
              guestRo.systemd.services.forgejo-one-job.serviceConfig.LoadCredential;
            assert guestRo.microvm.credentialFiles ? sccache-ro-credentials;
            assert
              !(builtins.elem "sccache-ro-credentials" guest.systemd.services.forgejo-one-job.serviceConfig.LoadCredential);
            # One dispatcher program with or without the pool opt-in (HOM-32 PR 12).
            assert
              let
                program = builtins.head (lib.splitString " " (builtins.unsafeDiscardStringContext (exec cc)));
              in
              lib.hasSuffix "/bin/forgejo-dispatcher" program
              &&
                lib.all (cfg: lib.hasPrefix "${program} --slot " (builtins.unsafeDiscardStringContext (exec cfg)))
                  [
                    cc
                    ccRo
                    prepared
                  ];
            assert (config cc).pools.ugalabugala.sccache.enable;
            assert lib.all (pool: !(config cc).pools.${pool}.sccache.enable) [
              "noosphere-user"
              "noosphere-org"
            ];
            assert
              vars.share
              && vars.files.credentials.secret
              && vars.files.credentials.owner == "root"
              && vars.files.credentials.mode == "0400";
            assert generator sc == null;
            # A guest without the gate has no cache units; production's guest
            # has them exactly when production provisions the cache (HOM-65).
            assert
              let
                offGuest =
                  (fixture (fleet // { sccacheCi = false; }) slots [ ] "ryza").microvm.vms.ryza-eph-1.config.config;
                live = self.lib.ciDispatcher.sccacheCi or false;
              in
              !(offGuest.systemd.paths ? ci-sccache)
              && !(offGuest.systemd.services ? ci-sccache)
              && (ordinaryGuest.systemd.paths ? ci-sccache) == live
              && (ordinaryGuest.systemd.services ? ci-sccache) == live;
            assert guest.systemd.paths.ci-sccache.pathConfig.PathExists == "/run/ci-trust/sccache-credentials";
            assert lib.getName (lib.head guest.systemd.services.forgejo-one-job.path) == "sccache";
            assert expects "trusted egress" (fixture fleet ciSlots [ activate ] fleet.host);
            assert expects "dispatcher.sccacheCi" (
              fixture (fleet // { sccacheCi = false; }) slots [ activate ] fleet.host
            );
            assert expects "trustedJobs" (
              fixture (fleet // { trustedJobs = false; }) slots [ activate ] fleet.host
            );
            assert expects "trustedJobs" (
              fixture fleet slots [
                activate
                { services.imperium.forgejoEphemeral.pools.ugalabugala.trust.repos = lib.mkForce { }; }
              ] fleet.host
            );
            assert expects "the remote dispatcher" (
              fixture (fleet // { remote = false; }) slots [ activate ] "ryza"
            );
            assert !refusesSharedCache self.nixosConfigurations.${ciDispatcher.host}.config;
            assert !refusesSharedCache (withSecondPool [ "manjo" "alice" ] [ "Alice" "Manjo" ]);
            assert refusesSharedCache (withSecondPool [ "manjo" ] [ "manjo" "alice" ]);
            pkgs.testers.runNixOSTest {
              name = "forgejo-ephemeral-sccache";
              nodes.guest = {
                imports = [ cache.guest ];
                users.groups.forgejo-one-job = { };
                users.users.forgejo-one-job = {
                  isSystemUser = true;
                  group = "forgejo-one-job";
                };
                systemd.tmpfiles.rules = [ "d /run/ci-trust 0700 root root - -" ];
                systemd.timers.ci-sccache.wantedBy = lib.mkForce [ ];
                environment.systemPackages = [
                  pkgs.python3
                  pkgs.stdenv.cc
                ];
              };
              testScript = ''
                import json
                from shlex import quote

                guest.wait_for_unit("ci-sccache.path")
                source = "/run/ci-trust/sccache-credentials"
                target = "/run/ci-sccache/credentials"
                wrapper = "runuser -u forgejo-one-job -- ${lib.getExe cache.wrapper}"
                ro_wrapper = "${lib.getExe cacheRo.wrapper}"
                cc_bin = "${lib.getExe' pkgs.stdenv.cc "cc"}"
                ro_key_id = "GK" + "11" * 12
                rw_key_id = "GK" + "22" * 12
                ro_fixture = f"[default]\naws_access_key_id = {ro_key_id}\naws_secret_access_key = {'ee' * 32}\n"
                rw_fixture = f"[default]\naws_access_key_id = {rw_key_id}\naws_secret_access_key = {'cd' * 32}\n"
                publish = f"umask 077; printf %s {quote(rw_fixture)} > {source}.tmp; mv {source}.tmp {source}"

                guest.succeed(f"test ! -e {target}")
                assert guest.succeed(f"{wrapper} ${lib.getExe' pkgs.coreutils "printf"} '%s' 'direct compile'") == "direct compile"
                guest.fail(f"{wrapper} --start-server")
                guest.fail("pgrep -u forgejo-one-job -x sccache")

                # Delivery wakes the path unit when an inotify event arrives.
                guest.succeed(publish)
                guest.wait_until_succeeds(f"cmp {source} {target}")
                assert guest.succeed(f"stat -c '%U:%G %a' {target}").strip() == "root:forgejo-one-job 440"
                guest.succeed(f"runuser -u forgejo-one-job -- test -r {target}")
                guest.fail(f"runuser -u forgejo-one-job -- test -r {source}")
                guest.fail(f"runuser -u forgejo-one-job -- chmod u+w {target}")
                guest.fail(f"runuser -u forgejo-one-job -- rm -f {target}")
                assert "sccache " in guest.succeed(f"{wrapper} --version")
                guest.succeed(f"rm {source}")
                guest.wait_until_succeeds(f"test ! -e {target}")

                # Without inotify (host-side virtiofs changes), the timer
                # still starts the watcher and it notices later delivery.
                guest.succeed("systemctl stop ci-sccache.path ci-sccache.service")
                guest.succeed("systemctl start ci-sccache.timer")
                guest.wait_for_unit("ci-sccache.service")
                guest.succeed(f"test ! -e {target}")
                guest.succeed(publish)
                guest.wait_until_succeeds(f"cmp {source} {target}")
                guest.succeed("systemctl stop ci-sccache.service")
                guest.succeed(f"test ! -e {target}")

                # HOM-65 step 3: RO boot credential via forgejo-one-job LoadCredential,
                # separate RO/RW server ports, and distinct RO (GK11...) vs RW (GK22...) keys.
                guest.succeed(f"rm -f {source} && systemctl start ci-sccache.path")
                guest.wait_until_succeeds(f"test ! -e {target}")
                guest.succeed(
                    "mkdir -p /run/mock-s3 /tmp/sccache-work",
                    f"printf %s {quote(ro_fixture)} > /run/mock-s3/ro-creds",
                    "printf 'none\\n' > /run/mock-s3/none-creds",
                    "chmod 0400 /run/mock-s3/ro-creds /run/mock-s3/none-creds",
                    "printf 'int f(void) { return 42; }\\n' > /tmp/sccache-work/a.c",
                    "chmod 0777 /tmp/sccache-work",
                    f"systemd-run --unit=mock-s3 -p Type=exec ${lib.getExe pkgs.python3} ${mockS3Script} 19000 /run/mock-s3 {ro_key_id} {rw_key_id}",
                )
                guest.wait_until_succeeds("test -f /run/mock-s3/ready")

                def read_reqs():
                    raw = guest.succeed("cat /run/mock-s3/reqs.jsonl 2>/dev/null || true")
                    return [json.loads(line) for line in raw.splitlines() if line.strip()]

                def clear_reqs():
                    guest.succeed(": > /run/mock-s3/reqs.jsonl")

                def run_in_job_unit(cred_src, script):
                    return guest.succeed(
                        "systemd-run --unit=forgejo-one-job --wait --pipe --collect "
                        "-p User=forgejo-one-job -p Group=forgejo-one-job "
                        "-p Environment=PATH=/run/current-system/sw/bin "
                        f"-p LoadCredential=sccache-ro-credentials:{cred_src} "
                        "-p Environment=SCCACHE_BUCKET=sccache-ci "
                        "-p Environment=SCCACHE_ENDPOINT=http://127.0.0.1:19000 "
                        "-p Environment=SCCACHE_REGION=main "
                        "-p Environment=SCCACHE_S3_ENABLE_VIRTUAL_HOST_STYLE=false "
                        "-p Environment=SCCACHE_IGNORE_SERVER_IO_ERROR=1 "
                        f"-- ${pkgs.runtimeShell} -eu -c {quote(script)}"
                    )

                with subtest("Untrusted job with RO credential: RO key, READ_ONLY on port+1, zero PUTs, RW absent"):
                    guest.succeed(f"rm -f {source} && test ! -e {target}")
                    clear_reqs()
                    out = run_in_job_unit("/run/mock-s3/ro-creds", f"""
                        cred=/run/credentials/forgejo-one-job.service/sccache-ro-credentials
                        test -r "$cred"
                        test ! -e {target}
                        if chmod u+w "$cred" 2>/dev/null; then exit 1; fi
                        if rm -f "$cred" 2>/dev/null; then exit 1; fi
                        # Default port 4226 -> RO server on 4227
                        {ro_wrapper} {cc_bin} -c /tmp/sccache-work/a.c -o /tmp/sccache-work/a.o
                        (exec 3<>/dev/tcp/127.0.0.1/4227)
                        if (exec 3<>/dev/tcp/127.0.0.1/4226) 2>/dev/null; then exit 1; fi
                        {ro_wrapper} --show-stats
                        {ro_wrapper} --stop-server
                        # Custom private server port 51000 -> RO server on 51001
                        SCCACHE_SERVER_PORT=51000 {ro_wrapper} --start-server
                        (exec 3<>/dev/tcp/127.0.0.1/51001)
                        SCCACHE_SERVER_PORT=51000 {ro_wrapper} --show-stats
                        SCCACHE_SERVER_PORT=51000 {ro_wrapper} --stop-server
                    """)
                    assert "Cache misses" in out, out
                    reqs = read_reqs()
                    assert len(reqs) >= 3, reqs
                    assert all(r["key"] == ro_key_id for r in reqs), reqs
                    assert all(r["method"] == "GET" for r in reqs), reqs
                    assert any(r["path"] == "/sccache-ci/.sccache_check" for r in reqs), reqs

                with subtest("Untrusted job with none sentinel: passes compile straight through"):
                    clear_reqs()
                    out = run_in_job_unit("/run/mock-s3/none-creds", f"""
                        test "$({ro_wrapper} ${lib.getExe' pkgs.coreutils "printf"} '%s' direct)" = "direct"
                        if {ro_wrapper} --start-server 2>/dev/null; then exit 1; fi
                        echo ok
                    """)
                    assert out.strip() == "ok", out
                    assert read_reqs() == []

                with subtest("RW key on untrusted source (403 on GET): start-server fails, not ReadOnly"):
                    guest.succeed("rm -f /run/mock-s3/allow-rw /tmp/sccache-unavailable-*")
                    guest.succeed(publish)
                    guest.wait_until_succeeds(f"cmp {source} {target}")
                    clear_reqs()
                    out = run_in_job_unit("/run/mock-s3/ro-creds", f"""
                        if {ro_wrapper} --start-server 2>/dev/null; then exit 1; fi
                        if (exec 3<>/dev/tcp/127.0.0.1/4226) 2>/dev/null; then exit 1; fi
                        {ro_wrapper} {cc_bin} -c /tmp/sccache-work/a.c -o /tmp/sccache-work/a2.o
                        # The compile path found no server, failed to start one, and set the
                        # cooldown marker (the wrapper writes it only there, not on --start-server).
                        test -e /tmp/sccache-unavailable-$(id -u)-4226
                        if (exec 3<>/dev/tcp/127.0.0.1/4226) 2>/dev/null; then exit 1; fi
                        echo failed-closed
                    """)
                    assert "failed-closed" in out.splitlines(), out
                    reqs = read_reqs()
                    assert len(reqs) >= 1, reqs
                    assert all(r["key"] == rw_key_id for r in reqs), reqs
                    assert all(r["method"] == "GET" for r in reqs), reqs

                with subtest("Trusted RW upgrades to port 4226 with RW key and PUTs without killing RO on 4227"):
                    guest.succeed(f"rm -f {source}")
                    guest.wait_until_succeeds(f"test ! -e {target}")
                    guest.succeed("rm -f /tmp/sccache-unavailable-* && touch /run/mock-s3/allow-rw")
                    clear_reqs()
                    # Run one job unit: start RO on 4227 before RW delivery, wait for RW delivery, then compile with RW on 4226.
                    guest.succeed(
                        "rm -f /tmp/ro-started /tmp/rw-done && "
                        "systemd-run --unit=forgejo-one-job --collect -p Type=exec "
                        "-p User=forgejo-one-job -p Group=forgejo-one-job "
                        "-p Environment=PATH=/run/current-system/sw/bin "
                        "-p LoadCredential=sccache-ro-credentials:/run/mock-s3/ro-creds "
                        "-p Environment=SCCACHE_BUCKET=sccache-ci "
                        "-p Environment=SCCACHE_ENDPOINT=http://127.0.0.1:19000 "
                        "-p Environment=SCCACHE_REGION=main "
                        "-p Environment=SCCACHE_S3_ENABLE_VIRTUAL_HOST_STYLE=false "
                        "-p Environment=SCCACHE_IGNORE_SERVER_IO_ERROR=1 "
                        "-- ${pkgs.runtimeShell} -eu -c " + quote(f"""
                            {ro_wrapper} --start-server
                            (exec 3<>/dev/tcp/127.0.0.1/4227)
                            touch /tmp/ro-started
                            while [ ! -r {target} ]; do sleep 0.2; done
                            {ro_wrapper} {cc_bin} -c /tmp/sccache-work/a.c -o /tmp/sccache-work/a3.o
                            # Both servers live on their separate ports: RO on 4227 was NOT killed, RW is on 4226.
                            (exec 3<>/dev/tcp/127.0.0.1/4227)
                            (exec 3<>/dev/tcp/127.0.0.1/4226)
                            {ro_wrapper} --stop-server
                            touch /tmp/rw-done
                        """)
                    )
                    guest.wait_until_succeeds("test -f /tmp/ro-started")
                    guest.succeed(publish)
                    guest.wait_until_succeeds("test -f /tmp/rw-done")
                    reqs = read_reqs()
                    assert any(r["key"] == ro_key_id and r["method"] == "GET" for r in reqs), reqs
                    assert any(r["key"] == rw_key_id and r["method"] == "PUT" for r in reqs), reqs
              '';
            };
          # HOM-32 PR 12 (docs/manual.md "Ryza takeover"), evaluated with the gate on:
          # ryza's nix-vm guests and their CI credentials are gone, its std
          # slots serve the user pools' `nix` (only `nix` since PR 16), and the
          # gate refuses each missing precondition, with and without trust.
          forgejo-ephemeral-takeover =
            let
              data =
                args:
                let
                  inventory = import ../rites/_ci-slots.nix (
                    {
                      takeover = true;
                      ryzaSlots = 2;
                      nodes = { };
                    }
                    // args
                  );
                in
                inventory
                // {
                  dispatcher = inventory.dispatcher // {
                    trustedJobs = false;
                    remote = true;
                    host = "cerberus";
                    sccacheCi = false;
                    # The default-flip state this fixture models; the live
                    # fleet turned it on in #86, and protectedRyza covers that.
                    protectStdSlots = false;
                  };
                  hosts = lib.recursiveUpdate inventory.hosts { ryza.egress.trusted = null; };
                };
              # Trust and trusted egress off: refused without the acknowledgement.
              on = data { };
              ack = data { untrustedTakeover = true; };
              threeSlots = data {
                ryzaSlots = 3;
                ryzaMemory = 28;
              };
              off = data { takeover = false; };
              trusted = fleet: fleet // { trustedJobs = true; };
              egressOn = hosts: lib.recursiveUpdate hosts { ryza.egress.trusted = "ryza-eph-trusted"; };
              # The live shape: trust and trusted egress on.
              live = {
                dispatcher = trusted on.dispatcher;
                hosts = egressOn on.hosts;
              };
              pr11 = machinesWorkflow;
              machinesYml = preLargeMachines;
              eval =
                host: fleet: slots: workflow: modules:
                (self.nixosConfigurations.${host}.extendModules {
                  specialArgs = {
                    ciDispatcher = fleet;
                    ciSlots = slots;
                    ciNodes = historical.nodes;
                    ciMachinesWorkflow = workflow;
                  };
                  inherit modules;
                }).config;
              failures = cfg: map (a: a.message) (builtins.filter (a: !a.assertion) cfg.assertions);
              refuses = reason: cfg: lib.any (lib.hasInfix reason) (failures cfg);
              clean = cfg: failures cfg == [ ] && builtins.isString cfg.system.build.toplevel.drvPath;
              # The live takeover on the PR 11 workflow (Machines on
              # `nix-machines`, which this fixture's dispatcher refuses only
              # because it has no node slot: onlyNoLarge).
              sc = eval "ryza" live.dispatcher live.hosts pr11 [ ];
              cc = eval "cerberus" live.dispatcher live.hosts pr11 [ ];
              # The same with 3 slots.
              sc3 = eval "ryza" (trusted threeSlots.dispatcher) (egressOn threeSlots.hosts) pr11 [ ];
              cc3 = eval "cerberus" (trusted threeSlots.dispatcher) (egressOn threeSlots.hosts) pr11 [ ];
              retiredVMs = [
                "ryza-ci-ugalabugala"
                "ryza-ci-noosphere"
              ];
              ciVars = [
                "forgejo-runner-ugalabugala"
                "forgejo-runner-noosphere"
                "nix-ci-signing-key"
                "ncps-upload-auth"
                "sccache-garage-key"
              ];
              hasCiVar = cfg: lib.filter (var: cfg.clan.core.vars.generators ? ${var}) ciVars;
              guestUnits =
                cfg:
                builtins.filter (name: lib.any (vm: lib.hasSuffix vm name) retiredVMs) (
                  builtins.attrNames cfg.systemd.services
                );
              poolsOf = cfg: cfg.services.imperium.forgejoEphemeral.pools;
              pools = poolsOf cc;
              sliceOf = cfg: name: cfg.systemd.slices.${name}.sliceConfig;
              hidden = cfg: slot: cfg.systemd.services."microvm@${slot}".serviceConfig.InaccessiblePaths;
              # PR 13 M1 on Ryza's std slots: only after the operator's opt-in,
              # so the merge keeps the live units (OOM victim first, MemoryHigh).
              protectedRyza = eval "ryza" (live.dispatcher // { protectStdSlots = true; }) live.hosts pr11 [ ];
              ryzaProtection =
                cfg:
                map
                  (
                    slot:
                    let
                      index = cfg.services.imperium.forgejoEphemeral.inventory.ryza.slots.${slot}.index;
                      slice = sliceOf cfg "forgejo-ephemeral${lib.optionalString (index != 1) (toString index)}";
                    in
                    {
                      memory = cfg.services.imperium.forgejoEphemeral.inventory.ryza.slots.${slot}.memory;
                      oom = map (unit: cfg.systemd.services.${unit}.serviceConfig.OOMScoreAdjust or null) [
                        "microvm@${slot}"
                        "microvm-virtiofsd@${slot}"
                        "microvm-tap-interfaces@${slot}"
                        "microvm-pci-devices@${slot}"
                      ];
                      high = slice.MemoryHigh or null;
                      inherit (slice) MemoryMax;
                    }
                  )
                  [
                    "ryza-eph-1"
                    "ryza-eph-2"
                  ];
              machinesRefused = "so machines.yml must be readable and off";
              withMachines = fleet: workflow: eval "cerberus" fleet on.hosts workflow [ ];
              trustRefused = "taking `nix` requires dispatcher.trustedJobs";
              # Ryza-side checks for both slot counts.
              ryzaOk =
                cfg: slots:
                clean cfg
                && !(cfg.services.imperium.sccache.enable or false)
                && builtins.attrNames cfg.microvm.vms == slots
                && guestUnits cfg == [ ]
                && hasCiVar cfg == [ ]
                && !(lib.any (name: lib.any (var: lib.hasInfix var name) ciVars) (
                  builtins.attrNames cfg.sops.secrets
                ))
                && builtins.attrNames cfg.services.imperium.forgejoEphemeral.internal.slotctlSlots == slots
                # Each std slice is 2 vCPU; ryza-eph-1 is 5 GiB and the
                # 8 GiB planner ryza-eph-2 is 9 GiB (guest + 1 for QEMU).
                && lib.all (
                  slot:
                  let
                    spec = cfg.services.imperium.forgejoEphemeral.inventory.ryza.slots.${slot};
                    index = spec.index;
                    slice = sliceOf cfg "forgejo-ephemeral${lib.optionalString (index != 1) (toString index)}";
                  in
                  slice.CPUQuota == "200%"
                  && slice.MemoryMax == "${toString (spec.memory + 1)}G"
                  && cfg.systemd.network.networks ? "20-vm-eph-${toString index}"
                  &&
                    cfg.microvm.vms.${slot}.config.config.systemd.network.networks."10-uplink".address
                    == [ "10.99.${toString (index + 1)}.2/24" ]
                ) slots
                # The retired guests' state stays hidden from every slot until removed by hand.
                && lib.all (
                  slot:
                  lib.all (
                    vm:
                    lib.all (path: builtins.elem path (hidden cfg slot)) [
                      "-/var/lib/microvms/${vm}"
                      "-/run/microvm-credentials/${vm}"
                    ]
                  ) retiredVMs
                ) slots;
              # This fixture fleet has no large node slot, so the dispatcher refuses
              # a nix-machines workflow, and only for that reason.
              onlyNoLarge = cfg: failures cfg != [ ] && lib.all (lib.hasInfix noLargeSlot) (failures cfg);
              cerberusShape =
                cfg: slots: labels:
                lib.all (
                  slot:
                  cfg.systemd.services ? "forgejo-ephemeral-dispatcher@${slot}"
                  &&
                    builtins.elem "forgejo-ephemeral-dispatcher@${slot}.service"
                      cfg.systemd.services."forgejo-ephemeral-dispatcher@".aliases
                ) slots
                &&
                  lib.all (pool: (poolsOf cfg).${pool}.labels == labels && (poolsOf cfg).${pool}.dispatch == "owner")
                    [
                      "ugalabugala"
                      "noosphere-user"
                    ]
                && lib.all (
                  pool:
                  pool.maxSlots == lib.length slots
                  && !(builtins.elem "nix-machines" pool.labels)
                  && !(builtins.elem "nix-kvm" pool.labels)
                ) (builtins.attrValues (poolsOf cfg));
              # A node with its slot off (no CI at all since HOM-32 PR 14) and on.
              stage = node: nodeEval node (nodeData node { trustedEgress = true; }) true;
              nodeCutover =
                node:
                let
                  staged = stage node;
                  enabled = nodeHosts.${node};
                  dispatcher = nodeDispatchers.${node};
                  slot = "${node}-eph-1";
                  baseFlags = staged.services.rke2.extraFlags;
                  rke2 = cfg: {
                    units = lib.genAttrs [ "rke2-server.service" "rke2-agent.service" ] (
                      name: if cfg.systemd.units ? ${name} then toString cfg.systemd.units.${name}.unit else null
                    );
                    registries = toString cfg.environment.etc."rancher/rke2/registries.yaml".source;
                    kernel = toString cfg.system.build.kernel;
                    flags = cfg.services.rke2.extraFlags;
                  };
                  units = cfg: builtins.attrNames cfg.systemd.units;
                  serviceDelta = from: to: {
                    removed = lib.subtractLists (units to) (units from);
                    added = lib.subtractLists (units from) (units to);
                    changed = builtins.filter (
                      name:
                      to.systemd.units ? ${name}
                      && toString from.systemd.units.${name}.unit != toString to.systemd.units.${name}.unit
                    ) (units from);
                  };
                  enrollment = serviceDelta staged enabled;
                  refused = nodeEval node (nodeOn node) false;
                  refusedOnDispatcher = nodeEval self.lib.ciDispatcher.host (nodeOn node) false;
                  noEgress = nodeEval node (nodeData node { slotsEnabled = true; }) true;
                  # A node slot outside the remote Ryza takeover fleet.
                  noTakeover =
                    let
                      d = nodeOn node;
                    in
                    nodeEval node (
                      d
                      // {
                        dispatcher = d.dispatcher // {
                          takeover = false;
                        };
                      }
                    ) true;
                  # No slot, no CI: nothing to protect, so no trust requirement.
                  stagedWithoutTrust = nodeEval node (nodeData node { }) false;
                  # Trust off needs both acknowledgements: the node's, and the
                  # fleet's for Ryza's std slots on `nix` (HOM-32 PR 16).
                  ack =
                    let
                      d = nodeData node {
                        slotsEnabled = true;
                        untrustedTakeover = true;
                      };
                    in
                    nodeEval node (
                      d
                      // {
                        dispatcher = d.dispatcher // {
                          untrustedTakeover = true;
                        };
                      }
                    ) false;
                  internal = dispatcher.services.imperium.forgejoEphemeral.internal;
                  load = path: builtins.fromJSON path.text;
                  exec =
                    name:
                    builtins.unsafeDiscardStringContext
                      dispatcher.systemd.services."forgejo-ephemeral-dispatcher@${name}".serviceConfig.ExecStart;
                  uses =
                    file: name: lib.hasInfix (builtins.unsafeDiscardStringContext "--pools ${file} ") (exec name);
                  stdPools = load internal.poolsFile;
                  largePools = load internal.largePoolsFile;
                  mesh = nodeEval self.lib.ciGuard (nodeOn node) true;
                  matcher = mesh.services.caddy.extraConfig;
                  # The cluster uplink's rendered networkd file, byte for byte.
                  uplinkFile = cfg: toString cfg.environment.etc."systemd/network/40-enp1s0.network".source;
                  addr = kind: self.lib.lan."${node}-eph${kind}";
                  snat = enabled.systemd.services.forgejo-ephemeral-snat;
                  # The slots' shared probe, built from the node's own pkgs (a path, not a build).
                  probe = builtins.unsafeDiscardStringContext (
                    lib.getExe (
                      import ../rites/_address-probe.nix {
                        inherit lib;
                        inherit (self.nixosConfigurations.${node}) pkgs;
                      }
                    )
                  );
                  dummy = enabled.services.imperium.forgejoEphemeral.inventory.${node}.egress.interface;
                  # `first` occurs in `text`, before the first `second`.
                  before =
                    first: second: text:
                    lib.hasInfix second text && lib.hasInfix first (builtins.head (lib.splitString second text));
                  # Every per-slot unit the host runs, the slot module's and microvm.nix's.
                  slotUnits = [
                    "microvm@${slot}"
                    "microvm-virtiofsd@${slot}"
                    "microvm-tap-interfaces@${slot}"
                    "microvm-pci-devices@${slot}"
                    "microvm-set-booted@${slot}"
                    "install-microvm-${slot}"
                    "forgejo-ephemeral-firewall"
                    "forgejo-ephemeral-trusted-egress@${slot}"
                    "forgejo-ephemeral-trusted-egress-cleanup@${slot}"
                    "forgejo-ephemeral-snat"
                  ];
                  oom = cfg: name: cfg.systemd.services.${name}.serviceConfig.OOMScoreAdjust or null;
                  cleanupUnit = "rke2-clean-dangling-store-links";
                  hasCleanup =
                    cfg:
                    cfg.systemd.services ? ${cleanupUnit}
                    && cfg.systemd.timers ? ${cleanupUnit}
                    && cfg.systemd.services.nix-gc.unitConfig.OnSuccess == [ "${cleanupUnit}.service" ];
                  cleanupScript = enabled.systemd.services.${cleanupUnit}.script;
                  # A node slot may not size itself apart from the kubelet reservation.
                  resized =
                    let
                      d = nodeOn node;
                    in
                    nodeEval node (
                      d // { hosts = lib.recursiveUpdate d.hosts { ${node}.slots.${slot}.memory = memory + 1; }; }
                    ) true;
                  memory = if node == "luna" then 3 else 4;
                  gc = cfg: {
                    inherit (cfg.nix.gc) automatic options;
                    minFree = cfg.nix.settings.min-free or null;
                    maxFree = cfg.nix.settings.max-free or null;
                  };
                in
                assert lib.all clean [
                  staged
                  enabled
                  dispatcher
                  ack
                  stagedWithoutTrust
                ];
                assert lib.all (refuses "${node}'s large slot requires") [
                  refused
                  refusedOnDispatcher
                  noEgress
                ];
                assert refuses "${node} large slots require the remote Ryza takeover fleet" noTakeover;
                # Toggling the slot never restarts rke2: same units, registries,
                # kernel and flags, the kubelet reservation (nodeMemory) included.
                assert rke2 staged == rke2 enabled;
                # The guest plus the slice's extra GiB for QEMU and virtiofsd.
                assert lib.last baseFlags == "--kubelet-arg=system-reserved=memory=${toString (memory + 1)}Gi";
                # Both lower kubepods.slice's memory.max or its eviction line
                # (taghmata/rke2/kubelet.nix): pin them per node, so a change
                # shows up here. Memory eviction on, rke2's fs thresholds kept.
                assert lib.all
                  (
                    cfg:
                    cfg.services.rke2.extraKubeletConfig.evictionHard == {
                      "memory.available" = "100Mi";
                      "nodefs.available" = "5%";
                      "imagefs.available" = "5%";
                    }
                    &&
                      cfg.services.rke2.extraKubeletConfig.kubeReserved or null
                      == (if node == "sol" then { memory = "1Gi"; } else null)
                  )
                  [
                    staged
                    enabled
                  ];
                assert staged.nix.gc.automatic && gc staged == gc enabled;
                assert lib.all (cfg: !(cfg.services.imperium ? forgejoRunner)) [
                  staged
                  enabled
                ];
                assert !staged.microvm.host.enable && builtins.attrNames enabled.microvm.vms == [ slot ];
                assert hasCiVar enabled == [ ] && !(enabled.services.imperium.sccache.enable or false);
                # M3/M4: enp1s0's file (so its address list and order) never changes;
                # both /32s go on a routeless, networkd-unmanaged dummy instead.
                assert uplinkFile staged == uplinkFile enabled;
                assert enabled.systemd.network.networks."40-enp1s0".addresses == [ ];
                assert dummy == "dummy-ci-snat" && lib.hasPrefix "dummy" dummy && lib.stringLength dummy <= 15;
                assert enabled.systemd.network.networks."10-${dummy}".linkConfig.Unmanaged;
                assert
                  !(staged.systemd.services ? forgejo-ephemeral-snat)
                  && !(staged.systemd.network.networks ? "10-${dummy}");
                assert lib.all (kind: lib.hasInfix (addr kind) snat.script) [
                  ""
                  "-trusted"
                ];
                assert lib.all (part: lib.hasInfix part snat.script) [
                  "${probe} enp1s0 \"$address\""
                  "link add ${dummy} type dummy"
                  "/32\" dev ${dummy}"
                  "arp_ignore arp_filter"
                ];
                assert lib.hasInfix "link delete ${dummy}" snat.preStop;
                # H1: ARP for both /32s leaves only by enp1s0. The table goes in
                # before the addresses and out after the dummy, and gratuitous
                # ARP on enp1s0 follows the addresses.
                assert lib.hasInfix
                  "arp saddr ip { ${addr ""}, ${addr "-trusted"} } oifname != \"enp1s0\" counter drop"
                  snat.script;
                assert before "trap unclaim EXIT" "nft -f -" snat.script;
                assert before "nft -f -" "/32\" dev ${dummy}" snat.script;
                assert before "/32\" dev ${dummy}" "arping -q -U -c 2 -I enp1s0 \"$address\"" snat.script;
                assert before "arping -q -U" "trap - EXIT" snat.script;
                assert before "link delete ${dummy}" "delete table arp ci-snat" snat.preStop;
                # N3: tied to the uplink device, waits for its IPv4, retries.
                assert lib.all (unit: builtins.elem "sys-subsystem-net-devices-enp1s0.device" snat.${unit}) [
                  "bindsTo"
                  "after"
                ];
                assert snat.serviceConfig.Restart == "on-failure" && snat.serviceConfig.RestartSec == 10;
                assert lib.all (part: lib.hasInfix part snat.script) [
                  "seq 60"
                  "-4 -o address show dev enp1s0 scope global"
                ];
                assert lib.all
                  (
                    unit:
                    builtins.elem "forgejo-ephemeral-snat.service"
                      enabled.systemd.services.forgejo-ephemeral-firewall.${unit}
                  )
                  [
                    "bindsTo"
                    "after"
                  ];
                assert lib.all (kind: lib.hasInfix (addr kind) matcher) [
                  ""
                  "-trusted"
                ];
                # M1: guest = kubelet's CI reservation; capped one GiB higher,
                # throttled only in the last 256 MiB, and the first OOM victim on
                # every slot unit.
                assert enabled.microvm.vms.${slot}.config.config.microvm.mem == memory * 1024;
                assert enabled.services.imperium.forgejoEphemeral.nodeMemory == memory;
                assert refuses "a node slot's memory is services.imperium.forgejoEphemeral.nodeMemory" resized;
                assert lib.all (unit: oom enabled unit == 1000) slotUnits;
                # N1: MemoryHigh only throttles the overhead above the guest.
                assert (sliceOf enabled "forgejo-ephemeral").MemoryHigh == "${toString (memory * 1024 + 768)}M";
                assert (sliceOf enabled "forgejo-ephemeral").MemoryMax == "${toString (memory + 1)}G";
                # M5: images on the second NVMe, never on the etcd root device.
                assert
                  enabled.microvm.stateDir == "/mnt/storage/microvms"
                  && staged.microvm.stateDir == "/var/lib/microvms";
                assert
                  enabled.systemd.services."install-microvm-${slot}".unitConfig.AssertPathIsMountPoint
                  == "/mnt/storage";
                assert
                  enabled.fileSystems."/mnt/storage".fsType == "ext4"
                  && enabled.fileSystems."/".device != enabled.fileSystems."/mnt/storage".device;
                # N5: 100 GiB above the images for Garage and swap on that disk.
                # The /var share is the large class's (HOM-57), read from the
                # slot's class value, never pinned here.
                assert
                  let
                    nodeInternal = enabled.services.imperium.forgejoEphemeral.internal;
                  in
                  nodeInternal.slotctlSlots.${slot}.min_free_bytes
                  == (150 + nodeInternal.slots.${slot}.varGiB + 10 + 100) * 1024 * 1024 * 1024;
                # N2: the returning timer never catches up on a stale stamp.
                assert lib.all (cfg: !cfg.nix.gc.persistent && !cfg.systemd.timers.nix-gc.timerConfig.Persistent) [
                  staged
                  enabled
                ];
                # H1: dangling RKE2 store links are cleaned whenever the automatic
                # GC runs, slot on or off, never touching rke2.
                assert hasCleanup staged && hasCleanup enabled;
                assert !(lib.hasInfix "rke2-server" cleanupScript) && !(lib.hasInfix "systemctl" cleanupScript);
                assert lib.all (dir: lib.hasInfix "$rke2/${dir}" cleanupScript) [
                  "server/manifests"
                  "server/static/charts"
                  "agent/images"
                  "agent/etc/containerd"
                ];
                assert uses internal.poolsFile "ryza-eph-1" && uses internal.largePoolsFile slot;
                assert lib.all
                  (
                    name:
                    stdPools.${name}.labels == [ "nix" ]
                    &&
                      largePools.${name}.labels == [
                        "nix"
                        "nix-machines"
                        "nix-kvm"
                      ]
                  )
                  [
                    "ugalabugala"
                    "noosphere-user"
                  ];
                assert
                  largePools.noosphere-org == stdPools.noosphere-org && stdPools.noosphere-org.labels == [ "nix" ];
                assert
                  lib.mapAttrs (_: pool: removeAttrs pool [ "labels" ]) stdPools
                  == lib.mapAttrs (_: pool: removeAttrs pool [ "labels" ]) largePools;
                assert largePools.ugalabugala.trust.repos."1".schedules;
                assert largePools.ugalabugala.trust.repos."9".schedules;
                {
                  inherit enrollment;
                  inherit (rke2 enabled)
                    units
                    registries
                    kernel
                    flags
                    ;
                  gc = map gc [
                    staged
                    enabled
                  ];
                  uplink = map uplinkFile [
                    staged
                    enabled
                  ];
                  toplevels = map (cfg: cfg.system.build.toplevel.drvPath) [
                    staged
                    enabled
                  ];
                  labels = {
                    std = lib.mapAttrs (_: pool: pool.labels) stdPools;
                    large = lib.mapAttrs (_: pool: pool.labels) largePools;
                  };
                };
              phalanxCutover =
                let
                  slot = "phalanx-eph-1";
                  phalanxData =
                    phalanxArgs:
                    import ../rites/_ci-slots.nix {
                      phalanx = phalanxArgs;
                    };
                  phalanxEval =
                    machine: d: extraModules:
                    (self.nixosConfigurations.${machine}.extendModules {
                      specialArgs = {
                        ciDispatcher = d.dispatcher;
                        ciSlots = d.hosts;
                        ciNodes = d.nodes;
                        ciMachinesWorkflow = pr11;
                      };
                      modules = extraModules;
                    }).config;
                  dOn = phalanxData {
                    slotsEnabled = true;
                    trustedEgress = true;
                  };
                  dNoEgress = phalanxData {
                    slotsEnabled = true;
                    trustedEgress = false;
                  };
                  dNoTrustedOnly = dOn // {
                    hosts = lib.recursiveUpdate dOn.hosts {
                      phalanx.slots.${slot}.trustedOnly = false;
                    };
                  };
                  dNoTrustedOnlyLarge = dOn // {
                    hosts = lib.recursiveUpdate dOn.hosts {
                      phalanx.slots.${slot} = {
                        class = "large";
                        trustedOnly = false;
                      };
                    };
                  };
                  dNoTrust = dOn // {
                    dispatcher = dOn.dispatcher // {
                      trustedJobs = false;
                      untrustedTakeover = true;
                    };
                  };
                  dNoTakeover = dOn // {
                    dispatcher = dOn.dispatcher // {
                      takeover = false;
                    };
                  };
                  enabled = phalanxEval "phalanx" dOn [ ];
                  dispatcher = phalanxEval "cerberus" dOn [ ];
                  # Run non-networkd and non-phalanx workstation checks on lightweight server
                  # configs (ryza/cerberus), and run the workstation trustedOnly / trustedEgress
                  # refusal checks directly on the enabled phalanx cutover config as well.
                  nonNetworkd = phalanxEval "ryza" dOn [ { networking.useNetworkd = lib.mkForce false; } ];
                  ryzaTrustedOnly =
                    d:
                    phalanxEval "ryza" (
                      d
                      // {
                        hosts = lib.recursiveUpdate d.hosts {
                          ryza.slots.ryza-eph-1 = {
                            class = "workstation";
                            trustedOnly = true;
                          };
                        };
                      }
                    ) [ ];
                  refusedNoEgressHost = ryzaTrustedOnly (
                    dOn // { hosts = lib.recursiveUpdate dOn.hosts { ryza.egress.trusted = null; }; }
                  );
                  refusedNoEgressPhalanx = phalanxEval "phalanx" dNoEgress [ ];
                  refusedNoEgressDisp = phalanxEval "cerberus" dNoEgress [ ];
                  refusedNoTrustHost = ryzaTrustedOnly dNoTrust;
                  refusedNoTrustDisp = phalanxEval "cerberus" dNoTrust [ ];
                  refusedNoTakeover = ryzaTrustedOnly dNoTakeover;
                  refusedNoTakeoverDisp = phalanxEval "cerberus" dNoTakeover [ ];
                  # Dropping trustedOnly = true from a workstation / phalanx slot must fail eval on both sides.
                  refusedNoTrustedOnlyPhalanx = phalanxEval "phalanx" dNoTrustedOnly [ ];
                  refusedNoTrustedOnlyDisp = phalanxEval "cerberus" dNoTrustedOnly [ ];
                  refusedNoTrustedOnlyPhalanxLarge = phalanxEval "cerberus" dNoTrustedOnlyLarge [ ];
                  refusedNoTrustedOnlyHost = phalanxEval "ryza" (
                    dOn
                    // {
                      hosts = lib.recursiveUpdate dOn.hosts {
                        ryza.slots.ryza-eph-1 = {
                          class = "workstation";
                          trustedOnly = false;
                        };
                      };
                    }
                  ) [ ];
                  workstationSlotMsg = "workstation slot ${slot} on phalanx must set trustedOnly = true and requires trustedJobs and egress.trusted";
                  workstationHostMsg = "workstation slots on phalanx must set trustedOnly = true and require trustedJobs and egress.trusted";
                  toplevelFails = cfg: !(builtins.tryEval cfg.system.build.toplevel.drvPath).success;
                  slice = sliceOf enabled "forgejo-ephemeral";
                  vmUnit = enabled.systemd.services."microvm@${slot}";
                  guardUnit = enabled.systemd.services.forgejo-ephemeral-firewall;
                  snatUnit = enabled.systemd.services.forgejo-ephemeral-snat;
                  resumeUnit = enabled.systemd.services.forgejo-ephemeral-snat-resume;
                  inhibitUnit = enabled.systemd.services."forgejo-ephemeral-sleep-inhibit@${slot}";
                  guestCfg = enabled.microvm.vms.${slot}.config.config;
                  internal = enabled.services.imperium.forgejoEphemeral.internal;
                  dispInternal = dispatcher.services.imperium.forgejoEphemeral.internal;
                  trustedPools = builtins.fromJSON dispInternal.trustedLargePoolsFile.text;
                  dispExec =
                    dispatcher.systemd.services."forgejo-ephemeral-dispatcher@${slot}".serviceConfig.ExecStart;
                  s3Host = "${self.lib.sccacheCiKey.endpointPrefix}.${dispatcher.noosphere.domain}";
                  oomUnits = [
                    "microvm@${slot}"
                    "microvm-virtiofsd@${slot}"
                    "microvm-tap-interfaces@${slot}"
                    "microvm-pci-devices@${slot}"
                    "microvm-set-booted@${slot}"
                    "install-microvm-${slot}"
                    "forgejo-ephemeral-firewall"
                    "forgejo-ephemeral-trusted-egress@${slot}"
                    "forgejo-ephemeral-trusted-egress-cleanup@${slot}"
                    "forgejo-ephemeral-sleep-inhibit@${slot}"
                    "forgejo-ephemeral-snat"
                    "forgejo-ephemeral-snat-resume"
                  ];
                in
                # Live default stays gated off on both phalanx and cerberus.
                assert !self.nixosConfigurations.phalanx.config.services.imperium.forgejoEphemeral.enable;
                assert !self.nixosConfigurations.phalanx.config.microvm.host.enable;
                assert
                  !(
                    self.nixosConfigurations.cerberus.config.systemd.services ? "forgejo-ephemeral-dispatcher@${slot}"
                  );
                # Enabled fixture evaluates cleanly on both phalanx and cerberus.
                assert clean enabled && clean dispatcher;
                # Refusals: missing trusted egress, missing trustedJobs (even with untrustedTakeover), or no takeover.
                assert lib.all (refuses "require trustedJobs and egress.trusted") [
                  refusedNoEgressHost
                  refusedNoTrustHost
                ];
                assert lib.all (refuses "requires trustedJobs and egress.trusted") [
                  refusedNoEgressDisp
                  refusedNoTrustDisp
                ];
                assert refuses "workstation slot ryza-eph-1 on ryza requires the remote takeover fleet"
                  refusedNoTakeover;
                assert refuses "workstation slot ${slot} on phalanx requires the remote takeover fleet"
                  refusedNoTakeoverDisp;
                # Negative cases on the enabled phalanx cutover config itself:
                # flipping trustedOnly = false or dropping trusted egress must fail
                # evaluation with the workstation assertion on both phalanx and cerberus.
                assert lib.all
                  (cfg: refuses workstationSlotMsg cfg && refuses workstationHostMsg cfg && toplevelFails cfg)
                  [
                    refusedNoTrustedOnlyPhalanx
                    refusedNoEgressPhalanx
                  ];
                assert lib.all
                  (
                    cfg:
                    let
                      matches = builtins.filter (lib.hasInfix workstationSlotMsg) (failures cfg);
                    in
                    builtins.length matches == 2 && toplevelFails cfg
                  )
                  [
                    refusedNoTrustedOnlyDisp
                    refusedNoEgressDisp
                    refusedNoTrustedOnlyPhalanxLarge
                  ];
                assert refuses
                  "workstation slot ryza-eph-1 on ryza must set trustedOnly = true and requires trustedJobs and egress.trusted"
                  refusedNoTrustedOnlyHost;
                assert refuses
                  "workstation slots on ryza must set trustedOnly = true and require trustedJobs and egress.trusted"
                  refusedNoTrustedOnlyHost;
                assert toplevelFails refusedNoTrustedOnlyHost;
                # Slice and OOM sizing: 16 vCPU, 32 GiB guest -> 33G Max, 33536M High, no io.max cap.
                assert slice.CPUQuota == "1600%";
                assert slice.MemoryMax == "33G";
                assert slice.MemoryHigh == "33536M";
                assert slice.MemorySwapMax == 0;
                assert slice.IOWeight == 20;
                assert !(slice ? IOWriteBandwidthMax);
                assert lib.all (
                  u: (enabled.systemd.services.${u}.serviceConfig.OOMScoreAdjust or null) == 1000
                ) oomUnits;
                # Guest specs: 16 vCPU, 32 GiB, max-jobs=1, cores=16, buffered btrfs images (direct=false), workstation class.
                assert guestCfg.microvm.vcpu == 16 && guestCfg.microvm.mem == 32 * 1024;
                assert guestCfg.nix.settings.max-jobs == 1 && guestCfg.nix.settings.cores == 16;
                assert lib.all (vol: !(vol.direct or false)) guestCfg.microvm.volumes;
                assert internal.slots.${slot}.varGiB == 60 && internal.slots.${slot}.netMBps == 30;
                assert internal.slots.${slot}.runnerMinutes == 360 && internal.slots.${slot}.writeMBps == null;
                # slotctl config: 320 GiB free-space floor, pause_file, trusted_egress, deliver.
                assert internal.slotctlSlots.${slot}.min_free_bytes == 320 * 1024 * 1024 * 1024;
                assert internal.slotctlSlots.${slot}.pause_file == "/run/forgejo-ephemeral-pause/paused";
                assert internal.slotctlSlots.${slot}.trusted_egress && internal.slotctlSlots.${slot}.deliver;
                assert lib.elem "d /run/forgejo-ephemeral-pause 0770 root wheel - -" enabled.systemd.tmpfiles.rules;
                # Host isolation: QEMU hides host secrets and libvirt; guard binds to dummy SNAT without mangle chains.
                assert lib.all (p: lib.elem p vmUnit.serviceConfig.InaccessiblePaths) [
                  "-/run/secrets"
                  "-/run/secrets.d"
                  "-/var/lib/sops-nix"
                  "-/var/lib/libvirt"
                ];
                assert !(lib.elem "+${internal.slots.${slot}.ioPreflight}" vmUnit.serviceConfig.ExecStartPre);
                assert lib.any (lib.hasInfix "egress-address-preflight") vmUnit.serviceConfig.ExecStartPre;
                assert lib.any (lib.hasInfix "trusted-egress-preflight") vmUnit.serviceConfig.ExecStartPre;
                assert guardUnit.bindsTo == [ "forgejo-ephemeral-snat.service" ];
                assert !(lib.hasInfix "apply iptables mangle" guardUnit.script);
                # Dummy SNAT, post-resume gratuitous ARP, and idle-sleep inhibitor.
                assert lib.hasInfix self.lib.lan.phalanx-eph snatUnit.script;
                assert lib.hasInfix self.lib.lan.phalanx-eph-trusted snatUnit.script;
                assert lib.hasInfix "enp6s0" snatUnit.script && lib.hasInfix "dummy-ci-snat" snatUnit.script;
                assert lib.elem "post-resume.target" resumeUnit.wantedBy;
                assert lib.hasInfix "arping" resumeUnit.script;
                assert inhibitUnit.bindsTo == [ "microvm@${slot}.service" ];
                assert lib.elem "forgejo-ephemeral-sleep-inhibit@${slot}.service" vmUnit.wants;
                assert lib.hasInfix "systemd-inhibit" inhibitUnit.serviceConfig.ExecStart;
                assert lib.hasInfix "--what=sleep --mode=block" inhibitUnit.serviceConfig.ExecStart;
                # NetworkManager unmanaged + networkd unmanaged + non-networkd tap-up IP fallback.
                assert enabled.systemd.network.networks."10-dummy-ci-snat".linkConfig.Unmanaged;
                assert lib.all (p: lib.elem p enabled.networking.networkmanager.unmanaged) [
                  "interface-name:vm-eph-*"
                  "interface-name:dummy-ci-snat"
                ];
                assert lib.hasInfix "addr replace 10.99.2.1/24 dev vm-eph-1"
                  nonNetworkd.microvm.vms.ryza-eph-1.config.config.microvm.binScripts.tap-up;
                # Dispatcher & Caddy guard on cerberus.
                assert lib.all (flag: lib.hasInfix flag (builtins.unsafeDiscardStringContext dispExec)) [
                  "--trusted-jobs"
                  "--trusted-egress"
                  "--trusted-only"
                  "--allow-offline"
                  "--pools ${builtins.unsafeDiscardStringContext (toString dispInternal.trustedLargePoolsFile)}"
                ];
                assert
                  builtins.attrNames trustedPools == [
                    "noosphere-user"
                    "ugalabugala"
                  ];
                assert lib.all
                  (
                    name:
                    trustedPools.${name}.labels == [
                      "nix"
                      "nix-machines"
                      "nix-kvm"
                    ]
                  )
                  [
                    "ugalabugala"
                    "noosphere-user"
                  ];
                assert lib.hasInfix self.lib.lan.phalanx-eph dispatcher.services.caddy.extraConfig;
                assert lib.hasInfix self.lib.lan.phalanx-eph-trusted dispatcher.services.caddy.extraConfig;
                assert lib.hasInfix self.lib.lan.phalanx-eph-trusted
                  dispatcher.services.caddy.virtualHosts.${s3Host}.extraConfig;
                {
                  slot = slot;
                  pools = builtins.attrNames trustedPools;
                  untrusted = self.lib.lan.phalanx-eph;
                  trusted = self.lib.lan.phalanx-eph-trusted;
                };
            in
            # The flake reads the same file; on adds slots and the retired guests.
            assert
              import ../rites/_ci-slots.nix { } == {
                dispatcher = self.lib.ciDispatcher;
                hosts = self.lib.ciSlots;
                guard = self.lib.ciGuard;
                nodes = self.lib.ciNodes;
                inherit (self.lib) sccacheCiKey;
              };
            assert !off.dispatcher.takeover && on.dispatcher.takeover;
            assert on.dispatcher == off.dispatcher // { takeover = true; } && on.guard == off.guard;
            # Defaults: no label knob (only `nix` since PR 16), no
            # acknowledgement, two slots.
            assert !(on.dispatcher ? takeoverLabels) && !on.dispatcher.untrustedTakeover;
            assert
              builtins.attrNames on.hosts.ryza.slots == [
                "ryza-eph-1"
                "ryza-eph-2"
              ];
            assert
              builtins.attrNames threeSlots.hosts.ryza.slots == [
                "ryza-eph-1"
                "ryza-eph-2"
                "ryza-eph-3"
              ];
            assert
              lib.mapAttrs (_: spec: spec.index) threeSlots.hosts.ryza.slots == {
                ryza-eph-1 = 1;
                ryza-eph-2 = 2;
                ryza-eph-3 = 3;
              };
            assert on.hosts.ryza.slots.ryza-eph-1 == off.hosts.ryza.slots.ryza-eph-1;
            assert on.hosts.ryza.slots.ryza-eph-2.memory == 8;
            assert on.hosts.ryza.slots.ryza-eph-2.extraLabels == [ "nix-planner" ];
            assert !(on.hosts.ryza.slots.ryza-eph-1 ? extraLabels);
            assert on.hosts.ryza.slots.ryza-eph-2.vcpu == 2 && on.hosts.ryza.slots.ryza-eph-2.class == "std";
            assert on.hosts.ryza.legacyVMs == off.hosts.ryza.legacyVMs ++ retiredVMs;
            assert
              !(builtins.tryEval
                (data {
                  ryzaSlots = 3;
                  ryzaMemory = 27;
                }).hosts.ryza.slots
              ).success;
            assert !(builtins.tryEval (data { ryzaSlots = 4; }).hosts.ryza.slots).success;
            # Gate off: still no guest or CI credential on Ryza (HOM-32 PR 14).
            assert
              let
                before = eval "ryza" off.dispatcher off.hosts null [ ];
              in
              clean before
              && builtins.attrNames before.microvm.vms == [ "ryza-eph-1" ]
              && guestUnits before == [ ]
              && hasCiVar before == [ ];
            # The live shape: trust and trusted egress on, PR 11.
            assert ryzaOk sc [
              "ryza-eph-1"
              "ryza-eph-2"
            ];
            assert !on.dispatcher.protectStdSlots;
            assert lib.all (
              s:
              s.oom == [
                null
                null
                null
                null
              ]
              && s.high == null
              && s.MemoryMax == "${toString (s.memory + 1)}G"
            ) (ryzaProtection sc);
            # Ryza's free-space floor is unchanged (std overlay + /var + 10 GiB);
            # the /var share is the std class's (HOM-57), not inventory data.
            assert lib.all
              (
                spec:
                let
                  scInternal = sc.services.imperium.forgejoEphemeral.internal;
                in
                scInternal.slotctlSlots.${spec}.min_free_bytes
                == (100 + scInternal.slots.${spec}.varGiB + 10) * 1024 * 1024 * 1024
              )
              [
                "ryza-eph-1"
                "ryza-eph-2"
              ];
            assert ryzaOk protectedRyza [
              "ryza-eph-1"
              "ryza-eph-2"
            ];
            assert lib.all (
              s:
              s.oom == [
                1000
                1000
                1000
                1000
              ]
              && s.high == "${toString (s.memory * 1024 + 768)}M"
              && s.MemoryMax == "${toString (s.memory + 1)}G"
            ) (ryzaProtection protectedRyza);
            # Ryza keeps its SNAT addresses on its uplink: no dummy, no extra unit.
            assert
              !(protectedRyza.systemd.services ? forgejo-ephemeral-snat) && !(on.hosts.ryza.egress ? interface);
            assert onlyNoLarge cc && cerberusShape cc [ "ryza-eph-1" "ryza-eph-2" ] [ "nix" ];
            assert
              lib.mapAttrs (_: repo: "${repo.owner}/${repo.name}") pools.ugalabugala.trust.repos == {
                "1" = "manjo/omnissiah";
                "7" = "manjo/nopresh";
                "8" = "manjo/fishing";
                "9" = "manjo/rust-app-template";
                "30" = "manjo/pilot";
                "39" = "manjo/cuda-packages";
              };
            assert
              lib.mapAttrs (_: repo: "${repo.owner}/${repo.name}") pools.noosphere-user.trust.repos == {
                "188" = "manjo/mushroom-farmer";
                "221" = "manjo/auspex";
                "234" = "manjo/logios";
              };
            assert lib.all (pool: pools.${pool}.trust.users == [ "manjo" ] && !pools.${pool}.sccache.enable) [
              "ugalabugala"
              "noosphere-user"
            ];
            assert lib.all (repo: !repo.schedules) (
              builtins.attrValues (pools.ugalabugala.trust.repos // pools.noosphere-user.trust.repos)
            );
            assert
              pools.noosphere-org.labels == [ "nix" ]
              && pools.noosphere-org.dispatch == "owner"
              && pools.noosphere-org.trust.repos == { };
            assert ryzaOk sc3 [
              "ryza-eph-1"
              "ryza-eph-2"
              "ryza-eph-3"
            ];
            assert onlyNoLarge cc3 && cerberusShape cc3 [ "ryza-eph-1" "ryza-eph-2" "ryza-eph-3" ] [ "nix" ];
            # Trust off later never needs a code edit: the acknowledgement
            # alone. Without it, trust or trusted egress off is refused.
            assert
              clean (eval "ryza" ack.dispatcher ack.hosts pr11 [ ])
              && onlyNoLarge (eval "cerberus" ack.dispatcher ack.hosts pr11 [ ]);
            assert lib.all (host: refuses trustRefused (eval host on.dispatcher on.hosts pr11 [ ])) [
              "ryza"
              "cerberus"
            ];
            assert lib.all (host: refuses trustRefused (eval host (trusted on.dispatcher) on.hosts pr11 [ ])) [
              "ryza"
              "cerberus"
            ];
            assert lib.all (host: refuses trustRefused (eval host on.dispatcher (egressOn on.hosts) pr11 [ ])) [
              "ryza"
              "cerberus"
            ];
            assert
              clean (eval "ryza" (trusted on.dispatcher) (egressOn on.hosts) pr11 [ ])
              && onlyNoLarge (eval "cerberus" (trusted on.dispatcher) (egressOn on.hosts) pr11 [ ]);
            # Other preconditions.
            assert refuses "needs the remote dispatcher" (
              eval "ryza" (ack.dispatcher // { remote = false; }) ack.hosts pr11 [ ]
            );
            # machines.yml: on a served label, missing, or in a form the check can't read, is refused.
            assert refuses "it runs on nix" (withMachines ack.dispatcher machinesYml);
            # The old aliases are no served label any more (PR 16): such a job
            # waits until Forgejo cancels it, nothing dispatches it.
            assert
              !(refuses machinesRefused (
                withMachines ack.dispatcher "jobs:\n  build:\n    runs-on: nix-vm # trial\n"
              ));
            assert refuses ".forgejo/workflows/machines.yml is missing" (withMachines ack.dispatcher null);
            assert lib.all (workflow: refuses machinesRefused (withMachines ack.dispatcher workflow)) [
              "jobs:\n  build:\n    runs-on: nix\r\n"
              "jobs:\n  build:\n    runs-on: [nix-machines]\n"
              "jobs:\n  build:\n    runs-on:\n      - nix-machines\n"
              "jobs:\n  build:\n    runs-on: >-\n      nix\n"
              "jobs:\n  build:\n    \"runs-on\": nix-machines\n"
              "jobs:\n  build:\n    'runs-on': nix-machines\n"
              "jobs:\n  build:\n    runs-on : nix\n"
              "jobs:\n  b: {runs-on: nix}\n"
              "x: &l nix\njobs:\n  build:\n    runs-on: *l\n"
              "x: &d\n  runs-on: nix\njobs:\n  build:\n    <<: *d\n"
              "jobs:\n  build:\n    \"run\\x73-on\": nix\n"
              "jobs:\n  build:\n    runs-on: \${{ matrix.label }}\n"
            ];
            # The parser accepts these forms; only the missing large slot refuses.
            assert onlyNoLarge (
              withMachines ack.dispatcher "jobs:\n  build:\n    runs-on: nix-machines # PR 11\n    steps:\n      - run: echo hello\n"
            );
            assert onlyNoLarge (withMachines ack.dispatcher "jobs:\n  build:\n    - runs-on: nix-machines\n");
            assert onlyNoLarge (
              withMachines ack.dispatcher "jobs:\r\n  build:\r\n    runs-on: nix-machines\r\n"
            );
            pkgs.writeText "forgejo-ephemeral-takeover.json" (
              builtins.unsafeDiscardStringContext (
                builtins.toJSON {
                  slots = builtins.attrNames sc.microvm.vms;
                  pools = lib.mapAttrs (_: pool: {
                    inherit (pool) labels dispatch;
                    trusted = builtins.attrNames pool.trust.repos;
                  }) pools;
                  nodes = lib.genAttrs largeNodes nodeCutover;
                  phalanx = phalanxCutover;
                }
              )
            );
          # Exercise the Go dispatcher (driving real Go slotctl subprocesses with
          # loopback Forgejo and fake systemd tools) and verify the shared
          # dispatcher↔slotctl constants contract.
          forgejo-ephemeral-dispatcher-tests =
            let
              dispatcher = self'.packages.forgejo-dispatcher;
              slotctl = self'.packages.forgejo-slotctl;
            in
            pkgs.runCommand "forgejo-ephemeral-dispatcher-tests"
              {
                nativeBuildInputs = [ pkgs.go ];
                inherit dispatcher;
              }
              ''
                export SLOTCTL_CONSTANTS_JSON="$PWD/slotctl-constants.json"
                export GOCACHE="$TMPDIR/go-cache" CGO_ENABLED=0 GOTOOLCHAIN=local
                # Fail if either contract test was skipped or renamed: `go test`
                # exits 0 on "no tests to run" and on a skip.
                (cd ${dispatcher.src} && go test -v -run '^TestExportSlotctlConstants$' .) | tee export.log
                grep -q -- '--- PASS: TestExportSlotctlConstants' export.log
                test -s "$SLOTCTL_CONSTANTS_JSON"
                (cd ${slotctl.src} && go test -v -run '^TestSharedConstantsAndCodes$' .) | tee go-test.log
                grep -q -- '--- PASS: TestSharedConstantsAndCodes' go-test.log
                touch "$out"
              '';
          # HOM-137 PR 2: verify VictoriaMetrics rule ledger + custom-rule drift,
          # alert_source invariants, prober & backup-helper unit tests (with real
          # vmbackup), vmalert rule validation + latest-job alert unittest, shadow
          # Alertmanager config, and manifest safety invariants.
          victoria-metrics-shadow =
            let
              py = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
              runbooks = import ../taghmata/nixidy/apps/augur/victoria-metrics/_runbooks.nix { inherit lib; };
              appDir = "${self}/modules/taghmata/nixidy/apps/augur/victoria-metrics";
              manifestsDir = "${self}/modules/noosphere/taghmata/nixidy/manifests/prod/victoria-metrics";
              breakglassCheck =
                self.nixosConfigurations.terra.config.systemd.services.rke2-breakglass-check.serviceConfig.ExecStart;
              # vmalert-tool starts at 2000-01-01. Terra is exactly 30 days
              # away at 20m; mars is already expired and its check goes stale.
              epoch = 946684800;
              breakglassUnittest = pkgs.writeText "vm-rke2-breakglass-unittest.yaml" ''
                evaluation_interval: 1m
                rule_files:
                  - rules/VMRule-vm-rke2-breakglass.yaml
                tests:
                  - interval: 1m
                    input_series:
                      - series: 'rke2_admin_kubeconfig_expiry_timestamp_seconds{job="node-exporter",node="terra",instance="10.0.0.1:9100"}'
                        values: '${toString (epoch + 20 * 60 + 30 * 86400)}+0x20'
                      - series: 'rke2_admin_kubeconfig_expiry_timestamp_seconds{job="node-exporter",node="mars",instance="10.0.0.2:9100"}'
                        values: '${toString (epoch - 60)}+0x20'
                      - series: 'rke2_admin_kubeconfig_expiry_timestamp_seconds{job="node-exporter",node="phobos",instance="10.0.0.3:9100"}'
                        values: '${toString (epoch + 31 * 86400)}+0x20'
                      - series: 'rke2_admin_kubeconfig_expiry_timestamp_seconds{job="node-exporter",node="lucius",instance="10.0.0.4:9100"}'
                        values: '${toString (epoch - 60)}+0x20'
                      - series: 'rke2_admin_kubeconfig_check_timestamp_seconds{job="node-exporter",node="terra",instance="10.0.0.1:9100"}'
                        values: '${toString epoch}+0x20'
                      - series: 'rke2_admin_kubeconfig_check_timestamp_seconds{job="node-exporter",node="mars",instance="10.0.0.2:9100"}'
                        values: '${toString (epoch - 2 * 3600)}+0x20'
                    alert_rule_test:
                      - eval_time: 20m
                        alertname: RKE2AdminKubeconfigExpiring
                        exp_alerts:
                          - exp_labels:
                              job: node-exporter
                              node: terra
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-rke2-breakglass" "RKE2AdminKubeconfigExpiring"}"
                              summary: "RKE2 break-glass kubeconfig on terra expires within 30 days or has expired"
                              description: "Check the RKE2 admin certificate and plan a one-node-at-a-time renewal; see docs/manual.md \"Etcd restore path and break-glass (HOM-162)\"."
                          - exp_labels:
                              job: node-exporter
                              node: mars
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-rke2-breakglass" "RKE2AdminKubeconfigExpiring"}"
                              summary: "RKE2 break-glass kubeconfig on mars expires within 30 days or has expired"
                              description: "Check the RKE2 admin certificate and plan a one-node-at-a-time renewal; see docs/manual.md \"Etcd restore path and break-glass (HOM-162)\"."
                      - eval_time: 20m
                        alertname: RKE2AdminKubeconfigCheckUnavailable
                        exp_alerts:
                          - exp_labels:
                              job: node-exporter
                              node: mars
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-rke2-breakglass" "RKE2AdminKubeconfigCheckUnavailable"}"
                              summary: "No fresh RKE2 break-glass kubeconfig check on mars"
                              description: "Check journalctl -u rke2-breakglass-check on the fabricator and verify the node-exporter textfile scrape."
                          - exp_labels:
                              job: node-exporter
                              node: phobos
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-rke2-breakglass" "RKE2AdminKubeconfigCheckUnavailable"}"
                              summary: "No fresh RKE2 break-glass kubeconfig check on phobos"
                              description: "Check journalctl -u rke2-breakglass-check on the fabricator and verify the node-exporter textfile scrape."
              '';
              backupUnittest = pkgs.writeText "vm-backup-unittest.yaml" ''
                evaluation_interval: 1m
                rule_files:
                  - rules/VMRule-vm-victoria-metrics-health.yaml
                tests:
                  - interval: 1m
                    input_series:
                      - series: 'kube_job_status_failed{namespace="observability",job_name="victoria-metrics-backup-1000"}'
                        values: '1+0x25'
                      - series: 'kube_job_created{namespace="observability",job_name="victoria-metrics-backup-1000"}'
                        values: '1000+0x25'
                      - series: 'kube_job_status_failed{namespace="observability",job_name="victoria-metrics-backup-2000"}'
                        values: '_ _ _ _ _ _ _ _ _ _ _ _ 0+0x15'
                      - series: 'kube_job_created{namespace="observability",job_name="victoria-metrics-backup-2000"}'
                        values: '_ _ _ _ _ _ _ _ _ _ _ _ 2000+0x15'
                      - series: 'kube_job_status_failed{namespace="observability",job_name="victoria-metrics-backup-weekly-1000"}'
                        values: '1+0x25'
                      - series: 'kube_job_created{namespace="observability",job_name="victoria-metrics-backup-weekly-1000"}'
                        values: '1000+0x25'
                      - series: 'kube_job_status_failed{namespace="observability",job_name="victoria-metrics-backup-weekly-2000"}'
                        values: '_ _ _ _ _ _ _ _ _ _ _ _ 0+0x15'
                      - series: 'kube_job_created{namespace="observability",job_name="victoria-metrics-backup-weekly-2000"}'
                        values: '_ _ _ _ _ _ _ _ _ _ _ _ 2000+0x15'
                    alert_rule_test:
                      - eval_time: 6m
                        alertname: VictoriaMetricsBackupJobFailed
                        exp_alerts:
                          - exp_labels:
                              namespace: observability
                              job_name: victoria-metrics-backup-1000
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-victoria-metrics-health" "VictoriaMetricsBackupJobFailed"}"
                              summary: "Latest nightly VictoriaMetrics backup job victoria-metrics-backup-1000 failed"
                              description: "The most recent Job for CronJob observability/victoria-metrics-backup failed. Check logs for gc-stale-snapshots and vmbackup-latest."
                      - eval_time: 15m
                        alertname: VictoriaMetricsBackupJobFailed
                        exp_alerts: []
                      - eval_time: 6m
                        alertname: VictoriaMetricsBackupWeeklyJobFailed
                        exp_alerts:
                          - exp_labels:
                              namespace: observability
                              job_name: victoria-metrics-backup-weekly-1000
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-victoria-metrics-health" "VictoriaMetricsBackupWeeklyJobFailed"}"
                              summary: "Latest weekly VictoriaMetrics backup rotation victoria-metrics-backup-weekly-1000 failed"
                              description: "The most recent Job for CronJob observability/victoria-metrics-backup-weekly failed. Check logs for bootstrap-weekly, rotate-current-to-previous, and snapshot-latest-to-current."
                      - eval_time: 15m
                        alertname: VictoriaMetricsBackupWeeklyJobFailed
                        exp_alerts: []
              '';
              # vm-backups' etcd rules (HOM-163 PR 2), with the label set
              # production carries: node=<host> from the DaemonSet scrape
              # (#364) and the .prom's own node label as exported_node.
              etcdUnittest = pkgs.writeText "vm-etcd-unittest.yaml" ''
                # vm-backups' etcd rules (HOM-163 PR 2), with the label set production carries:
                # job="node-exporter" plus node=<host> (copied from the pod by the DaemonSet
                # scrape, #364), and the .prom's own node label arriving as exported_node.
                # vmalert-tool evaluates on a fixed 2000-01-01 clock, so the epochs below are
                # from 1999-12-31: only their distance from that clock matters (27 h vs 1 h).
                evaluation_interval: 1m
                rule_files:
                  - rules/VMRule-vm-backups.yaml
                tests:
                  - interval: 1m
                    input_series:
                      # terra: the metric is present but its value is 27 h old (a whole snapshot
                      # cycle was missed).
                      - series: 'etcd_snapshot_backup_newest_timestamp_seconds{job="node-exporter",node="terra",instance="192.168.1.138:9100",exported_node="terra",namespace="observability",pod="kube-prometheus-stack-prometheus-node-exporter-jgs9n",service="kube-prometheus-stack-prometheus-node-exporter",container="node-exporter",endpoint="http-metrics",prometheus="observability/victoria-metrics"}'
                        values: '946587600+0x130'
                      # luna: archived an hour ago, must not alert.
                      - series: 'etcd_snapshot_backup_newest_timestamp_seconds{job="node-exporter",node="luna",instance="192.168.1.232:9100",exported_node="luna",namespace="observability",pod="kube-prometheus-stack-prometheus-node-exporter-xffsd",service="kube-prometheus-stack-prometheus-node-exporter",container="node-exporter",endpoint="http-metrics",prometheus="observability/victoria-metrics"}'
                        values: '946681200+0x130'
                      # sol and mars export nothing: never reported.
                    alert_rule_test:
                      - eval_time: 45m
                        alertname: EtcdSnapshotOffNodeStale
                        exp_alerts:
                          - exp_labels:
                              job: node-exporter
                              node: terra
                              instance: 192.168.1.138:9100
                              exported_node: terra
                              namespace: observability
                              pod: kube-prometheus-stack-prometheus-node-exporter-jgs9n
                              service: kube-prometheus-stack-prometheus-node-exporter
                              container: node-exporter
                              endpoint: http-metrics
                              prometheus: observability/victoria-metrics
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-backups" "EtcdSnapshotOffNodeStale"}"
                              summary: "The newest etcd snapshot off terra is more than 26 hours old"
                              description: "The newest etcd snapshot in terra's last successful borg archive was already older than 26 hours, so either RKE2 stopped writing snapshots (disk full, etcd unhealthy, its snapshot schedule changed) or the job has not archived a fresh one since. The metric is written only after a successful run, so a failing job shows here as well as in BorgBackupFailed. Check `ls -lh /var/lib/rancher/rke2/server/db/snapshots` on terra and `journalctl -u borgbackup-job-nas` there. See docs/manual.md \"Backups\"."
                      - eval_time: 45m
                        alertname: EtcdSnapshotBackupMissing
                        exp_alerts: []
                      - eval_time: 2h
                        alertname: EtcdSnapshotOffNodeStale
                        exp_alerts:
                          - exp_labels:
                              job: node-exporter
                              node: terra
                              instance: 192.168.1.138:9100
                              exported_node: terra
                              namespace: observability
                              pod: kube-prometheus-stack-prometheus-node-exporter-jgs9n
                              service: kube-prometheus-stack-prometheus-node-exporter
                              container: node-exporter
                              endpoint: http-metrics
                              prometheus: observability/victoria-metrics
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-backups" "EtcdSnapshotOffNodeStale"}"
                              summary: "The newest etcd snapshot off terra is more than 26 hours old"
                              description: "The newest etcd snapshot in terra's last successful borg archive was already older than 26 hours, so either RKE2 stopped writing snapshots (disk full, etcd unhealthy, its snapshot schedule changed) or the job has not archived a fresh one since. The metric is written only after a successful run, so a failing job shows here as well as in BorgBackupFailed. Check `ls -lh /var/lib/rancher/rke2/server/db/snapshots` on terra and `journalctl -u borgbackup-job-nas` there. See docs/manual.md \"Backups\"."
                      - eval_time: 2h
                        alertname: EtcdSnapshotBackupMissing
                        exp_alerts:
                          - exp_labels:
                              job: node-exporter
                              node: mars
                              instance: mars
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-backups" "EtcdSnapshotBackupMissing"}"
                              summary: "mars has never reported a successful etcd snapshot backup"
                              description: "mars is a fabricator and a backup client (cartographa backup.clients), but the cluster node exporter has no etcd_snapshot_backup_newest_timestamp_seconds for it: the etcd snapshot module is not deployed there, its pre-check failed every run (the .prom is written only after a successful archive), the textfile directory is gone, or the cluster node-exporter DaemonSet no longer reads it. `journalctl -u borgbackup-job-nas` and `ls -lh /var/lib/rancher/rke2/server/db/snapshots` on mars. See docs/manual.md \"Backups\"."
                          - exp_labels:
                              job: node-exporter
                              node: phobos
                              instance: phobos
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-backups" "EtcdSnapshotBackupMissing"}"
                              summary: "phobos has never reported a successful etcd snapshot backup"
                              description: "phobos is a fabricator and a backup client (cartographa backup.clients), but the cluster node exporter has no etcd_snapshot_backup_newest_timestamp_seconds for it: the etcd snapshot module is not deployed there, its pre-check failed every run (the .prom is written only after a successful archive), the textfile directory is gone, or the cluster node-exporter DaemonSet no longer reads it. `journalctl -u borgbackup-job-nas` and `ls -lh /var/lib/rancher/rke2/server/db/snapshots` on phobos. See docs/manual.md \"Backups\"."
              '';
              # vm-backups' garage-backup metadata rules (HOM-251), with the
              # DaemonSet scrape's label set (no node label in the .prom, so no
              # exported_node), on vmalert-tool's 2000-01-01T00:00:00Z clock
              # (946684800).
              garageMetaUnittest = pkgs.writeText "vm-garage-meta-unittest.yaml" ''
                evaluation_interval: 1m
                rule_files:
                  - rules/VMRule-vm-backups.yaml
                tests:
                  # terra archived a snapshot that started 33 h ago, and this run's check failed.
                  - interval: 1m
                    input_series:
                      - series: 'garage_metadata_backup_snapshot_timestamp_seconds{job="node-exporter",node="terra",instance="192.168.1.138:9100",cluster="garage-backup",namespace="observability",pod="kube-prometheus-stack-prometheus-node-exporter-jgs9n",service="kube-prometheus-stack-prometheus-node-exporter",container="node-exporter",endpoint="http-metrics",prometheus="observability/victoria-metrics"}'
                        values: '946566000+0x60'
                      - series: 'garage_metadata_backup_ok{job="node-exporter",node="terra",instance="192.168.1.138:9100",cluster="garage-backup",namespace="observability",pod="kube-prometheus-stack-prometheus-node-exporter-jgs9n",service="kube-prometheus-stack-prometheus-node-exporter",container="node-exporter",endpoint="http-metrics",prometheus="observability/victoria-metrics"}'
                        values: '0+0x60'
                    alert_rule_test:
                      - eval_time: 20m
                        alertname: GarageMetadataSnapshotOffNodeStale
                        exp_alerts: []
                      - eval_time: 20m
                        alertname: GarageMetadataSnapshotInvalid
                        exp_alerts: []
                      - eval_time: 45m
                        alertname: GarageMetadataSnapshotOffNodeStale
                        exp_alerts:
                          - exp_labels:
                              job: node-exporter
                              node: terra
                              instance: 192.168.1.138:9100
                              cluster: garage-backup
                              namespace: observability
                              pod: kube-prometheus-stack-prometheus-node-exporter-jgs9n
                              service: kube-prometheus-stack-prometheus-node-exporter
                              container: node-exporter
                              endpoint: http-metrics
                              prometheus: observability/victoria-metrics
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-backups" "GarageMetadataSnapshotOffNodeStale"}"
                              summary: "The newest garage-backup metadata snapshot off terra is more than 32 hours old"
                              description: "The garage-backup metadata snapshot in terra's last successful borg archive started more than 32 hours ago. Either Garage stopped writing snapshots (the storage pod restarting more often than every 3 h, a full disk), the staging check keeps rejecting them (GarageMetadataSnapshotInvalid), or borg has not succeeded since (BorgBackupFailed). Check `ls -l /mnt/storage/garage/pvc-*_garage-operator_metadata-garage-backup-*/snapshots` and `journalctl -u borgbackup-job-nas | grep garage-meta-stage` on terra. See docs/manual.md \"Garage-backup metadata restore (HOM-251)\"."
                      - eval_time: 45m
                        alertname: GarageMetadataSnapshotInvalid
                        exp_alerts:
                          - exp_labels:
                              job: node-exporter
                              node: terra
                              instance: 192.168.1.138:9100
                              cluster: garage-backup
                              namespace: observability
                              pod: kube-prometheus-stack-prometheus-node-exporter-jgs9n
                              service: kube-prometheus-stack-prometheus-node-exporter
                              container: node-exporter
                              endpoint: http-metrics
                              prometheus: observability/victoria-metrics
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-backups" "GarageMetadataSnapshotInvalid"}"
                              summary: "terra's last borg run archived no fresh garage-backup metadata snapshot"
                              description: "In terra's last successful borg run, staging the newest garage-backup metadata snapshot failed, so the archive holds the previous staged copy, if any. Causes: no or several garage-backup metadata PV directories under /mnt/storage/garage, no complete snapshot, the newest complete one older than 15 h or under 1 MiB, a failed quick_check, or no node_key. `journalctl -u borgbackup-job-nas | grep garage-meta-stage` on terra names it. See docs/manual.md \"Garage-backup metadata restore (HOM-251)\"."
                      - eval_time: 45m
                        alertname: GarageMetadataBackupMissing
                        exp_alerts: []
                  # terra archived a 1 h old snapshot and its check passed: still quiet at 27 h (28 h old).
                  - interval: 1m
                    input_series:
                      - series: 'garage_metadata_backup_snapshot_timestamp_seconds{job="node-exporter",node="terra",instance="192.168.1.138:9100",cluster="garage-backup"}'
                        values: '946681200+0x1650'
                      - series: 'garage_metadata_backup_ok{job="node-exporter",node="terra",instance="192.168.1.138:9100",cluster="garage-backup"}'
                        values: '1+0x1650'
                    alert_rule_test:
                      - eval_time: 27h
                        alertname: GarageMetadataSnapshotOffNodeStale
                        exp_alerts: []
                      - eval_time: 27h
                        alertname: GarageMetadataSnapshotInvalid
                        exp_alerts: []
                      - eval_time: 27h
                        alertname: GarageMetadataBackupMissing
                        exp_alerts: []
                  # Staging has never succeeded: only the ok series, no timestamp.
                  - interval: 1m
                    input_series:
                      - series: 'garage_metadata_backup_ok{job="node-exporter",node="terra",instance="192.168.1.138:9100",cluster="garage-backup"}'
                        values: '0+0x1650'
                    alert_rule_test:
                      - eval_time: 25h
                        alertname: GarageMetadataBackupMissing
                        exp_alerts: []
                      - eval_time: 27h
                        alertname: GarageMetadataBackupMissing
                        exp_alerts:
                          - exp_labels:
                              job: node-exporter
                              node: terra
                              instance: terra
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-backups" "GarageMetadataBackupMissing"}"
                              summary: "terra has never reported an archived garage-backup metadata snapshot"
                              description: "terra is in cartographa backup.garageMetadataHosts, but the cluster node exporter has no garage_metadata_backup_snapshot_timestamp_seconds for it: the module is not deployed there, no borg run has succeeded since, staging has never succeeded (see GarageMetadataSnapshotInvalid), or the textfile directory is not read. `journalctl -u borgbackup-job-nas` and `ls -l /mnt/storage/garage-metadata-backup-staging/current` on terra. See docs/manual.md \"Garage-backup metadata restore (HOM-251)\"."
              '';
              # vm-backups' cerberus PostgreSQL dump rules (HOM-249), evaluated on
              # vmalert-tool's fixed 2000-01-01T00:00:00Z clock (946684800).
              pgBackupUnittest = pkgs.writeText "vm-pg-backup-unittest.yaml" ''
                evaluation_interval: 1m
                rule_files:
                  - rules/VMRule-vm-backups.yaml
                tests:
                  - interval: 1m
                    input_series:
                      # vaultwarden: 31 h old at t=0 -> fires PostgresqlBackupOffHostStale after 30m.
                      - series: 'postgresql_backup_newest_timestamp_seconds{job="cerberus-node",instance="192.168.1.105:9100",database="vaultwarden"}'
                        values: '946573200+0x1650'
                      # forgejo, hass, immich, nopresh: 1 h old at t=0 (28 h old at 27h -> still <= 30 h).
                      - series: 'postgresql_backup_newest_timestamp_seconds{job="cerberus-node",instance="192.168.1.105:9100",database="forgejo"}'
                        values: '946681200+0x1650'
                      - series: 'postgresql_backup_newest_timestamp_seconds{job="cerberus-node",instance="192.168.1.105:9100",database="hass"}'
                        values: '946681200+0x1650'
                      - series: 'postgresql_backup_newest_timestamp_seconds{job="cerberus-node",instance="192.168.1.105:9100",database="immich"}'
                        values: '946681200+0x1650'
                      - series: 'postgresql_backup_newest_timestamp_seconds{job="cerberus-node",instance="192.168.1.105:9100",database="nopresh"}'
                        values: '946681200+0x1650'
                      # pilot exports nothing: triggers PostgresqlBackupMissing after 26h.
                    alert_rule_test:
                      - eval_time: 20m
                        alertname: PostgresqlBackupOffHostStale
                        exp_alerts: []
                      - eval_time: 45m
                        alertname: PostgresqlBackupOffHostStale
                        exp_alerts:
                          - exp_labels:
                              job: cerberus-node
                              instance: 192.168.1.105:9100
                              database: vaultwarden
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-backups" "PostgresqlBackupOffHostStale"}"
                              summary: "The newest archived cerberus PostgreSQL dump for vaultwarden is more than 30 hours old"
                              description: "The newest vaultwarden pg_dump in cerberus's last successful borg archive was already older than 30 hours, so either postgresqlBackup-vaultwarden.service stopped writing fresh dumps to /mnt/nas/postgres_backup/manjo or borgbackup-job-nas on cerberus has not archived one since. The metric is written only after a successful borg run, so a failing job shows here as well as in BorgBackupFailed. Check `systemctl status postgresqlBackup-vaultwarden` and `journalctl -u borgbackup-job-nas` on cerberus. See docs/manual.md \"Backups\"."
                      - eval_time: 45m
                        alertname: PostgresqlBackupMissing
                        exp_alerts: []
                      - eval_time: 27h
                        alertname: PostgresqlBackupMissing
                        exp_alerts:
                          - exp_labels:
                              job: cerberus-node
                              instance: cerberus
                              database: pilot
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-backups" "PostgresqlBackupMissing"}"
                              summary: "cerberus is not reporting a verified archived PostgreSQL dump for pilot"
                              description: "cerberus exports no postgresql_backup_newest_timestamp_seconds for database pilot (cartographa backup.cerberusDatabases): the backup metrics are not deployed, no Borg run has succeeded, or the pre-check for pilot failed during the last successful run. Check `journalctl -u borgbackup-job-nas` and `ls -lh /mnt/nas/postgres_backup/manjo/pilot-*.dump` on cerberus. See docs/manual.md \"Backups\"."
                  - interval: 1m
                    input_series:
                      - series: 'postgresql_backup_dump_ok{job="cerberus-node",instance="192.168.1.105:9100",database="pilot"}'
                        values: '0+0x45'
                      - series: 'postgresql_backup_dump_ok{job="cerberus-node",instance="192.168.1.105:9100",database="vaultwarden"}'
                        values: '1+0x45'
                    alert_rule_test:
                      - eval_time: 20m
                        alertname: PostgresqlBackupDumpInvalid
                        exp_alerts: []
                      - eval_time: 45m
                        alertname: PostgresqlBackupDumpInvalid
                        exp_alerts:
                          - exp_labels:
                              job: cerberus-node
                              instance: 192.168.1.105:9100
                              database: pilot
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-backups" "PostgresqlBackupDumpInvalid"}"
                              summary: "The cerberus PostgreSQL dump for pilot failed its backup check"
                              description: "In the last successful borg run on cerberus, the newest scheduled dump for pilot was missing, at least 26 hours old, or unreadable by pg_restore --list. Borg still ran. Check `systemctl status postgresqlBackup-pilot` and `journalctl -u borgbackup-job-nas` on cerberus. See docs/manual.md \"Backups\"."
              '';
              # vm-backups' per-repository rules (HOM-304). The textfile is scraped
              # continuously, so the input series are dense (1m) like production;
              # `offset 2d` then reads the value two days earlier, and is empty for a
              # repository younger than two days (the whole-seed first value must not
              # page). cerberus is a clan client (job="cerberus-node", host label),
              # terra an RKE2 client (job="node-exporter", node label). vmalert-tool's
              # clock is 2000-01-01 (946684800); 2d = 2880m.
              repoStatsUnittest = pkgs.writeText "vm-borg-repo-unittest.yaml" ''
                evaluation_interval: 1m
                rule_files:
                  - rules/VMRule-vm-backups.yaml
                tests:
                  # GrowingFast: cerberus jumps 10->30 GiB at 48h; terra stable; ryza a
                  # new repository whose first value is the whole 15 GiB seed.
                  - interval: 1m
                    input_series:
                      - series: 'borgbackup_repo_deduplicated_size_bytes{job="cerberus-node",instance="cerberus",host="cerberus",borg_job="nas"}'
                        values: '10737418240+0x2879 32212254720+0x120'
                      - series: 'borgbackup_repo_deduplicated_size_bytes{job="node-exporter",node="terra",instance="192.168.1.138:9100",borg_job="nas"}'
                        values: '10737418240+0x3120'
                      - series: 'borgbackup_repo_deduplicated_size_bytes{job="ryza-node",instance="ryza",host="ryza",borg_job="nas"}'
                        values: '16106127360+0x3120'
                    alert_rule_test:
                      - eval_time: 1h
                        alertname: BorgRepoGrowingFast
                        exp_alerts: []
                      # New repository: first value is the whole seed, offset 2d empty.
                      - eval_time: 24h
                        alertname: BorgRepoGrowingFast
                        exp_alerts: []
                      - eval_time: 47h
                        alertname: BorgRepoGrowingFast
                        exp_alerts: []
                      - eval_time: 50h
                        alertname: BorgRepoGrowingFast
                        exp_alerts:
                          - exp_labels:
                              job: cerberus-node
                              instance: cerberus
                              host: cerberus
                              borg_job: nas
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-backups" "BorgRepoGrowingFast"}"
                              summary: "cerberus's borg repository grew unusually fast"
                              description: "The deduplicated size of cerberus's borg repository grew by more than 5 GiB in two days. Something big entered a backup: a new large state folder, a dump that stopped deduplicating, or logs. Normal growth is well under 1 GiB a day (docs/manual.md \"Backups\", \"Growth and compaction\"). Check what the newest archives added with `borg-job-nas list` and `journalctl -u borgbackup-job-nas` on cerberus."
                  # Shrinking is a collapse (>half AND >1 GiB), not routine retention:
                  # cerberus prunes 1.5 GiB out of 15 GiB (does not fire); terra loses
                  # 10 GiB out of 15 GiB, more than half (fires).
                  - interval: 1m
                    input_series:
                      - series: 'borgbackup_repo_deduplicated_size_bytes{job="cerberus-node",instance="cerberus",host="cerberus",borg_job="nas"}'
                        values: '16106127360+0x2879 14495514624+0x120'
                      - series: 'borgbackup_repo_deduplicated_size_bytes{job="node-exporter",node="terra",instance="192.168.1.138:9100",borg_job="nas"}'
                        values: '16106127360+0x2879 5368709120+0x120'
                    alert_rule_test:
                      - eval_time: 47h
                        alertname: BorgRepoShrinking
                        exp_alerts: []
                      - eval_time: 50h
                        alertname: BorgRepoShrinking
                        exp_alerts:
                          - exp_labels:
                              job: node-exporter
                              node: terra
                              instance: 192.168.1.138:9100
                              borg_job: nas
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-backups" "BorgRepoShrinking"}"
                              summary: "terra's borg repository size collapsed"
                              description: "More than half of the deduplicated size of the archives borg lists on terra disappeared in two days (and more than 1 GiB). This size falls when prune removes archives, so routine retention only drops a little; a collapse means most archives were removed, a mass prune or delete. The repository on the NAS does not shrink until it is compacted. Compare `borg-job-nas list` on terra with what retention should keep and read the NAS transactions log and snapshots before touching anything (docs/manual.md \"Backups\", \"Growth and compaction\")."
                  # ArchiveCountFalling: cerberus 35->20 (fires); terra 35->34, normal
                  # retention churn (does not).
                  - interval: 1m
                    input_series:
                      - series: 'borgbackup_repo_archives{job="cerberus-node",instance="cerberus",host="cerberus",borg_job="nas"}'
                        values: '35+0x2879 20+0x120'
                      - series: 'borgbackup_repo_archives{job="node-exporter",node="terra",instance="192.168.1.138:9100",borg_job="nas"}'
                        values: '35+0x2879 34+0x120'
                    alert_rule_test:
                      - eval_time: 47h
                        alertname: BorgRepoArchiveCountFalling
                        exp_alerts: []
                      - eval_time: 50h
                        alertname: BorgRepoArchiveCountFalling
                        exp_alerts:
                          - exp_labels:
                              job: cerberus-node
                              instance: cerberus
                              host: cerberus
                              borg_job: nas
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-backups" "BorgRepoArchiveCountFalling"}"
                              summary: "cerberus's borg repository lost archives"
                              description: "cerberus's borg repository has more than 5 fewer archives than two days ago, beyond normal retention churn. A deliberate `borg delete` plus prune can look routine in the transactions log. Compare `borg-job-nas list` on cerberus with what retention should keep and check the NAS snapshots (docs/manual.md \"Backups\", \"Growth and compaction\")."
                  # StatsStale: cerberus keeps backing up (last_success advances) but the
                  # repo's last archive time is frozen (collection failing) -> gap > 2d.
                  # terra's last archive tracks its last success (600s behind) -> healthy.
                  - interval: 1m
                    input_series:
                      - series: 'borgbackup_last_success_timestamp_seconds{job="cerberus-node",instance="cerberus",host="cerberus",borg_job="nas"}'
                        values: '946684800+60x3120'
                      - series: 'borgbackup_repo_last_archive_timestamp_seconds{job="cerberus-node",instance="cerberus",host="cerberus",borg_job="nas"}'
                        values: '946684800+0x3120'
                      - series: 'borgbackup_last_success_timestamp_seconds{job="node-exporter",node="terra",instance="192.168.1.138:9100",borg_job="nas"}'
                        values: '946684800+60x3120'
                      - series: 'borgbackup_repo_last_archive_timestamp_seconds{job="node-exporter",node="terra",instance="192.168.1.138:9100",borg_job="nas"}'
                        values: '946684200+60x3120'
                    alert_rule_test:
                      - eval_time: 47h
                        alertname: BorgRepoStatsStale
                        exp_alerts: []
                      - eval_time: 50h
                        alertname: BorgRepoStatsStale
                        exp_alerts:
                          - exp_labels:
                              job: cerberus-node
                              instance: cerberus
                              host: cerberus
                              borg_job: nas
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-backups" "BorgRepoStatsStale"}"
                              summary: "cerberus's borg repository stats stopped being collected"
                              description: "The newest archive in cerberus's repository metrics is more than 2 days older than its last successful backup, so the per-repository stats stopped being collected although backups still succeed: `borg info`/`borg list` in the job's postHook keep failing (a held lock, a cache or key problem). The size and history panels for cerberus are stale. Check `journalctl -u borgbackup-job-nas | grep 'borg repo stats'` on cerberus. See docs/manual.md \"Backups\"."
              '';
              # vm-etcd rules (etcd-metrics): the label set the VMNodeScrape
              # carries in production, job="etcd" plus node=<hostname> and
              # instance=<node-ip>:2381 (cartographa.hosts). Histograms use
              # increasing bucket counters so rate() yields a nonzero, steady
              # distribution; vmalert-tool evaluates on the fixed 2000-01-01
              # clock, so only relative times matter.
              etcdAlertUnittest = pkgs.writeText "vm-etcd-alerts-unittest.yaml" ''
                evaluation_interval: 1m
                rule_files:
                  - rules/VMRule-vm-etcd.yaml
                tests:
                  - interval: 1m
                    name: etcdMembersDown
                    input_series:
                      - series: 'up{job="etcd",node="terra",instance="192.168.1.138:2381"}'
                        values: '0+0x60'
                      - series: 'up{job="etcd",node="luna",instance="192.168.1.232:2381"}'
                        values: '1+0x60'
                      - series: 'up{job="etcd",node="sol",instance="192.168.1.42:2381"}'
                        values: '1+0x60'
                      - series: 'up{job="etcd",node="mars",instance="192.168.1.44:2381"}'
                        values: '1+0x60'
                    alert_rule_test:
                      - eval_time: 9m
                        alertname: etcdMembersDown
                        exp_alerts: []
                      - eval_time: 20m
                        alertname: etcdMembersDown
                        exp_alerts:
                          - exp_labels:
                              job: etcd
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-etcd" "etcdMembersDown"}"
                              summary: "etcd has 1 member(s) down"
                              description: "1 etcd member(s) have not been scraped for 10 minutes (job=etcd). With 4 members quorum survives one down; two down takes the cluster down. Check `kubectl --context default get nodes -l role=control-plane`, `etcdctl endpoint health` from a healthy member, and `journalctl -u rke2-server` on the affected node(s)."
                  - interval: 1m
                    name: etcdNoLeader
                    input_series:
                      - series: 'etcd_server_has_leader{job="etcd",node="terra",instance="192.168.1.138:2381"}'
                        values: '0+0x10'
                      - series: 'etcd_server_has_leader{job="etcd",node="luna",instance="192.168.1.232:2381"}'
                        values: '1+0x10'
                    alert_rule_test:
                      - eval_time: 2m
                        alertname: etcdNoLeader
                        exp_alerts:
                          - exp_labels:
                              job: etcd
                              node: terra
                              instance: 192.168.1.138:2381
                              severity: critical
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-etcd" "etcdNoLeader"}"
                              summary: "etcd member terra has no leader"
                              description: "etcd_server_has_leader has been 0 on terra for 1 minute: the member cannot elect or reach a leader. This usually accompanies an etcd outage or a network partition, and the apiserver may already be failing. Check `etcdctl endpoint health` and `journalctl -u rke2-server` on terra."
                  - interval: 1m
                    name: etcdHighNumberOfLeaderChanges
                    input_series:
                      - series: 'etcd_server_leader_changes_seen_total{job="etcd",node="terra",instance="192.168.1.138:2381"}'
                        values: '0+1x25'
                    alert_rule_test:
                      - eval_time: 2m
                        alertname: etcdHighNumberOfLeaderChanges
                        exp_alerts: []
                      - eval_time: 20m
                        alertname: etcdHighNumberOfLeaderChanges
                        exp_alerts:
                          - exp_labels:
                              job: etcd
                              node: terra
                              instance: 192.168.1.138:2381
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-etcd" "etcdHighNumberOfLeaderChanges"}"
                              summary: "etcd has seen 15 leader changes in 15 minutes on terra"
                              description: "Frequent elections are a sign of insufficient resources, high network latency, or disruption by other components. Check `etcdctl endpoint status -w table`, correlate with node load (the CI slots on luna/sol/terra), and the fsync/commit duration alerts."
                  - interval: 1m
                    name: etcdHighFsyncDurationsWarning
                    input_series:
                      # p99 ~= 0.995s: above the 0.5s warning, below the 1s critical.
                      - series: 'etcd_disk_wal_fsync_duration_seconds_bucket{job="etcd",node="terra",instance="192.168.1.138:2381",le="0.5"}'
                        values: '0+0x60'
                      - series: 'etcd_disk_wal_fsync_duration_seconds_bucket{job="etcd",node="terra",instance="192.168.1.138:2381",le="1"}'
                        values: '0+10x60'
                      - series: 'etcd_disk_wal_fsync_duration_seconds_bucket{job="etcd",node="terra",instance="192.168.1.138:2381",le="+Inf"}'
                        values: '0+10x60'
                    alert_rule_test:
                      - eval_time: 20m
                        alertname: etcdHighFsyncDurations
                        exp_alerts:
                          - exp_labels:
                              job: etcd
                              node: terra
                              instance: 192.168.1.138:2381
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-etcd" "etcdHighFsyncDurations"}"
                              summary: "etcd WAL fsync p99 is 0.9949999999999999s on terra"
                              description: "The 99th percentile WAL fsync duration has been above 0.5s for 10 minutes. Slow fsync means the datastore disk cannot keep up and etcd writes (hence the apiserver) stall. Check `iostat`, SMART, and `journalctl -u rke2-server` on terra."
                  - interval: 1m
                    name: etcdHighFsyncDurationsCritical
                    input_series:
                      # Every observation in (1s, 2s]: p99 ~= 1.99s, above the
                      # 1s critical (and also the 0.5s warning).
                      - series: 'etcd_disk_wal_fsync_duration_seconds_bucket{job="etcd",node="luna",instance="192.168.1.232:2381",le="0.5"}'
                        values: '0+0x60'
                      - series: 'etcd_disk_wal_fsync_duration_seconds_bucket{job="etcd",node="luna",instance="192.168.1.232:2381",le="1"}'
                        values: '0+0x60'
                      - series: 'etcd_disk_wal_fsync_duration_seconds_bucket{job="etcd",node="luna",instance="192.168.1.232:2381",le="2"}'
                        values: '0+10x60'
                      - series: 'etcd_disk_wal_fsync_duration_seconds_bucket{job="etcd",node="luna",instance="192.168.1.232:2381",le="+Inf"}'
                        values: '0+10x60'
                    alert_rule_test:
                      - eval_time: 20m
                        alertname: etcdHighFsyncDurations
                        exp_alerts:
                          - exp_labels:
                              job: etcd
                              node: luna
                              instance: 192.168.1.232:2381
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-etcd" "etcdHighFsyncDurations"}"
                              summary: "etcd WAL fsync p99 is 1.9899999999999998s on luna"
                              description: "The 99th percentile WAL fsync duration has been above 0.5s for 10 minutes. Slow fsync means the datastore disk cannot keep up and etcd writes (hence the apiserver) stall. Check `iostat`, SMART, and `journalctl -u rke2-server` on luna."
                          - exp_labels:
                              job: etcd
                              node: luna
                              instance: 192.168.1.232:2381
                              severity: critical
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-etcd" "etcdHighFsyncDurations"}"
                              summary: "etcd WAL fsync p99 is 1.9899999999999998s on luna"
                              description: "The 99th percentile WAL fsync duration has been above 1s for 10 minutes. The datastore disk is severely overloaded or failing; etcd and the apiserver will stall. Check `iostat`, SMART, and `journalctl -u rke2-server` on luna."
                  - interval: 1m
                    name: etcdHighCommitDurations
                    input_series:
                      # p99 ~= 0.4975s: above the 0.25s warning.
                      - series: 'etcd_disk_backend_commit_duration_seconds_bucket{job="etcd",node="sol",instance="192.168.1.42:2381",le="0.25"}'
                        values: '0+0x60'
                      - series: 'etcd_disk_backend_commit_duration_seconds_bucket{job="etcd",node="sol",instance="192.168.1.42:2381",le="0.5"}'
                        values: '0+10x60'
                      - series: 'etcd_disk_backend_commit_duration_seconds_bucket{job="etcd",node="sol",instance="192.168.1.42:2381",le="+Inf"}'
                        values: '0+10x60'
                    alert_rule_test:
                      - eval_time: 20m
                        alertname: etcdHighCommitDurations
                        exp_alerts:
                          - exp_labels:
                              job: etcd
                              node: sol
                              instance: 192.168.1.42:2381
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-etcd" "etcdHighCommitDurations"}"
                              summary: "etcd commit p99 is 0.49749999999999994s on sol"
                              description: "The 99th percentile backend commit duration has been above 0.25s for 10 minutes. This is the same disk-pressure signature as slow fsync; check the datastore disk on sol."
                  - interval: 1m
                    name: etcdQuotaLowSpace
                    input_series:
                      # terra at 90% (database warning only), mars at 97% (both).
                      - series: 'etcd_mvcc_db_total_size_in_bytes{job="etcd",node="terra",instance="192.168.1.138:2381"}'
                        values: '90+0x60'
                      - series: 'etcd_server_quota_backend_bytes{job="etcd",node="terra",instance="192.168.1.138:2381"}'
                        values: '100+0x60'
                      - series: 'etcd_mvcc_db_total_size_in_bytes{job="etcd",node="mars",instance="192.168.1.44:2381"}'
                        values: '97+0x60'
                      - series: 'etcd_server_quota_backend_bytes{job="etcd",node="mars",instance="192.168.1.44:2381"}'
                        values: '100+0x60'
                    alert_rule_test:
                      - eval_time: 20m
                        alertname: etcdDatabaseQuotaLowSpace
                        exp_alerts:
                          - exp_labels:
                              job: etcd
                              node: terra
                              instance: 192.168.1.138:2381
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-etcd" "etcdDatabaseQuotaLowSpace"}"
                              summary: "etcd database is over 80% of quota on terra"
                              description: "etcd's database is at 90% of its quota on terra. Defragment (`etcdctl defrag`) to reclaim space or raise the quota; when the database hits the quota, writes stop and the cluster freezes."
                          - exp_labels:
                              job: etcd
                              node: mars
                              instance: 192.168.1.44:2381
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-etcd" "etcdDatabaseQuotaLowSpace"}"
                              summary: "etcd database is over 80% of quota on mars"
                              description: "etcd's database is at 97% of its quota on mars. Defragment (`etcdctl defrag`) to reclaim space or raise the quota; when the database hits the quota, writes stop and the cluster freezes."
                      - eval_time: 20m
                        alertname: etcdBackendQuotaLowSpace
                        exp_alerts:
                          - exp_labels:
                              job: etcd
                              node: mars
                              instance: 192.168.1.44:2381
                              severity: critical
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-etcd" "etcdBackendQuotaLowSpace"}"
                              summary: "etcd database is over 95% of quota on mars"
                              description: "etcd's database is at 97% of its quota on mars. Writes will be rejected when it reaches the quota, freezing the cluster. Defragment or raise the quota now."
              '';
              # vm-capacity (HOM-189 OOM/eviction/memory-pressure, HOM-182
              # disk-full predictions), plus the two HOM-182 rewrites of
              # ported rules: NodeFilesystemSpaceFillingUp (pseudo-fs
              # exclusion + notify=phone) and KubePersistentVolumeFillingUp's
              # four-day warning (notify=phone). The declining filesystem
              # series sit at 13.6% available at 90m: under the 15%
              # prediction gate but over the 10%/5% static gates, so only
              # the intended alerts fire. tmpfs and cerberus are negative
              # controls (pseudo-fs exclusion; cerberus keeps its own 24 h
              # rule).
              capacityUnittest = pkgs.writeText "vm-capacity-unittest.yaml" ''
                evaluation_interval: 1m
                rule_files:
                  - rules/VMRule-vm-capacity.yaml
                  - rules/VMRule-vm-node-exporter.yaml
                  - rules/VMRule-vm-kubernetes-storage.yaml
                tests:
                  - interval: 1m
                    input_series:
                      # OOM: census restarts once at 10m with OOMKilled as its
                      # last termination reason; crashy restarts too but its
                      # reason is Error, so it must not alert.
                      - series: 'kube_pod_container_status_restarts_total{job="kube-state-metrics",namespace="garage-operator",pod="garage-main-block-census-abc",container="census"}'
                        values: '0x9 1+0x30'
                      - series: 'kube_pod_container_status_last_terminated_reason{job="kube-state-metrics",namespace="garage-operator",pod="garage-main-block-census-abc",container="census",reason="OOMKilled"}'
                        values: '1+0x40'
                      - series: 'kube_pod_container_status_restarts_total{job="kube-state-metrics",namespace="default",pod="crashy",container="app"}'
                        values: '0x9 1+0x30'
                      - series: 'kube_pod_container_status_last_terminated_reason{job="kube-state-metrics",namespace="default",pod="crashy",container="app",reason="Error"}'
                        values: '1+0x40'
                      # A kubelet pressure eviction leaves the pod behind with
                      # reason=Evicted (descheduler evictions delete the pod).
                      # victim stays Evicted for 3h: the alert must fire while
                      # the eviction is fresh and resolve on its own after 1h.
                      - series: 'kube_pod_status_reason{job="kube-state-metrics",namespace="default",pod="victim",reason="Evicted"}'
                        values: '1+0x180'
                      # MemoryPressure on terra; the status="false" twin must
                      # not alert.
                      - series: 'kube_node_status_condition{job="kube-state-metrics",node="terra",condition="MemoryPressure",status="true"}'
                        values: '1+0x30'
                      - series: 'kube_node_status_condition{job="kube-state-metrics",node="terra",condition="MemoryPressure",status="false"}'
                        values: '1+0x30'
                      # terra uses 96% of allocatable (0.4 GB available of
                      # 10 GB); luna is healthy at 50%.
                      - series: 'node_memory_MemAvailable_bytes{job="node-exporter",node="terra",instance="192.168.1.138:9100"}'
                        values: '400000000+0x30'
                      - series: 'kube_node_status_allocatable{job="kube-state-metrics",node="terra",resource="memory"}'
                        values: '10000000000+0x30'
                      - series: 'node_memory_MemAvailable_bytes{job="node-exporter",node="luna",instance="192.168.1.232:9100"}'
                        values: '5000000000+0x30'
                      - series: 'kube_node_status_allocatable{job="kube-state-metrics",node="luna",resource="memory"}'
                        values: '10000000000+0x30'
                      # Declining filesystems: 1450 -> 1360 of 10000 at 90m
                      # (13.6%), slope -1/min so both the 24 h and 4 d
                      # predictions cross zero. mars is a cluster node, ryza a
                      # clan host, cerberus a clan host with its own 24 h rule,
                      # and the tmpfs twin must be excluded everywhere.
                      - series: 'node_filesystem_avail_bytes{job="node-exporter",node="mars",instance="192.168.1.44:9100",device="/dev/sda1",fstype="ext4",mountpoint="/"}'
                        values: '1450-1x1000'
                      - series: 'node_filesystem_size_bytes{job="node-exporter",node="mars",instance="192.168.1.44:9100",device="/dev/sda1",fstype="ext4",mountpoint="/"}'
                        values: '10000+0x1000'
                      - series: 'node_filesystem_readonly{job="node-exporter",node="mars",instance="192.168.1.44:9100",device="/dev/sda1",fstype="ext4",mountpoint="/"}'
                        values: '0+0x1000'
                      - series: 'node_filesystem_avail_bytes{job="node-exporter",node="mars",instance="192.168.1.44:9100",device="tmpfs",fstype="tmpfs",mountpoint="/run"}'
                        values: '1450-1x1000'
                      - series: 'node_filesystem_size_bytes{job="node-exporter",node="mars",instance="192.168.1.44:9100",device="tmpfs",fstype="tmpfs",mountpoint="/run"}'
                        values: '10000+0x1000'
                      - series: 'node_filesystem_readonly{job="node-exporter",node="mars",instance="192.168.1.44:9100",device="tmpfs",fstype="tmpfs",mountpoint="/run"}'
                        values: '0+0x1000'
                      - series: 'node_filesystem_avail_bytes{job="ryza-node",host="ryza",instance="ryza",device="/dev/nvme0n1p2",fstype="btrfs",mountpoint="/"}'
                        values: '1450-1x1000'
                      - series: 'node_filesystem_size_bytes{job="ryza-node",host="ryza",instance="ryza",device="/dev/nvme0n1p2",fstype="btrfs",mountpoint="/"}'
                        values: '10000+0x1000'
                      - series: 'node_filesystem_readonly{job="ryza-node",host="ryza",instance="ryza",device="/dev/nvme0n1p2",fstype="btrfs",mountpoint="/"}'
                        values: '0+0x1000'
                      - series: 'node_filesystem_avail_bytes{job="cerberus-node",host="cerberus",instance="cerberus",device="/dev/sda2",fstype="ext4",mountpoint="/"}'
                        values: '1450-1x1000'
                      - series: 'node_filesystem_size_bytes{job="cerberus-node",host="cerberus",instance="cerberus",device="/dev/sda2",fstype="ext4",mountpoint="/"}'
                        values: '10000+0x1000'
                      - series: 'node_filesystem_readonly{job="cerberus-node",host="cerberus",instance="cerberus",device="/dev/sda2",fstype="ext4",mountpoint="/"}'
                        values: '0+0x1000'
                      # /boot: terra at 20% free (under the 25% gate), luna
                      # healthy at 60%.
                      - series: 'node_filesystem_avail_bytes{job="node-exporter",node="terra",instance="192.168.1.138:9100",device="/dev/nvme0n1p1",fstype="vfat",mountpoint="/boot"}'
                        values: '200+0x30'
                      - series: 'node_filesystem_size_bytes{job="node-exporter",node="terra",instance="192.168.1.138:9100",device="/dev/nvme0n1p1",fstype="vfat",mountpoint="/boot"}'
                        values: '1000+0x30'
                      - series: 'node_filesystem_avail_bytes{job="node-exporter",node="luna",instance="192.168.1.232:9100",device="/dev/nvme0n1p1",fstype="vfat",mountpoint="/boot"}'
                        values: '600+0x30'
                      - series: 'node_filesystem_size_bytes{job="node-exporter",node="luna",instance="192.168.1.232:9100",device="/dev/nvme0n1p1",fstype="vfat",mountpoint="/boot"}'
                        values: '1000+0x30'
                      # PVC with the same 13.6%-at-90m decline: the ported
                      # four-day warning must fire and carry notify=phone.
                      - series: 'kubelet_volume_stats_available_bytes{job="kubelet",metrics_path="/metrics",namespace="yarr",persistentvolumeclaim="data-yarr-0"}'
                        values: '1450-1x1000'
                      - series: 'kubelet_volume_stats_capacity_bytes{job="kubelet",metrics_path="/metrics",namespace="yarr",persistentvolumeclaim="data-yarr-0"}'
                        values: '10000+0x1000'
                      - series: 'kubelet_volume_stats_used_bytes{job="kubelet",metrics_path="/metrics",namespace="yarr",persistentvolumeclaim="data-yarr-0"}'
                        values: '8550+1x1000'
                    alert_rule_test:
                      - eval_time: 9m
                        alertname: KubeContainerOOMKilled
                        exp_alerts: []
                      - eval_time: 11m
                        alertname: KubeContainerOOMKilled
                        exp_alerts:
                          - exp_labels:
                              job: kube-state-metrics
                              namespace: garage-operator
                              pod: garage-main-block-census-abc
                              container: census
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-capacity" "KubeContainerOOMKilled"}"
                              summary: "Container census in garage-operator/garage-main-block-census-abc was OOMKilled"
                              description: "The container restarted and its last termination reason is OOMKilled: it hit its memory limit and the kernel killed it. Check `kubectl --context default -n garage-operator describe pod garage-main-block-census-abc` (Last State, limits) and `kubectl --context default -n garage-operator logs garage-main-block-census-abc -c census --previous`. Raise the container's memory limit or fix the leak; if it repeats, look at what changed in the workload."
                      # The 10 m restart window has passed: a single OOM fires
                      # once, not for as long as the reason gauge stays 1.
                      - eval_time: 25m
                        alertname: KubeContainerOOMKilled
                        exp_alerts: []
                      - eval_time: 5m
                        alertname: KubePodPressureEvicted
                        exp_alerts:
                          - exp_labels:
                              job: kube-state-metrics
                              namespace: default
                              pod: victim
                              reason: Evicted
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-capacity" "KubePodPressureEvicted"}"
                              summary: "Pod default/victim was evicted by node pressure"
                              description: "The kubelet evicted this pod under node pressure (MemoryPressure/DiskPressure); the pod is left in phase Failed with reason Evicted. This is NOT a descheduler eviction (those delete the pod and are alerted by DeschedulerEvictionSpike). The alert fires for the first hour after the eviction and then resolves on its own, but the Failed pod object stays until deleted. Find the node with `kubectl --context default -n default get pod victim -o wide`, check `kubectl --context default describe node <node>` for the pressure condition and `kubectl --context default top nodes`, then delete the pod (`kubectl --context default -n default delete pod victim`); its controller reschedules it."
                      # The pod is still Evicted, but the eviction is an hour
                      # old: the unless-offset window resolves the alert.
                      - eval_time: 61m
                        alertname: KubePodPressureEvicted
                        exp_alerts: []
                      - eval_time: 180m
                        alertname: KubePodPressureEvicted
                        exp_alerts: []
                      - eval_time: 4m
                        alertname: KubeNodeMemoryPressure
                        exp_alerts: []
                      - eval_time: 6m
                        alertname: KubeNodeMemoryPressure
                        exp_alerts:
                          - exp_labels:
                              job: kube-state-metrics
                              node: terra
                              condition: MemoryPressure
                              status: "true"
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-capacity" "KubeNodeMemoryPressure"}"
                              summary: "Node terra has MemoryPressure"
                              description: "The kubelet on terra reports MemoryPressure for over 5 minutes: it is evicting pods to reclaim memory. Check `kubectl --context default describe node terra` (conditions, allocatable, allocated resources) and `kubectl --context default top nodes` / `top pods -A --sort-by=memory`. Requests on terra/luna/sol run close to allocatable (KubeMemoryOvercommit); a node above its actual memory is eviction territory."
                      - eval_time: 14m
                        alertname: KubeNodeMemoryOverAllocatable
                        exp_alerts: []
                      - eval_time: 16m
                        alertname: KubeNodeMemoryOverAllocatable
                        exp_alerts:
                          - exp_labels:
                              job: node-exporter
                              node: terra
                              instance: 192.168.1.138:9100
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-capacity" "KubeNodeMemoryOverAllocatable"}"
                              summary: "Node terra has under 5% of allocatable memory available"
                              description: "node_memory_MemAvailable_bytes on terra has been under 5% of the kubelet's allocatable memory for 15 minutes: the node is using more memory than Kubernetes thinks it can schedule, so the kubelet will evict or the kernel will OOM regardless of requests. Check `kubectl --context default top nodes` and `top pods -A --sort-by=memory`, and node_memory_MemAvailable_bytes in Grafana; move workload off the node or lower requests/limits elsewhere."
                      - eval_time: 10m
                        alertname: NodeBootSpaceLow
                        exp_alerts: []
                      - eval_time: 20m
                        alertname: NodeBootSpaceLow
                        exp_alerts:
                          - exp_labels:
                              job: node-exporter
                              node: terra
                              instance: 192.168.1.138:9100
                              device: /dev/nvme0n1p1
                              fstype: vfat
                              mountpoint: /boot
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-capacity" "NodeBootSpaceLow"}"
                              summary: "192.168.1.138:9100 /boot is under 25% free"
                              description: "/boot on 192.168.1.138:9100 (/dev/nvme0n1p1) has under 25% available space: NixOS generations accumulate kernels and initrds there, and a full /boot fails switch-to-configuration/bootctl updates. Check `bootctl list` and `df -h /boot` on the host, remove old generations (`nix-collect-garbage -d` or `nix-env --delete-generations` plus the boot entry cleanup the host's boot setup documents), and keep at least two good generations."
                      - eval_time: 30m
                        alertname: NodeFilesystemFullIn4Days
                        exp_alerts: []
                      - eval_time: 30m
                        alertname: ClanNodeFilesystemSpaceFillingUp
                        exp_alerts: []
                      - eval_time: 30m
                        alertname: NodeFilesystemSpaceFillingUp
                        exp_alerts: []
                      - eval_time: 30m
                        alertname: KubePersistentVolumeFillingUp
                        exp_alerts: []
                      - eval_time: 90m
                        alertname: NodeFilesystemFullIn4Days
                        exp_alerts:
                          - exp_labels:
                              job: node-exporter
                              node: mars
                              instance: 192.168.1.44:9100
                              device: /dev/sda1
                              fstype: ext4
                              mountpoint: /
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-capacity" "NodeFilesystemFullIn4Days"}"
                              summary: "192.168.1.44:9100 / is predicted to fill within 4 days"
                              description: "predict_linear over 6 h projects node_filesystem_avail_bytes on / (/dev/sda1) crossing zero within 4 days while available is already under 15%. Slow-burn fill: check what grows there (nix store/gc margins, logs, container volumes, model caches) with `du -xh --max-depth=2 <mountpoint> | sort -h | tail` on the host, then clean up or grow the filesystem. Cluster nodes: job=node-exporter; clan hosts: <host>-node."
                          - exp_labels:
                              job: ryza-node
                              host: ryza
                              instance: ryza
                              device: /dev/nvme0n1p2
                              fstype: btrfs
                              mountpoint: /
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-capacity" "NodeFilesystemFullIn4Days"}"
                              summary: "ryza / is predicted to fill within 4 days"
                              description: "predict_linear over 6 h projects node_filesystem_avail_bytes on / (/dev/nvme0n1p2) crossing zero within 4 days while available is already under 15%. Slow-burn fill: check what grows there (nix store/gc margins, logs, container volumes, model caches) with `du -xh --max-depth=2 <mountpoint> | sort -h | tail` on the host, then clean up or grow the filesystem. Cluster nodes: job=node-exporter; clan hosts: <host>-node."
                          - exp_labels:
                              job: cerberus-node
                              host: cerberus
                              instance: cerberus
                              device: /dev/sda2
                              fstype: ext4
                              mountpoint: /
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-capacity" "NodeFilesystemFullIn4Days"}"
                              summary: "cerberus / is predicted to fill within 4 days"
                              description: "predict_linear over 6 h projects node_filesystem_avail_bytes on / (/dev/sda2) crossing zero within 4 days while available is already under 15%. Slow-burn fill: check what grows there (nix store/gc margins, logs, container volumes, model caches) with `du -xh --max-depth=2 <mountpoint> | sort -h | tail` on the host, then clean up or grow the filesystem. Cluster nodes: job=node-exporter; clan hosts: <host>-node."
                      # cerberus is excluded (its own CerberusFilesystemSpaceFillingUp
                      # covers 24 h) and cluster nodes are not clan jobs.
                      - eval_time: 90m
                        alertname: ClanNodeFilesystemSpaceFillingUp
                        exp_alerts:
                          - exp_labels:
                              job: ryza-node
                              host: ryza
                              instance: ryza
                              device: /dev/nvme0n1p2
                              fstype: btrfs
                              mountpoint: /
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-capacity" "ClanNodeFilesystemSpaceFillingUp"}"
                              summary: "ryza / is predicted to fill within 24 hours"
                              description: "predict_linear over 6 h projects node_filesystem_avail_bytes on / (/dev/nvme0n1p2) crossing zero within 24 hours while available is already under 15%. Check `df -h /` and `du -xh --max-depth=2 / | sort -h | tail` on ryza; nix store/gc margins, runner workspaces and /var/lib volumes are the usual suspects. cerberus has its own CerberusFilesystemSpaceFillingUp; cluster nodes are covered by the ported NodeFilesystemSpaceFillingUp."
                      # Ported 24 h prediction: now phone-delivered, and the
                      # tmpfs twin must not produce an alert.
                      - eval_time: 90m
                        alertname: NodeFilesystemSpaceFillingUp
                        exp_alerts:
                          - exp_labels:
                              job: node-exporter
                              node: mars
                              instance: 192.168.1.44:9100
                              device: /dev/sda1
                              fstype: ext4
                              mountpoint: /
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              summary: "Filesystem is predicted to run out of space within the next 24 hours."
                              description: "Filesystem on /dev/sda1, mounted on /, at 192.168.1.44:9100 has only 13.60% available space left and is filling up."
                              runbook_url: "https://runbooks.prometheus-operator.dev/runbooks/node/nodefilesystemspacefillingup"
                      # Ported four-day PVC prediction: now phone-delivered.
                      - eval_time: 90m
                        alertname: KubePersistentVolumeFillingUp
                        exp_alerts:
                          - exp_labels:
                              job: kubelet
                              metrics_path: /metrics
                              namespace: yarr
                              persistentvolumeclaim: data-yarr-0
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              summary: "PersistentVolume is filling up."
                              description: "Based on recent sampling, the PersistentVolume claimed by data-yarr-0 in Namespace yarr  is expected to fill up within four days. Currently 13.6% is available."
                              runbook_url: "https://runbooks.prometheus-operator.dev/runbooks/kubernetes/kubepersistentvolumefillingup"
              '';
              # vm-argocd (HOM-85). `broken` fails a sync once at 10m (the counter
              # series only appears then, as after a controller restart) and stays
              # out of sync and Degraded; `rolling` is only briefly OutOfSync and
              # Progressing, as during any normal sync; two applications share
              # one Unknown alert. The second test has no metrics at all.
              argocdUnittest = pkgs.writeText "vm-argocd-unittest.yaml" ''
                evaluation_interval: 1m
                rule_files:
                  - rules/VMRule-vm-argocd.yaml
                tests:
                  - interval: 1m
                    input_series:
                      - series: 'argocd_app_sync_total{job="observability/argocd-application-controller",name="broken",phase="Failed"}'
                        values: '_x10 1+0x120'
                      - series: 'argocd_app_sync_total{job="observability/argocd-application-controller",name="rolling",phase="Succeeded"}'
                        values: '0+1x130'
                      - series: 'argocd_app_info{job="observability/argocd-application-controller",name="broken",sync_status="OutOfSync",health_status="Degraded"}'
                        values: '1+0x130'
                      - series: 'argocd_app_info{job="observability/argocd-application-controller",name="rolling",sync_status="OutOfSync",health_status="Progressing"}'
                        values: '1+0x20'
                      - series: 'argocd_app_info{job="observability/argocd-application-controller",name="lost-a",sync_status="Unknown",health_status="Healthy"}'
                        values: '1+0x130'
                      - series: 'argocd_app_info{job="observability/argocd-application-controller",name="lost-b",sync_status="Unknown",health_status="Healthy"}'
                        values: '1+0x130'
                    alert_rule_test:
                      - eval_time: 9m
                        alertname: ArgoCDAppSyncFailed
                        exp_alerts: []
                      - eval_time: 12m
                        alertname: ArgoCDAppSyncFailed
                        exp_alerts:
                          - exp_labels:
                              name: broken
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-argocd" "ArgoCDAppSyncFailed"}"
                              summary: "Argo CD could not sync broken"
                              description: "A sync of the Argo CD application broken failed in the last 30 minutes, so what is merged is not, or only partly, applied. The reason: `kubectl --context default -n argocd get application broken -o jsonpath='{.status.operationState.message}'`."
                      - eval_time: 45m
                        alertname: ArgoCDAppSyncFailed
                        exp_alerts: []
                      - eval_time: 14m
                        alertname: ArgoCDAppUnhealthy
                        exp_alerts: []
                      - eval_time: 16m
                        alertname: ArgoCDAppUnhealthy
                        exp_alerts:
                          - exp_labels:
                              name: broken
                              health_status: Degraded
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-argocd" "ArgoCDAppUnhealthy"}"
                              summary: "Argo CD application broken is Degraded"
                              description: "broken has been Degraded for over 15 minutes. Degraded: a workload in it fails; Missing: a declared resource does not exist. Open the application in Argo CD to see which resource."
                      - eval_time: 59m
                        alertname: ArgoCDAppOutOfSync
                        exp_alerts: []
                      - eval_time: 61m
                        alertname: ArgoCDAppOutOfSync
                        exp_alerts:
                          - exp_labels:
                              name: broken
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-argocd" "ArgoCDAppOutOfSync"}"
                              summary: "Argo CD application broken has been out of sync for an hour"
                              description: "The cluster differs from the merged manifests of broken. Either its sync fails, it is a manual-sync application waiting for the owner, or something changed the resource in the cluster. The diff is in Argo CD."
                      - eval_time: 29m
                        alertname: ArgoCDAppsSyncUnknown
                        exp_alerts: []
                      - eval_time: 31m
                        alertname: ArgoCDAppsSyncUnknown
                        exp_alerts:
                          - exp_labels:
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-argocd" "ArgoCDAppsSyncUnknown"}"
                              summary: "Argo CD cannot compare 2 application(s) with git"
                              description: "2 Argo CD applications have had an Unknown sync status for over 30 minutes, so merges are not applied. If it is all of them, the repo-server can't reach the git repository: `kubectl --context default -n argocd logs deploy/argo-cd-argocd-repo-server --since=1h`."
                      - eval_time: 61m
                        alertname: ArgoCDMetricsAbsent
                        exp_alerts: []
                  - interval: 1m
                    input_series:
                      - series: 'up{job="other"}'
                        values: '1+0x30'
                    alert_rule_test:
                      - eval_time: 14m
                        alertname: ArgoCDMetricsAbsent
                        exp_alerts: []
                      - eval_time: 16m
                        alertname: ArgoCDMetricsAbsent
                        exp_alerts:
                          - exp_labels:
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-argocd" "ArgoCDMetricsAbsent"}"
                              summary: "Argo CD's application metrics are missing"
                              description: "VictoriaMetrics has had no argocd_app_info for over 15 minutes, so none of the other Argo CD alerts can fire. Check the application controller: `kubectl --context default -n argocd get pods`."
              '';
              # vm-exportarr (HOM-268): every alert fires and does not fire.
              # lidarr's exporter restarts for 5 minutes (up 0 at 0..4m): the
              # 15m `for` must keep ExportarrDown quiet through it. Prowlarr's
              # indexer-source health issue is excluded from ArrHealthIssues
              # (it pages once via ProwlarrIndexerUnavailable); its application
              # issue must still alert. Radarr's AllowedHostsCheck hint must not.
              # sabnzbd controls: downloading normally,
              # paused, empty queue — none may alert.
              exportarrUnittest = pkgs.writeText "vm-exportarr-unittest.yaml" ''
                evaluation_interval: 1m
                rule_files:
                  - rules/VMRule-vm-exportarr.yaml
                tests:
                  - interval: 1m
                    input_series:
                      - series: 'up{job="exportarr",app="radarr",instance="10.42.0.10:9707"}'
                        values: '0x45'
                      - series: 'up{job="exportarr",app="sonarr",instance="10.42.0.11:9707"}'
                        values: '1+0x45'
                      - series: 'up{job="exportarr",app="lidarr",instance="10.42.0.12:9707"}'
                        values: '0x5 1+0x40'
                      - series: 'sonarr_system_health_issues{job="exportarr",app="sonarr",instance="10.42.0.11:9707",source="DownloadClientStatusCheck",type="warning",message="Download client unreachable",wikiurl="https://wiki.servarr.com/sonarr/system"}'
                        values: '1+0x60'
                      - series: 'radarr_system_health_issues{job="exportarr",app="radarr",instance="10.42.0.10:9707",source="",type="",message="",wikiurl=""}'
                        values: '0+0x60'
                      - series: 'radarr_system_health_issues{job="exportarr",app="radarr",instance="10.42.0.10:9707",source="AllowedHostsCheck",type="warning",message="Allowed Hosts is not configured",wikiurl="https://wiki.servarr.com/radarr/system"}'
                        values: '1+0x60'
                      - series: 'prowlarr_system_health_issues{job="exportarr",app="prowlarr",instance="10.42.0.13:9707",source="IndexerLongTermStatusCheck",type="warning",message="Indexers unavailable due to failures for more than 6 hours: SomeIndexer",wikiurl="https://wiki.servarr.com/prowlarr/system"}'
                        values: '1+0x60'
                      - series: 'prowlarr_system_health_issues{job="exportarr",app="prowlarr",instance="10.42.0.13:9707",source="ApplicationStatusCheck",type="warning",message="Application sync failing",wikiurl="https://wiki.servarr.com/prowlarr/system"}'
                        values: '1+0x60'
                      - series: 'prowlarr_indexer_unavailable{job="exportarr",app="prowlarr",instance="10.42.0.13:9707",indexer="SomeIndexer",url="http://prowlarr.yarr.svc:80"}'
                        values: '1+0x60'
                      - series: 'sabnzbd_queue_length{job="exportarr",app="sabnzbd",instance="10.42.0.14:9707",url="http://sabnzbd.yarr.svc:80"}'
                        values: '5+0x60'
                      - series: 'sabnzbd_speed_bps{job="exportarr",app="sabnzbd",instance="10.42.0.14:9707",url="http://sabnzbd.yarr.svc:80"}'
                        values: '0+0x60'
                      - series: 'sabnzbd_paused{job="exportarr",app="sabnzbd",instance="10.42.0.14:9707",url="http://sabnzbd.yarr.svc:80"}'
                        values: '0+0x60'
                      - series: 'sabnzbd_queue_length{job="exportarr",app="sabnzbd",instance="10.42.0.15:9707",url="http://sabnzbd.yarr.svc:80"}'
                        values: '3+0x60'
                      - series: 'sabnzbd_speed_bps{job="exportarr",app="sabnzbd",instance="10.42.0.15:9707",url="http://sabnzbd.yarr.svc:80"}'
                        values: '1000000+0x60'
                      - series: 'sabnzbd_paused{job="exportarr",app="sabnzbd",instance="10.42.0.15:9707",url="http://sabnzbd.yarr.svc:80"}'
                        values: '0+0x60'
                      - series: 'sabnzbd_queue_length{job="exportarr",app="sabnzbd",instance="10.42.0.16:9707",url="http://sabnzbd.yarr.svc:80"}'
                        values: '2+0x60'
                      - series: 'sabnzbd_speed_bps{job="exportarr",app="sabnzbd",instance="10.42.0.16:9707",url="http://sabnzbd.yarr.svc:80"}'
                        values: '0+0x60'
                      - series: 'sabnzbd_paused{job="exportarr",app="sabnzbd",instance="10.42.0.16:9707",url="http://sabnzbd.yarr.svc:80"}'
                        values: '1+0x60'
                      - series: 'sabnzbd_queue_length{job="exportarr",app="sabnzbd",instance="10.42.0.17:9707",url="http://sabnzbd.yarr.svc:80"}'
                        values: '0+0x60'
                      - series: 'sabnzbd_speed_bps{job="exportarr",app="sabnzbd",instance="10.42.0.17:9707",url="http://sabnzbd.yarr.svc:80"}'
                        values: '0+0x60'
                      - series: 'sabnzbd_paused{job="exportarr",app="sabnzbd",instance="10.42.0.17:9707",url="http://sabnzbd.yarr.svc:80"}'
                        values: '0+0x60'
                      - series: 'radarr_rootfolder_freespace_bytes{job="exportarr",app="radarr",instance="10.42.0.10:9707",path="/data/media/movies",url="http://radarr.yarr.svc:80"}'
                        values: '400000000000+0x60'
                      - series: 'sonarr_rootfolder_freespace_bytes{job="exportarr",app="sonarr",instance="10.42.0.11:9707",path="/data/media/tv",url="http://sonarr.yarr.svc:80"}'
                        values: '600000000000+0x60'
                    alert_rule_test:
                      - eval_time: 10m
                        alertname: ExportarrDown
                        exp_alerts: []
                      - eval_time: 14m
                        alertname: ExportarrDown
                        exp_alerts: []
                      - eval_time: 16m
                        alertname: ExportarrDown
                        exp_alerts:
                          - exp_labels:
                              job: exportarr
                              app: radarr
                              instance: 10.42.0.10:9707
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-exportarr" "ExportarrDown"}"
                              summary: "radarr: exportarr scrape is failing"
                              description: "The scrape of the radarr exporter (job=exportarr) has failed for over 15 minutes. Exportarr v2.3.0 returns HTTP 500 when it cannot reach the app, so either the exporter pod is down or the app itself is unreachable. Check `kubectl --context default -n yarr get pods -l app=exportarr-radarr` and the app's own pod, then `kubectl --context default -n yarr logs deploy/exportarr-radarr`; docs/manual.md \"Exportarr alerts (HOM-268)\"."
                      # lidarr's 5-minute restart never pages; radarr still down.
                      - eval_time: 30m
                        alertname: ExportarrDown
                        exp_alerts:
                          - exp_labels:
                              job: exportarr
                              app: radarr
                              instance: 10.42.0.10:9707
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-exportarr" "ExportarrDown"}"
                              summary: "radarr: exportarr scrape is failing"
                              description: "The scrape of the radarr exporter (job=exportarr) has failed for over 15 minutes. Exportarr v2.3.0 returns HTTP 500 when it cannot reach the app, so either the exporter pod is down or the app itself is unreachable. Check `kubectl --context default -n yarr get pods -l app=exportarr-radarr` and the app's own pod, then `kubectl --context default -n yarr logs deploy/exportarr-radarr`; docs/manual.md \"Exportarr alerts (HOM-268)\"."
                      - eval_time: 29m
                        alertname: ArrHealthIssues
                        exp_alerts: []
                      - eval_time: 31m
                        alertname: ArrHealthIssues
                        exp_alerts:
                          - exp_labels:
                              app: sonarr
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-exportarr" "ArrHealthIssues"}"
                              summary: "sonarr: health checks are failing"
                              description: "sonarr has reported 1 health issue(s) for over 30 minutes. Open the app's System > Status page to read them (download client unreachable, failing connections, ...). Indexer health sources are excluded here: indexer failures page once via ProwlarrIndexerUnavailable; docs/manual.md \"Exportarr alerts (HOM-268)\"."
                          - exp_labels:
                              app: prowlarr
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-exportarr" "ArrHealthIssues"}"
                              summary: "prowlarr: health checks are failing"
                              description: "prowlarr has reported 1 health issue(s) for over 30 minutes. Open the app's System > Status page to read them (download client unreachable, failing connections, ...). Indexer health sources are excluded here: indexer failures page once via ProwlarrIndexerUnavailable; docs/manual.md \"Exportarr alerts (HOM-268)\"."
                      # radarr's healthy zero series and prowlarr's excluded
                      # indexer source still must not alert.
                      - eval_time: 60m
                        alertname: ArrHealthIssues
                        exp_alerts:
                          - exp_labels:
                              app: sonarr
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-exportarr" "ArrHealthIssues"}"
                              summary: "sonarr: health checks are failing"
                              description: "sonarr has reported 1 health issue(s) for over 30 minutes. Open the app's System > Status page to read them (download client unreachable, failing connections, ...). Indexer health sources are excluded here: indexer failures page once via ProwlarrIndexerUnavailable; docs/manual.md \"Exportarr alerts (HOM-268)\"."
                          - exp_labels:
                              app: prowlarr
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-exportarr" "ArrHealthIssues"}"
                              summary: "prowlarr: health checks are failing"
                              description: "prowlarr has reported 1 health issue(s) for over 30 minutes. Open the app's System > Status page to read them (download client unreachable, failing connections, ...). Indexer health sources are excluded here: indexer failures page once via ProwlarrIndexerUnavailable; docs/manual.md \"Exportarr alerts (HOM-268)\"."
                      - eval_time: 29m
                        alertname: ProwlarrIndexerUnavailable
                        exp_alerts: []
                      - eval_time: 31m
                        alertname: ProwlarrIndexerUnavailable
                        exp_alerts:
                          - exp_labels:
                              job: exportarr
                              app: prowlarr
                              instance: 10.42.0.13:9707
                              indexer: SomeIndexer
                              url: "http://prowlarr.yarr.svc:80"
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-exportarr" "ProwlarrIndexerUnavailable"}"
                              summary: "prowlarr: indexer SomeIndexer is unavailable"
                              description: "Prowlarr has marked indexer SomeIndexer unavailable after repeated errors, for over 30 minutes: searches through it fail. Check the indexer's site and credentials, and Prowlarr's System > Status page; docs/manual.md \"Exportarr alerts (HOM-268)\"."
                      - eval_time: 29m
                        alertname: SabnzbdQueueStalled
                        exp_alerts: []
                      - eval_time: 31m
                        alertname: SabnzbdQueueStalled
                        exp_alerts:
                          - exp_labels:
                              job: exportarr
                              app: sabnzbd
                              instance: 10.42.0.14:9707
                              url: "http://sabnzbd.yarr.svc:80"
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-exportarr" "SabnzbdQueueStalled"}"
                              summary: "sabnzbd: queue is stalled"
                              description: "SABnzbd has 5 item(s) in the queue but has downloaded at 0 B/s for over 30 minutes, and is not paused: the queue is stuck. Check the Usenet servers (Settings > Servers), the host's network, and `kubectl --context default -n yarr logs deploy/sabnzbd`; docs/manual.md \"Exportarr alerts (HOM-268)\"."
                      - eval_time: 29m
                        alertname: ArrRootFolderLowSpace
                        exp_alerts: []
                      - eval_time: 31m
                        alertname: ArrRootFolderLowSpace
                        exp_alerts:
                          - exp_labels:
                              job: exportarr
                              app: radarr
                              instance: 10.42.0.10:9707
                              path: /data/media/movies
                              url: "http://radarr.yarr.svc:80"
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-exportarr" "ArrRootFolderLowSpace"}"
                              summary: "radarr: root folder /data/media/movies is under 500 GiB free"
                              description: "Root folder /data/media/movies has been under 500 GiB free for over 30 minutes. The root folders sit on the manjaca NFS share (/volume1/data), whose free space no other alert watches and every app shares. Clean up or grow the share before downloads fail; docs/manual.md \"Exportarr alerts (HOM-268)\"."
              '';
              victoriaLogsUnittest = pkgs.writeText "vm-victoria-logs-unittest.yaml" ''
                evaluation_interval: 1m
                rule_files:
                  - rules/VMRule-vm-victoria-logs.yaml
                  - rules/VMRule-vm-victoria-metrics-health.yaml
                tests:
                  - interval: 1m
                    input_series:
                      - series: 'vl_http_errors_total{job="vlsingle-victoria-logs",namespace="observability",path="/insert/native"}'
                        values: '0x4 1+0x20'
                      - series: 'vl_http_errors_total{job="vlsingle-victoria-logs",namespace="observability",path="/select/logsql/query"}'
                        values: '0+1x25'
                      - series: 'vl_rows_dropped_total{job="vlsingle-victoria-logs",namespace="observability",reason="too_many_fields"}'
                        values: '0x4 1+0x20'
                      - series: 'vl_rows_dropped_total{job="vlsingle-victoria-logs",namespace="observability",reason="debug"}'
                        values: '0+1x25'
                      - series: 'node_filesystem_size_bytes{job="node-exporter",node="lucius",mountpoint="/mnt/victoria-logs"}'
                        values: '100+0x25'
                      - series: 'node_filesystem_avail_bytes{job="node-exporter",node="lucius",mountpoint="/mnt/victoria-logs"}'
                        values: '25+0x4 15+0x20'
                    alert_rule_test:
                      - eval_time: 9m
                        alertname: VictoriaLogsIngestionErrors
                        exp_alerts: []
                      - eval_time: 9m
                        alertname: VictoriaLogsRowsDropped
                        exp_alerts: []
                      - eval_time: 10m
                        alertname: VictoriaLogsIngestionErrors
                        exp_alerts:
                          - exp_labels:
                              job: vlsingle-victoria-logs
                              namespace: observability
                              path: /insert/native
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-victoria-logs" "VictoriaLogsIngestionErrors"}"
                              summary: "VictoriaLogs is reporting native ingestion errors"
                              description: "VLSingle failed to decode native ingestion requests over the last 10 minutes. Check the VLSingle and VLAgent logs."
                      - eval_time: 10m
                        alertname: VictoriaLogsRowsDropped
                        exp_alerts:
                          - exp_labels:
                              job: vlsingle-victoria-logs
                              namespace: observability
                              reason: too_many_fields
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-victoria-logs" "VictoriaLogsRowsDropped"}"
                              summary: "VictoriaLogs is dropping log rows (too_many_fields)"
                              description: "VLSingle dropped log rows over the last 10 minutes. Check agent/source timestamps, field limits, and VLSingle logs."
                      - eval_time: 19m
                        alertname: LuciusDataDiskHighUsage
                        exp_alerts: []
                      - eval_time: 20m
                        alertname: LuciusDataDiskHighUsage
                        exp_alerts:
                          - exp_labels:
                              job: node-exporter
                              node: lucius
                              mountpoint: /mnt/victoria-logs
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-victoria-metrics-health" "LuciusDataDiskHighUsage"}"
                              summary: "lucius data disk /mnt/victoria-logs is over 80% full"
                              description: "/mnt/victoria-logs on lucius has been above 80% used for 15 minutes (85%). Size up the disk in manufactorum.nix rather than shortening retention."
                      - eval_time: 20m
                        alertname: LuciusDataDiskAlmostFull
                        exp_alerts: []
                      - eval_time: 20m
                        alertname: VictoriaLogsIngestionErrors
                        exp_alerts: []
                      - eval_time: 20m
                        alertname: VictoriaLogsRowsDropped
                        exp_alerts: []
              '';
              # vm-disk-health (HOM-70): each SMART rule fires once on its
              # synthetic disk. Negative controls: terra's healthy disk (wear
              # 79, media errors flat at a non-zero 5), sol's power-on hours
              # rising every minute and the flat normalized value of
              # attribute 5, and every rising rule just before the rise.
              # smartctl_devices and the status series carry the `prometheus`
              # label VMAgent adds: SmartDeviceUnreadable must stay quiet for
              # terra, luna and sol with it.
              diskHealthUnittest = pkgs.writeText "vm-disk-health-unittest.yaml" ''
                evaluation_interval: 1m
                rule_files:
                  - rules/VMRule-vm-disk-health.yaml
                tests:
                  - interval: 1m
                    input_series:
                      # terra: a healthy disk (status 1, no warning, wear 79 just under the
                      # gate, media errors constant at 5: an old count must not alert) and a
                      # failing one. Both read, so smartctl_devices=2 matches.
                      - series: 'up{job="smartctl",host="terra",instance="terra"}'
                        values: '1+0x100'
                      - series: 'smartctl_devices{job="smartctl",prometheus="observability/victoria-metrics",host="terra",instance="terra"}'
                        values: '2+0x100'
                      - series: 'smartctl_device_smart_status{job="smartctl",prometheus="observability/victoria-metrics",host="terra",instance="terra",device="nvme-good"}'
                        values: '1+0x100'
                      - series: 'smartctl_device_critical_warning{job="smartctl",host="terra",instance="terra",device="nvme-good"}'
                        values: '0+0x100'
                      - series: 'smartctl_device_media_errors{job="smartctl",host="terra",instance="terra",device="nvme-good"}'
                        values: '5+0x100'
                      - series: 'smartctl_device_percentage_used{job="smartctl",host="terra",instance="terra",device="nvme-good"}'
                        values: '79+0x100'
                      - series: 'smartctl_device_smart_status{job="smartctl",prometheus="observability/victoria-metrics",host="terra",instance="terra",device="nvme-bad"}'
                        values: '0+0x100'
                      # luna: one NVMe with a critical warning (2, temperature), wear 85, and
                      # media errors 3 -> 4 at 10m. No `up` series: luna is absent.
                      - series: 'smartctl_devices{job="smartctl",prometheus="observability/victoria-metrics",host="luna",instance="luna"}'
                        values: '1+0x100'
                      - series: 'smartctl_device_smart_status{job="smartctl",prometheus="observability/victoria-metrics",host="luna",instance="luna",device="nvme-worn"}'
                        values: '1+0x100'
                      - series: 'smartctl_device_critical_warning{job="smartctl",host="luna",instance="luna",device="nvme-worn"}'
                        values: '2+0x100'
                      - series: 'smartctl_device_percentage_used{job="smartctl",host="luna",instance="luna",device="nvme-worn"}'
                        values: '85+0x100'
                      - series: 'smartctl_device_media_errors{job="smartctl",host="luna",instance="luna",device="nvme-worn"}'
                        values: '3+0x9 4+0x90'
                      # sol: a SATA disk whose reallocated (5) and pending (197) raw counts
                      # rise at 10m; power-on hours (9) rise every minute and the normalized
                      # value of 5 stays flat: neither may alert.
                      - series: 'up{job="smartctl",host="sol",instance="sol"}'
                        values: '1+0x100'
                      - series: 'smartctl_devices{job="smartctl",prometheus="observability/victoria-metrics",host="sol",instance="sol"}'
                        values: '1+0x100'
                      - series: 'smartctl_device_smart_status{job="smartctl",prometheus="observability/victoria-metrics",host="sol",instance="sol",device="ata-disk"}'
                        values: '1+0x100'
                      - series: 'smartctl_device_attribute{job="smartctl",host="sol",instance="sol",device="ata-disk",attribute_id="5",attribute_name="Reallocated_Sector_Ct",attribute_flags_short="PO--CK",attribute_flags_long="prefailure,updated_online,event_count,auto_keep",attribute_value_type="raw"}'
                        values: '0+0x9 1+0x90'
                      - series: 'smartctl_device_attribute{job="smartctl",host="sol",instance="sol",device="ata-disk",attribute_id="5",attribute_name="Reallocated_Sector_Ct",attribute_flags_short="PO--CK",attribute_flags_long="prefailure,updated_online,event_count,auto_keep",attribute_value_type="value"}'
                        values: '100+0x100'
                      - series: 'smartctl_device_attribute{job="smartctl",host="sol",instance="sol",device="ata-disk",attribute_id="197",attribute_name="Current_Pending_Sector",attribute_flags_short="-O--CK",attribute_flags_long="updated_online,event_count,auto_keep",attribute_value_type="raw"}'
                        values: '0+0x9 2+0x90'
                      - series: 'smartctl_device_attribute{job="smartctl",host="sol",instance="sol",device="ata-disk",attribute_id="9",attribute_name="Power_On_Hours",attribute_flags_short="-O--CK",attribute_flags_long="updated_online,event_count,auto_keep",attribute_value_type="raw"}'
                        values: '1000+1x100'
                      # titan: the scrape fails, and before that two disks were configured
                      # but only one reported a status.
                      - series: 'up{job="smartctl",host="titan",instance="titan"}'
                        values: '0+0x100'
                      - series: 'smartctl_devices{job="smartctl",prometheus="observability/victoria-metrics",host="titan",instance="titan"}'
                        values: '2+0x100'
                      - series: 'smartctl_device_smart_status{job="smartctl",prometheus="observability/victoria-metrics",host="titan",instance="titan",device="nvme-only"}'
                        values: '1+0x100'
                    alert_rule_test:
                      - eval_time: 4m
                        alertname: SmartDeviceFailing
                        exp_alerts: []
                      - eval_time: 6m
                        alertname: SmartDeviceFailing
                        exp_alerts:
                          - exp_labels:
                              job: smartctl
                              host: terra
                              instance: terra
                              device: nvme-bad
                              prometheus: observability/victoria-metrics
                              severity: critical
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-disk-health" "SmartDeviceFailing"}"
                              summary: "terra disk nvme-bad fails its SMART health check"
                              description: "smartctl reports the overall SMART health of nvme-bad on terra as FAILED: the drive itself predicts failure. Back up what lives on it now (Longhorn replicas, etcd, Garage, the ZFS pool on titan) and plan the replacement. Details: `smartctl -x /dev/disk/by-id/nvme-bad` on terra; docs/manual.md \"Disk health (SMART, HOM-70)\"."
                      - eval_time: 6m
                        alertname: SmartNvmeCriticalWarning
                        exp_alerts:
                          - exp_labels:
                              job: smartctl
                              host: luna
                              instance: luna
                              device: nvme-worn
                              severity: critical
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-disk-health" "SmartNvmeCriticalWarning"}"
                              summary: "luna NVMe nvme-worn raises a critical warning"
                              description: "The NVMe critical warning field of nvme-worn on luna is 2 (bits: 1 spare below threshold, 2 temperature, 4 reliability degraded, 8 read-only, 16 volatile backup failed). Read `Critical Warning` in `smartctl -x /dev/disk/by-id/nvme-worn` on luna; docs/manual.md \"Disk health (SMART, HOM-70)\"."
                      - eval_time: 9m
                        alertname: SmartReallocatedSectorsIncreasing
                        exp_alerts: []
                      - eval_time: 11m
                        alertname: SmartReallocatedSectorsIncreasing
                        exp_alerts:
                          - exp_labels:
                              job: smartctl
                              host: sol
                              instance: sol
                              device: ata-disk
                              attribute_id: "5"
                              attribute_name: Reallocated_Sector_Ct
                              attribute_flags_short: PO--CK
                              attribute_flags_long: prefailure,updated_online,event_count,auto_keep
                              attribute_value_type: raw
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-disk-health" "SmartReallocatedSectorsIncreasing"}"
                              summary: "sol disk ata-disk reallocated more sectors"
                              description: "Reallocated_Sector_Ct (SMART 5) of ata-disk on sol rose within 24 hours, to 1: the drive is remapping bad sectors. A steady climb means it is wearing out. Check `smartctl -x /dev/disk/by-id/ata-disk` on sol; docs/manual.md \"Disk health (SMART, HOM-70)\"."
                      - eval_time: 11m
                        alertname: SmartPendingSectorsIncreasing
                        exp_alerts:
                          - exp_labels:
                              job: smartctl
                              host: sol
                              instance: sol
                              device: ata-disk
                              attribute_id: "197"
                              attribute_name: Current_Pending_Sector
                              attribute_flags_short: -O--CK
                              attribute_flags_long: updated_online,event_count,auto_keep
                              attribute_value_type: raw
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-disk-health" "SmartPendingSectorsIncreasing"}"
                              summary: "sol disk ata-disk has more pending sectors"
                              description: "Current_Pending_Sector (SMART 197) of ata-disk on sol rose within 24 hours, to 2: sectors the drive could not read and has not yet remapped. Data on them may be lost. Check `smartctl -x /dev/disk/by-id/ata-disk` on sol; docs/manual.md \"Disk health (SMART, HOM-70)\"."
                      - eval_time: 9m
                        alertname: SmartNvmeMediaErrorsIncreasing
                        exp_alerts: []
                      - eval_time: 11m
                        alertname: SmartNvmeMediaErrorsIncreasing
                        exp_alerts:
                          - exp_labels:
                              job: smartctl
                              host: luna
                              instance: luna
                              device: nvme-worn
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-disk-health" "SmartNvmeMediaErrorsIncreasing"}"
                              summary: "luna NVMe nvme-worn logged new media errors"
                              description: "Media and Data Integrity Errors of nvme-worn on luna rose within 24 hours, to 4: the controller hit unrecovered data integrity errors. Check `smartctl -x /dev/disk/by-id/nvme-worn` on luna and the kernel log for I/O errors; docs/manual.md \"Disk health (SMART, HOM-70)\"."
                      - eval_time: 59m
                        alertname: SmartNvmeWearHigh
                        exp_alerts: []
                      - eval_time: 62m
                        alertname: SmartNvmeWearHigh
                        exp_alerts:
                          - exp_labels:
                              job: smartctl
                              host: luna
                              instance: luna
                              device: nvme-worn
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-disk-health" "SmartNvmeWearHigh"}"
                              summary: "luna NVMe nvme-worn is 85% worn"
                              description: "Percentage Used of nvme-worn on luna is 85%: the vendor's estimate of how much of the drive's rated endurance is spent. Plan its replacement before 100%. Check `smartctl -x /dev/disk/by-id/nvme-worn` on luna; docs/manual.md \"Disk health (SMART, HOM-70)\"."
                      - eval_time: 29m
                        alertname: SmartDeviceUnreadable
                        exp_alerts: []
                      - eval_time: 32m
                        alertname: SmartDeviceUnreadable
                        exp_alerts:
                          - exp_labels:
                              job: smartctl
                              host: titan
                              instance: titan
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-disk-health" "SmartDeviceUnreadable"}"
                              summary: "titan's smartctl exporter cannot read every configured disk"
                              description: "prometheus-smartctl-exporter on titan is configured with 2 disks but reports a SMART status for fewer: a disk is missing, renamed, or smartctl cannot open it. Compare modules/cartographa/_disks.nix with `ls -l /dev/disk/by-id/` and read `journalctl -u prometheus-smartctl-exporter` on titan; docs/manual.md \"Disk health (SMART, HOM-70)\"."
                      - eval_time: 16m
                        alertname: SmartExporterDown
                        exp_alerts:
                          - exp_labels:
                              job: smartctl
                              host: titan
                              instance: titan
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-disk-health" "SmartExporterDown"}"
                              summary: "titan's smartctl exporter is not answering"
                              description: "The scrape of titan:9633 has failed for over 15 minutes, so its disks are unwatched: the host is down, prometheus-smartctl-exporter.service is not running, or its firewall no longer admits the scraper node (modules/rites/disk-health.nix); docs/manual.md \"Disk health (SMART, HOM-70)\"."
                      - eval_time: 16m
                        alertname: SmartExporterAbsent
                        exp_alerts:
                          - exp_labels:
                              job: smartctl
                              host: luna
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-disk-health" "SmartExporterAbsent"}"
                              summary: "luna's disks are not being scraped at all"
                              description: "No target for job=smartctl, host=luna exists in the VMAgent configuration: check VMStaticScrape smartctl in observability and modules/cartographa/_disks.nix; docs/manual.md \"Disk health (SMART, HOM-70)\"."
              '';
              # vm-cnpg-restore-tests (HOM-174): failed, overdue and missing tests, and
              # the suspended ones that must stay silent. vmalert-tool starts at
              # 2000-01-01 (946684800); one step is an hour.
              restoreTestUnittest = pkgs.writeText "vm-cnpg-restore-tests-unittest.yaml" ''
                evaluation_interval: 1h
                rule_files:
                  - rules/VMRule-vm-cnpg-restore-tests.yaml
                tests:
                  - interval: 1h
                    input_series:
                      - series: 'kube_cronjob_info{namespace="restore-tests",cronjob="good"}'
                        values: '1+0x600'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="good"}'
                        values: '0+0x600'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="good"}'
                        values: '941500800+0x600'
                      - series: 'kube_cronjob_status_last_schedule_time{namespace="restore-tests",cronjob="good"}'
                        values: '946681200+0x600'
                      - series: 'kube_cronjob_status_last_successful_time{namespace="restore-tests",cronjob="good"}'
                        values: '946681800+0x600'
                      - series: 'kube_cronjob_info{namespace="restore-tests",cronjob="fails"}'
                        values: '1+0x600'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="fails"}'
                        values: '0+0x600'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="fails"}'
                        values: '941500800+0x600'
                      - series: 'kube_cronjob_status_last_schedule_time{namespace="restore-tests",cronjob="fails"}'
                        values: '946681200+0x600'
                      - series: 'kube_cronjob_status_last_successful_time{namespace="restore-tests",cronjob="fails"}'
                        values: '946076400+0x9 946720800+0x590'
                      - series: 'kube_cronjob_info{namespace="restore-tests",cronjob="never-succeeded"}'
                        values: '1+0x600'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="never-succeeded"}'
                        values: '0+0x600'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="never-succeeded"}'
                        values: '946598400+0x600'
                      - series: 'kube_cronjob_status_last_schedule_time{namespace="restore-tests",cronjob="never-succeeded"}'
                        values: '946681200+0x600'
                      - series: 'kube_cronjob_info{namespace="restore-tests",cronjob="running"}'
                        values: '1+0x600'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="running"}'
                        values: '0+0x600'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="running"}'
                        values: '941500800+0x600'
                      - series: 'kube_cronjob_status_last_schedule_time{namespace="restore-tests",cronjob="running"}'
                        values: '946076400+0x4 946702800+0x595'
                      - series: 'kube_cronjob_status_last_successful_time{namespace="restore-tests",cronjob="running"}'
                        values: '946077000+0x5 946704600+0x594'
                      - series: 'kube_cronjob_info{namespace="restore-tests",cronjob="failed-then-off"}'
                        values: '1+0x600'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="failed-then-off"}'
                        values: '1+0x600'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="failed-then-off"}'
                        values: '941500800+0x600'
                      - series: 'kube_cronjob_status_last_schedule_time{namespace="restore-tests",cronjob="failed-then-off"}'
                        values: '946681200+0x600'
                    alert_rule_test:
                      - eval_time: 1h
                        alertname: CNPGRestoreTestFailed
                        exp_alerts: []
                      - eval_time: 6h
                        alertname: CNPGRestoreTestFailed
                        exp_alerts:
                          - exp_labels:
                              cronjob: fails
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestFailed"}"
                              summary: "The backup restore of fails failed"
                              description: "The last scheduled run restored nothing, found bad data, or could not clean up, and no run has succeeded since. The backup may be unusable. Read the run's last lines in VictoriaLogs (namespace restore-tests), then run it again by hand: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                          - exp_labels:
                              cronjob: never-succeeded
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestFailed"}"
                              summary: "The backup restore of never-succeeded failed"
                              description: "The last scheduled run restored nothing, found bad data, or could not clean up, and no run has succeeded since. The backup may be unusable. Read the run's last lines in VictoriaLogs (namespace restore-tests), then run it again by hand: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                      - eval_time: 14h
                        alertname: CNPGRestoreTestFailed
                        exp_alerts:
                          - exp_labels:
                              cronjob: never-succeeded
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestFailed"}"
                              summary: "The backup restore of never-succeeded failed"
                              description: "The last scheduled run restored nothing, found bad data, or could not clean up, and no run has succeeded since. The backup may be unusable. Read the run's last lines in VictoriaLogs (namespace restore-tests), then run it again by hand: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                  - interval: 1h
                    input_series:
                      - series: 'kube_cronjob_info{namespace="restore-tests",cronjob="off-never-ran"}'
                        values: '1+0x600'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="off-never-ran"}'
                        values: '1+0x600'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="off-never-ran"}'
                        values: '941500800+0x600'
                      - series: 'kube_cronjob_info{namespace="restore-tests",cronjob="off-stale"}'
                        values: '1+0x600'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="off-stale"}'
                        values: '1+0x600'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="off-stale"}'
                        values: '941500800+0x600'
                      - series: 'kube_cronjob_status_last_successful_time{namespace="restore-tests",cronjob="off-stale"}'
                        values: '943228800+0x600'
                      - series: 'kube_cronjob_info{namespace="restore-tests",cronjob="on-never-ran"}'
                        values: '1+0x600'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="on-never-ran"}'
                        values: '0+0x600'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="on-never-ran"}'
                        values: '946684800+0x600'
                      - series: 'kube_cronjob_info{namespace="restore-tests",cronjob="switched-on"}'
                        values: '1+0x600'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="switched-on"}'
                        values: '1+0x23 0+0x576'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="switched-on"}'
                        values: '941500800+0x600'
                      - series: 'kube_cronjob_info{namespace="restore-tests",cronjob="stale"}'
                        values: '1+0x600'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="stale"}'
                        values: '0+0x600'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="stale"}'
                        values: '941500800+0x600'
                      - series: 'kube_cronjob_status_last_successful_time{namespace="restore-tests",cronjob="stale"}'
                        values: '945302400+0x600'
                      - series: 'kube_cronjob_info{namespace="restore-tests",cronjob="fresh"}'
                        values: '1+0x600'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="fresh"}'
                        values: '0+0x600'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="fresh"}'
                        values: '941500800+0x600'
                      - series: 'kube_cronjob_status_last_successful_time{namespace="restore-tests",cronjob="fresh"}'
                        values: '947764800+0x600'
                    alert_rule_test:
                      - eval_time: 4h
                        alertname: CNPGRestoreTestOverdue
                        exp_alerts:
                          - exp_labels:
                              cronjob: stale
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestOverdue"}"
                              summary: "stale has not proven its backup for 15 days"
                              description: "No successful restore for 16d 4h 0m 0s (counted from the CronJob's creation if there never was one). It runs weekly, so at least two runs failed or never started. Check that lucius is up and has room, and run it by hand: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                      - eval_time: 150h
                        alertname: CNPGRestoreTestOverdue
                        exp_alerts:
                          - exp_labels:
                              cronjob: stale
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestOverdue"}"
                              summary: "stale has not proven its backup for 15 days"
                              description: "No successful restore for 22d 6h 0m 0s (counted from the CronJob's creation if there never was one). It runs weekly, so at least two runs failed or never started. Check that lucius is up and has room, and run it by hand: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                      - eval_time: 220h
                        alertname: CNPGRestoreTestOverdue
                        exp_alerts:
                          - exp_labels:
                              cronjob: stale
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestOverdue"}"
                              summary: "stale has not proven its backup for 15 days"
                              description: "No successful restore for 25d 4h 0m 0s (counted from the CronJob's creation if there never was one). It runs weekly, so at least two runs failed or never started. Check that lucius is up and has room, and run it by hand: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                          - exp_labels:
                              cronjob: switched-on
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestOverdue"}"
                              summary: "switched-on has not proven its backup for 15 days"
                              description: "No successful restore for 69d 4h 0m 0s (counted from the CronJob's creation if there never was one). It runs weekly, so at least two runs failed or never started. Check that lucius is up and has room, and run it by hand: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                      - eval_time: 364h
                        alertname: CNPGRestoreTestOverdue
                        exp_alerts:
                          - exp_labels:
                              cronjob: stale
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestOverdue"}"
                              summary: "stale has not proven its backup for 15 days"
                              description: "No successful restore for 31d 4h 0m 0s (counted from the CronJob's creation if there never was one). It runs weekly, so at least two runs failed or never started. Check that lucius is up and has room, and run it by hand: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                          - exp_labels:
                              cronjob: switched-on
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestOverdue"}"
                              summary: "switched-on has not proven its backup for 15 days"
                              description: "No successful restore for 75d 4h 0m 0s (counted from the CronJob's creation if there never was one). It runs weekly, so at least two runs failed or never started. Check that lucius is up and has room, and run it by hand: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                          - exp_labels:
                              cronjob: on-never-ran
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestOverdue"}"
                              summary: "on-never-ran has not proven its backup for 15 days"
                              description: "No successful restore for 15d 4h 0m 0s (counted from the CronJob's creation if there never was one). It runs weekly, so at least two runs failed or never started. Check that lucius is up and has room, and run it by hand: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                  # Suspended for 30 days (720 h). `old` and `new` are two
                  # kube-state-metrics pods with a gap between them, and there is
                  # a second gap at 812 h.
                  - interval: 1h
                    input_series:
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="forgotten",instance="old"}'
                        values: '1+0x399'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="forgotten",instance="old"}'
                        values: '946684800+0x399'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="forgotten",instance="new"}'
                        values: '_x410 1+0x401 _x8 1+0x60'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="forgotten",instance="new"}'
                        values: '_x410 946684800+0x401 _x8 946684800+0x60'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="off-at-100h-same-pod",instance="old"}'
                        values: '0+0x99 1+0x800'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="off-at-100h-same-pod",instance="old"}'
                        values: '941500800+0x900'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="switched-off-at-100h",instance="old"}'
                        values: '0+0x99'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="switched-off-at-100h",instance="old"}'
                        values: '941500800+0x99'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="switched-off-at-100h",instance="new"}'
                        values: '_x100 1+0x800'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="switched-off-at-100h",instance="new"}'
                        values: '_x100 941500800+0x800'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="switched-on-at-730h",instance="old"}'
                        values: '1+0x729 0+0x170'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="switched-on-at-730h",instance="old"}'
                        values: '946684800+0x729 946684800+0x170'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="always-on",instance="old"}'
                        values: '0+0x900'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="always-on",instance="old"}'
                        values: '941500800+0x900'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="new",instance="old"}'
                        values: '_x500 1+0x400'
                      - series: 'kube_cronjob_created{namespace="restore-tests",cronjob="new",instance="old"}'
                        values: '_x500 948484800+0x400'
                    alert_rule_test:
                      - eval_time: 719h
                        alertname: CNPGRestoreTestSuspended
                        exp_alerts: []
                      - eval_time: 724h
                        alertname: CNPGRestoreTestSuspended
                        exp_alerts:
                          - exp_labels:
                              cronjob: forgotten
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestSuspended"}"
                              summary: "forgotten has been suspended for more than 30 days"
                              description: "Nothing tests this backup and no other alert says so. Set `suspend = false` in apps/datavault/restore-tests/_databases.nix, or move the database to `exempt` with a reason: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                          - exp_labels:
                              cronjob: switched-on-at-730h
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestSuspended"}"
                              summary: "switched-on-at-730h has been suspended for more than 30 days"
                              description: "Nothing tests this backup and no other alert says so. Set `suspend = false` in apps/datavault/restore-tests/_databases.nix, or move the database to `exempt` with a reason: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                      - eval_time: 735h
                        alertname: CNPGRestoreTestSuspended
                        exp_alerts:
                          - exp_labels:
                              cronjob: forgotten
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestSuspended"}"
                              summary: "forgotten has been suspended for more than 30 days"
                              description: "Nothing tests this backup and no other alert says so. Set `suspend = false` in apps/datavault/restore-tests/_databases.nix, or move the database to `exempt` with a reason: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                      - eval_time: 816h
                        alertname: CNPGRestoreTestSuspended
                        exp_alerts:
                          - exp_labels:
                              cronjob: forgotten
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestSuspended"}"
                              summary: "forgotten has been suspended for more than 30 days"
                              description: "Nothing tests this backup and no other alert says so. Set `suspend = false` in apps/datavault/restore-tests/_databases.nix, or move the database to `exempt` with a reason: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                      - eval_time: 830h
                        alertname: CNPGRestoreTestSuspended
                        exp_alerts:
                          - exp_labels:
                              cronjob: forgotten
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestSuspended"}"
                              summary: "forgotten has been suspended for more than 30 days"
                              description: "Nothing tests this backup and no other alert says so. Set `suspend = false` in apps/datavault/restore-tests/_databases.nix, or move the database to `exempt` with a reason: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                          - exp_labels:
                              cronjob: switched-off-at-100h
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestSuspended"}"
                              summary: "switched-off-at-100h has been suspended for more than 30 days"
                              description: "Nothing tests this backup and no other alert says so. Set `suspend = false` in apps/datavault/restore-tests/_databases.nix, or move the database to `exempt` with a reason: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                          - exp_labels:
                              cronjob: off-at-100h-same-pod
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestSuspended"}"
                              summary: "off-at-100h-same-pod has been suspended for more than 30 days"
                              description: "Nothing tests this backup and no other alert says so. Set `suspend = false` in apps/datavault/restore-tests/_databases.nix, or move the database to `exempt` with a reason: docs/manual.md \"CNPG restore tests (HOM-174)\"."
                  # davical's CronJob is gone; pilot's is there, suspended.
                  - interval: 1h
                    input_series:
                      - series: 'kube_cronjob_info{namespace="restore-tests",cronjob="restore-test-pilot"}'
                        values: '1+0x10'
                      - series: 'kube_cronjob_spec_suspend{namespace="restore-tests",cronjob="restore-test-pilot"}'
                        values: '1+0x10'
                    alert_rule_test:
                      - eval_time: 1h
                        alertname: CNPGRestoreTestMissing
                        exp_alerts: []
                      - eval_time: 4h
                        alertname: CNPGRestoreTestMissing
                        exp_alerts:
                          - exp_labels:
                              cronjob: restore-test-davical
                              namespace: restore-tests
                              severity: warning
                              notify: phone
                              alert_source: vmalert
                            exp_annotations:
                              runbook_url: "${runbooks.urlFor "vm-cnpg-restore-tests" "CNPGRestoreTestMissing"}"
                              summary: "The restore test of davical doesn't exist in the cluster"
                              description: "CronJob restore-tests/restore-test-davical is not in the metrics, so nothing tests this backup. Check the restore-tests application in Argo CD: docs/manual.md \"CNPG restore tests (HOM-174)\"."
              '';
              # vm-end-of-life (HOM-191): the generator on fixture dates around the
              # vmalert-tool clock (./_end-of-life-fixture.nix).
              endOfLifeFixture = import ./_end-of-life-fixture.nix { inherit lib; };
              endOfLifeRules = pkgs.writeText "eol-rules.yaml" endOfLifeFixture.rulesFile;
              endOfLifeUnittest = pkgs.writeText "eol-unittest.yaml" endOfLifeFixture.unittest;
            in
            pkgs.runCommand "victoria-metrics-shadow"
              {
                nativeBuildInputs = [
                  py
                  pkgs.jq
                  pkgs.yq-go
                  pkgs.victoriametrics
                  pkgs.prometheus-alertmanager
                  pkgs.openssl
                ];
              }
              ''
                set -euo pipefail

                # 1. Rule ledger, 46 custom-rule drift check, and alert_source invariants.
                python3 ${appDir}/_generate-rules.py --check --repo-root ${self}

                # 1b. HOM-85: runbook_url on our alerts and manual citations, then
                # mutations of the render and the manual that must each fail.
                runbook_check() {
                  python3 ${appDir}/_runbook-check.py --manifests "$1" --manual "$2" \
                    --baseline ${appDir}/_prometheus-baseline
                }
                runbook_check ${manifestsDir} ${self}/docs/manual.md
                expect_runbook_failure() {  # what, expected message, manifests, manual
                  if runbook_check "$3" "$4" > runbook.log 2>&1; then
                    echo "runbook check accepted $1" >&2
                    return 1
                  fi
                  if ! grep -Fq -- "$2" runbook.log; then
                    cat runbook.log >&2
                    echo "runbook check rejected $1 without: $2" >&2
                    return 1
                  fi
                }
                mutate() {  # file, yq expression
                  rm -rf rb && cp -r ${manifestsDir} rb && chmod -R u+w rb
                  yq -i "$2" "rb/$1"
                }
                garage='.spec.groups[].rules[] | select(.alert == "GarageClusterUnavailable")'
                smart='.spec.groups[].rules[] | select(.alert == "SmartDeviceFailing")'
                manual=${self}/docs/manual.md
                base=${runbooks.url "Garage alerts"}
                base=''${base%#*}
                mutate VMRule-vm-garage.yaml "del($garage | .annotations.runbook_url)"
                expect_runbook_failure "a critical alert without runbook_url" \
                  "vm-garage/GarageClusterUnavailable: critical alert has no runbook_url" rb "$manual"
                mutate VMRule-vm-garage.yaml "($garage).annotations.runbook_url = \"$base#no-such-heading\""
                expect_runbook_failure "an anchor of no heading" \
                  "vm-garage/GarageClusterUnavailable: runbook_url $base#no-such-heading names no manual heading" rb "$manual"
                mutate VMRule-vm-garage.yaml "($garage).annotations.runbook_url = \"$base#rollback\""
                expect_runbook_failure "a repeated heading" \
                  "points at 'Rollback', which is not a unique heading" rb "$manual"
                mutate VMRule-vm-garage.yaml "($garage).annotations.description = \"see docs/manual.md \\\"No such section\\\"\""
                expect_runbook_failure "a citation of no heading" \
                  "cites docs/manual.md 'No such section', which is 0 headings" rb "$manual"
                mutate VMRule-vm-disk-health.yaml "($smart).annotations.runbook_url = \"$base#garage-alerts\""
                expect_runbook_failure "a URL apart from the cited section" \
                  "points at 'Garage alerts', but the description cites ['Disk health (SMART, HOM-70)']" rb "$manual"
                mutate VMRule-vm-node-exporter.yaml "(.spec.groups[0].rules[0]).annotations.runbook_url = \"$base#garage-alerts\""
                expect_runbook_failure "our URL on an upstream alert" \
                  "upstream alert carries our runbook_url" rb "$manual"
                sed 's/^### Garage alerts$/### Garage alarms/' "$manual" > renamed.md
                expect_runbook_failure "a renamed heading" \
                  "vm-garage/GarageClusterUnavailable: runbook_url $base#garage-alerts names no manual heading" \
                  ${manifestsDir} renamed.md

                # 2. Prober & backup-helper unit tests + real vmbackup auth/-origin contract.
                VMBACKUP_BIN=${pkgs.victoriametrics}/bin/vmbackup \
                  python3 ${appDir}/_tests.py

                # 3. Validate all rendered VMRule specs with real vmalert and run unittest.
                mkdir -p rules
                for f in ${manifestsDir}/VMRule-*.yaml; do
                  yq '.spec' "$f" > "rules/$(basename "$f")"
                done
                vmalert -dryRun -rule.validateTemplates=true -rule.validateExpressions=true -rule="rules/*.yaml"
                cp ${backupUnittest} backup-unittest.yaml
                vmalert-tool unittest --disableAlertgroupLabel --files=backup-unittest.yaml
                cp ${etcdUnittest} etcd-unittest.yaml
                vmalert-tool unittest --disableAlertgroupLabel --files=etcd-unittest.yaml
                cp ${pgBackupUnittest} pg-backup-unittest.yaml
                vmalert-tool unittest --disableAlertgroupLabel --files=pg-backup-unittest.yaml
                cp ${repoStatsUnittest} borg-repo-unittest.yaml
                vmalert-tool unittest --disableAlertgroupLabel --files=borg-repo-unittest.yaml
                cp ${garageMetaUnittest} garage-meta-unittest.yaml
                vmalert-tool unittest --disableAlertgroupLabel --files=garage-meta-unittest.yaml
                cp ${etcdAlertUnittest} etcd-alerts-unittest.yaml
                vmalert-tool unittest --disableAlertgroupLabel --files=etcd-alerts-unittest.yaml
                cp ${capacityUnittest} capacity-unittest.yaml
                vmalert-tool unittest --disableAlertgroupLabel --files=capacity-unittest.yaml
                cp ${argocdUnittest} argocd-unittest.yaml
                vmalert-tool unittest --disableAlertgroupLabel --files=argocd-unittest.yaml
                cp ${exportarrUnittest} exportarr-unittest.yaml
                vmalert-tool unittest --disableAlertgroupLabel --files=exportarr-unittest.yaml
                cp ${victoriaLogsUnittest} victoria-logs-unittest.yaml
                vmalert-tool unittest --disableAlertgroupLabel --files=victoria-logs-unittest.yaml
                cp ${breakglassUnittest} breakglass-unittest.yaml
                vmalert-tool unittest --disableAlertgroupLabel --files=breakglass-unittest.yaml
                cp ${diskHealthUnittest} disk-health-unittest.yaml
                vmalert-tool unittest --disableAlertgroupLabel --files=disk-health-unittest.yaml
                cp ${restoreTestUnittest} restore-tests-unittest.yaml
                vmalert-tool unittest --disableAlertgroupLabel --files=restore-tests-unittest.yaml
                cp ${endOfLifeRules} eol-rules.yaml
                vmalert -dryRun -rule.validateTemplates=true -rule.validateExpressions=true -rule=eol-rules.yaml
                cp ${endOfLifeUnittest} eol-unittest.yaml
                vmalert-tool unittest --disableAlertgroupLabel --files=eol-unittest.yaml

                # Run the production writer on a kubeconfig with a synthetic
                # 10-day cert. A bad read must not refresh the published check.
                export RKE2_KUBECONFIG="$PWD/breakglass.yaml"
                export RKE2_BREAKGLASS_METRICS_FILE="$PWD/breakglass.prom"
                before=$(date -u +%s)
                openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc \
                  -subj /CN=system:admin/O=system:masters -days 10 \
                  -keyout /dev/null -out breakglass.crt
                cat > "$RKE2_KUBECONFIG" <<EOF
                users:
                  - name: default
                    user:
                      client-certificate-data: $(base64 -w0 breakglass.crt)
                      client-key-data: do-not-log-this
                EOF
                ${breakglassCheck}
                after=$(date -u +%s)
                expiry=$(awk '$1 == "rke2_admin_kubeconfig_expiry_timestamp_seconds" {print $2}' "$RKE2_BREAKGLASS_METRICS_FILE")
                checked=$(awk '$1 == "rke2_admin_kubeconfig_check_timestamp_seconds" {print $2}' "$RKE2_BREAKGLASS_METRICS_FILE")
                test "$expiry" -ge "$(( before + 10 * 86400 ))"
                test "$expiry" -le "$(( after + 10 * 86400 ))"
                test "$checked" -ge "$before"
                test "$checked" -le "$after"

                # Make last success distinct from this second so a bogus
                # timestamp refresh cannot accidentally pass the comparison.
                sed -i '/^rke2_admin_kubeconfig_check_timestamp_seconds /s/ [0-9]*$/ 946684800/' \
                  "$RKE2_BREAKGLASS_METRICS_FILE"
                cp "$RKE2_BREAKGLASS_METRICS_FILE" breakglass.last-good
                expect_breakglass_failure() {
                  if ${breakglassCheck} > breakglass.log 2>&1; then
                    echo "break-glass check accepted $1 input" >&2
                    return 1
                  fi
                  cmp breakglass.last-good "$RKE2_BREAKGLASS_METRICS_FILE"
                  if grep -Fq 'do-not-log-this' breakglass.log; then
                    echo 'break-glass check leaked kubeconfig data' >&2
                    return 1
                  fi
                }
                mv "$RKE2_KUBECONFIG" breakglass.valid.yaml
                expect_breakglass_failure missing
                printf 'users: [do-not-log-this\n' > "$RKE2_KUBECONFIG"
                expect_breakglass_failure malformed
                sed 's/client-certificate-data:.*/client-certificate-data: bm90IGEgY2VydAo=/' \
                  breakglass.valid.yaml > "$RKE2_KUBECONFIG"
                expect_breakglass_failure 'non-certificate'

                # 4. Validate the production config and the delivery boundaries.
                yq -r '.spec.configRawYaml' ${manifestsDir}/VMAlertmanager-victoria-metrics.yaml > am.yaml
                amtool check-config am.yaml
                route() {
                  local expected=$1
                  shift
                  amtool config routes test --config.file=am.yaml --verify.receivers="$expected" "$@"
                }
                route heartbeat alertname=Watchdog alert_source=prober
                route null alertname=Watchdog alert_source=vmalert
                route ntfy-critical severity=critical alertname=TestCritical
                route ntfy-warning severity=warning garage_cluster=garage-main
                route ntfy-warning severity=warning notify=phone
                route null severity=warning alertname=OrdinaryWarning
                # End-of-life (HOM-191): its own routes, daily for critical, weekly else.
                route ntfy-critical alertname=EndOfLifeImminent severity=critical product=forgejo cycle=17.0
                route ntfy-warning alertname=EndOfLifeApproaching severity=warning notify=phone product=forgejo cycle=17.0
                route ntfy-warning alertname=EndOfLifeDateMissing severity=warning notify=phone
                route ntfy-warning alertname=EndOfLifeDatesStale severity=warning notify=phone
                route ntfy-warning alertname=CNPGRestoreTestSuspended severity=warning notify=phone
                test "$(yq '.route.routes[] | select(.matchers[0] == "alertname = \"CNPGRestoreTestSuspended\"") | .repeat_interval' am.yaml)" = 168h
                eolRoutes=$(yq '.route.routes[] | select(.matchers[0] == "alertname =~ \"EndOfLife.+\"") | .receiver + " " + .repeat_interval + " " + (.group_by | join(","))' am.yaml)
                test "$eolRoutes" = "$(printf 'ntfy-critical 24h alertname\nntfy-warning 168h alertname')"

                # 5. Manifest safety invariants (no plaintext Secrets, webhook/auth/scrape guards).
                ! find ${manifestsDir} -name 'Secret-*.yaml' | grep -q .
                ! grep -rn '^kind: Secret$' ${manifestsDir}
                test -f ${manifestsDir}/SopsSecret-victoria-metrics-snapshot-auth.yaml
                yq -e '.sops.age | length > 0' ${manifestsDir}/SopsSecret-victoria-metrics-snapshot-auth.yaml >/dev/null
                yq -e '.spec | has("storageDataPath") | not' ${manifestsDir}/VMSingle-victoria-metrics.yaml >/dev/null
                yq -e '.spec.extraArgs.snapshotAuthKey == "file:///etc/vm/snapshot-auth/key"' ${manifestsDir}/VMSingle-victoria-metrics.yaml >/dev/null
                yq -e '.spec.extraArgs.deleteAuthKey == "file:///etc/vm/snapshot-auth/key"' ${manifestsDir}/VMSingle-victoria-metrics.yaml >/dev/null
                yq -e '.spec.endpoints[0].max_scrape_size == "64MiB"' ${manifestsDir}/VMServiceScrape-kubernetes-apiserver.yaml >/dev/null

                touch "$out"
              '';
          # `vmChecks` names exactly the checks that are NixOS VM tests, so a
          # new VM test can't slip into the Machines matrix unlisted.
          ci-vm-checks =
            let
              actual = builtins.attrNames (
                lib.filterAttrs (_: check: check ? driver) (builtins.removeAttrs self'.checks [ "ci-vm-checks" ])
              );
            in
            assert lib.assertMsg (
              actual == lib.sort lib.lessThan vmChecks
            ) "checks.nix vmChecks must list exactly the VM tests: ${builtins.toJSON actual}";
            pkgs.writeText "ci-vm-checks.json" (builtins.toJSON actual);
        };

      # One derivation that links every check, for building them all at once.
      packages.ci =
        pkgs.runCommand "ci-build"
          {
            # All check paths as a space-separated env var
            checkPaths = builtins.attrValues self'.checks;
          }
          ''
            mkdir -p "$out"
            # Just symlink everything into $out; works for files AND dirs
            for p in $checkPaths; do
              ln -s "$p" "$out"/
            done
          '';
    };
}
