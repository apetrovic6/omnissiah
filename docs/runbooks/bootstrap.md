# Homelab Bootstrap and Disaster Recovery Runbook (HOM-162)

Recover the `omnissiah` estate from a total loss (cluster, both forges, and workstations gone at once) or from single-component failures. Keep a printed copy of this file outside the house with the offline kit (`docs/manual.md "Restore drill"`).

Rules during any recovery:

- Run `kubectl` only with `--context default`.
- Never print or commit secret values.
- Deploy Kubernetes nodes one at a time and wait for health between nodes.

---

## 1. What you need in hand

Keep an off-house copy of the items marked **Offline kit**. Every encrypted machine secret (`vars/`) and the rendered cluster manifests already live in the public GitHub mirror (`https://github.com/apetrovic6/omnissiah.git`) and need no login to clone.

| Item | What it unlocks | Where it lives |
|---|---|---|
| **Classic admin age key** (`AGE-SECRET-KEY-1…`) — **Offline kit** | Every `vars/` secret in `omnissiah`: `borgbackup` keys and passphrases, `taghmata-node-token`, root console passwords (`user-password-root`), and the cluster's SOPS age key (`sops-age-key`) | `~/.config/sops/age/keys.txt` on `phalanx` and `enginseer`, Vaultwarden on `cerberus`, and one off-house copy (`docs/manual.md "Restore drill"`) |
| **Post-quantum owner age key** (`AGE-SECRET-KEY-PQ-1…`) — **Offline kit** | OpenTofu credentials and both state keys (`tofunix-routeros-secret`, `tofunix-state-key`, `tofunix-network-state-key`, recipient `modules/cartographa/_owner-age-pq.nix`), Garage off-site `rclone crypt` key (`garage-offsite-crypt`), and off-site S3 RO key copies (`garage-{main,backup}-offsite-ro` `owner-creds`) | `~/.config/sops/age/keys.txt` beside the classic key on the owner's workstation; back up off-house (`docs/manual.md "MikroTik routers"`) |
| **YubiKey + PIN/PUK** | WebAuthn second factor where enrolled; **not** used for SOPS/age today (`UNKNOWN: YubiKey age identity, PIN/PUK storage, and backup hardware key setup`) | Physical key on person; backup key and PIN/PUK location: `UNKNOWN: YubiKey PIN/PUK and backup YubiKey off-house location` |
| **Admin SSH private key** (private half of `~/.ssh/apetrovic.pub`) — **Offline kit** | `root@<machine>` SSH on every NixOS host (`modules/stc/sshd.nix`) and `forge.ugalabugala.org:2222` (`modules/users/apetrovic/_ssh.nix`) | Vaultwarden (`https://vaultwarden.ugalabugala.org`), cached in `.config/Bitwarden` (served via `~/.bitwarden-ssh-agent.sock`) on `phalanx`, `enginseer`, and `genetor`; off-house export: `UNKNOWN: off-house Vaultwarden export / admin SSH key copy location` |
| **Vaultwarden emergency access or encrypted export** — **Offline kit** | All human passwords, passkeys, SSH private keys, and service recovery codes when `cerberus` and `manjaca` are both gone | Live in PostgreSQL `vaultwarden` on `cerberus`; nightly `pg_dump` on `manjaca` at `/mnt/nas/postgres_backup/manjo/vaultwarden-*.dump` (not synced to Koofr). Off-house export: `UNKNOWN: off-house Vaultwarden export or emergency access location` |
| **Off-site backup location and credentials (Koofr)** — **Offline kit** | Off-site Borg archives at `koofr:borg/<machine>` (`cerberus`, `ryza`, `stygies`, `titan`, `terra`, `mars`, `phobos`) and 30-day displaced segments at `koofr:borg-old/<date>/<machine>` | Account email, password, and 2FA recovery codes in Vaultwarden and off-house copy (`docs/manual.md "Restore drill"`). NAS app password in `/volume1/borg/rclone/rclone.conf` on `manjaca` |
| **Exported Borg repo keys** — **Offline kit** | Convenience copy of each machine's `borg key export` (also inside each repo's `config` on Koofr, unlocked by `borgbackup.repokey` in `vars/`) | Vaultwarden and off-house copy (`docs/manual.md "NAS setup (one time, on the NAS)"`, step 7) |
| **Garage off-site `rclone crypt` password & salt** (`garage-offsite-crypt`) — **Offline kit** | Decrypts off-site `garage-main` and `garage-backup` buckets on Koofr (`koofr:garage-main/{current,old}`, `koofr:garage-backup/{current,old}`) and `/volume1/borg/garage-main` on `manjaca` (`HOM-250`, `HOM-263`). **Irrecoverable if lost:** regenerating the var creates a new key and renders all existing ciphertext permanently unreadable. | Encrypted to `ownerAgePq` in `vars/shared/garage-offsite-crypt/garage-offsite-crypt/value` (unlocked by `AGE-SECRET-KEY-PQ-1…` in `~/.config/sops/age/keys.txt`); also obscured in `/volume1/borg/rclone/rclone.conf` on `manjaca`. Write down the decrypted `password` and `password2` in Vaultwarden and in the off-house offline kit (printed/paper or offline encrypted copy alongside `AGE-SECRET-KEY-PQ-1…`) immediately after generating the var. |
| **Pocket ID credentials & recovery** | OIDC SSO (`https://id.noosphere.uk`) for `kubectl`, Argo CD, Forges, Longhorn, Glance, and Incus UI | Passkeys in Bitwarden / platform authenticators; DB encryption key in shared clan var `pocket-id-encryption-key`; tofunix API key: the static key in shared clan var `pocket-id-static-api-key` (manual "Pocket ID API key"). Off-house passkey fallback: `UNKNOWN: Pocket ID recovery or passkey fallback outside Vaultwarden` |
| **VPN (Pangolin / Tailscale) & VPS access** | Public edge and site tunnel (`cypramundi` `152.53.34.16`, Pangolin `https://ugalabugala.org`, `newt` var on `cerberus`), `alfrost` (`172.245.55.111`), and workstation Tailscale (`modules/stc/_workstation.nix`) | `cerberus` tunnel secret in clan var `newt`; Pangolin org key in `glance-pangolin`. VPS provider and Tailscale logins/recovery codes: `UNKNOWN: VPS hosting provider and Tailscale recovery codes off-house location` |
| **Cloudflare, GitHub, Synology DSM, and domain registrars** — **Offline kit** | DNS zones and ACME (`noosphere.uk`, `ugalabugala.org`, `keksic.xyz`), `github.com/apetrovic6` mirrors, and `manjaca` (`192.168.1.61`) administration | API tokens in clan vars `caddy-env`, `cloudflare-keksic`, `cloudflare-dns`, `cloudflare-api-token`, `tofunix-github-secret`, `manjaca-nas-credentials`, and `tofunix-synology-secret` (includes `tofu` DSM user, password, and TOTP `otp_secret`). Master account logins and 2FA recovery codes: `UNKNOWN: Cloudflare, GitHub, primary DSM, and registrar recovery codes off-house location` |
| **ISP PPPoE and router credentials** — **Offline kit** | WAN internet link and LAN gateway (`192.168.1.1`) | MikroTik hAP ax3 REST login in `tofunix-routeros-secret` (factory admin password on device sticker; `docs/manual.md "MikroTik routers"`). ISP PPPoE login: `tofunix-pppoe-secret`, the real one since 2026-12-29, not tested before the cutover; also a copy on paper: `UNKNOWN: not confirmed`. The HT box has no login of the owner's; HT changes it on a call |
| **Installer media** | Bare-metal and VM NixOS installs | One ZFS-capable NixOS UEFI installer USB (`titan` requires ZFS in the live installer) and the NixOS minimal ISO (`docs/manual.md "Phase 4 — Install titan, then a fresh mars (45–75 min)"`) |

---

## 2. Bootstrap order (total loss)

Assume the cluster, both forges, and `phalanx` are gone. Bring systems back in strict dependency order. Total elapsed time: `5–9 h (est.)` plus bulk restore transfers.

### Step 0 — Operator environment and secret decryption

- **Expected time:** `15–30 min (est.)`
- **Source of truth:** `https://github.com/apetrovic6/omnissiah.git`, `flake.nix`, `modules/stc/_base.nix`, `docs/manual.md "Restore drill"`

1. Boot a surviving workstation (`enginseer` or `genetor`) or any Linux machine / NixOS live USB connected to `192.168.1.0/24` with Nix enabled (`--extra-experimental-features 'nix-command flakes pipe-operators'`).
2. Write the classic and post-quantum admin age keys into `~/.config/sops/age/keys.txt` (`chmod 600`) and export `SOPS_AGE_KEY_FILE="$HOME/.config/sops/age/keys.txt"`.
3. Load the admin SSH private key into `ssh-agent`, save its public half (`modules/stc/sshd.nix`) to `~/.ssh/apetrovic.pub`, and set `admin_pub="$HOME/.ssh/apetrovic.pub"`. If no SSH private key copy is available until Vaultwarden returns, generate a temporary keypair and authorize it temporarily in `modules/stc/sshd.nix` locally (do not push), or use console root passwords decrypted from `vars/per-machine/<machine>/user-password-root/user-password/secret`.
4. Clone the public GitHub mirror:
   ```sh
   git clone https://github.com/apetrovic6/omnissiah.git
   cd omnissiah
   ```
5. **Cold `/nix/store` caveat:** `flake.nix` references `sabnzbd-tui` on `forge.noosphere.uk` (mirrored at `github:apetrovic6/sabnzbd-tui`) and `synology-provider`, `cuda-packages`, and `pilot` on `forge.ugalabugala.org` (no GitHub mirrors: `UNKNOWN: GitHub mirror URLs for synology-provider, cuda-packages, and pilot`). Before `cerberus` is up, decrypt `vars/` directly with `sops` rather than `clan vars get` (`docs/manual.md "Restore drill"`):
   ```sh
   nix shell nixpkgs#sops -c sops decrypt --input-type json --extract '["data"]' \
     vars/per-machine/<machine>/<generator>/<file>/secret
   ```

### Step 1 — Network (router and Blocky DNS)

- **Expected time:** `20–45 min (est.)`
- **Source of truth:** `modules/cartographa/_chart.nix`, `modules/rites/blocky.nix`, `modules/taghmata/_tofunix/network/`, `machines/servitor/configuration.nix`, `docs/manual.md "MikroTik routers"`

1. Bring up the router on `192.168.1.1` (`192.168.1.0/24`) and connect WAN (PPPoE on the hAP once it is cut over, `UNKNOWN: login`; until then the HT box). `nix run .#tofunix.network` manages the hAP ax3's LAN address, DHCP, firewall, services, Wi-Fi and PPPoE, but keeps its state in `garage-main`: without the cluster, set the LAN address, DHCP and PPPoE on the router by hand, and do not block on tofu.
2. Keep the router's DHCP pool clear of:
   - Low static addresses `.10`–`.13` (`proxmox` `.10`, `titan` `.11`, `k8sApi` VIP `.12`, `servitor` `.13`).
   - CI SNAT and static block `.232`–`.253` (note `.250` is `vips.squatted` — never assign it).
   - Reserved VM MACs: `cerberus` `bc:24:11:b8:59:3a` (`.105`), `mars` `bc:24:11:0d:aa:bc` (`.44`), `ryza` `bc:24:11:5a:6e:01` (`.45`), `lucius` `bc:24:11:5a:6e:03` (`.234`), `phobos` `bc:24:11:5a:6e:04` (`.236`).
3. Check LAN DNS (`lan.resolvers`: `192.168.1.105`, `192.168.1.45`, `192.168.1.13`). Blocky uses Quad9 DoT by IP (`9.9.9.9:853`, `149.112.112.112:853`) and falls back to journal query logging while `cerberus` PostgreSQL is offline. If `servitor` (`192.168.1.13`) is alive, split-horizon DNS works immediately; otherwise `cerberus` brings up the first resolver in Step 3.

### Step 2 — NAS (`manjaca`) or Koofr off-site staging

- **Expected time:** `15–45 min (est.)` (plus download time if pulling from Koofr)
- **Source of truth:** `modules/cartographa/_chart.nix` (`backup`), `modules/taghmata/_tofunix/nas.nix`, `modules/rites/borg-nas.nix`, `docs/manual.md "Backups"`, `docs/manual.md "NAS setup (one time, on the NAS)"`, `docs/manual.md "Restore drill"`

1. **If `manjaca` (`192.168.1.61`) survived:** confirm DSM answers on `https://192.168.1.61:5001`, NFS exports (`/volume1/git`, `/volume1/postgres_backup`, `/volume1/photos`, `/volume1/selfhosted`, `/volume1/longhorn_backup`, `/volume1/iso`) are online, and `borg-nas` answers on `192.168.1.61:2223`.
2. **If `manjaca` was lost:**
   - Log in to Koofr, create an app password, configure `rclone`, and download the off-site Borg repositories (`docs/manual.md "Restore drill"`, drill B):
     ```sh
     for m in terra mars phobos titan cerberus ryza stygies; do
       rclone copy "koofr:borg/$m" "./$m-repo"
     done
     ```
     Read from these local copies with `BORG_RELOCATED_REPO_ACCESS_IS_OK=yes`; never push new backups into a relocated copy.
   - Provision the replacement Synology at `192.168.1.61` with the shares in `modules/taghmata/_tofunix/nas.nix` and `borg-nas` per `docs/manual.md "NAS setup (one time, on the NAS)"`. Hold off enabling the `06:00` `koofr-sync` task until restores are complete so empty repositories never overwrite Koofr.

### Step 3 — `cerberus` (DNS, `forge.ugalabugala.org`, Vaultwarden, secrets live)

- **Expected time:** `45–90 min (est.)`
- **Source of truth:** `machines/cerberus/`, `modules/noosphere/pharos/vaultwarden.nix`, `modules/rites/postgresql.nix`, `docs/manual.md "Restore drill"`

1. On Proxmox host `pve` (`192.168.1.10`), ensure the `cerberus` VM exists with NIC MAC `bc:24:11:b8:59:3a` (`machines/cerberus/network.nix`) and disk at `/dev/disk/by-path/pci-0000:06:0a.0` (`machines/cerberus/disko.nix`). Exact VM CPU, RAM, and disk sizes on `pve` are `UNKNOWN: cerberus Proxmox VM hardware spec on pve (192.168.1.10)`.
2. Boot the NixOS minimal ISO on `cerberus`, start `sshd`, find its installer IP, and install:
   ```sh
   clan machines install cerberus --target-host root@<installer-ip> \
     -i "$admin_pub" --update-hardware-config none --phases disko,install,reboot
   ```
3. Pause CI dispatchers immediately so jobs do not fire mid-bootstrap:
   ```sh
   ssh root@192.168.1.105 'install -d /run/forgejo-ephemeral && touch /run/forgejo-ephemeral/pause'
   ```
4. Verify NFS mounts on `cerberus`:
   ```sh
   ssh root@192.168.1.105 'findmnt /mnt/nas/git /mnt/nas/postgres_backup /mnt/nas/photos'
   ```
5. If `/mnt/nas/postgres_backup/manjo` survived on `manjaca`, stop writers and restore the local PostgreSQL 17 databases (`forgejo`, `vaultwarden`, `hass`, `immich`, `pilot`):
   ```sh
   ssh root@192.168.1.105 'systemctl stop forgejo vaultwarden home-assistant immich-server pilot-api'
   for db in forgejo vaultwarden hass immich pilot; do
     ssh root@192.168.1.105 "sudo -u postgres dropdb --if-exists $db && sudo -u postgres createdb -O $db $db"
     ssh root@192.168.1.105 "sudo -u postgres pg_restore -U postgres -d $db --role=$db --no-owner --no-acl --single-transaction --exit-on-error < \$(ls -t /mnt/nas/postgres_backup/manjo/${db}-*.dump | head -1)"
   done
   ssh root@192.168.1.105 'systemctl start postgresql-password-init forgejo vaultwarden immich-server pilot-api'
   ```
   If the NAS dumps were lost too, follow **Forge lost** and import the off-house Vaultwarden export into a fresh Vaultwarden account (`UNKNOWN: off-house Vaultwarden export restore procedure`).
6. Restore `/var/lib/hass` from `cerberus`'s Borg archive (`var/lib/hass-backup-staging/var/lib/hass/`) and upload the newest Audiobookshelf zip (`var/lib/audiobookshelf/metadata/backups/`) per `docs/manual.md "Restore drill"`.
7. Confirm `dig @192.168.1.105 forge.ugalabugala.org` returns `192.168.1.105`, `https://forge.ugalabugala.org/api/healthz` and `https://vaultwarden.ugalabugala.org/alive` answer `200`, and `newt.service` is active. Bitwarden SSH agent and `forge.ugalabugala.org` flake inputs are now available.

### Step 4 — Hypervisors and non-cluster VMs (`titan`, `ryza`, `stygies`, `pve` shell for `phobos`)

- **Expected time:** `60–120 min (est.)`
- **Source of truth:** `machines/titan/`, `modules/rites/incus.nix`, `machines/ryza/backup.nix`, `machines/stygies/backup.nix`, `docs/manual.md "Incus hypervisor (titan) & disk limits"`, `docs/manual.md "Phase 4 — Install titan, then a fresh mars (45–75 min)"`, `docs/manual.md "phobos"`

1. Boot `titan` (`192.168.1.11`) from the ZFS-capable NixOS UEFI USB, verify `modprobe zfs && zpool version` in the live environment, and install (`docs/manual.md "Phase 4 — Install titan, then a fresh mars (45–75 min)"`):
   ```sh
   clan machines install titan --target-host "root@<titan-installer-ip>" \
     -i "$admin_pub" --update-hardware-config none --phases disko,install,reboot
   ```
2. On `titan` (`192.168.1.11`), verify ZFS pool `tank` and declarative Incus shells (`mars`, `ryza`, `stygies`, `lucius`, plus custom volumes `lucius-vmdata` and `lucius-vldata`):
   ```sh
   ssh root@192.168.1.11 'zpool status tank && systemctl start incus-reconcile.service && incus list && incus storage volume list default'
   ssh root@192.168.1.11 'grep -E "incus_reconcile_(last_exit_status|instance_drifted)" /var/lib/node-exporter-textfile/incus-reconcile.prom'
   ```
3. Import a NixOS minimal ISO onto `titan` (`incus storage volume import default <iso-path> nixos-installer --type=iso`), attach it (`incus config device add <vm> installer disk pool=default source=nixos-installer boot.priority=20`), and install `ryza` (`192.168.1.45`) and `stygies` (`192.168.1.248`) one at a time with `clan machines install <vm> --target-host root@<installer-ip> -i "$admin_pub" --update-hardware-config none --phases disko,install`, then stop, remove `installer`, and `incus start <vm>`.
4. On `ryza`, stop `renovate.timer`, then restore `/var/lib/hermes` and staged SQLite databases from `ryza`'s Borg archive per `docs/manual.md "Restore drill"` (drill C). Verify second Blocky resolver (`dig @192.168.1.45 forge.ugalabugala.org`).
5. On `stygies`, extract `/home/hermes/personal`, `/home/hermes/.hermes`, and `/srv/obsidian` from `stygies`'s Borg archive (`machines/stygies/backup.nix`).
6. On `pve` (`192.168.1.10`), create the empty `phobos` VM shell per the settings table in `docs/manual.md "phobos"` (MAC `BC:24:11:5A:6E:04`, 60 GiB NVMe disk, `i6300esb` watchdog), **do not boot RKE2 on `mars` or `phobos` until `terra` finishes Step 5's etcd restore.**

### Step 5 — RKE2 control plane (etcd restore) and worker nodes

- **Expected time:** `60–120 min (est.)`
- **Source of truth:** `inventory/machines.nix`, `modules/stc/taghmata.nix`, `modules/stc/_taghmata.nix`, `docs/manual.md "The taghmata cluster roles"`, `docs/manual.md "Demoting a server to an agent (HOM-214)"`, `docs/manual.md "The Kubernetes API VIP (HOM-232)"`, `docs/manual.md "Etcd restore path and break-glass (HOM-162)"`, `docs/manual.md "Etcd restore drill (HOM-163)"`

1. Install the cluster founder `terra` (`192.168.1.138`) from a NixOS minimal ISO:
   ```sh
   clan machines install terra --target-host "root@<terra-installer-ip>" \
     -i "$admin_pub" --update-hardware-config none --phases disko,install,reboot
   ```
2. Stop `rke2-server` on `terra` and terminate its control-plane static pod containers (`KillMode=process` leaves them alive; `docs/manual.md "Demoting a server to an agent (HOM-214)"`):
   ```sh
   ssh root@192.168.1.138 'systemctl stop borgbackup-job-nas.timer rke2-server; pkill -TERM -x etcd; pkill -TERM -x kube-apiserver; pkill -TERM -x kube-scheduler; pkill -TERM -f "^kube-controller-manager "; pkill -TERM -f "^cloud-controller-manager"'
   ```
3. Extract the newest fabricator snapshot (`terra`, `mars`, or `phobos`) from `borg-nas` or Koofr, run `rke2 server --cluster-reset` with `taghmata-node-token`, and start `rke2-server` **following `docs/manual.md "Etcd restore path and break-glass (HOM-162)"`** (rehearsed via `docs/manual.md "Etcd restore drill (HOM-163)"`).
4. Verify `terra` is `Ready`, `sops/sops-age-key-file` exists (`publish-sops-age-key-file.service`), and keepalived holds the API VIP `192.168.1.12` (`k8s.omnissiah.internal`). While Pocket ID is down, run `kubectl` against `/etc/rancher/rke2/rke2.yaml` on `terra` (break-glass kubeconfig: see docs/manual.md (HOM-162 follow-up)):
   ```sh
   ssh root@192.168.1.138 'ip -br -4 addr | grep 192.168.1.12/32 && kubectl --kubeconfig /etc/rancher/rke2/rke2.yaml --context default get nodes'
   ```
5. Install and join the remaining two `fabricator` nodes **one at a time**, on empty disks (never restore old `/var/lib/rancher/rke2/server`):
   - `mars` (`192.168.1.44` on `titan`) per `docs/manual.md "Phase 4 — Install titan, then a fresh mars (45–75 min)"`. Wait for 2/2 healthy voting etcd members and `mars` `Ready`.
   - `phobos` (`192.168.1.236` on `pve`) per `docs/manual.md "phobos"`. Wait for 3/3 healthy voting etcd members (`terra`, `mars`, `phobos`) and `phobos` `Ready`.
6. Install and join the `skitarii` workers **one at a time**:
   - Bare-metal `luna` (`192.168.1.232`), then `sol` (`192.168.1.42`):
     ```sh
     clan machines install <node> --target-host "root@<installer-ip>" \
       -i "$admin_pub" --update-hardware-config none --phases disko,install,reboot
     ```
   - Incus VM `lucius` (`192.168.1.234` on `titan`): install via attached NixOS ISO (`machines/lucius/`), then verify `findmnt /mnt/victoria-metrics /mnt/victoria-logs` and `node/lucius` `Ready`.

### Step 6 — Argo CD and cluster foundation

- **Expected time:** `20–40 min (est.)`
- **Source of truth:** `modules/stc/_taghmata.nix` (`autoDeployCharts.argo-cd`), `modules/taghmata/nixidy/taghmata.nix`, `modules/noosphere/taghmata/nixidy/manifests/prod/bootstrap.yaml`, `docs/manual.md "Empty-cluster Argo CD bootstrap (HOM-255)"`, `docs/manual.md "CNPG on local-path (HOM-138)"`

1. RKE2's `autoDeployCharts.argo-cd` deploys Argo CD (`10.9.6`) into `argocd`. Because etcd came from a snapshot, all Argo CD `Application` resources are already present and pull rendered manifests directly from `https://github.com/apetrovic6/omnissiah.git` (`master`, `modules/noosphere/taghmata/nixidy/manifests/prod`).
   - *Empty-cluster fallback (no etcd snapshot, not rehearsed):* stage foundation `Application`s in dependency order, restore stateful storage, then apply the root app-of-apps (`kubectl --context default apply -f modules/noosphere/taghmata/nixidy/manifests/prod/bootstrap.yaml` or `nix run .#nixidy -- bootstrap .#prod | kubectl --context default apply -f -`) per `docs/manual.md "Empty-cluster Argo CD bootstrap (HOM-255)"`.
2. Wait for foundation applications to sync and become `Healthy`: `sops-secrets`, `metallb` (Traefik VIP `192.168.1.251`), `cert-manager`, `local-path-provisioner`, `csi-driver-nfs`, `longhorn`, `garage-operator`, `cloudnativepg`, `barman-cloud`, and `redis-operator`.
3. Verify `local-path-provisioner` loaded both `/mnt/storage/garage` and `/mnt/storage/cnpg` (`docs/manual.md "CNPG on local-path (HOM-138)"`):
   ```sh
   ssh root@192.168.1.138 'kubectl --kubeconfig /etc/rancher/rke2/rke2.yaml --context default -n local-path-storage logs deploy/local-path-provisioner --since=10m | grep -E "failed to load|Applied config"'
   ```

### Step 7 — Cluster storage (Longhorn and Garage restore)

- **Expected time:** `45–90 min (est.)`
- **Source of truth:** `modules/taghmata/nixidy/apps/datavault/longhorn/default.nix`, `modules/taghmata/nixidy/apps/datavault/garage-operator/`, `modules/taghmata/nixidy/apps/pharos/sso/README.md`, `rituals/longhorn-restore/main.go`, `docs/manual.md "Longhorn bulk volume restore (HOM-255)"`, `docs/manual.md "Garage keys"`

1. **Longhorn (`longhorn-system`):**
   - Port-forward the UI bypassing SSO (`modules/taghmata/nixidy/apps/pharos/sso/README.md`):
     ```sh
     ssh -L 8080:127.0.0.1:8080 root@192.168.1.138 \
       kubectl --kubeconfig /etc/rancher/rke2/rke2.yaml --context default -n longhorn-system port-forward svc/longhorn-frontend 8080:80
     ```
   - Confirm `BackupTarget` `default` (`nfs://192.168.1.61:/volume1/longhorn_backup`) lists the daily backups. Restore wiped application volumes (`forgejo` repository storage, `obsidian` CouchDB, `karakeep`, `searxng`, `bytestash`, `figcraft`, `memos`, `tautulli`, `kanidm`, and `*arr`) and statically rebind their PVCs with `nix shell nixpkgs#go -c go run ./rituals/longhorn-restore/main.go -context default` (dry-run by default; `-apply` to create; not rehearsed; see `docs/manual.md "Longhorn bulk volume restore (HOM-255)"`).
2. **Garage (`garage-operator`):**
   - **`garage-backup`:** data blocks live on Synology NFS (`synology-nfs`, `/volume1/selfhosted/garage-operator`), while SQLite metadata (`metadata-garage-backup-*`) lives on `local-path` (`/mnt/storage/garage` on `terra`, `luna`, `sol`). If at least two `/mnt/storage/garage` disks survived, `garage-backup` reaches quorum and preserves every CNPG backup. **If all three bare-metal `/mnt/storage` disks were wiped simultaneously, `garage-backup` SQLite metadata is gone** (no off-node backup exists; see **Gaps found**) and `garage-backup` initializes empty.
   - **`garage-main`:** both data and metadata live on `local-path` (`/mnt/storage/garage` on `terra`, `luna`, `sol`). If all three bare-metal disks were wiped, clear stale `Retain` PVs so `garage-operator` provisions fresh volumes.
   - When rebuilding either Garage cluster onto fresh metadata, re-import native `GarageKey` Secrets by removing the `garage.rajsingh.info/resolved-import-access-key-id: FENCED-<id>` fence until `status.accessKeyId` is populated, then restore the fence (`docs/manual.md "Garage keys"`).

### Step 8 — CNPG restores from Barman (`garage-backup`)

- **Expected time:** `45–90 min (est.)`
- **Source of truth:** `modules/taghmata/nixidy/_modules/templates/database-template.nix`, `modules/taghmata/nixidy/_modules/templates/garage-object-store.nix`, `docs/manual.md "CNPG on local-path (HOM-138)"`

1. Restore **`pg-pocket-id` (`pocket-id`) first** so OIDC login works across the estate, then **`pg-forgejo`**, **`pg-ncps-rev1`**, and the remaining app clusters (`pg-kaneo`, `pg-davical`, `pg-memos`, `pg-yarr`, `pg-pilot`, `pg-aurral`).
2. Barman refuses to archive a recovered cluster into a non-empty archive prefix (`"Expected empty archive"`). Recover **from** the old `serverName` **into** a new cluster revision (options in `modules/taghmata/nixidy/_modules/templates/database-template.nix`):
   ```nix
   cluster.spec = {
     bootstrap.recovery = {
       source = "origin";
       # Optional: backupID = "<id>"; or targetTime = "<ISO8601 with tz>";
     };
     externalClusters = [
       {
         plugin.parameters = {
           barmanObjectName = objectStoreName;
           serverName = "<previous-cluster-name>";
         };
       }
     ];
   };
   ```
3. Render, check, commit, and publish to the branch Argo CD tracks:
   ```sh
   nix run .#render-prod
   nix build --no-link .#nixidyChecks.x86_64-linux.prod
   ```
4. Verify each recovered cluster is healthy and archiving WALs (`--context` must come after `cnpg`):
   ```sh
   kubectl cnpg status <cluster> -n <namespace> --context default
   ```

### Step 9 — Applications, OpenTofu, workstations, and CI resume

- **Expected time:** `30–60 min (est.)`
- **Source of truth:** `modules/taghmata/tofunix.nix`, `rituals/vmrestore-job.yaml`, `docs/manual.md "VictoriaMetrics restore (vmrestore, HOM-255)"`, `docs/manual.md "kubectl login through Pocket ID (HOM-177)"`, `docs/manual.md "Phase 6 — Resume and hand off (30–45 min)"`

1. Verify Pocket ID (`https://id.noosphere.uk`) and workstation `kubectl --context default auth whoami` (`docs/manual.md "kubectl login through Pocket ID (HOM-177)"`).
2. Confirm all Argo CD applications are `Synced` and `Healthy`:
   ```sh
   kubectl --context default -n argocd get applications.argoproj.io
   ```
   If `lucius-vmdata` was lost, stop `VMSingle/victoria-metrics` and restore from `s3://victoria-metrics-backup/latest` on `garage-backup` with `rituals/vmrestore-job.yaml` (not rehearsed; see `docs/manual.md "VictoriaMetrics restore (vmrestore, HOM-255)"`).
3. Run a read-only OpenTofu check from the checkout root once `s3.main.garage.noosphere.uk` and `yarr` pods are `Ready`:
   ```sh
   nix run .#tofunix -- plan
   ```
4. Reinstall `phalanx` (`192.168.1.46`) if needed (see **Desktop lost** below) and `servitor` (`192.168.1.13`) if needed (`clan machines update servitor`).
5. Resume backup timers, Renovate, and CI dispatchers (`docs/manual.md "Phase 6 — Resume and hand off (30–45 min)"`):
   ```sh
   for h in 192.168.1.105 192.168.1.45 192.168.1.248 192.168.1.11 192.168.1.138 192.168.1.44 192.168.1.236; do
     ssh "root@$h" 'systemctl start borgbackup-job-nas.timer'
   done
   ssh root@192.168.1.45 'systemctl start renovate.timer'
   ssh root@192.168.1.105 'rm -f /run/forgejo-ephemeral/pause'
   ```

---

## 3. Single-failure runbooks

### One node dead

Check the node's tags in `inventory/machines.nix` (`docs/manual.md "The taghmata cluster roles"`).

- **Worker (`skitarii` only: `luna` `.232`, `sol` `.42`, `lucius` `.234`)** — `30–60 min (est.)`
  1. Etcd quorum (3/3) and API VIP (`.12`) are unaffected. For `luna` or `sol`, MetalLB moves `192.168.1.251`, Garage stays up on 2/3 nodes, multi-instance CNPG fails over, and Longhorn detaches/reattaches 2-replica volumes (`searxng` and single-instance `local-path-cnpg` DBs on that host wait). If `lucius` dies, VictoriaMetrics, VictoriaLogs, and Glance are down until `lucius` returns.
  2. Boot the replacement machine or Incus VM into the NixOS minimal ISO and install:
     ```sh
     clan machines install <node> --target-host "root@<installer-ip>" \
       -i "$admin_pub" --update-hardware-config nixos-facter --phases disko,install,reboot
     ```
     (On `lucius`, preserve `lucius-vmdata` and `lucius-vldata` on `titan` so historical metrics and logs mount without reformatting; `docs/manual.md "Phase 5 — Import five volumes and boot guests one at a time (45–75 min)"`.)
  3. Confirm `kubectl --context default get node <node>` is `Ready`, Garage resyncs 3/3 storage pods, and re-clone any missing `local-path-cnpg` replica with `kubectl cnpg destroy <cluster> <instance> -n <ns> --context default`.

- **Control-plane VM (`fabricator` only: `mars` `.44` on `titan`, `phobos` `.236` on `pve`)** — `30–60 min (est.)`
  1. Etcd holds 2/3 quorum on the two survivors; keepalived moves `192.168.1.12` (`docs/manual.md "The Kubernetes API VIP (HOM-232)"`).
  2. Remove the dead etcd member from `terra` **before** booting a replacement (`docs/manual.md "Demoting a server to an agent (HOM-214)"`):
     ```sh
     kubectl --context default -n kube-system exec etcd-terra -- \
       etcdctl --endpoints=https://127.0.0.1:2379 \
       --cacert=/var/lib/rancher/rke2/server/tls/etcd/server-ca.crt \
       --cert=/var/lib/rancher/rke2/server/tls/etcd/server-client.crt \
       --key=/var/lib/rancher/rke2/server/tls/etcd/server-client.key \
       member list -w table
     # Then: ... member remove <dead-member-id>
     ```
  3. Reinstall on an **empty** disk (`mars` per `docs/manual.md "Phase 4 — Install titan, then a fresh mars (45–75 min)"`; `phobos` per `docs/manual.md "phobos"`). Never restore old `/var/lib/rancher/rke2/server`. Confirm etcd returns to 3/3 voting members.

- **Cluster founder (`terra` `.138`: `fabricator` + `skitarii`)** — `60–90 min (est.)`
  1. `mars` and `phobos` keep 2/3 quorum and the API VIP `.12`, **but `terra` has `founder = true` and no `serverAddr` (`modules/stc/taghmata.nix`, `modules/stc/_taghmata.nix`)**: installing a wiped `terra` as-is will initialize a separate 1-node etcd cluster instead of joining `mars` and `phobos`.
  2. Remove dead `terra` from etcd via `etcd-mars` (`etcdctl member remove <id>`).
  3. In `modules/stc/taghmata.nix`, temporarily set `roles.fabricator.settings.joinAddress = "https://192.168.1.44:9345"` and `roles.fabricator.machines.terra.settings.founder = false` (setting `founder = true` on `mars`), then install `terra` on empty disks.
  4. Once `terra` is `Ready` and etcd shows 3/3 healthy voting members, restore `founder = true` on `terra` and deploy `mars`, `phobos`, and `terra` one at a time.

### Etcd quorum lost (restore from snapshot)

- **Expected time:** `45–90 min (est.)`
- **Source of truth:** `docs/manual.md "Etcd restore path and break-glass (HOM-162)"`, `docs/manual.md "Etcd restore drill (HOM-163)"`

1. Stop `rke2-server` and kill all static control-plane pod processes (`etcd`, `kube-apiserver`, `kube-scheduler`, `kube-controller-manager`, `cloud-controller-manager`) on **every** reachable fabricator (`terra`, `mars`, `phobos`), and stop `rke2-agent` on `luna`, `sol`, and `lucius`.
2. On `terra` (`192.168.1.138`), extract the newest fabricator snapshot from `borg-nas` (`borg-job-nas`) or `koofr:borg/<fabricator>` and run `rke2 server --cluster-reset` **as specified in `docs/manual.md "Etcd restore path and break-glass (HOM-162)"`** (drill details in `docs/manual.md "Etcd restore drill (HOM-163)"`). Start `rke2-server` on `terra` (break-glass kubeconfig: see docs/manual.md (HOM-162 follow-up)).
3. Reinstall or wipe `/var/lib/rancher/rke2/server/db` on `mars` and `phobos`, then start `rke2-server` on `mars` (wait for 2/2 etcd health) and `phobos` (wait for 3/3 etcd health).
4. Start `rke2-agent` on `luna`, `sol`, and `lucius` one at a time, then verify Longhorn volume attachments and CNPG cluster health (`kubectl cnpg status <cluster> -n <ns> --context default`).

### Garage lost

- **Expected time:** `30–90 min (est.)`
- **Source of truth:** `modules/taghmata/nixidy/apps/datavault/garage-operator/`, `docs/manual.md "Garage keys"`

- **One Garage node corrupted or wiped (2/3 healthy):** both `garage-main` and `garage-backup` stay available (`replication.factor = 3`, `minNodesHealthy = 2`). If one node's SQLite DB panicked after a power cut, copy the newest 6-hourly snapshot from `metadata_dir/snapshots` over `db.sqlite` (`_cluster-main/default.nix`); otherwise wipe that node's PVC directories and let Garage resync from peers. Verify `garage-main-block-census` / `garage-backup-block-census`.
- **`garage-backup` lost (all 3 metadata DBs or NFS blocks lost):**
  1. Live CNPG clusters keep serving traffic, **but WAL archiving stops** and WAL PVCs will fill until `garage-backup` accepts writes again.
  2. Recreate `garage-backup` storage volumes, re-import `cluster = "backup"` `GarageKey` Secrets by temporarily removing each `FENCED-<id>` annotation until `status.accessKeyId` is set (`docs/manual.md "Garage keys"`), and restore the fences.
  3. Trigger an immediate base backup on every CNPG cluster:
     ```sh
     kubectl cnpg backup <cluster> -n <ns> --method plugin \
       --plugin-name barman-cloud.cloudnative-pg.io --context default
     ```
     Trigger a manual Job from CronJob `observability/victoria-metrics-backup`.
- **`garage-main` lost (all 3 `/mnt/storage/garage` disks lost):**
  1. Recreate `garage-main` volumes and re-import `cluster = "main"` `GarageKey` Secrets (`docs/manual.md "Garage keys"`).
  2. `ncps`, `zot`, `sccache`, and `sccache-ci` repopulate on demand; rebuild product images into `zot` via CI.
  3. `s3://opentofu` (`terraform.tfstate` and `network.tfstate`) has no backup outside `garage-main`: before the HOM-248/HOM-254 cut-over, a rebuilt `garage-main` mints a deterministic key that differs from `tofunix-s3-secrets` — either cut `garage.keys.opentofu` over to `importSecret = "opentofu-s3-import"` during recovery (seeding ephemeral `Secret/opentofu-s3-import` from `vars/shared/tofunix-s3-secrets`, untested; no tombstone exists on a fresh `garage-main`) or update `tofunix-s3-secrets` (`docs/manual.md "Generated secrets (HOM-218)"`). After the cut-over, a `garage-main`-only rebuild re-imports automatically from etcd `opentofu-import-snapshot` (untested), while a full cluster rebuild seeds ephemeral `Secret/opentofu-s3-import` before syncing `garage-operator` and deletes it once Ready. Then re-import live resources (`nix run .#tofunix -- import ...`, `docs/manual.md "Pocket ID users"`, `docs/manual.md "MikroTik routers"`). `kaneo`, `memos`, and `forgejo` / `forgejo-lfs` attachments on `garage-main` have no external backup (see **Gaps found**).

### NAS lost (`manjaca`, `192.168.1.61`)

- **Expected time:** `2–4 h (est.)`
- **Source of truth:** `modules/cartographa/_chart.nix` (`backup`), `modules/taghmata/_tofunix/nas.nix`, `modules/rites/borg-nas.nix`, `docs/manual.md "NAS setup (one time, on the NAS)"`, `docs/manual.md "Adopting existing Synology NFS exports"`, `docs/manual.md "Restore drill"`

1. **Impact:** `cerberus` loses `/mnt/nas/git` (`forge.ugalabugala.org` offline), `/mnt/nas/postgres_backup`, `/mnt/nas/photos` (Immich), and SMB mounts. Cluster loses `synology-nfs` (including `garage-backup` data blocks — monitor CNPG WAL disk space!), Longhorn NFS `BackupTarget`, media mounts, and `borg-nas`. Argo CD, Pocket ID, `local-path-cnpg` DBs, and `garage-main` stay up.
2. Before configuring sync on a replacement NAS, copy any needed Borg archives down from `koofr:borg/<machine>` (`docs/manual.md "Restore drill"`, drill B) so an empty NAS never overwrites Koofr.
3. Bring up the replacement Synology at `192.168.1.61`. Provision the `tofu` DSM admin (`tofunix-synology-secret`, `docs/manual.md "Adopting existing Synology NFS exports"`) and apply `modules/taghmata/_tofunix/nas.nix` (`nix run .#tofunix -- apply`) to recreate shared folders and NFS rules.
4. Set up `borg-nas` (`nix build .#borg-nas-image`, `nix run .#borg-nas-authorized-keys`, `/volume1/borg/{repos,ssh,rclone,logs}`, `/volume1/postgres_backup/backup-status`) per `docs/manual.md "NAS setup (one time, on the NAS)"`. If `borg-nas` generated a new SSH host key, update `backup.nas.hostKey` in `modules/cartographa/_chart.nix` and deploy `backup.clients`.
5. Remount NFS/SMB on `cerberus`, run `postgresqlBackup-*` services on `cerberus` to write fresh Postgres dumps, re-seed `/mnt/nas/git` if disks were lost (see **Forge lost**), recover `garage-backup` (see **Garage lost**), and verify `borgbackup-job-nas` succeeds on every client before re-enabling the `06:00` `koofr-sync` task.

### `cerberus` lost (`192.168.1.105`)

- **Expected time:** `45–75 min (est.)`
- **Source of truth:** `machines/cerberus/`, `docs/manual.md "Backups"`, `docs/manual.md "Restore drill"`

1. **Impact:** `forge.ugalabugala.org`, CI dispatchers, Vaultwarden, Home Assistant, Immich, Plex, Audiobookshelf, Cerberus ntfy/pilot/Caddy, and the `newt` Pangolin tunnel go offline. LAN DNS stays up via `ryza` (`.45`) and `servitor` (`.13`) (note: on `enginseer`, `dnsmasq` forwards internal zones only to `.105`; temporarily query `192.168.1.45` if working from `enginseer`). The RKE2 cluster and NAS data (`/volume1/git`, `/volume1/postgres_backup/manjo`, `/volume1/photos`, `/volume1/borg/repos/cerberus`) remain intact.
2. Recreate the `cerberus` VM on `pve` (`192.168.1.10`) with MAC `bc:24:11:b8:59:3a`, install via `clan machines install cerberus` from a workstation with warm flake inputs, restore the five PostgreSQL dumps from `/mnt/nas/postgres_backup/manjo`, and restore `hass` and `audiobookshelf` from `borg-nas` by following **Step 3** of the bootstrap order above.

### Forge lost (GitHub mirror as source)

- **Expected time:** `45–90 min (est.)`
- **Source of truth:** `modules/taghmata/_tofunix/scriptorium/forge-cerberus.nix`, `modules/taghmata/_tofunix/scriptorium/forge-noosphere.nix`, `modules/taghmata/_tofunix/fabricata.nix`, `modules/taghmata/nixidy/apps/scriptorium/forgejo/default.nix`

- **`forge.ugalabugala.org` (on `cerberus`):**
  - *NAS `/volume1/git` and `/volume1/postgres_backup/manjo/forgejo-*.dump` intact:* restore `forgejo-*.dump` into `cerberus` PostgreSQL and start `forgejo.service` (Step 3).
  - *Both database and `/volume1/git` lost:*
    1. Start `forgejo.service` on `cerberus` with an empty `forgejo` database and sign in via Pocket ID (or `ssh root@192.168.1.105 forgejo-admin admin user create ...`).
    2. Create `manjo/omnissiah`, clone `https://github.com/apetrovic6/omnissiah.git`, and push `master` to `ssh://git@forge.ugalabugala.org:2222/manjo/omnissiah.git`.
    3. Re-add the push mirror from `manjo/omnissiah` to `https://github.com/apetrovic6/omnissiah.git` in Forgejo settings (hand-configured; not in OpenTofu).
    4. Mint a fresh admin token for `tofunix-forgejo-nix-secret` (`clan vars generate terra --generator tofunix-forgejo-nix-secret --regenerate`), run `nix run .#tofunix -- apply` (`forge-cerberus.nix`, `fabricata.nix`) to recreate bot users, branch protections, Actions secrets, and product repositories, and push unmirrored repos (`rust-app-template`, `pilot`, `cuda-packages`, `terraform-provider-synology`, products) from surviving checkouts on `phalanx`, `enginseer`, or `stygies`.

- **`forge.noosphere.uk` (in-cluster):**
  - Restore the `forgejo` Longhorn PVC from `nfs://192.168.1.61:/volume1/longhorn_backup` and recover `pg-forgejo` from `s3://forgejo-backup/backups` on `garage-backup` (Step 8).
  - If rebuilding without backups, let Argo CD deploy a fresh `forgejo`, regenerate `tofunix-forgejo-secret`, run `nix run .#tofunix -- apply` (`forge-noosphere.nix`), and push `sabnzbd-tui` and `auspex` back from `https://github.com/apetrovic6/sabnzbd-tui` and `https://github.com/apetrovic6/auspex` (plus remaining repos from workstation checkouts).

### Desktop lost (`phalanx`, `192.168.1.46`)

- **Expected time:** `45–75 min (est.)`
- **Source of truth:** `machines/phalanx/`, `modules/rites/workstation-host.nix`, `modules/stc/_workstation.nix`, `modules/users/apetrovic/_persistence.nix`

1. **Impact:** Local Strata/LLM inference disappears; cluster, DNS, backups, and `cerberus` are unaffected. Drive recovery from `enginseer`, `genetor`, or `stygies`.
2. If the NVMe drive was replaced, update `diskId` in `machines/phalanx/disko.nix` and `machines/phalanx/configuration.nix` to the new `/dev/disk/by-id/...` path.
3. Put UEFI into Secure Boot Setup Mode, boot a NixOS minimal ISO on `phalanx`, start `sshd`, and install:
   ```sh
   clan machines install phalanx --target-host root@<installer-ip> \
     -i "$admin_pub" --update-hardware-config nixos-facter --phases disko,install,reboot
   ```
   Enroll Lanzaboote Secure Boot keys on `phalanx` (`/var/lib/sbctl`; `UNKNOWN: Lanzaboote sbctl key creation and UEFI enrollment steps`).
4. Copy `~/.config/sops/age/keys.txt` (classic + post-quantum keys) from `enginseer` or the offline kit, sign into `bitwarden-desktop` (`https://vaultwarden.ugalabugala.org`) to restore `~/.bitwarden-ssh-agent.sock`, run `kubectl --context default get nodes` (Pocket ID login), re-pair Obsidian LiveSync (`docs/manual.md "Obsidian sync (HOM-53)"`), and clone `ssh://git@forge.ugalabugala.org:2222/manjo/omnissiah.git`. (`phalanx` is not in `backup.clients`, so unpushed local files on `phalanx` are not in Borg.)

### YubiKey or admin age key lost

- **Expected time:** `30 min (est.)` for device loss without compromise; `3–5 h (est.)` for full key compromise rotation
- **Source of truth:** `modules/cartographa/_noosphere-values.nix`, `modules/cartographa/_owner-age-pq.nix`, `modules/taghmata/rke2/sops-age-key.nix`, `docs/manual.md "Restore drill"`

- **YubiKey lost:** no SOPS/age or NixOS SSH key uses a YubiKey today (`UNKNOWN: YubiKey configuration in omnissiah`). Log in to Pocket ID, Vaultwarden, GitHub, Cloudflare, Koofr, and registrars using a backup passkey or offline recovery codes, revoke the lost YubiKey WebAuthn credential on each service, and register a replacement key.
- **Workstation holding `~/.config/sops/age/keys.txt` lost (disk LUKS-encrypted, key not exposed):** restore `~/.config/sops/age/keys.txt` (classic + post-quantum identities) from the surviving workstation, Vaultwarden, or the off-house copy (`docs/manual.md "Restore drill"`).
- **Admin age key or cluster age key compromised (exposed in plaintext):**
  1. Because `https://github.com/apetrovic6/omnissiah.git` is public, **every ciphertext ever committed in `vars/` and rendered `SopsSecret` manifests must be treated as exposed.** Re-encrypting to a new recipient is not enough; rotate the underlying secrets too.
  2. Replace the admin age recipient in `sops/` (`UNKNOWN: clan CLI command to rotate the admin age recipient across vars/`), replace the post-quantum recipient in `modules/cartographa/_owner-age-pq.nix`, and mint a new cluster age keypair (`noosphere.agePublicKey` in `modules/cartographa/_noosphere-values.nix` + `clan vars set terra sops-age-key/key`).
  3. Rotate external tokens and internal secrets (`clan vars generate --regenerate ...` for service secrets, Cloudflare, GitHub, Synology, RouterOS, Borg keys/passphrases, `garage-{main,backup}-offsite-ro` — delete and recreate the `GarageKey` CRs plus update `manjaca`'s `rclone.conf`, `kube-agent-token`, `taghmata-node-token`), run `nix run .#render-prod`, deploy every machine with `clan machines update <machine>`, and update the off-house offline kit. **Never `--regenerate` the OpenTofu state keys** (`tofunix-state-key`, `tofunix-network-state-key`): that makes the state unreadable. Rotate them with the fallback rollover (`docs/manual.md "OpenTofu"`), keeping the old PQ identity until it is finished — do not replace the recipient first. Only regenerate `garage-offsite-crypt` when re-seeding Koofr ciphertext from live Garage clusters (regenerating it makes existing Koofr Garage backups unreadable).

---

## 4. Gaps found

- **Provision an offline break-glass kubeconfig (HOM-162 follow-up)** — The old RKE2 admin client certificate fallback in `~/.kube/config` expired on 2026-12-22, leaving SSH to a live fabricator (`/etc/rancher/rke2/rke2.yaml`) as the only cluster-admin path when Pocket ID is down.
- **Back up Vaultwarden and Cerberus PostgreSQL dumps off-site to Koofr** — `cerberus`'s Borg job backs up only `hass` and `audiobookshelf`, so `vaultwarden`, `forgejo`, `immich`, and `pilot` dumps live only on `manjaca` (`/mnt/nas/postgres_backup/manjo`) and are lost if the house is lost.
- **Mirror `cuda-packages`, `pilot`, and `terraform-provider-synology` to GitHub** — `flake.nix` pulls these three inputs from `forge.ugalabugala.org`, preventing a cold workstation with an empty `/nix/store` from evaluating `omnissiah` or installing `cerberus` while `cerberus` is dead.
- **Manage `omnissiah` and its GitHub push mirror in OpenTofu** — `forge.ugalabugala.org/manjo/omnissiah` and its push mirror to `github.com/apetrovic6/omnissiah` (which Argo CD syncs from) are configured by hand outside `modules/taghmata/_tofunix/scriptorium/forge-cerberus.nix` and will not be recreated on a forge rebuild.
- **Back up `garage-backup` SQLite metadata off the bare-metal nodes** — `garage-backup` stores data blocks on Synology NFS (`synology-nfs`) but keeps all three SQLite metadata volumes on `local-path` (`/mnt/storage/garage`), making every CNPG Barman backup unreadable if `terra`, `luna`, and `sol` lose `/mnt/storage` together.
- **Back up `garage-main` stateful buckets (`opentofu`, `kaneo`, `memos`, `forgejo`, `forgejo-lfs`)** — `garage-main` lives solely on the three bare-metal `/mnt/storage/garage` disks with no NAS or Koofr backup, so losing all three disks wipes both OpenTofu states and app attachments/LFS objects.
- **Unify `opentofu` GarageKey with `tofunix-s3-secrets` via `importSecret` (HOM-218 / HOM-254)** — `garage.keys.opentofu` still uses its original operator-minted key instead of importing `tofunix-s3-secrets`; live cut-over is deferred to the HOM-248 rotation (`spec.importKey` is immutable on the live CR and a committed cluster `SopsSecret` would add X25519 ciphertext), documented in `docs/manual.md "Generated secrets (HOM-218)"`.
- **Rehearse empty-cluster Argo CD bootstrap, Longhorn bulk restore, and `vmrestore` (HOM-255 / HOM-3)** — The committed root manifest (`modules/noosphere/taghmata/nixidy/manifests/prod/bootstrap.yaml`), Go restore tool (`rituals/longhorn-restore/main.go`), `vmrestore` Job (`rituals/vmrestore-job.yaml`), and `docs/manual.md` sections are in place, but end-to-end rehearsal awaits the HOM-3 microVM cluster.
- **Rehearse multi-node etcd quorum recovery and `terra` founder rejoin** — `nix run .#etcd-restore-drill` tests only one airgapped VM, while reinstalling a wiped `terra` (`founder = true`, no `serverAddr`) initializes a split 1-node etcd cluster unless `joinAddress` and `founder` are temporarily flipped.
- **Record `cerberus` Proxmox VM hardware spec on `pve` (`192.168.1.10`)** — Unlike `phobos` (`docs/manual.md "phobos"`) and `titan`'s `machines/titan/instances.nix`, `cerberus`'s CPU, memory, BIOS, and disk settings on `pve` are undocumented in the repository.
- **Finish MikroTik hAP ax3 migration and record ISP PPPoE credentials** — the hAP's configuration is in `modules/taghmata/_tofunix/network/`, with LAN, DHCP, Wi-Fi and WAN staged off while the HT box remains the router (`docs/manual.md "Cutover plan (HOM-95)"`). The var holds the real PPPoE login since 2026-12-29; put a copy on paper into the offline kit.
- **Complete offline-kit inventory, YubiKey decision, Lanzaboote runbook, and age key rotation procedure** — No YubiKey age setup exists in the repo despite HOM-162 assuming one, and the off-house storage locations for third-party recovery codes (Cloudflare, GitHub, Pocket ID, Pangolin/VPS, Tailscale, DSM, registrars), `sbctl` enrollment steps, and `clan` admin age key rotation commands are undocumented.
- **Point `enginseer` `dnsmasq` at all three Blocky resolvers and decide workstation Borg enrolment** — `machines/enginseer/configuration.nix` forwards internal zones only to `192.168.1.105` (`cerberus`) instead of falling back to `ryza` (`.45`) and `servitor` (`.13`), and neither `phalanx` nor `enginseer` is in `backup.clients`.
