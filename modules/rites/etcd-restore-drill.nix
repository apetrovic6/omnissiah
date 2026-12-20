# Etcd restore drill (docs/manual.md "Restore drill", HOM-163 PR 3).
#
# The airgapped single-node drill that proves snapshot + node token is enough to
# read a cluster back. Three outputs, all x86_64-linux only:
#
#   packages.etcd-restore-drill-vm          the NixOS VM (`nix build .#...`):
#                                           the cluster's RKE2 server with the core
#                                           images tarball, no slirp NIC, a dummy0
#                                           at 172.31.254.10 with a default route,
#                                           and an airgap guard that refuses to let
#                                           rke2-server start unless only lo and
#                                           dummy0 exist.
#   packages.etcd-restore-drill             the host-side driver the owner runs on
#                                           phalanx: fetch the newest terra snapshot
#                                           and the token into /dev/shm/etcd-drill
#                                           (0700), boot the VM over the serial
#                                           console, and clean up on exit.
#   checks.etcd-restore-drill-vm-airgap     eval-only asserts that the VM really has
#                                           no NIC and the guard is ordered before
#                                           rke2-server.
#
# The VM itself runs no part of the drill: the owner runs the in-VM helper
# `etcd-drill-restore` (installed in the VM) on the serial console. It does the
# cluster-reset restore, starts rke2-server and runs the pass checks against the
# live counts the driver wrote into /dev/shm/etcd-drill (shared into /drill).
{ self, ... }:
let
  # The cluster's RKE2 minor: a snapshot is read back by the RKE2 that wrote it.
  rke2Minor = import ../taghmata/rke2/_version.nix;
  inherit (self.lib.backup) nas;
in
{
  perSystem =
    {
      pkgs,
      lib,
      system,
      ...
    }:
    let
      # The machine to restore. terra is the founder whose snapshot the plan §4
      # uses; the owner can pass another with `--machine`.
      nodeIP = "172.31.254.10";

      # Shared into the VM at /drill (virtualisation.sharedDirectories below).
      drillDirInVM = "/drill";

      # Inside the VM, the host's $ETCD_DRILL_DIR is /drill. borg extracts the
      # snapshot under the archive's var/lib/... path, so the snapshot ends up at
      # /drill/var/lib/rancher/rke2/server/db/snapshots/etcd-snapshot-<host>-<epoch>.
      snapdirInVM = "${drillDirInVM}/var/lib/rancher/rke2/server/db/snapshots";

      liveCountsFile = "${drillDirInVM}/live-counts";
      encShaFile = "${drillDirInVM}/encryption-sha256";

      # The one interface rke2 is allowed to see: only lo and dummy0. Both the
      # systemd guard (Before=rke2-server) and etcd-drill-restore (before the
      # cluster-reset) run this same check, so the token-only reset can never run
      # on a host with a real NIC even when rke2-server itself is not involved yet.
      airgapCheck = pkgs.writeShellApplication {
        name = "etcd-drill-airgap-check";
        text = ''
          set -euo pipefail
          for iface in /sys/class/net/*; do
            [ -e "$iface" ] || continue
            name="''${iface##*/}"
            case "$name" in
              lo | dummy0) ;;
              *)
                echo "etcd-drill-airgap-check: unexpected interface '$name' (only lo and dummy0 allowed)" >&2
                exit 1
                ;;
            esac
          done
        '';
      };

      # The in-VM helper: cluster-reset restore, then start rke2-server, then the
      # pass checks. It reads the live counts and (optional) encryption-config
      # sha256 reference the host driver wrote into /drill and compares.
      etcdDrillRestore = pkgs.writeShellApplication {
        name = "etcd-drill-restore";
        runtimeInputs = with pkgs; [
          coreutils
          kubectl
          age
          util-linux
          airgapCheck
        ];
        text = ''
          set -euo pipefail

          snapshot="''${1:-}"
          if [ -z "$snapshot" ]; then
            echo "usage: etcd-drill-restore <snapshot-path> [--no-wait]" >&2
            echo "  e.g. etcd-drill-restore ${snapdirInVM}/etcd-snapshot-terra-<epoch>" >&2
            exit 1
          fi

          fail=0
          check() {
            # check NAME EXPECTED GOT
            if [ "$2" = "$3" ]; then
              printf 'PASS %s (%s)\n' "$1" "$3"
            else
              printf 'FAIL %s (expected %s, got %s)\n' "$1" "$2" "$3"
              fail=1
            fi
          }

          echo "== airgap check (only lo and dummy0) =="
          etcd-drill-airgap-check

          echo "== cluster-reset restore (token only; encryption-config.json withheld) =="
          rke2 server \
            --cluster-reset \
            --cluster-reset-restore-path="$snapshot" \
            --token-file="${drillDirInVM}/token"

          echo "== starting rke2-server =="
          systemctl start rke2-server

          echo "== waiting for the apiserver =="
          export KUBECONFIG=/etc/rancher/rke2/rke2.yaml
          for _ in $(seq 1 180); do
            kubectl get --raw=/readyz >/dev/null 2>&1 && break
            sleep 5
          done
          kubectl get --raw=/readyz >/dev/null

          echo "== pass checks =="

          # 1. Secrets encryption is Enabled (peer-hash warnings are expected and
          #    harmless on a fresh single-member etcd).
          status=$(rke2 secrets-encrypt status 2>&1 || true)
          printf '%s\n' "$status" | sed 's/^/  secrets-encrypt: /'
          printf '%s\n' "$status" | grep -q 'Encryption Status: Enabled' \
            || { echo 'FAIL secrets-encrypt: not Enabled'; fail=1; }

          # 2. The regenerated encryption-config.json hashes to the live reference.
          got_sha=$(sha256sum /var/lib/rancher/rke2/server/cred/encryption-config.json | awk '{print $1}')
          printf '  encryption-config.json sha256: %s\n' "$got_sha"
          if [ -f "${encShaFile}" ]; then
            want_sha=$(cat "${encShaFile}")
            check "encryption-config sha256" "$want_sha" "$got_sha"
          else
            echo "  (no ${encShaFile}; compare the sha256 above with the live node's value)"
          fi

          # 3-6. Counts, compared with the live counts captured before the drill.
          if [ -f "${liveCountsFile}" ]; then
            check "namespace count" \
              "$(sed -n 's/^namespaces=//p' "${liveCountsFile}")" \
              "$(kubectl get ns --no-headers | wc -l)"
            check "argocd application count" \
              "$(sed -n 's/^argocd_applications=//p' "${liveCountsFile}")" \
              "$(kubectl get applications.argoproj.io -A --no-headers | wc -l)"
            check "persistent volume count" \
              "$(sed -n 's/^persistent_volumes=//p' "${liveCountsFile}")" \
              "$(kubectl get pv --no-headers | wc -l)"
            check "persistent volume claim count" \
              "$(sed -n 's/^persistent_volume_claims=//p' "${liveCountsFile}")" \
              "$(kubectl get pvc -A --no-headers | wc -l)"
            check "cnpg cluster count" \
              "$(sed -n 's/^cnpg_clusters=//p' "${liveCountsFile}")" \
              "$(kubectl get clusters.postgresql.cnpg.io -A --no-headers | wc -l)"
          else
            echo "  (no ${liveCountsFile}; the counts below must match the live cluster)"
            echo "  namespaces:            $(kubectl get ns --no-headers | wc -l)"
            echo "  argocd applications:   $(kubectl get applications.argoproj.io -A --no-headers | wc -l)"
            echo "  persistent volumes:    $(kubectl get pv --no-headers | wc -l)"
            echo "  persistent volumeclaims: $(kubectl get pvc -A --no-headers | wc -l)"
            echo "  cnpg clusters:         $(kubectl get clusters.postgresql.cnpg.io -A --no-headers | wc -l)"
          fi

          # 7. The sops age key Secret holds a valid age identity (without printing
          #    the key). age-keygen -y derives the public half and fails on garbage.
          if kubectl -n sops get secret sops-age-key-file -o jsonpath='{.data.key}' \
              | base64 -d | age-keygen -y >/dev/null 2>&1; then
            echo "PASS sops/sops-age-key-file (valid age identity)"
          else
            echo "FAIL sops/sops-age-key-file (no valid age key in the Secret)"
            fail=1
          fi

          echo
          if [ "$fail" -eq 0 ]; then
            echo "DRILL PASS CHECKS: all passed"
          else
            echo "DRILL PASS CHECKS: FAILURES"
            exit 1
          fi
        '';
      };

      drillModule =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        {
          networking.hostName = "etcd-drill";
          networking.useNetworkd = true;
          networking.useDHCP = false;

          # Airgapped: QEMU must be told explicitly to add NO NIC at all. With an
          # empty networkingOptions QEMU would fall back to its built-in default
          # NIC (e1000e on user-mode slirp), which reaches the LAN and the live
          # cluster. `-nic none` turns that off. (nixpkgs' VM runner no longer has
          # a `vlans` option.) The guard below and the in-VM helper refuse to run
          # unless only lo and dummy0 exist.
          virtualisation.qemu.networkingOptions = lib.mkForce [ "-nic none" ];
          virtualisation.graphics = false; # -nographic: serial console on stdio
          virtualisation.memorySize = 8192;
          virtualisation.cores = 4;
          # Root disk (rke2's extracted images + etcd). Sparse qcow2 under
          # /dev/shm/etcd-drill via NIX_DISK_IMAGE.
          virtualisation.diskSize = 16384;

          # The one interface rke2 is allowed: dummy0 with the node IP and a
          # default route through it. networkd creates it as a Kind=dummy netdev:
          # systemd's own modprobe.d sets `options dummy numdummies=0`, so merely
          # loading the `dummy` module creates nothing; the netdev path creates
          # dummy0 explicitly regardless.
          systemd.network.netdevs.dummy0 = {
            netdevConfig = {
              Name = "dummy0";
              Kind = "dummy";
            };
          };
          systemd.network.networks."10-dummy0" = {
            matchConfig.Name = "dummy0";
            address = [ "${nodeIP}/24" ];
            gateway = [ "172.31.254.1" ];
            linkConfig.RequiredForOnline = "routable";
          };

          services.getty.autologinUser = "root";

          services.rke2 = {
            enable = true;
            role = "server";
            package = pkgs."rke2_${rke2Minor}";
            # cni=none; no coredns/ingress/metrics/snapshot-controller (plan §4).
            cni = "none";
            disable = [
              "rke2-coredns"
              "rke2-ingress-nginx"
              "rke2-metrics-server"
              "rke2-snapshot-controller"
            ];
            nodeIP = nodeIP;
            tokenFile = "${drillDirInVM}/token";
            extraFlags = [
              "--advertise-address=${nodeIP}"
              "--kube-apiserver-extra-env=GOMEMLIMIT=1800MiB"
            ];
            # Preload the core images tarball so the airgapped VM can start the
            # control plane without pulling anything.
            images = [ pkgs."rke2_${rke2Minor}".images-core-linux-amd64-tar-zst ];
          };

          # The drill runs the cluster-reset restore before rke2-server starts, so
          # rke2-server must not auto-start at boot.
          systemd.services.rke2-server.wantedBy = lib.mkForce [ ];

          # The host driver puts the snapshot, token, key and passphrase under
          # $ETCD_DRILL_DIR; share it into the VM (virtiofs on Linux).
          virtualisation.sharedDirectories.drill = {
            source = "$ETCD_DRILL_DIR";
            target = drillDirInVM;
          };

          systemd.services.etcd-drill-airgap-guard = {
            description = "Refuse to run rke2-server unless the drill VM is airgapped";
            before = [ "rke2-server.service" ];
            requiredBy = [ "rke2-server.service" ];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = lib.getExe airgapCheck;
            };
          };

          environment.systemPackages = with pkgs; [
            airgapCheck
            etcd
            etcdDrillRestore
            iproute2
          ];

          # pkgs is the flake-parts perSystem nixpkgs (free packages only); the
          # VM is built on nixpkgs-unstable, so pin the stateVersion to match.
          system.stateVersion = "27.05";
        };

      # Only forced on x86_64-linux (lazy). pkgs.extend applies self.overlays.rke2,
      # the same boringcrypto ldflag patch the cluster nodes run. `pkgs.nixos` (not
      # flake-parts' `lib.nixosSystem`) keeps every module and the qemu-vm runner on
      # this flake's nixpkgs-unstable, so there is no nixpkgs/option duplication. The
      # VM runner is no longer in nixpkgs' default module list (it moved to
      # documentation.nixos.extraModules), so import it explicitly.
      drillPkgs = pkgs.extend self.overlays.rke2;
      vm = drillPkgs.nixos {
        imports = [
          (drillPkgs.path + "/nixos/modules/virtualisation/qemu-vm.nix")
          drillModule
        ];
      };
    in
    lib.optionalAttrs (system == "x86_64-linux") {
      packages.etcd-restore-drill-vm = vm.config.system.build.vm;

      packages.etcd-restore-drill = pkgs.writeShellApplication {
        name = "etcd-restore-drill";
        runtimeInputs = with pkgs; [
          borgbackup
          coreutils
          findutils
          kubectl
          openssh
          self.inputs.clan-core.packages.${system}.clan-cli
          vm.config.system.build.vm
        ];
        text = ''
          set -euo pipefail

          machine=terra
          drill_dir="/dev/shm/etcd-drill"
          flake="."
          archive=""
          enc_sha=""

          usage() {
            echo "usage: $0 [--machine terra] [--dir /dev/shm/etcd-drill] [--flake .] [--archive NAME] [--encryption-sha256 HEX]" >&2
            exit 1
          }

          while [ "$#" -gt 0 ]; do
            case "$1" in
              --machine) machine="''${2:?}"; shift 2 ;;
              --dir) drill_dir="''${2:?}"; shift 2 ;;
              --flake) flake="''${2:?}"; shift 2 ;;
              --archive) archive="''${2:?}"; shift 2 ;;
              --encryption-sha256) enc_sha="''${2:?}"; shift 2 ;;
              *) usage ;;
            esac
          done

          # Everything the drill touches goes in here, mode 0700, removed on exit.
          umask 077
          rm -rf "''${drill_dir:?}"
          mkdir -p "$drill_dir"
          chmod 700 "$drill_dir"

          cleanup() {
            echo "etcd-restore-drill: cleaning up $drill_dir" >&2
            rm -rf "''${drill_dir:?}"
          }
          trap cleanup EXIT

          echo "== keys and token (never echoed) =="
          CLAN_DIR="$flake" clan vars get "$machine" borgbackup/borgbackup.ssh > "$drill_dir/key"
          CLAN_DIR="$flake" clan vars get "$machine" borgbackup/borgbackup.repokey > "$drill_dir/pass"
          CLAN_DIR="$flake" clan vars get "$machine" taghmata-node-token/node-token > "$drill_dir/token"
          chmod 600 "$drill_dir/key" "$drill_dir/pass" "$drill_dir/token"

          echo "== live counts (read-only kubectl, compare after the restore) =="
          kubectl --context default get ns >/dev/null 2>&1 \
            || { echo "cannot reach the live cluster via kubectl --context default" >&2; exit 1; }
          {
            printf 'namespaces=%s\n' "$(kubectl --context default get ns --no-headers | wc -l)"
            printf 'argocd_applications=%s\n' "$(kubectl --context default get applications.argoproj.io -A --no-headers | wc -l)"
            printf 'persistent_volumes=%s\n' "$(kubectl --context default get pv --no-headers | wc -l)"
            printf 'persistent_volume_claims=%s\n' "$(kubectl --context default get pvc -A --no-headers | wc -l)"
            printf 'cnpg_clusters=%s\n' "$(kubectl --context default get clusters.postgresql.cnpg.io -A --no-headers | wc -l)"
          } > "$drill_dir/live-counts"
          cat "$drill_dir/live-counts"

          if [ -n "$enc_sha" ]; then
            printf '%s\n' "$enc_sha" > "$drill_dir/encryption-sha256"
          else
            echo "no --encryption-sha256; get it on a live fabricator (hash only, never the file):" >&2
            echo "  ssh terra 'sha256sum /var/lib/rancher/rke2/server/cred/encryption-config.json' | awk '{print \$1}'" >&2
          fi

          echo "== fetching the newest $machine snapshot from borg =="
          printf '[%s]:%s %s\n' "${nas.host}" "${toString nas.port}" "${nas.hostKey}" > "$drill_dir/known_hosts"
          export BORG_RSH="ssh -i $drill_dir/key -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$drill_dir/known_hosts -p ${toString nas.port}"
          export BORG_PASSCOMMAND="cat $drill_dir/pass"
          export BORG_REPO="ssh://${nas.user}@${nas.host}:${toString nas.port}${nas.base}/$machine"

          if [ -z "$archive" ]; then
            archive=$(borg list --short | tail -1)
          fi
          echo "archive: $archive"
          (cd "$drill_dir" && borg extract "::$archive" var/lib/rancher/rke2/server/db/snapshots)

          snapdir_host="$drill_dir/var/lib/rancher/rke2/server/db/snapshots"
          snapshot=$(find "$snapdir_host" -maxdepth 1 -type f -name "etcd-snapshot-$machine-[0-9]*" -printf '%p\n' \
            | sort -V | tail -1)
          echo "snapshot: $snapshot"

          echo
          echo "== starting the drill VM (serial console) =="
          echo "inside the VM, run:"
          echo "  etcd-drill-restore ${drillDirInVM}''${snapshot#"$drill_dir"}"
          echo "then, when done, shut the VM down with:  poweroff"
          echo

          export ETCD_DRILL_DIR="$drill_dir"
          export NIX_DISK_IMAGE="$drill_dir/disk.qcow2"
          run-etcd-drill-vm
        '';
      };

      checks.etcd-restore-drill-vm-airgap =
        let
          cfg = vm.config;
          guard = cfg.systemd.services.etcd-drill-airgap-guard;
        in
        pkgs.writeText "etcd-restore-drill-vm-airgap.json" (
          builtins.unsafeDiscardStringContext (
            builtins.toJSON {
              noNic =
                assert lib.assertMsg (cfg.virtualisation.qemu.networkingOptions == [ "-nic none" ])
                  "etcd-restore-drill-vm: virtualisation.qemu.networkingOptions must be exactly [ \"-nic none\" ] so QEMU adds no default NIC";
                true;
              guardBeforeRke2 =
                assert lib.assertMsg (lib.elem "rke2-server.service" (
                  guard.before or [ ]
                )) "etcd-restore-drill-vm: etcd-drill-airgap-guard must be ordered Before=rke2-server";
                true;
              guardRequiredByRke2 =
                assert lib.assertMsg (lib.elem "rke2-server.service" (
                  guard.requiredBy or [ ]
                )) "etcd-restore-drill-vm: rke2-server must Require etcd-drill-airgap-guard";
                true;
            }
          )
        );
    };
}
