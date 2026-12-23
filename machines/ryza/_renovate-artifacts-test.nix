{ pkgs, lib }:
let
  cartographa = import ../../modules/cartographa/_chart.nix;
  mockChartContent = "chart: substituted-from-ncps\n";
  mockChartHash = builtins.hashString "sha256" mockChartContent;
  missingChartHash = builtins.hashString "sha256" "chart: not-in-ncps\n";
  expectedChartOutPath =
    builtins.unsafeDiscardStringContext
      (builtins.derivation {
        name = "helm-chart-mock-1.0.0";
        system = "x86_64-linux";
        builder = "/bin/sh";
        args = [
          "-c"
          "exit 1"
        ];
        outputHashMode = "flat";
        outputHashAlgo = "sha256";
        outputHash = mockChartHash;
      }).outPath;
  mockNcps =
    pkgs.runCommand "renovate-mock-ncps"
      {
        nativeBuildInputs = [
          pkgs.nix
          pkgs.openssl
        ];
      }
      ''
        mkdir -p "$out/www"
        openssl req -new -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
          -keyout ca.key -out "$out/ca.pem" -days 3650 -subj '/CN=Mock ncps CA' \
          -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign'
        openssl req -new -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
          -keyout "$out/server.key" -out server.csr -subj '/CN=ncps.noosphere.uk'
        printf 'basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:ncps.noosphere.uk\n' > ext
        openssl x509 -req -in server.csr -CA "$out/ca.pem" -CAkey ca.key -CAcreateserial \
          -out "$out/server.pem" -days 3650 -extfile ext

        export HOME="$TMPDIR" NIX_STATE_DIR="$TMPDIR/state"
        nix --extra-experimental-features nix-command key generate-secret \
          --key-name ncps.noosphere.uk-test-1 > cache.sec
        nix --extra-experimental-features nix-command key convert-secret-to-public \
          < cache.sec > "$out/cache-key.pub"
        printf %s ${lib.escapeShellArg mockChartContent} > "$TMPDIR/helm-chart-mock-1.0.0"
        store_path=$(nix --extra-experimental-features nix-command \
          --store "local?root=$TMPDIR/local" store add-file "$TMPDIR/helm-chart-mock-1.0.0")
        test "$store_path" = ${lib.escapeShellArg expectedChartOutPath}
        nix --extra-experimental-features nix-command \
          --store "local?root=$TMPDIR/local" copy \
          --to "file://$out/www?compression=none&secret-key=$PWD/cache.sec" "$store_path"
        printf 'Priority: 10\n' >> "$out/www/nix-cache-info"
      '';
  mockNcpsServer = pkgs.writeScript "mock-ncps-https" ''
    #!${lib.getExe pkgs.python3}
    import functools, http.server, ssl
    handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory='${mockNcps}/www')
    httpd = http.server.ThreadingHTTPServer(('127.0.0.1', 18443), handler)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain('${mockNcps}/server.pem', '${mockNcps}/server.key')
    httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
    httpd.serve_forever()
  '';
  software = import ./_renovate-artifacts-package.nix {
    inherit pkgs lib;
    accelerator = "tcg";
    ncpsPublicKeyFile = "${mockNcps}/cache-key.pub";
    pinnedUpstreams = {
      "ncps.noosphere.uk" = "127.0.0.1:18443";
      "forge.ugalabugala.org" = "${cartographa.hosts.cerberus.ip}:443";
    };
    publicCa = "${mockNcps}/ca.pem";
  };
  root = "modules/noosphere/taghmata/nixidy/manifests/prod";
  app = "modules/taghmata/nixidy/apps/fixture/default.nix";
  fixture = pkgs.runCommand "renovate-artifact-vm-test-source" { } ''
    mkdir -p "$out/${root}/example" "$out/$(dirname '${app}')"
    printf 'image = "example/test:1";\n' > "$out/${app}"
    printf 'original\n' > "$out/${root}/example/remove.yaml"
    printf 'keep\n' > "$out/${root}/example/keep.yaml"
    printf 'sentinel\n' > "$out/not-an-output.txt"
    ln -s prod/example/keep.yaml "$out/${root}/../readable-link"
    cat > "$out/flake.nix" <<'NIX'
    {
      outputs = { self }:
      let
        appText = builtins.readFile ./${app};
        isMissing =
          builtins.stringLength (builtins.replaceStrings [ ":5\"" ] [ "" ] appText)
          != builtins.stringLength appText;
        mockChart = builtins.derivation {
          name = "helm-chart-mock-1.0.0";
          system = "x86_64-linux";
          builder = "/bin/sh";
          args = [ "-c" "echo 'Error: helm pull attempted without ncps' >&2; exit 1" ];
          outputHashMode = "flat";
          outputHashAlgo = "sha256";
          outputHash = "${mockChartHash}";
        };
        missingChart = builtins.derivation {
          name = "helm-chart-missing-1.0.0";
          system = "x86_64-linux";
          builder = "/bin/sh";
          args = [ "-c" "echo 'Error: helm pull failed: no such host' >&2; exit 1" ];
          outputHashMode = "flat";
          outputHashAlgo = "sha256";
          outputHash = "${missingChartHash}";
        };
        chart = if isMissing then missingChart else mockChart;
      in {
        apps.x86_64-linux.render-prod = { type = "app"; program = "''${self}/render-script"; };
        nixidyChecks.x86_64-linux.prod = builtins.derivation {
          name = "renovate-boundary-drift";
          system = "x86_64-linux";
          builder = "/bin/sh";
          args = [
            "-c"
            "read -r line < \"''${chart}\" && test \"$line\" = 'chart: substituted-from-ncps' && echo checked > \"$out\""
          ];
        };
      };
    }
    NIX
    cat > "$out/render-script" <<'SH'
    #!/bin/sh
    set -eu
    root='${root}'
    test -z "''${CREDENTIALS_DIRECTORY:-}"
    test ! -e /run/credentials/renovate.service/forge-token
    test ! -e /run/credential-source/forge-token
    test ! -e /nix/var/nix/daemon-socket/socket
    test ! -e untracked-secret
    test -z "$(git remote -v)"
    test "$(cat "$root/../readable-link")" = keep
    # Test the actual HTTPS proxy refusal, not just inability to route direct.
    deny=$(curl -ksS -o /dev/null -w '%{http_connect}' --max-time 5 https://10.0.2.2:443/ || true)
    test "$deny" = 403
    # Removed Helm chart hosts are refused at CONNECT.
    chart_deny=$(curl -ksS -o /dev/null -w '%{http_connect}' --max-time 5 https://charts.jetstack.io/ || true)
    test "$chart_deny" = 403
    # ncps is strictly read-only: writes, /upload, and /metrics are closed by the proxy.
    ncps_put=$(curl -sS -o /dev/null -w '%{http_connect}:%{http_code}' --max-time 5 -X PUT https://ncps.noosphere.uk/upload/test || true)
    test "$ncps_put" = 200:000
    ncps_upload=$(curl -sS -o /dev/null -w '%{http_connect}:%{http_code}' --max-time 5 https://ncps.noosphere.uk/upload/test || true)
    test "$ncps_upload" = 200:000
    ncps_metrics=$(curl -sS -o /dev/null -w '%{http_connect}:%{http_code}' --max-time 5 https://ncps.noosphere.uk/metrics || true)
    test "$ncps_metrics" = 200:000
    # A configured dependency name resolving to a private address fails after
    # CONNECT, even though its guest-visible CA is valid for this exact host.
    private=$(curl -sS -o /dev/null -w '%{http_connect}:%{http_code}' --max-time 5 https://releases.nixos.org/ || true)
    test "$private" = 200:000
    ip route add default via 10.0.2.2 dev eth0
    if curl --noproxy '*' -fsS --max-time 3 http://10.0.2.2:18080/; then exit 88; fi
    case "$(cat '${app}')" in
      *:2\"*)
        printf 'returned-by-vm\n' > "$root/example/new.yaml"
        rm "$root/example/remove.yaml"
        printf 'guest-only\n' > not-an-output.txt
        ;;
      *:3\"*)
        # Bypass the guest collector; prove the trusted broker's parser (not
        # merely guest code) rejects a mixed response before anything imports.
        write_rec() {
          p=$1
          len=''${#p}
          hi=$((len / 256))
          lo=$((len % 256))
          printf "\\001\\$(printf '%03o' "$hi")\\$(printf '%03o' "$lo")\\000\\000\\000\\003%sbad" "$p"
        }
        {
          printf 'OUT1'
          write_rec "$root/example/new.yaml"
          write_rec 'not-an-output.txt'
          printf '\000\000\000\000\000\000\000'
        } > /dev/artifact-response
        sync
        /bin/busybox poweroff -f
        ;;
      *:4\"*)
        ln -s keep.yaml "$root/example/new.yaml"
        ;;
      *:5\"*)
        printf 'stale-should-not-import\n' > "$root/example/new.yaml"
        ;;
      *) exit 89 ;;
    esac
    SH
    chmod +x "$out/render-script"
  '';
  exercise = pkgs.writeShellScript "exercise-renovate-artifact-boundary" ''
    set -eu
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.git
        pkgs.gnused
        pkgs.gnugrep
      ]
    }
    test "$(cat "$CREDENTIALS_DIRECTORY/forge-token")" = credential-canary
    cd "$RUNTIME_DIRECTORY"
    cp -R ${fixture}/. .
    chmod -R u+rwX .
    git init -q
    git add .
    git -c user.email=fixture@invalid -c user.name=Fixture commit -qm base
    git remote add origin https://credential-canary@forge.invalid/fixture
    printf 'not-for-the-vm\n' > untracked-secret
    sed -i 's/:1";/:2";/' '${app}'
    ${lib.getExe software.client} render
    test "$(cat '${root}/example/new.yaml')" = returned-by-vm
    test ! -e '${root}/example/remove.yaml'
    test "$(cat not-an-output.txt)" = sentinel
    git diff --cached --quiet
    git checkout HEAD -- '${root}'
    rm '${root}/example/new.yaml'
    sed -i 's/:2";/:3";/' '${app}'
    if ${lib.getExe software.client} render > reject.log 2>&1; then exit 1; fi
    grep -F 'guest output path not allowed: not-an-output.txt' reject.log
    test ! -e '${root}/example/new.yaml'
    test "$(cat not-an-output.txt)" = sentinel
    sed -i 's/:3";/:4";/' '${app}'
    if ${lib.getExe software.client} render > reject.log 2>&1; then exit 1; fi
    grep -F 'not an ordinary file: new.yaml' reject.log
    test ! -e '${root}/example/new.yaml'
    sed -i 's/:4";/:5";/' '${app}'
    if ${lib.getExe software.client} render > reject.log 2>&1; then exit 1; fi
    grep -F 'missing from ncps' reject.log
    test ! -e '${root}/example/new.yaml'
    git diff --cached --quiet
  '';
in
pkgs.testers.runNixOSTest {
  name = "renovate-artifact-worker-boundary";
  nodes.machine =
    { lib, ... }:
    {
      imports = [ ./_renovate-omnissiah-worker.nix ];
      options.services.imperium.renovateOmnissiah.enable =
        lib.mkEnableOption "artifact worker under test";
      config = {
        services.imperium.renovateOmnissiah.enable = true;
        # Software VM acceleration and the local mock ncps upstream are the only
        # changes from the production worker units.
        systemd.services.renovate-artifacts.serviceConfig.ExecStart = lib.mkForce (
          lib.getExe software.broker
        );
        systemd.services.renovate-artifacts-egress.serviceConfig.ExecStart = lib.mkForce (
          lib.getExe software.egress
        );
        virtualisation.memorySize = 7680;
        virtualisation.cores = 4;
        networking.hosts."127.0.0.1" = [ "releases.nixos.org" ];
        systemd.services.fixture-canary = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${lib.getExe pkgs.python3} -m http.server 18080 --bind 127.0.0.1";
        };
        systemd.services.mock-ncps = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${mockNcpsServer}";
        };
        systemd.services.renovate.serviceConfig = {
          Type = "oneshot";
          TimeoutStartSec = "15min";
          DynamicUser = true;
          RuntimeDirectory = "renovate-artifact-fixture";
          LoadCredential = "forge-token:/run/credential-source/forge-token";
          ExecStart = "${exercise}";
        };
      };
    };
  testScript = ''
    start_all()
    machine.wait_for_unit("renovate-artifacts.socket")
    machine.wait_for_unit("renovate-artifacts-egress.socket")
    machine.wait_for_open_port(18080)
    machine.wait_for_open_port(18443)
    machine.succeed("test $(stat -c '%a:%G' /run/renovate-artifacts.sock) = 660:renovate-artifacts")
    machine.succeed("test $(stat -c '%a:%G' /run/renovate-artifacts-egress.sock) = 660:renovate-artifact-egress")
    machine.succeed("install -m 700 -d /run/credential-source; printf credential-canary > /run/credential-source/forge-token; chmod 600 /run/credential-source/forge-token")
    machine.succeed("systemctl start renovate.service || { journalctl -u renovate.service -u renovate-artifacts.service -u renovate-artifacts-egress.service -u mock-ncps.service --no-pager; exit 1; }")
  '';
}
