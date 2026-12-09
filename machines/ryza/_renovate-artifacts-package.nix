{
  pkgs,
  lib,
  accelerator ? "kvm",
  cartographa ? import ../../modules/cartographa/_chart.nix,
  ncpsPublicKeyFile ? ../../vars/shared/ncps-signing-key/ncps-signing-key.pub/value,
  pinnedUpstreams ? {
    "ncps.noosphere.uk" = "${cartographa.vips.traefik}:443";
    "forge.ugalabugala.org" = "${cartographa.hosts.cerberus}:443";
  },
  publicCa ? "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt",
}:
let
  timeouts = import ./_renovate-artifacts-timeouts.nix;
  brokerSocket = "/run/renovate-artifacts.sock";
  egressSocket = "/run/renovate-artifacts-egress.sock";
  ncpsHost = "ncps.noosphere.uk";
  forgeHost = "forge.ugalabugala.org";
  python = lib.getExe pkgs.python3;
  qemu = "${pkgs.qemu_kvm}/bin/qemu-system-x86_64";
  busybox = "${pkgs.pkgsStatic.busybox}/bin/busybox";
  kernel = pkgs.linuxPackages.kernel;

  # Derive flake-input egress hosts mechanically from flake.lock so the worker
  # never carries hand-maintained chart or catalog host lists.
  lock = builtins.fromJSON (builtins.readFile ../../flake.lock);
  lockedNodes = lib.filter (node: node ? locked) (builtins.attrValues lock.nodes);
  parseHttps =
    url:
    let
      parts = builtins.match "https://([A-Za-z0-9.-]+)(:[0-9]+)?(/.*)?" url;
    in
    assert lib.assertMsg (parts != null) "renovate-artifacts: non-HTTPS flake.lock URL: ${url}";
    let
      host = builtins.elemAt parts 0;
      port = builtins.elemAt parts 1;
      path = builtins.elemAt parts 2;
    in
    assert lib.assertMsg (
      port == null || port == ":443"
    ) "renovate-artifacts: unsupported port in flake.lock URL: ${url}";
    {
      inherit host;
      path = if path == null then "/" else path;
    };
  flakeHostsFor =
    node:
    let
      locked = node.locked;
      kind = locked.type;
    in
    if kind == "github" then
      let
        host = locked.host or "github.com";
      in
      if host == "github.com" then
        [
          "api.github.com"
          "codeload.github.com"
          "github.com"
        ]
      else
        [ host ]
    else if kind == "gitlab" then
      [ (locked.host or "gitlab.com") ]
    else if kind == "sourcehut" then
      [ (locked.host or "git.sr.ht") ]
    else if kind == "tarball" || kind == "file" || kind == "git" || kind == "hg" then
      [ (parseHttps locked.url).host ]
    else
      throw "renovate-artifacts: unsupported flake.lock input type '${kind}'";
  flakeHosts = lib.concatMap flakeHostsFor lockedNodes;
  gitNodes = lib.filter (node: node.locked.type == "git") lockedNodes;
  gitHosts = lib.sort builtins.lessThan (
    lib.unique (map (node: (parseHttps node.locked.url).host) gitNodes)
  );
  forgeRepoPaths = lib.sort builtins.lessThan (
    lib.unique (
      map (node: lib.removeSuffix "/" (lib.removeSuffix ".git" (parseHttps node.locked.url).path)) (
        lib.filter (node: (parseHttps node.locked.url).host == forgeHost) gitNodes
      )
    )
  );
  substituterHosts = [
    ncpsHost
    "cache.nixos.org"
  ];
  tofuHosts = [
    "api.opentofu.org"
    "github.com"
    "objects.githubusercontent.com"
    "registry.opentofu.org"
    "release-assets.githubusercontent.com"
    "releases.hashicorp.com"
  ];
  allowedHosts = lib.sort builtins.lessThan (
    lib.unique (flakeHosts ++ substituterHosts ++ tofuHosts)
  );
  egressConfig =
    assert lib.assertMsg (lib.all (host: builtins.elem host allowedHosts) (
      builtins.attrNames pinnedUpstreams
    )) "renovate-artifacts: pinnedUpstreams must only reference allowlisted hosts";
    pkgs.writeText "renovate-artifact-egress.json" (
      builtins.toJSON {
        hosts = allowedHosts;
        git_hosts = gitHosts;
        forge_repo_paths = forgeRepoPaths;
        pinned_upstreams = pinnedUpstreams;
        ncps_host = ncpsHost;
        forge_host = forgeHost;
        public_ca = publicCa;
      }
    );

  modules = pkgs.makeModulesClosure {
    kernel = lib.getOutput "modules" kernel;
    firmware = pkgs.runCommand "renovate-artifact-no-firmware" { } "mkdir -p $out";
    rootModules = [
      "virtio_pci"
      "virtio_blk"
      "virtio_net"
      "virtio_rng"
      "ext4"
      "squashfs"
      "overlay"
    ];
  };
  programs = pkgs.runCommand "renovate-artifact-programs" { } ''
    mkdir -p "$out"
    cp ${./_renovate-artifacts-common.py} "$out/common.py"
    substitute ${./_renovate-artifacts-client.py} "$out/client.py" \
      --replace-fail '@git@' '${lib.getExe pkgs.git}' \
      --replace-fail '@clientSeconds@' '${toString timeouts.clientSeconds}' \
      --replace-fail '@brokerSocket@' '${brokerSocket}'
    cp ${./_renovate-artifacts-guest.py} "$out/guest.py"
  '';
  guestPackages = [
    pkgs.bash
    pkgs.coreutils
    pkgs.curl
    pkgs.git
    pkgs.nix
    pkgs.python3
  ];
  storeInfo = pkgs.closureInfo { rootPaths = [ programs ] ++ guestPackages; };
  image =
    pkgs.runCommand "renovate-artifact-store.squashfs"
      {
        nativeBuildInputs = [ pkgs.squashfsTools ];
        __structuredAttrs = true;
        # The private image contains actual store objects, not runtime references
        # to the host store. Keep only the image in the deployed broker closure.
        unsafeDiscardReferences.out = true;
      }
      ''
        mapfile -t roots < ${storeInfo}/store-paths
        cp ${storeInfo}/registration .registration
        mksquashfs "''${roots[@]}" .registration "$out" -noappend -all-root -no-xattrs -processors 2 -comp gzip
      '';
  init = pkgs.writeText "renovate-artifact-init" ''
    #!/bin/busybox sh
    set -eu
    export PATH=/bin
    /bin/busybox --install -s /bin
    mount -t devtmpfs devtmpfs /dev
    mount -t proc proc /proc
    mount -t sysfs sysfs /sys
    for module in /boot-modules/*.ko; do
      [ -e "$module" ] || continue
      insmod "$module"
    done
    for attempt in 1 2 3 4 5; do
      for node in /sys/block/vd*; do
        [ -r "$node/serial" ] || continue
        serial="$(cat "$node/serial")"
        case "$serial" in
          artifact-base|artifact-work|artifact-request|artifact-response)
            ln -sf "/dev/''${node##*/}" "/dev/$serial"
            ;;
        esac
      done
      [ -b /dev/artifact-base ] && [ -b /dev/artifact-work ] &&
        [ -b /dev/artifact-request ] && [ -b /dev/artifact-response ] && break
      sleep 1
    done
    mount -t squashfs -o ro /dev/artifact-base /base
    mount -t ext4 -o noatime /dev/artifact-work /work
    mkdir -p /work/store /work/overlay /work/home /work/tmp /work/nix-state /dev/pts /etc/nix /etc/ssl/certs
    mount -t overlay -o lowerdir=/base,upperdir=/work/store,workdir=/work/overlay overlay /nix/store
    mount -t devpts devpts /dev/pts
    ln -s /work/nix-state /nix/var
    ln -sf ${pkgs.bash}/bin/sh /bin/sh
    ln -s /work/tmp /tmp
    ln -s /work/worker-ca.pem /etc/ssl/certs/ca-certificates.crt
    printf 'root:x:0:0:root:/work/home:/bin/sh\n' > /etc/passwd
    printf 'root:x:0:\n' > /etc/group
    printf '127.0.0.1 localhost\n' > /etc/hosts
    cat > /etc/nix/nix.conf <<'EOF'
    experimental-features = nix-command flakes pipe-operators
    sandbox = false
    build-users-group =
    builders =
    max-jobs = 2
    cores = 2
    accept-flake-config = false
    flake-registry =
    substituters = https://${ncpsHost} https://cache.nixos.org
    trusted-public-keys = @ncpsPublicKey@ cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=
    always-allow-substitutes = true
    http-connections = 16
    connect-timeout = 10
    EOF
    ip link set lo up
    ip link set eth0 up
    ip addr add 10.0.2.15/24 dev eth0
    export HOME=/work/home TMPDIR=/work/tmp NIX_REMOTE=local
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
    export SSL_CERT_FILE=/work/worker-ca.pem NIX_SSL_CERT_FILE=/work/worker-ca.pem GIT_SSL_CAINFO=/work/worker-ca.pem
    export NIX_CURL_FLAGS='--cacert /work/worker-ca.pem'
    export http_proxy=http://10.0.2.100:3128 https_proxy=http://10.0.2.100:3128
    export HTTP_PROXY="$http_proxy" HTTPS_PROXY="$https_proxy"
    export PATH=${lib.makeBinPath guestPackages}:/bin
    ${lib.getExe' pkgs.nix "nix-store"} --load-db < /base/.registration
    ${python} -B ${programs}/guest.py || true
    sync
    /bin/busybox poweroff -f
  '';
  initrd =
    pkgs.runCommand "renovate-artifact-initrd"
      {
        nativeBuildInputs = [
          pkgs.cpio
          pkgs.gzip
          pkgs.xz
          pkgs.zstd
        ];
      }
      ''
        mkdir -p root/{bin,dev,etc,proc,sys,base,work,nix/store,boot-modules}
        cp ${busybox} root/bin/busybox
        ncps_key="$(tr -d '\r\n' < ${ncpsPublicKeyFile})"
        substitute ${init} root/init --replace-fail '@ncpsPublicKey@' "$ncps_key"
        chmod 0755 root/init
        number=0
        if [ -f ${modules}/insmod-list ]; then
          while IFS= read -r module; do
            printf -v target 'root/boot-modules/%03d.ko' "$number"
            case "$module" in
              *.zst) zstd -dqc "$module" > "$target" ;;
              *.xz) xz -dc "$module" > "$target" ;;
              *.gz) gzip -dc "$module" > "$target" ;;
              *) cp "$module" "$target" ;;
            esac
            number=$((number + 1))
          done < ${modules}/insmod-list
        fi
        (cd root; find . -print0 | sort -z | cpio --null -o -H newc --reproducible) | gzip -n > "$out"
      '';
  mkTool =
    name: main:
    pkgs.writeShellScriptBin name ''
      exec ${python} -B ${main} "$@"
    '';
  broker = pkgs.runCommand "renovate-artifact-broker-program" { } ''
    mkdir -p "$out"
    ln -s ${programs}/common.py "$out/common.py"
    substitute ${./_renovate-artifacts-broker.py} "$out/broker.py" \
      --replace-fail '@vmSeconds@' '${toString timeouts.vmSeconds}' \
      --replace-fail '@proxyCaSeconds@' '${toString timeouts.proxyCaSeconds}' \
      --replace-fail '@requestSeconds@' '${toString timeouts.requestSeconds}' \
      --replace-fail '@mkfsSeconds@' '${toString timeouts.mkfsSeconds}' \
      --replace-fail '@replySeconds@' '${toString timeouts.replySeconds}' \
      --replace-fail '@errorSeconds@' '${toString timeouts.errorSeconds}' \
      --replace-fail '@egressSocket@' '${egressSocket}' \
      --replace-fail '@qemu@' '${qemu}' \
      --replace-fail '@mkfs@' '${lib.getExe' pkgs.e2fsprogs "mkfs.ext4"}' \
      --replace-fail '@socat@' '${lib.getExe pkgs.socat}' \
      --replace-fail '@accel@' '${accelerator}' \
      --replace-fail '@cpu@' '${if accelerator == "kvm" then "host" else "max"}' \
      --replace-fail '@kernel@' '${kernel}/bzImage' \
      --replace-fail '@initrd@' '${initrd}' \
      --replace-fail '@image@' '${image}' \
      --replace-fail '@hostPath@' '${lib.makeBinPath [ pkgs.coreutils ]}'
  '';
  egress = pkgs.runCommand "renovate-artifact-egress-program" { } ''
    mkdir -p "$out"
    ln -s ${programs}/common.py "$out/common.py"
    substitute ${./_renovate-artifacts-egress.py} "$out/egress.py" \
      --replace-fail '@openssl@' '${lib.getExe pkgs.openssl}' \
      --replace-fail '@egressConfig@' '${egressConfig}'
  '';
in
{
  inherit brokerSocket egressSocket;
  client = mkTool "renovate-artifacts" "${programs}/client.py";
  broker = mkTool "renovate-artifact-broker" "${broker}/broker.py";
  egress = mkTool "renovate-artifact-egress" "${egress}/egress.py";
}
