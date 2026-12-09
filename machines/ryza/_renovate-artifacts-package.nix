{
  pkgs,
  lib,
  accelerator ? "kvm",
}:
let
  timeouts = import ./_renovate-artifacts-timeouts.nix;
  brokerSocket = "/run/renovate-artifacts.sock";
  egressSocket = "/run/renovate-artifacts-egress.sock";
  python = lib.getExe pkgs.python3;
  qemu = "${pkgs.qemu_kvm}/bin/qemu-system-x86_64";
  busybox = "${pkgs.pkgsStatic.busybox}/bin/busybox";
  kernel = pkgs.linuxPackages.kernel;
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
    experimental-features = nix-command flakes
    sandbox = false
    build-users-group =
    builders =
    max-jobs = 2
    cores = 2
    accept-flake-config = false
    flake-registry =
    substituters = https://cache.nixos.org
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
        install -m755 ${init} root/init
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
      --replace-fail '@publicCa@' '${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt'
  '';
in
{
  inherit brokerSocket egressSocket;
  client = mkTool "renovate-artifacts" "${programs}/client.py";
  broker = mkTool "renovate-artifact-broker" "${broker}/broker.py";
  egress = mkTool "renovate-artifact-egress" "${egress}/egress.py";
}
