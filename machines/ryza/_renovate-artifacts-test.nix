{ pkgs, lib }:
let
  software = import ./_renovate-artifacts-package.nix {
    inherit pkgs lib;
    accelerator = "tcg";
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
      outputs = { self }: {
        apps.x86_64-linux.render-prod = { type = "app"; program = "''${self}/render-script"; };
        nixidyChecks.x86_64-linux.prod = builtins.derivation {
          name = "renovate-boundary-drift";
          system = "x86_64-linux";
          builder = "/bin/sh";
          args = [ "-c" "echo checked > \"$out\"" ];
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
        python3 - <<'PY'
    import struct
    with open('/dev/artifact-response', 'wb') as out:
        out.write(b'OUT1')
        for path in (b'${root}/example/new.yaml', b'not-an-output.txt'):
            out.write(struct.pack('!BHI', 1, len(path), 3) + path + b'bad')
        out.write(bytes(7))
    PY
        sync
        /bin/busybox poweroff -f
        ;;
      *:4\"*)
        ln -s keep.yaml "$root/example/new.yaml"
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
    git diff --cached --quiet
  '';
in
pkgs.testers.runNixOSTest {
  name = "renovate-artifact-worker-boundary";
  nodes.machine = { lib, ... }: {
    imports = [ ./_renovate-omnissiah-worker.nix ];
    options.services.imperium.renovateOmnissiah.enable =
      lib.mkEnableOption "artifact worker under test";
    config = {
      services.imperium.renovateOmnissiah.enable = true;
      # Software VM acceleration is the only change to the production broker.
      systemd.services.renovate-artifacts.serviceConfig.ExecStart = lib.mkForce (
        lib.getExe software.broker
      );
      virtualisation.memorySize = 7680;
      virtualisation.cores = 4;
      networking.hosts."127.0.0.1" = [ "releases.nixos.org" ];
      systemd.services.fixture-canary = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${lib.getExe pkgs.python3} -m http.server 18080 --bind 127.0.0.1";
      };
      systemd.services.renovate.serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "10min";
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
    machine.succeed("test $(stat -c '%a:%G' /run/renovate-artifacts.sock) = 660:renovate-artifacts")
    machine.succeed("test $(stat -c '%a:%G' /run/renovate-artifacts-egress.sock) = 660:renovate-artifact-egress")
    machine.succeed("install -m 700 -d /run/credential-source; printf credential-canary > /run/credential-source/forge-token; chmod 600 /run/credential-source/forge-token")
    machine.succeed("systemctl start renovate.service || { journalctl -u renovate.service -u renovate-artifacts.service -u renovate-artifacts-egress.service --no-pager; exit 1; }")
  '';
}
