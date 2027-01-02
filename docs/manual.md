# Omnissiah: operator and agent manual

The operator's and agents' manual for this
[clan](https://clan.lol) NixOS flake (workstations, the home server, two VPSes
and the `taghmata` RKE2 cluster): runbooks, procedures, per-host notes and the
gotchas behind them. Code comments cite its sections as
`docs/manual.md "<section>"`. For an overview of the repository, start with
[README.md](../README.md); agents start with [AGENTS.md](../AGENTS.md).

Everything is named after Warhammer 40,000's Adeptus Mechanicus; the lexicon
below maps the names to what they do.

## Lexicon

### Directories

| Name | Meaning here |
|---|---|
| `machines/` | One directory per host: its own configuration, disk layout and hardware report |
| `modules/stc/` | Standard Template Constructs: clan services used as roles. Each role's `<role>.nix` registers it as `@imperium/<role>` and attaches it to machines by tag in `inventory/machines.nix`; the service itself is in `_<role>.nix`. Also the instances of clan-core's services (`sshd`, `root-user`, `borgbackup`, `tor`) |
| `modules/rites/` | Reusable NixOS modules, each exported as `nixosModules.<name>` |
| `modules/users/` | One directory per user: the clan user instances and their Home Manager features, exported as `homeModules.<name>` |
| `modules/litanies/` | `flake.lib` helper functions |
| `modules/noosphere/` | Self-hosted services, grouped by domain (below) |
| `modules/taghmata/` | The Kubernetes cluster: RKE2 node modules (`rke2/`), secret generators (`reliquary/`), nixidy apps (`nixidy/`), OpenTofu config (`_tofunix/`). Its rendered manifests are the one thing left under `modules/noosphere/taghmata/`, where ArgoCD reads them |
| `modules/manufactorum/` | What the flake builds for itself: checks, packages, the dev shell and formatter |
| `modules/cartographa/` | The chart of the estate: host and network addresses (`_chart.nix`), flake-wide values such as the domain and SSO provider, paths into the vars store, and shared clan vars |
| `overlays/` | Nixpkgs overlays, exported as `overlays.<name>` |
| `services/` | Packages built from source in this repo |
| `relics/` | Vendored binary assets: wallpapers, the Rocksmith DLL |
| `rituals/` | Operational scripts run by hand |
| `vars/`, `sops/` | Clan-managed secrets and generated values; do not edit by hand |

Everything under `modules/` and `overlays/` is loaded automatically by
`import-tree` as a flake-parts module. Files and directories whose name starts
with `_` are skipped and must be imported explicitly.

### Noosphere domains

| Name | Holds |
|---|---|
| `pharos` | Edge and access: Caddy, Pangolin, CrowdSec, Vaultwarden |
| `librarium` | Media libraries: Plex, Tautulli, Immich, Navidrome, Audiobookshelf |
| `munitorum` | Acquisition: SABnzbd, NZBHydra |
| `lexicanum` | Search: SearXNG |
| `scriptorium` | Code hosting: Forgejo |
| `vox` | Messaging: Matrix, ntfy |

### Machines

| Name | What it is |
|---|---|
| `phalanx` | Desktop workstation, also runs local LLM inference |
| `enginseer` | Laptop workstation |
| `genetor` | macOS machine (nix-darwin) |
| `cerberus` | Home server: DNS, reverse proxy, Forgejo, PostgreSQL, media, Home Assistant |
| `cypramundi` | VPS running the Pangolin reverse proxy and Matrix |
| `alfrost` | VPS |
| `terra`, `luna`, `sol` | Bare-metal `taghmata` nodes: control plane and workloads. terra founded the cluster |
| `titan` | NixOS Incus hypervisor with ZFS pool `tank`; replaced pve2 (HOM-209) |
| `mars` | `taghmata` control-plane node on titan that takes no workloads |
| `phobos` | `taghmata` control-plane node (VM on pve, cerberus's Proxmox host) that takes no workloads (HOM-214) |
| `lucius` | Opt-in `taghmata` worker on titan; no CI slot, Longhorn storage or VIP announcements |
| `servitor` | Banana Pi BPI-M5 single-board computer; not part of the cluster |
| `ryza` | General-purpose Incus VM next to `mars`: the CI runners for both forges and the always-on Hermes agent; strict ephemeral root |
| `stygies` | Persistent Incus dev VM on titan for the operator and the unprivileged Hermes SSH user |

### Home Assistant recorder retention

Cerberus keeps seven days of raw recorder history; long-term statistics
are not affected. Wait for HA's automatic purge, then compare `hass` size
before and after ordinary `VACUUM (ANALYZE)`. Ordinary vacuum makes space
reusable and may not return it to the filesystem. At 967 MB a manual
`VACUUM FULL` is not part of the rollout. Consider one only if measured
reclaim and filesystem pressure justify an exclusive-lock maintenance
window and space for a table rewrite.

### Sandboxing a local systemd service

Import `modules/rites/_systemd-hardening.nix` and use
`serviceConfig = hardening.default // { ... };` on the unit. Above the helper's
baseline, choose the service user, writable directories, socket families and
device access for that command. Keep the existing identity if the command
needs it; do not restore capabilities just to make a score check pass.

With `ProtectSystem=strict`, name only the existing output directory in
`ReadWritePaths`, not a file the service will create. Use `RuntimeDirectory`
or `StateDirectory` for new service-owned storage, or order the unit after
the mount or directory setup. Check from a cold boot: a missing writable
path stops setup with `226/NAMESPACE` before the command runs. Prefixing an
`ExecStart` or `ExecStartPre` command with `+` is not a fix. `PrivateDevices`
hides real devices; a reader that needs one should use `DevicePolicy=closed`
with a specific `DeviceAllow` instead. An allow on the device node does not
filter its ioctl operations.

Run the `systemd-hardening` check locally or enter that name in the manual
Machines run. Use `systemd-analyze security <unit>.service` to compare
exposure and the unit's journal and output to check actual behavior.

### The taghmata cluster roles

`modules/stc/_taghmata.nix` is one clan service with two roles, assigned by the machine
tags of the same name in `inventory/machines.nix`. The `taghmata` tag
selects every node; `fabricator` selects the control plane. Neither is a
safe deployment batch: deploy Kubernetes nodes one at a time and wait for
recovery before the next. A machine may hold either role or both:

| Roles held | What the machine runs |
|---|---|
| `fabricator` + `skitarii` | RKE2 server that also takes workloads (terra) |
| `fabricator` | RKE2 server, tainted so only the control plane runs there (mars, phobos) |
| `skitarii` | RKE2 agent (lucius, sol, luna) |

`fabricator` is the control plane: etcd, the ArgoCD chart, the cluster's secret
generators. `skitarii` brings iSCSI and NFS helpers for workloads. The
bare-metal workers also use a swap file on their storage drive. Nodes
register with the founder (terra) unless `roles.fabricator.settings.joinAddress`
is set.

#### Demoting a server to an agent (HOM-214)

Removing a machine's `fabricator` tag is only the target state. RKE2 can't
turn a server into an agent in place, and etcd must lose the member
deliberately. One node at a time, and only while every other etcd member is
healthy:

1. **Before:** the `endpoint health --cluster` of every member is healthy;
   no CNPG primary sits on the node (`kubectl cnpg promote` another instance
   first; a single-instance cluster just restarts); **pause the node's CI slot
   and wait until it is idle**, so step 5 never waits on a job;
   `kubectl cordon <node>`. A full drain isn't needed: the pods keep running
   across the RKE2 switch, and the node's local-path and strict-local PVs
   can't move anyway.

   **Steps 2 to 5 are one block, done quickly:** from step 2 the node is
   NotReady, and after 5 minutes the `unreachable` taint evicts its pods. They
   come back (to the same node, local PVs) only once it is uncordoned.
   sol's demotion (2026-12-13) sat NotReady for ~20 minutes behind a CI job,
   and every pod on it restarted.
2. **On the node:** `systemctl stop rke2-server`, then stop the control-plane
   containers. The unit has `KillMode=process`: stopping it ends rke2,
   kubelet and containerd but leaves every container running under its shim,
   which keeps the workloads alive and also keeps **etcd and the apiserver
   running**:
   `pkill -TERM -x etcd; pkill -TERM -x kube-apiserver; pkill -TERM -x kube-scheduler; pkill -TERM -f '^kube-controller-manager '; pkill -TERM -f '^cloud-controller-manager'`.
   The apiserver can ignore TERM for its shutdown delay; `kill -KILL` it after
   ~30 s. Then `endpoint health --cluster` shows this member unhealthy and
   the rest healthy (quorum held by the others).
3. **Remove the etcd member** from a healthy server, never the node itself:
   `etcdctl member remove <id>` (in `etcd-terra`, with the server-client
   certs).
4. **On the node:** delete the server state and the control-plane static pod
   manifests (an agent never removes them, and kubelet would keep running
   them):
   `rm -rf /var/lib/rancher/rke2/server /var/lib/rancher/rke2/agent/pod-manifests/{etcd,kube-apiserver,kube-controller-manager,kube-scheduler,cloud-controller-manager}.yaml`.
5. **Deploy** the merged change (`clan machines update <node>`): the rke2-agent
   unit starts, joins through the founder and keeps the node object.
6. **Relabel:** kubelet doesn't remove the server's labels from an existing
   node object. `kubectl label node <node> node-role.kubernetes.io/control-plane- node-role.kubernetes.io/etcd- role=worker --overwrite`.
   The etcd `VMNodeScrape` selects `role=control-plane`, so a stale label
   is an `etcdMembersDown` alert.
7. **Check:** the node Ready, the member list without it, every remaining
   member healthy, then `kubectl uncordon <node>`.

To select Lucius, use the retained label `taghmata.omnissiah.uk/node-pool: pve2`
and a matching `NoSchedule` toleration. The label predates the move to titan.
Do not select it for workloads that need Longhorn PVCs. Only Luna, Sol and
Terra may announce MetalLB's LAN VIPs.

#### The Kubernetes API VIP (HOM-232)

kubectl reaches the API at `https://k8s.omnissiah.internal:6443`, the VIP
192.168.1.12 (cartographa `vips.k8sApi`, also `hosts.k8s.ip`, so Blocky and
CoreDNS publish the name). It works with any one control-plane node up.

- **Who holds it:** keepalived on every fabricator, VRRP over unicast between
  their node IPs, virtual router ID 50. A node holds the VIP only while its own
  kube-apiserver answers `/readyz`, checked every 2 s as RKE2's admin client
  (anonymous requests get 401); two failures give it up. All nodes are BACKUP
  at the same priority with `nopreempt`, so the VIP stays put when a node
  comes back.
- **Where:** a /32 on `settings.apiVipInterface`, set per machine in
  `modules/stc/taghmata.nix`. It changes when a VM moves hypervisor: check
  `ip -br -4 addr` after a move.
- **Certificates:** every server has `--tls-san` for the VIP and the name.
  Adding a SAN restarts rke2-server, one server at a time with etcd 3/3 between.
- **Which node has it:** `ip -br -4 addr | grep 192.168.1.12/32` on the
  fabricators, or `journalctl -u keepalived` (look for `Entering MASTER STATE`).
- **Failover test:** `systemctl stop keepalived` on the holder, while
  `kubectl --context default get --raw /readyz` loops against the VIP. It
  should fail for a few seconds at most, then the VIP is on another node.
  Start keepalived again afterwards. Stopping rke2-server is not a test: it
  leaves the kube-apiserver container running, so `/readyz` stays green and
  the VIP never moves.
- **Kubeconfig:** the `default` cluster's `server:` is
  `https://k8s.omnissiah.internal:6443`. If DNS is the problem, use
  `--server https://192.168.1.12:6443` or a node IP (each cert covers its own
  node IP).
- **Address:** in the low static block (proxmox .10, titan .11, servitor .13),
  where no DHCP lease was seen. It was .250 first. A LAN device has .250 set as a
  static IP and answers ARP for it (cartographa `vips.squatted`), so hosts that
  cached that device's MAC got "connection refused".
- **Firewall:** VRRP (IP protocol 112) is accepted only from the other
  fabricators, by our own rule. Not keepalived's `openFirewall`: its unguarded
  stop commands made the first firewall reload fail ("Bad rule"), and the host
  kept its old ruleset. After a fabricator deploy, check
  `journalctl -u firewall | grep "Reload failed"`.
- **No VRRP authentication:** as with MetalLB's ARP, anything on the LAN could
  claim the address.

#### kubectl login through Pocket ID (HOM-177)

The apiserver accepts ID tokens from Pocket ID's `kubernetes` client
(tofunix `pharos/clients.nix`, public with PKCE, callbacks on localhost
8000 and 18000, only the Kubernetes Admins group may log in).
`modules/taghmata/rke2/oidc-authn.nix` writes
`/etc/rancher/rke2/authentication-config.yaml`, a structured
AuthenticationConfiguration passed as
`--kube-apiserver-arg=authentication-config=...`.

- **Who you are:** `oidc:<preferred_username>`, in groups
  `oidc:<group name>`. The nixidy app `kube-access` binds `oidc:k8s-admins`
  to cluster-admin. Pocket ID puts the group's name, not its key, in the
  `groups` claim, and only when the `groups` scope is asked for.
- **When Pocket ID is down:** `default` on the workstation cannot log in.
  The apiserver retries discovery; client certificates and ServiceAccount
  tokens are separate authenticators. Follow
  [Etcd restore path and break-glass](#etcd-restore-path-and-break-glass-hom-162)
  to use a fabricator's local API instead.
- **CA:** the issuer's certificate is checked against the whole
  `pkgs.cacert` bundle, embedded in the file. The pod's `/etc/ssl/certs` is
  the host's, whose NixOS symlinks point at `/etc/static`, outside the pod.
- **Changing it** restarts rke2-server (restartTriggers): the API on that
  node is gone for a minute and etcd loses a member. Roll out like a SAN
  change: one fabricator at a time (mars, phobos, terra), each one fully back
  before the next.

Rollout, per fabricator:

1. `clan machines update <node>`.
2. etcd 3/3 and the node Ready. The RKE2 1.37 HelmChart stopgap, which a
   server restart undoes, comes back by itself:
   `rke2-helmchart-force-conflicts.timer` on every server
   (`modules/taghmata/rke2/helmchart-force-conflicts.nix`) sets
   `spec.forceConflicts` back to false on RKE2's HelmCharts for the Gateway
   API CRDs, the Multus CRDs and the runtime classes, and deletes their failed
   release Secrets. It runs 5 minutes after boot and then every 5 minutes (plus
   up to 30 s) after its last run, on all three servers, so the fix usually
   lands within about 5 minutes of a restart and at most about 10. To do it at
   once: `systemctl start rke2-helmchart-force-conflicts` on any server, after
   rke2-server is up (before RKE2 has re-applied the charts it finds nothing to
   fix). `journalctl -u rke2-helmchart-force-conflicts` shows what it did; a
   failed run names the chart it couldn't read or fix.
3. The pod mounts the file once:
   `kubectl --context default -n kube-system get pod kube-apiserver-<node> -o json | jq '[.spec.volumes[] | select(.hostPath.path == "/etc/rancher/rke2/authentication-config.yaml")] | length'`
   is `1`.
4. No JWT or x509 errors:
   `kubectl --context default -n kube-system logs kube-apiserver-<node> | grep -iE 'jwt|oidc|x509' | tail`.
5. `/readyz` doesn't depend on Pocket ID:
   `kubectl --context default get --raw '/readyz?verbose' --server https://<node IP>:6443`
   lists no authenticator check (keepalived follows `/readyz`).
6. Once a node has it, an OIDC login works against that node's IP:
   `kubectl oidc-login get-token --oidc-issuer-url=https://id.noosphere.uk --oidc-client-id=kubernetes --oidc-extra-scope=groups,profile,email`
   then `kubectl --server https://<node IP>:6443 --token <id_token> auth whoami`
   shows `oidc:<you>` and `oidc:k8s-admins`.

Rollback: revert the module and deploy one fabricator at a time; the flag and
file disappear together.

**The declared kubeconfig** (`modules/rites/kube-access.nix`,
`services.imperium.kubeAccess`) is `/etc/kube/omnissiah.yaml`, and
`KUBECONFIG=$HOME/.kube/config:/etc/kube/omnissiah.yaml`. One cluster,
`taghmata` (the VIP, with RKE2's public server CA committed under
`modules/rites/_kube-access/`), and two contexts:

| Context | Who | Where |
|---|---|---|
| `default` | The owner, through Pocket ID: kubelogin's `get-token`, the token cached in the keyring (gnome-keyring, the Keychain on genetor) | phalanx, enginseer, genetor |
| `taghmata-ro` | Agents: the ServiceAccount `kube-access/agent-readonly`, read-only, no Secrets | phalanx, enginseer, stygies (apetrovic and hermes), ryza (hermes) |

The file's own current context is `taghmata-ro` wherever it exists, so a bare
`kubectl` with no `~/.kube/config` never starts as cluster-admin. tofunix's
kubernetes provider reads this file's `default` context.

- **The token** is the shared clan var `kube-agent-token`, set once by pipe
  (the hidden prompt mangles long tokens):
  `kubectl --context default -n kube-access get secret agent-readonly-token -o jsonpath='{.data.token}' | base64 -d | clan vars set phalanx kube-agent-token/token`.
  Revoke it by deleting that Secret (the token controller mints a new one),
  then set the var again and deploy the four machines.
- **The old entries:** `~/.kube/config` comes first, so its old `default`
  cluster, user and context hide the Pocket ID `default`. If those old RKE2
  admin entries are still there, remove them:
  ```sh
  kubectl --context default --kubeconfig "$HOME/.kube/config" config delete-context default
  kubectl --context default --kubeconfig "$HOME/.kube/config" config delete-user default
  kubectl --context default --kubeconfig "$HOME/.kube/config" config delete-cluster default
  ```
  Do not keep a copy. The RKE2-managed kubeconfig stays on the fabricator.
- **Agents:** a cached Pocket ID login is the owner's, and anything running
  as apetrovic can use it. The `taghmata-ro` context guards against accidents,
  not against a hostile process. AGENTS.md sends agents' reads to
  `taghmata-ro` and their writes and server dry-runs to `default`, only for
  changes the owner asked for.

**Switching a workstation over,** once it runs the declared kubeconfig
(phalanx, enginseer, genetor):

1. Keep the old file: `cp ~/.kube/config ~/.kube/config.pre-hom177`. Its
   `default` entries hold the RKE2 admin certificate, the break glass until
   the offline kit has one (HOM-162); store a copy there.
2. Delete the old entries:
   `kubectl config delete-context default; kubectl config delete-user default; kubectl config delete-cluster default`.
   Check the names first with `kubectl config get-contexts`: only the three
   called `default` that point at `k8s.omnissiah.internal` go.
3. `kubectl --context default auth whoami` opens the browser once, then shows
   `oidc:<you>` in `oidc:k8s-admins`. `kubectl --context taghmata-ro auth whoami`
   shows `system:serviceaccount:kube-access:agent-readonly`.
4. `nix run .#tofunix -- plan` logs in the same way (the kubernetes provider
   reads `/etc/kube/omnissiah.yaml`).

### Image pulls: Spegel, then zot (HOM-121)

Every node's `/etc/rancher/rke2/registries.yaml`
(`modules/taghmata/rke2/rke2-registry-cache.nix`) sends a pull to three places,
in order:

1. **Spegel,** RKE2's embedded registry (`--embedded-registry` on the
   servers). Any node that already has the image serves it: a registry on 9345
   (client certificate from the cluster CA) and a peer-to-peer index on 5001,
   both opened on every node. Spegel stores nothing itself; it shares
   containerd's store. It never serves `latest` tags.
2. **zot's pull-through cache,** for docker.io and ghcr.io only
   (`zotRegistries`): `https://zot.noosphere.uk` with the path rewritten to
   `/docker.io/...` or `/ghcr.io/...`. zot fetches a missing image from the
   upstream on the first read (sync `onDemand`) and keeps it in Garage.
   Anonymous read is allowed on `docker.io/**` and `ghcr.io/**` only.
3. **The registry itself,** containerd's default endpoint, always last.
   `disable-default-registry-endpoint` stays off, so a pull still works with
   zot down.

quay.io and registry.k8s.io are listed with no endpoint (`peerRegistries`): Spegel,
then the registry.

**Why this order:** Harbor's mirror was a cycle. Harbor needed CNPG and
Longhorn, whose images it served. Spegel serves the images that start
Longhorn, Calico, CNPG, Garage and zot from peers, whatever is down.

**Changing registries.yaml** restarts rke2 on that node
(`rke2-restart-on-registries-change`): deploy one node at a time, servers
first, CI slots drained. After a server restarts, check the 1.37 HelmChart
loop (memory: forceConflicts on rke2-gateway-api-crd and the other two).

**Checks:**

- Where a pull came from: `grep -iE "spegel|mirror" /var/lib/rancher/rke2/agent/containerd/containerd.log`
  on the node.
- zot answers anonymously:
  `curl -s -o /dev/null -w '%{http_code}' https://zot.noosphere.uk/v2/docker.io/library/busybox/manifests/1.37`
  should give 200. That read also fills the cache.
- An image no node has yet: `crictl pull docker.io/library/<image>:<tag>` on
  one node, then the same on another. The second pull should come from the
  first node.

**Trust:** Spegel trusts every node equally. An image pulled with credentials
on one node is shared without them, and a tag planted in one node's
containerd is trusted by the rest. Pin images by digest.

### Zot push users

zot (`apps/scriptorium/zot`) logs users in from one htpasswd file. Each holder's
password has its own clan vars generator in `modules/taghmata/reliquary/zot`,
and a combiner joins their lines. Adding or rotating one holder never changes
another.

| Generator | Holds | Who reads it |
|---|---|---|
| `zot-push-auth` | `ci` (the owner's push user for images built by hand) and `manjo` (UI/CLI login) | the owner: Secret `zot-push-auth`, keys `username`/`password`, `manjo-username`/`manjo-password` |
| `zot-product-<p>`, one per product in `modules/taghmata/_products.nix` | `<p>-ci`, which may push to `<p>/**` only | OpenTofu: a sops document (`username`, `password`) that fabricata puts in the product repo's action secrets |
| `zot-auth` | nothing random: the lines of all of the above, joined and checked by `zot-htpasswd-join` | zot, as Secret `zot-auth`, key `htpasswd` |

Each holder's generator also keeps its lines in a clan secret named `htpasswd`.
It is not deployed. It exists because a generator can read another one's files
(`dependencies`, `$in/<generator>/<file>`) only if clan can decrypt them, and the
documents are encrypted to the cluster's key or the owner's. `checks.zot-htpasswd-join`
tests the join on fake lines. The zot pod mounts only `zot-auth`'s `htpasswd`.
`zot-push-auth`'s own `htpasswd` key is left in its Secret, unused.

**Access.** `**` lists only `ci` and `manjo`, and zot uses the longest pattern
that matches. So `<p>-ci` can read, create and update `<p>/**` and nothing else:
not `homelab/`, and not the pull-through cache every node trusts. Never give a
product the `ci` login. A product with `public = true` is readable anonymously,
as on Harbor, so the kubelet needs no pull secret. A product must not be named
like one of zot's own prefixes (`homelab`, `docker.io`, `ghcr.io`); evaluation
refuses it. zot applies `anonymousPolicy` only to requests with no login. So a
product's CI logged in as `<p>-ci` gets 403 on `docker.io/**`; it must pull base
images without logging in to zot.

**Owner steps:**

- **Adding a product:** add it to `_products.nix`, then `clan vars generate terra`.
  Only `zot-product-<p>` is missing, so only it and its dependent `zot-auth`
  run. Commit the vars, re-render, and sync zot. A changed config or htpasswd
  restarts zot through its `checksum/config` and `checksum/htpasswd`
  annotations. Then run tofunix for the repo's secrets.
- **Rotating one:** `clan vars generate terra --regenerate --generator zot-product-<p>`
  (or `zot-push-auth`). clan re-runs `zot-auth`, a dependent; the rest keep
  their values. Commit, re-render, sync zot, then run tofunix: a product's
  password is also its repo's `REGISTRY_PASSWORD`.
- **Removing one:** drop it from `_products.nix`, delete
  `vars/shared/zot-product-<p>`, then
  `clan vars generate terra --regenerate --generator zot-auth`. After a removal
  nothing is missing, so clan would not re-run the combiner by itself.
- **Never `clan vars generate --generator zot-push-auth`** unless you mean to
  rotate ci and manjo. With `--generator`, clan always runs that generator
  (full closure), `--regenerate` or not.

**Seeding `zot-push-auth/htpasswd`.** `zot-push-auth` gained its `htpasswd`
file after its passwords were minted. The file was seeded from the live Secret
in the same change (HOM-121), so the change never reached master unseeded.

While the file is missing, **anything that runs the generators regenerates
`zot-push-auth` and rotates ci and manjo**. That includes `clan vars generate`,
`clan machines update`, `clan machines build`, `clan machines install` and a
flash: each runs every missing generator of every machine, whichever machine it
targets.

If the file is ever missing again (say, deleted by hand), seed it before running
any of them. Run this in the checkout that will carry the commit:

```sh
h="$(kubectl --context default -n zot get secret zot-push-auth -o jsonpath='{.data.htpasswd}' | base64 -d)" \
  && [ "$(printf '%s\n' "$h" | grep -cE '^(ci|manjo):\$2[aby]\$')" -eq 2 ] \
  && printf '%s\n' "$h" | clan vars set terra zot-push-auth/htpasswd
unset h
```

The count guard stops an empty or partial read from being stored.

**Checking the seed.** `clan vars set` commits what it writes. So check the
commit, not `git status`:
- `git show --stat HEAD` should be `vars: update zot-push-auth/htpasswd for
  machine terra`, touching only `vars/shared/zot-push-auth/htpasswd/`.
- `git diff HEAD~1 -- vars/shared/zot-push-auth/zot-push-auth` should be empty:
  the Secret did not change.
- `clan vars get terra zot-push-auth/htpasswd | cut -d: -f1` should print `ci`
  and `manjo`.

If the `kubectl` half failed anyway and an empty value was stored, the combiner
refuses it (no accepted line), so nothing reaches zot. **Re-run the seed**, which
overwrites the file. Do not `--regenerate`: that rotates ci and manjo.

**Retention (not on yet).** zot keeps every product tag for now. A retention
policy is a later, time-boxed step:
1. Add `storage.retention` for the product repositories only, with
   `dryRun = true`.
2. Read zot's `module=retention` decisions for a few days. Check them again
   after a pod restart, because the metadata DB is rebuilt from S3.
3. Turn `dryRun` off.

Two v2.1.24 behaviours to know before starting:
- **`retention.dryRun = true` stops ALL garbage collection**, in every
  repository: no orphan blobs, untagged manifests or stale uploads are deleted
  anywhere while it is set (`pkg/storage/gc/gc.go`). The Garage bucket only
  grows. Keep the dry run short, and put its end date in the commit that starts
  it.
- **`pulledWithin` also keeps anything *pushed* within that window**
  (`PullTimestamp` or `PushTimestamp` after the cut-off, `pkg/retention/rules.go`).
  With `mostRecentlyPushedCount = 10` plus `pulledWithin = "720h"`, the cap of 10
  only bites on tags older than 30 days.

A repository that no policy matches keeps every tag (`homelab/`, the pull-through
cache). A tag that matches no `keepTags` entry is deleted, but an empty
`patterns` list matches every tag.

### Scheduler scoring (request headroom)

RKE2 runs kube-scheduler with no `--config` (default profile). For **scoring**
the scheduler counts every container *without* requests as 100m CPU / 200Mi.
terra has ~28 such containers, luna ~20, sol ~16, so in scheduler terms terra
and luna are >100% requested while sol is not. `NodeResourcesFit`
(LeastAllocated) then scores the over-full nodes ~0, and
`NodeResourcesBalancedAllocation` caps its fractions at 1, so those same
over-full nodes look "perfectly balanced" (100) while sol loses points;
`ImageLocality` tips the result to whichever node already has the image.
Verified with probe pods (2026-12-13): bare 50m/320Mi pods whose image is on
every node landed 4/4 on luna and never on sol, and descheduler evictions from
terra went back to terra.

The fix (`modules/taghmata/rke2/scheduler-scoring.nix`, owner-approved
2026-12-13) writes `/etc/rancher/rke2/scheduler-config.yaml` and passes
`--kube-scheduler-arg=config=…` (rke2 mounts the file into the static pod itself; an extra `--kube-scheduler-extra-mount` for the same path makes kubelet reject the pod) on
the fabricators. One `default-scheduler` profile: `NodeResourcesFit` score
weight raised to 5 (LeastAllocated, cpu/memory weight 1) so request headroom
dominates, and `NodeResourcesBalancedAllocation` disabled in `score`. Everything
else stays default. With `--config` the scheduler reads
`clientConnection.kubeconfig` and `leaderElection` from the file (rke2's
`--kubeconfig`/`--profiling` are deprecated and ignored), while the
authn/authz-kubeconfig and TLS/serving flags rke2 sets still apply. The config
was validated offline with the pinned `v1.35.10+rke2r1` kube-scheduler via
`--write-config-to` (report `~/.herdr/notes/sched-scoring.md`).

**Verify with a probe pod.** Schedule a bare pod with small requests and an
image already present on every node, e.g.
`kubectl --context default run sched-probe --image=<image-on-all-nodes> --restart=Never --overrides='{"spec":{"containers":[{"name":"sched-probe","image":"<image-on-all-nodes>","resources":{"requests":{"cpu":"50m","memory":"320Mi"}}}]}}'`
then `kubectl --context default get pod sched-probe -o wide`. It should land on
the node with the most request headroom (sol), not pile onto luna/terra.
Repeat a few times; delete the pod between runs. Before the fix it landed on
luna every time.

**Rollout.** The flags rewrite `rke2-server.service` and restart the control
plane, and a config-content change restarts it via `restartTriggers`. Deploy
**one fabricator at a time** (like the etcd-metrics flag, PR #385), waiting for
the node Ready, etcd healthy and the scheduler pod running before the next.
Only the fabricators (terra, mars, phobos) change; agents are untouched.

### Off-site metrics (HOM-11)

Prometheus pulls Cypramundi and Alfrost over a separate Clan WireGuard
instance, `offsite-mon`. Servitor is the only home peer. The scrape jobs use
literal IPv6 overlay targets and an IPv4 HTTP proxy on `192.168.1.13:9310`;
the proxy only allows the cluster node IPs to fetch the enrolled exporters'
`/metrics`. There is no home WAN forward, cluster networking change, or
dependency on Pangolin/Newt. The overlay uses networkd and reserves UDP
51821 on the VPSes and 51822 on Servitor; Newt keeps 51820, including after
the move to Servitor. Do not forward 51822 or open it in the home firewall.

**Home IP changes.** If the home public IP changes, the router's NAT conntrack
entry for Servitor's WireGuard flow can keep the old SNAT address: the 25 s
keepalives refresh it forever, so handshakes to both VPSes go stale while
VPS↔VPS stays fine. Taking the link down does not expire the entry. A new
source port is a new 5-tuple, so the router builds a fresh NAT entry with the
new address. A gateway-only watchdog (`offsite-tunnel-watchdog.timer`, every
2 min) rotates Servitor's `offsite-mon` listen port between 51822 and 51823
when every peer's last handshake is older than 5 min (or never handshaked)
and the default route is up, debounced to one rotation per 5 min (state in
`/run`). It logs one journal line (old/new port, handshake ages; no keys) and
never runs on the VPSes. After a rotation that restores a handshake the port
is left as is; a later deploy of Servitor resets it to 51822, which is fine
once the stale NAT entry has expired. The alternate source port 51823 needs
no firewall change: the isolation firewall only filters IPv6 on the overlay
and the host firewall allows outbound UDP plus its established replies; Newt
keeps 51820. Manual fallback: `wg set offsite-mon listen-port 51823` on
Servitor.

**Operator rollout.** Both `inventory/offsite-hosts.nix` and
`inventory/offsite-scrapes.nix` ship `false`. With hosts disabled the Clan
instances and their generators are absent; routine updates cannot enroll
hosts or activate the overlay, even if the vars already exist.

1. On both VPSes, record listen ports and IPv4/IPv6 routes; on Cypramundi
   also record `wg0` and the existing Pangolin listeners. Confirm UDP 51821
   is unused on the VPSes and UDP 51822 is unused on Servitor. Check time
   sync on all three and the cluster. Keep Cypramundi's ntpd workaround
   and existing provider rules.
2. On the approved rollout branch, set `inventory/offsite-hosts.nix` to
   `true`. Leave `inventory/offsite-scrapes.nix` false. Generate only the
   two new Clan generators for `alfrost`, `cypramundi` and `servitor`
   (from the dev shell):

   ```sh
   for machine in alfrost cypramundi servitor; do
     CLAN_NO_COMMIT=1 clan vars generate "$machine" --generator wireguard-network-offsite-mon
     CLAN_NO_COMMIT=1 clan vars generate "$machine" --generator wireguard-keys-offsite-mon
   done
   ```

   Verify distinct controller `/56`s in the same `/40`, no existing ULA
   overlap, and each participant's encrypted private-key access. Never
   print private keys. Commit the required public vars and encrypted keys
   together with the host switch **on the rollout branch**. An enabled host
   cannot build until the vars are present. Don't merge or deploy that branch
   with partial provisioning. Build all three configs from it before switching.
3. Allow only the new UDP 51821 on each VPS provider firewall. It is
   stateless: check inbound destination 51821 and outbound access to the
   home NAT source port and to the other VPS's 51821. Restrict the source
   to the home egress IPv4 and other VPS where the provider supports it
   and the home egress address is stable. Don't open TCP 9100 or change
   any Newt, Pangolin, SSH or NTP rules.
4. Deploy Alfrost and Servitor from that branch first, then Cypramundi
   with console access available: the first netdev can restart networkd.
   Check `systemctl is-active offsite-monitoring-firewall` before testing
   the tunnel and `networkctl status offsite-mon` for the configured link.
   Networkd manages the physical uplinks independently; a failed isolation
   service leaves only `offsite-mon` down. After correcting the error,
   start `offsite-monitoring-firewall.service` to activate the overlay.
   Also start it explicitly after a re-enable if the old down netdev was
   retained; the device event only starts the service for a new link.
   Check `wg show offsite-mon latest-handshakes` and
   `ip -6 route get <controller-ULA>`. Use `ss -lnt` to confirm each
   exporter binds precisely its bracketed ULA; verify TCP 9100 is closed
   on public addresses and the proxy rejects non-cluster sources.
   Compare uplink routes, existing Newt/Pangolin bindings, `wg0` and
   external access with the baseline.
5. From the Prometheus pod/network, prove complete `/metrics` pulls via
   the proxy, including after placement on any workload node. Check that
   Kubernetes InternalIPs, Calico IPv4 annotations and existing pod
   readiness are unchanged. Use `kubectl --context default` explicitly.
   Only then set `inventory/offsite-scrapes.nix` to `true`, run
   `nix run .#render-prod`, review the new `ScrapeConfig`s and `clan-nodes`
   rules, and run `nix build .#nixidyChecks.x86_64-linux.prod`. Commit the
   switch and rendered manifests together and merge the reviewed branch:
   ArgoCD applies scrapes and alerts as soon as it sees that merge.
   Check `up{job=~"alfrost-node|cypramundi-node"} == 1` for both.
6. In an approved drill, interrupt only one exporter/tunnel path. After
   five minutes of failed scrapes expect `ClanNodeTargetDown`; a missing
   scrape target instead triggers `ClanNodeTargetAbsent` after five
   minutes of absence. Verify recovery and that the other VPS stayed up.
   If Servitor fails, its own availability alert takes precedence; if
   Servitor answers but the proxy is inactive or missing, expect
   `ClanOffsiteScrapeProxyDown` instead of two VPS-down alerts. A two-minute
   gateway lookback keeps a single missed scrape from clearing a VPS alert.
   Alertmanager publishes to Cerberus ntfy over LAN even without Pangolin.
   An off-LAN phone still needs Pangolin to fetch the message; verify LAN
   and off-LAN receipt separately. Reliable off-LAN paging during a
   Cypramundi outage requires a separately approved independent recipient.

**Rollback.** For a full rollback, set the scrape switch back to `false`,
render, and roll out that manifest change before setting the host switch to
`false` and redeploying the three hosts. Stopping the isolation service
brings the overlay link down and removes its dedicated IPv6 firewall rules;
no reboot is required. If networkd retains the down `offsite-mon` device,
it can be deleted after redeploying with the host switch off. Close only
the two new provider UDP allowances.
For one controller, remove its `offsite` tag, re-render and
merge the affected scrape/rule changes before switching hosts to the
updated peers and ACLs. Servitor's default hostname subnet follows the
remaining controller; each scrape still targets its own controller.
Revoke any suspect WireGuard key at all counterparts. Recheck LAN scrapes,
Pangolin access, and the saved IPv4/IPv6 route and socket baselines. No
phone, laptop or Newt changes are part of this procedure.

### Modules

Each noosphere domain is one NixOS module, `nixosModules.<domain>`, holding
option-gated wrappers: importing it declares `services.imperium.*` options and
enables nothing. Three exports are different:

| Module | What it is |
|---|---|
| `noosphere` | Only the `noosphere.*` options (domain, SSO, age key) |
| `taghmata` | The RKE2 server/agent wrappers, the node token and the registry cache |
| `impermanence` | An ephemeral root: `services.imperium.impermanence` takes the system and per-user paths that survive a reboot and resets the root from a blank btrfs snapshot in the initrd. It can be imported from several modules at once, so a module that keeps state imports it and declares its own paths (`strata`, `awscli`, `proaudio`). apetrovic's personal list is `modules/users/apetrovic/_persistence.nix` |
| `workstation-host` | What phalanx and enginseer share as hosts: encrypted btrfs root, secure boot, impermanence, NVIDIA settings, NAS shares. The desktop and tooling come from the `workstation` role |
| `taghmata-node` | What the bare-metal cluster machines share as hosts: static address, CI runner. `machines/{terra,luna,sol}` set only what differs; their disk layout is `taghmata/_node-disko.nix` |
| `reliquary` | Generators for secrets that only the cluster consumes. Imported by the `taghmata` servers, so `clan vars generate terra` creates them |
| `reliquary-memos`, `-ntfy`, `-ncps`, `-obsidian` | Generators for secrets shared between the cluster and a host. Each is imported by the module that consumes it on the host side |
| `reliquary/kaneo` | Generators for Kaneo's existing cluster authentication and Garage import secrets |
| `vox-matrix` | The Matrix homeserver. Not option-gated: importing it runs Synapse |

### Litanies

Helpers under `self.lib` (`modules/litanies`):

| Helper | Use |
|---|---|
| `mkSopsGenerators pkgs { <name> = {...}; }` | Clan vars generators that produce one sops-encrypted document: a `SopsSecret` for the cluster when `namespace` is set, a plain document for OpenTofu otherwise. Values come from `random`, `prompts` or a `setup` script. Documented in `_sops-generators.nix` |
| `mkImperiumService { inherit lib pkgs; name = "..."; }` | The options every `services.imperium.<name>` wrapper shares |
| `mkDomain`, `mkRevProxyVHost` | A Caddy virtual host on the lab domain |
| `hosts`, `lan`, `vips`, `vars` | The network chart and vars paths (below) |

### Option namespaces

- `services.imperium.<name>`: this repo's own service wrappers.
- `noosphere.*`: flake-wide values such as the base domain and SSO provider.

## VictoriaLogs

`vlsingle-victoria-logs` in `observability` runs only on lucius. Its retained
36 GiB local PV points at `/mnt/victoria-logs/data` on the dedicated 40 GiB
disk. If the disk is missing, the pod cannot mount the PV; it does not fall
back to the root filesystem. Logs age out after 30 days, or sooner as the
32 GiB retention target removes older daily partitions. This is not a hard
quota: VictoriaLogs keeps the two newest daily partitions and stops taking
writes when free space falls below 2 GiB.

The `vlagent-victoria-logs` DaemonSet runs on every node, including tainted
control-plane nodes and lucius. It follows kubelet's container symlinks
into `/var/log/pods` using read-only mounts. It sends Kubernetes pod logs
over the in-cluster native endpoint, with streams keyed by namespace, pod
and container. The per-pod queue can buffer up to 256 MiB during an outage;
it drops old buffered logs once full. Queue and checkpoints survive a
container restart but not pod replacement, so replacement may lose queued
logs or replay logs still on disk.

Every clan NixOS machine ships its local system journal with Fluent Bit.
Separate user journal files are excluded, including on phalanx and
enginseer; messages written to the system journal itself are still included.
LAN hosts use `https://logs-ingest.noosphere.uk`; the VPSes use their existing
`offsite-mon` WireGuard connection to servitor. The relay accepts only ingest
POSTs from the assigned peers and forwards them over verified HTTPS to the
internal ingress. The Pangolin wildcard rejects this hostname.

Traefik forwards `POST /insert/jsonline` to vmauth. The exact legacy
`POST /insert/journald/upload` path stays available during rollout; no other
method or path reaches vmauth. Each machine has its own HTTP Basic account
(scoped to those paths). Clan installs the host's existing authentication
file as a private systemd credential. The matching SopsSecret supplies the
password in `observability`.

For a new host, run `clan vars generate <machine> --generator victoria-logs-journal`,
commit its encrypted vars and re-run `nix run .#render-prod`. Existing hosts
keep their credentials: do not regenerate them for this migration. Keep
cerberus's Pangolin block in place. Sync the VictoriaMetrics app and deploy
servitor's relay before switching the VPSes to Fluent Bit. Check the
`vmauth-victoria-logs-journal` Deployment and ingress certificate are ready;
from the public path the hostname must not reach vmauth. First start reads
all available journal history, including entries the old uploader may have
sent. Watch the initial backlog and lucius disk usage. The fleet-wide
first start OOM-killed the VLSingle at its old 1 GiB limit (2026-12-14): it
now has 2 GiB and `-maxConcurrentInserts=4`, so a backlog queues (Fluent Bit
retries 503s and keeps its disk queue) instead of growing ingest memory. If
it restarts with `OOMKilled` again, lower that flag before raising the limit;
lucius memory limits are already fully committed.

To rotate one machine, run
`clan vars generate <machine> --generator victoria-logs-journal --regenerate`,
commit its encrypted vars and re-render. Sync the cluster copy and redeploy
that machine in close succession. Fluent Bit retries 401s while the passwords
differ; the update restarts it without resetting its cursor or queue.
Never print the host credential, generated VMAuth config, or Secret data.

On a host, check the Fluent Bit service, journal cursor DB, and disk queue:

```sh
systemctl status fluent-bit
sudo journalctl -u fluent-bit -n 50
sudo stat /var/lib/fluent-bit/journal.db
sudo du -sh /var/lib/fluent-bit/chunks
```

The DB tracks what Fluent Bit has read, not what VictoriaLogs has accepted.
Unsent chunks survive restarts and retry on connection failures and server
errors. Once the queue reaches its 256 MB cap, it drops the oldest chunks
to make room. If the DB is lost, Fluent Bit starts from available journal
history and may replay logs. On ryza, `/var/lib/private/fluent-bit` persists;
both workstations persist all of `/var/lib`. In VMUI, try
`_time:15m {_HOSTNAME="ryza"}` after rollout.

For ad-hoc LogsQL queries, open
[VictoriaLogs VMUI](https://victoria-logs.noosphere.uk/select/vmui/), which
sits behind Pocket ID (group `admin`). The ingress routes only `/select/`
(VMUI and the read-only LogsQL API); ingestion, `/delete/`, `/internal/`,
`/metrics` and `/flags` are not reachable through it. Try
`_time:15m {kubernetes.pod_namespace="observability"}`. Add
`kubernetes.pod_name` or `kubernetes.container_name` to the stream selector
to narrow it down. Treat the results as sensitive: VictoriaLogs has no
authentication of its own, so in-cluster access is limited by the
`vlsingle-victoria-logs` NetworkPolicy (VLAgent, VMAgent, the journal
vmauth, the prober, Grafana and Traefik). Without Pocket ID, port-forward:

```sh
kubectl --context default -n observability port-forward svc/vlsingle-victoria-logs 9428:9428
```

**Grafana** has a VictoriaLogs datasource (uid `victorialogs`,
`apps/augur/grafana/victorialogs.nix`) and a starter "Logs overview"
dashboard: journald lines by host, pod log lines by namespace, and journald
errors (PRIORITY 0-3) by host and as a log list. Journald streams are keyed
by `_HOSTNAME` and `_SYSTEMD_UNIT`; `PRIORITY` is a plain field.

The plugin (`victoriametrics-logs-datasource`, signed by Grafana) is never
downloaded from grafana.com at pod start. `services/grafana-victorialogs-plugin`
pins the signed grafana.com package by sha256. Grafana's init container
`victorialogs-plugin` runs an installer from the Nix store through nixkube
("nixkube (HOM-229)" below), which copies the plugin into the `storage` emptyDir on
every pod start (about 235 MB). Nothing is removed from the package: Grafana checks
every file against the signed `MANIFEST.txt`. So Grafana runs only on nixkube's
nodes: lucius, or luna while lucius is down.

**Bumping the plugin:** set `version` and `hash` in
`services/grafana-victorialogs-plugin/package.nix` (the `any` package's
`sha256` from
`https://grafana.com/api/plugins/victoriametrics-logs-datasource/versions/<version>`),
then re-render. The Machines run after the merge uploads it to ncps with lucius's
toplevel. Until then the new pod waits in ContainerCreating and the old one keeps
serving. In Grafana, Connections, Data sources, VictoriaLogs, "Save & test" should
pass; the init container's log names the version.

After rollout, check that the PVC is bound, the DaemonSet is ready on every
node, and VMUI shows recent logs from more than one node:

```sh
kubectl --context default -n observability get pvc vlsingle-victoria-logs
kubectl --context default -n observability get daemonset vlagent-victoria-logs
```

The independent prober sends `VictoriaLogsUnavailable` and checks the
lucius mount; the existing lucius disk alerts cover high usage. Check
`up{job="vlsingle-victoria-logs"}` and `rate(vl_rows_ingested_total[5m])`
in VictoriaMetrics after rollout. Watch lucius disk growth and mars's etcd
WAL fsync p99: lucius and mars share `tank` on titan.

## Cluster audit log (HOM-79)

The apiserver on each fabricator logs who did what. Look at it in Grafana,
dashboard **Cluster changes**: changes by user, changes made by people, shells
opened in pods, Secrets read, and deletions.

- **How:** `modules/taghmata/rke2/audit-log.nix` makes the apiserver write audit
  lines to its stdout. The VLAgent ships them like any pod's log, so they are kept
  as long as the others ("VictoriaLogs" above). While VictoriaLogs is down, they
  wait on the node, in the apiserver's rotated container logs.
- **What:** `_audit-policy.nix` next to it. All changes, `exec`, port-forward and
  the like, and who read a Secret. Not leases, events, kubelet status, or other
  reads.
- **Never Secret contents:** only the `Metadata` level is used: user, verb, name,
  result. `checks.rke2-audit-policy` runs an apiserver with the policy and fails
  if a Secret's value or a token shows up. But an `exec` line has the whole
  command, so a password typed into `kubectl exec ... -- cmd` is logged.
- **By hand**, in VMUI:
  `_time:1h {kubernetes.container_name="kube-apiserver"} auditID:* objectRef.namespace:=kaneo verb:=delete`
- **It can't prove much against an attacker:** whoever is root on a fabricator, or
  can write to VictoriaLogs, can change or remove it.

Changing the policy restarts rke2-server. Roll out one fabricator at a time, as in
"kubectl login through Pocket ID (HOM-177)", steps 1 and 2. Then check:

```sh
kubectl --context default -n kube-system logs kube-apiserver-<node> --tail=2000 | grep -c audit.k8s.io/v1
```

Rollback: revert the module and deploy each fabricator again.

## trivy-operator (HOM-222)

`trivy-operator` checks workload images for CVEs and exposed secrets in all
namespaces except `trivy-system`, including `kube-system`. It scans CronJob
templates rather than scanning each generated Job. Configuration, RBAC,
infrastructure and compliance scans are off. Reports are refreshed on a
24-hour TTL. One scan Job runs at a time; it uses the shared CVE server and
a shared Java index instead of each Job downloading databases.

```sh
kubectl --context default get vulnerabilityreports -A
kubectl --context default -n <namespace> get vulnerabilityreport <name> \
  -o jsonpath='{range .report.vulnerabilities[*]}{.vulnerabilityID}{"\t"}{.resource}{"\t"}{.installedVersion}{"\t"}{.fixedVersion}{"\n"}{end}'
kubectl --context default get exposedsecretreports -A
```

Read the affected package, installed version and fixed version together. An
empty fixed version means the report has no known fix. Treat exposed-secret
report contents as sensitive; do not paste them into tickets or chat.

The Grafana **Trivy Operator Dashboard** shows report counts. The phone alert
`TrivyRunningImageFixableCritical` requires a Critical finding with a known
fix and a currently running matching image digest for an hour. It does not
page for unfixed Critical findings. `TrivyRunningImageHigh` uses the existing
lower-priority warning notification, grouped by alert name. The rules bridge
short report gaps during rescans; reports without a digest match still appear
in the CRs and dashboard, but do not notify.

The Argo app is manual-sync. To pause new scans without deleting reports or
databases, run `kubectl --context default -n trivy-system scale deployment/trivy-operator --replicas=0`.
In-flight Jobs can finish; existing reports stop refreshing. To resume, scale
back to `1` or sync the app. Do not delete the report CRDs to pause scanning.

## Disk health (SMART, HOM-70)

The bare-metal hosts run `smartd` and `prometheus-smartctl-exporter`
(`modules/rites/disk-health.nix`, imported by the `base` role):

- **terra, luna and sol** each have a Kingston SFYRD2000G (boot and etcd) and
  a WD Red SN700 (storage).
- **titan** has its Crucial T500, which holds root and the ZFS pool `tank`.

All of them are NVMe.

The VMs are not covered, because their virtio disks have no SMART. Neither is
servitor (eMMC) or the workstations. pve, cerberus's Proxmox host, is not
NixOS. The USB sticks terra, luna and sol report as `/dev/sda` are left out on
purpose.

**One list.** `modules/cartographa/_disks.nix` maps each host to its
`/dev/disk/by-id/` paths. The NixOS module switches itself on for the hosts
listed there. The VictoriaMetrics scrape (`VMStaticScrape smartctl`,
job=`smartctl`, label `host`) and the `SmartExporterAbsent` rules come from the
same list. To add a disk, add its path from the host's `facter.json`. Eval fails
if a listed path is not in the host's facter report, so re-capture
`facter.json` after a disk swap.

**smartd** monitors only the listed disks (no DEVICESCAN), with every
notification off. What it finds goes to the journal. Alerting is done by
VictoriaMetrics.

**The exporter** listens on :9633. The firewall admits only the cluster node
IPs, the same list as node_exporter. A scrape of the vmagent pod's own node
arrives from the pod IP, and Calico accepts it before the NixOS firewall
(`FELIX_DEFAULTENDPOINTTOHOSTACTION=ACCEPT`). The exporter has one limit to
know about. A disk that never reads emits no series; `SmartDeviceUnreadable`
catches that case. A disk that fails after a good read keeps showing its last
good values until the exporter restarts.

**Alerts** are in the `vm-disk-health` VMRule:

| Alert | Severity | Meaning |
|---|---|---|
| `SmartDeviceFailing` | critical | The drive's own SMART health check says FAILED |
| `SmartNvmeCriticalWarning` | critical | The NVMe critical warning field is non-zero: spare below threshold, over temperature, reliability degraded, read-only, or volatile backup failed |
| `SmartNvmeMediaErrorsIncreasing` | phone | Media and Data Integrity Errors rose within 24 h |
| `SmartNvmeWearHigh` | phone | Percentage Used is at or over 80 |
| `SmartReallocatedSectorsIncreasing`, `SmartPendingSectorsIncreasing` | phone | ATA attributes 5 or 197 rose within 24 h. No SATA disk is listed today |
| `SmartDeviceUnreadable` | phone | The exporter has fewer status series than configured disks |
| `SmartExporterDown`, `SmartExporterAbsent` | phone | The scrape fails, or the host has no target at all |

"Rose" means higher than its own minimum over the last 24 hours. A disk with
old errors does not page when it is first scraped, and an alert clears 24
hours after the last rise. The unit test is in
`modules/manufactorum/checks.nix` (`victoria-metrics-shadow`,
`diskHealthUnittest`).

**When one fires.** On the host:

```sh
smartctl -x /dev/disk/by-id/<device>     # the device label is the name after by-id/
journalctl -u smartd -u prometheus-smartctl-exporter
```

For a failing or worn disk, find what lives on it first:

- **The Kingston:** etcd and the root filesystem.
- **The SN700:** `/mnt/storage`, with Longhorn, Garage and swap.
- **titan:** everything, its guests included.

Then plan the replacement, one node at a time.

**After a deploy**, check that the exporter answers from a cluster node:

```sh
curl -s http://<host-ip>:9633/metrics | grep '^smartctl_device_smart_status'
```

In Grafana, `smartctl_device_smart_status` should show all seven disks.

**The Grafana dashboard** "Disk health (SMART)" (HOM-146,
`modules/taghmata/nixidy/apps/augur/grafana/smart.nix`) shows each disk's
health, wear, media errors, temperature and power-on time, now and over time,
by host and device.

## Workstation data disks (HOM-210)

phalanx's extra drives, each LUKS, then btrfs (`modules/rites/_data-disk.nix`):

| Mount | Drive | Serial | For |
|---|---|---|---|
| `/data` | ADATA SX8200, NVMe (was Windows) | `2L162LCNC4J2` | games, models, VMs, CI, caches |
| `/games` | Crucial BX500, SATA SSD | `2407E8986CC9` | a second Steam library, `/games/steam` |
| `/bulk` | Seagate ST2000DM008, hard drive | `WFL3XC6P` | cold copies: models, games, archives |

**Only things that can be downloaded again:** `/data` has 67 media errors on
record (2026-12-30), and `/bulk` over a million head parks. `hdparm -B 254` now
stops the parking.

Each drive's key is a var (`<name>-disk-key`), deployed onto the encrypted root
disk, so no drive needs a second passphrase. Without a drive the workstation boots
as usual: its mountpoint is then an empty, read-only directory.

**Setting one up.** Format before the first deploy, or the deploy reports a failed
mount. On phalanx, at the root of a checkout with the drive declared, e.g. for
`bulk`:

```sh
n=bulk
nix shell --inputs-from . clan-core#clan-cli -c clan vars generate phalanx --generator $n-disk-key
git push
fmt=$(nix build --no-link --print-out-paths .#nixosConfigurations.phalanx.config.system.build.${n}DiskFormat)/bin/$n-disk-format
sudo "$fmt"                    # shows the drive and changes nothing
key=$(nix shell --inputs-from . clan-core#clan-cli -c clan vars get phalanx $n-disk-key/key)
echo ${#key}                   # must print 64
```

Check that it shows the right drive. The next command **erases it, for good**:

```sh
printf %s "$key" | sudo "$fmt" ERASE-<serial>; unset key
```

Deploy, then `findmnt /$n` and `systemctl status systemd-cryptsetup@$n`.

**What is on `/data`** keeps its old path, through bind mounts in
`machines/phalanx/configuration.nix`: Steam's `steamapps`, `~/Games`,
`/var/lib/microvms` (the CI slot's images), and the Go, Rust, Gradle and Nix caches
(`homeFolders`), which the reset of the root disk would delete at every boot.

If the format script says a program still uses the drive, look for a Nix build that
started while it was mounted.

**A key must not be regenerated:** its drive would no longer open. The script
refuses to format a drive that is a data disk already; to start over, first
`sudo wipefs --all` its partition and the drive.

## Windows VM (HOM-212)

`windows` on phalanx starts a Windows 11 VM and opens its window. NixVirt declares
it from `modules/rites/_windows-vm.nix`, and **deletes every libvirt VM that isn't
declared** (their disks stay). A changed definition applies at the VM's next start.

Its disk is `/data/vm/windows.qcow2`: copy anything irreplaceable to the NAS.

**Installing Windows**, once:

```sh
sudo cp ~/Downloads/<the Windows 11 x64 ISO> /data/vm/install.iso
windows        # press a key at "Press any key to boot from CD or DVD"
```

If that prompt was missed: `virsh -c qemu:///system reset windows`.

In Windows, run `virtio-win-guest-tools.exe` from the "virtio-win" CD (screen size,
clipboard), not `virtio-win-gt-x64.msi`, which has only drivers. Turn off **Device
encryption**, so a lost TPM state can't lock the disk. Then shut Windows down and
`sudo rm /data/vm/install.iso`.

**Snapshots**, only while Windows is shut down: `sudo qemu-img snapshot -c <name>
/data/vm/windows.qcow2` saves one, `-l` lists, `-a` goes back, `-d` deletes.
**A bigger disk**, also shut down: `sudo qemu-img resize /data/vm/windows.qcow2
512G`, then Extend Volume in Windows' Disk Management; set `diskGiB` to match.

## Alert runbooks

Our own alerts carry a `runbook_url` that links to a section of this manual
(HOM-85). The table is `sections` in
`modules/taghmata/nixidy/apps/augur/victoria-metrics/_runbooks.nix`, which
maps each rule set to a heading. The upstream kube-prometheus alerts keep
their runbooks.prometheus-operator.dev links. Rule sets with a home elsewhere
point there: the backup alerts at [Monitoring](#monitoring) under Backups
(the garage-backup metadata ones at
[Garage-backup metadata restore](#garage-backup-metadata-restore-hom-251)),
SMART at [Disk health](#disk-health-smart-hom-70), end of life at
[End-of-life tracking](#end-of-life-tracking-hom-191), and the titan Incus
and ZFS alerts at
[Incus hypervisor (titan) & disk limits](#incus-hypervisor-titan-disk-limits).
The sections below cover the rest. The `victoria-metrics-shadow` check fails
when a critical alert has no `runbook_url`, or when a link or a
`docs/manual.md "<section>"` citation names no unique heading. So rename a
heading only together with the table, and never reuse a heading's text.

### Host availability alerts

`ClanNodeTargetDown`, `CerberusTargetDown`: the scrape of `<host>:9100`
(node_exporter) has failed for 5 minutes (3 on cerberus). In order:

1. Is the host up? Try ssh, or look at its console.
2. Run `systemctl status prometheus-node-exporter` on it.
3. Does its firewall still admit the cluster node the VMAgent pod runs on
   (`modules/rites/node-exporter.nix`)?

`ClanNodeTargetAbsent`, `CerberusTargetAbsent`: VMAgent has no target for
`job=<host>-node` at all. Check `VMStaticScrape <host>-node` in
`observability` (`_scrapes.nix`).

For an off-site host, the scrape goes through servitor's proxy; see
[Off-site metrics (HOM-11)](#off-site-metrics-hom-11).

Cerberus also has its own disk and unit alerts:
- `CerberusFilesystemAlmostFull`: above 95%, where Postgres, Forgejo and the
  nix daemon start failing writes.
- `CerberusFilesystemHighUsage` and `CerberusFilesystemSpaceFillingUp`:
  look first at nix store/gc margins, runner workspaces and `/var/lib`
  container volumes.
- `CerberusSystemdUnitFailed`: read the unit's journal, fix it, then
  `systemctl reset-failed <unit>`.
- `CerberusMemoryPressure`: under 10% of memory available for 15 minutes.

### Blocky alerts

Blocky runs on cerberus, ryza and servitor. Each serves metrics through
`blocky-metrics-proxy` on :4001 (`modules/rites/blocky.nix`).

- `BlockyAllInstancesDown` (critical): no resolver was scraped for 2 minutes.
  First tell "no DNS" apart from "no scrape": run
  `dig @192.168.1.105 example.org` from a LAN machine.
  - If DNS fails, restart `blocky` on the resolvers.
  - If DNS works, the scrape path is broken: the proxy, the firewall
    (`metricsProxy.sources`) or VMAgent.
- `BlockyInstanceDown`: one resolver is gone. Clients fail over, so DNS
  still works, but redundancy is lost. Check
  `systemctl status blocky blocky-metrics-proxy` on the host. If
  `dig @<host>` answers, the proxy or the firewall is at fault, not DNS.
- `BlockyBlockingDisabled`: re-enable blocking with
  `curl -X GET http://127.0.0.1:4000/api/blocking/enable` on the host, or
  restart `blocky.service`.
- `BlockyDenylist*TooSmall` and `BlockyDenylist*Missing`: a list failed to
  download or parse. Read `journalctl -u blocky` and check
  `blocky_failed_downloads_total`. For nrd, also check `blocky-nrd.service`,
  which converts the list into `/var/lib/blocky-nrd`.
- `BlockyHelperUnitFailed`: if `blocky-nrd` fails, the nrd list goes stale
  (the previous file is kept). `blocky-querylog-watchdog` fails on purpose
  when Postgres refuses Blocky's login. Fix the cause, then run
  `systemctl reset-failed <unit>`.

### etcd alerts

etcd is scraped on :2381 of every `role=control-plane` node, as `job=etcd`. The `etcd_on` helper and
the member checks are in
[Phase 1 — Health, backups and workload quiesce (30–45 min)](#phase-1-health-backups-and-workload-quiesce-30-45-min):
`etcd member list -w table`, `etcd endpoint status --cluster -w table` and
`etcd endpoint health --cluster`.

- `etcdNoLeader` (critical): a member has had no leader for a minute. This
  usually means an etcd outage or a network partition, and the apiserver may
  already be failing. Run `endpoint health`, then `journalctl -u rke2-server`
  on that node.
- `etcdMembersDown`: a member is not scraped. Quorum survives one member
  down, but not two. Check `kubectl --context default get nodes`,
  `endpoint health`, and `journalctl -u rke2-server` on the node.
- `etcdHighFsyncDurations` (warning above 0.5 s p99, critical above 1 s) and
  `etcdHighCommitDurations`: the datastore disk cannot keep up. Check
  `iostat`, SMART ([Disk health](#disk-health-smart-hom-70)) and what else
  writes there. The CI slots on luna, sol and terra are a known cause; see
  [The fsync sampler](#the-fsync-sampler).
- `etcdHighNumberOfLeaderChanges`: correlate the elections with node load
  and the fsync alerts.
- `etcdBackendQuotaLowSpace` (critical, 95%) and `etcdDatabaseQuotaLowSpace`
  (80%): at the quota, writes stop and the cluster freezes. Defragment
  (`etcdctl defrag`), or raise the quota.

For a lost quorum or a restore, see
[Etcd restore path and break-glass (HOM-162)](#etcd-restore-path-and-break-glass-hom-162).

### Garage alerts

Two Garage clusters run in namespace `garage-operator`, with 3 nodes each and
replication factor 3:

- **garage-main** keeps data and metadata on `local-path`
  (`/mnt/storage/garage`).
- **garage-backup** keeps data on the NAS (`synology-nfs`) and metadata on
  `local-path`.

Inside one of a cluster's pods, `garage status` shows the nodes. The alerts
carry `garage_cluster`.

- `GarageClusterUnavailable`: quorum is lost, and reads and writes are
  refused.
- `GarageStorageNodesMissing` and `GaragePartitionsWithoutQuorum`: fewer
  nodes are connected or OK than the replication factor. Find the missing
  pod: `kubectl --context default -n garage-operator get pods -o wide`.
- `GarageClusterUnhealthy` and `GaragePartitionsUnderReplicated`: the
  cluster still serves, but it is one node loss away from losing quorum.
- `GarageTargetDown` and `GarageClusterNotScraped`: the admin endpoint
  (:3903) of a pod does not answer, or fewer than 3 targets exist.
- `GarageDiskAlmostFull` (95%) and `GarageDiskCapacityHigh` (85%): writes
  start failing, and a full metadata volume takes the node out of the
  cluster. On garage-main, `/mnt/storage` is shared with CNPG, Longhorn, the
  slot images and swap (`CNPGStorageDiskLow`).
- `GarageBlockResyncErrors` and `GarageResyncQueueStalled`: blocks fail to
  resync. Check the node's log and its disk.
- `GarageBucketQuotaNearing`: the sccache buckets are near their size quota.
- `GarageDataMarkerMissing`: the `garage-marker` file is gone from a live
  data directory. On 2026-11-07, hand-deleted blocks went unnoticed until a
  restart crashlooped. **Do not restart the node.** Restore the marker
  first, then run `garage repair --yes blocks`.
- `GarageBlockCountDivergence` and `GarageBlockCensusIncomplete`: the block
  census (the `*-block-census` workloads) shows nodes holding different
  block counts, or it has not scanned within an hour.

Keys and buckets: [Garage keys](#garage-keys).

### CNPG alerts

Read the cluster state first:
`kubectl cnpg status <cluster> -n <namespace> --context default`. The
`--context` flag goes after the plugin name.

- `CNPGWalHuge` (critical, above 8 GiB) and `CNPGWalLarge` (above 2 GiB):
  pg_wal is keeping WAL it should recycle. The cause is failing archiving,
  or a replication slot whose standby is gone. On the primary, run
  `SELECT slot_name, active, pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) FROM pg_replication_slots`.
  On `local-path-cnpg`, nothing caps the directory, so it grows into
  `/mnt/storage`.
- `CNPGReplicationSlotInactive`: a standby is not streaming. Is that
  instance down, Pending or re-cloning? Nothing bounds the WAL a slot holds.
- `CNPGWalArchivingFailing` and `CNPGWalArchiveBacklog`: Barman to
  garage-backup is failing or is too slow. Look at `Last Failed WAL` in the
  status and the `plugin-barman-cloud` sidecar's log. Then check
  `GarageClusterUnavailable` and the ObjectStore credentials.
- `CNPGBackupTooOld`: no base backup in 36 hours. Run
  `kubectl --context default -n <namespace> get scheduledbackups,backups.postgresql.cnpg.io`.
- `CNPGStorageDiskCritical` (critical, under 10% free) and
  `CNPGStorageDiskLow` (under 20%): `/mnt/storage` on the node holds
  local-path-cnpg, Garage-main, Longhorn replicas, the slot images and swap.
  When it fills, Postgres PANICs on a full pg_wal. Look for a growing
  pg_wal first: run `sudo du -sh /mnt/storage/*` on the node.
- `CNPGLocalPathVolumePending`: the PVC can't be provisioned. Read the
  reason in
  `kubectl --context default -n local-path-storage logs deploy/local-path-provisioner`.
  `config doesn't contain node` means the instance was scheduled outside
  terra, luna and sol.

Background: [CNPG on local-path (HOM-138)](#cnpg-on-local-path-hom-138).

### CNPG restore tests (HOM-174)

A CronJob per database (namespace `restore-tests`, on lucius) restores the
newest garage-backup backup into a throwaway Cluster `rt-<name>`, checks the
backup's age, row counts and newest rows, and deletes the Cluster. The list is
`apps/datavault/restore-tests/_databases.nix`; the program is
`services/cnpg-restore-test`. It can't write to the backups: its S3 keys are
read-only, and the throwaway has no WAL archiver. Its volumes
(`local-path-restore-test`, `/var/lib/restore-tests`) go with it.

**Last verified restore**, per database:
`kubectl --context taghmata-ro -n restore-tests get cronjobs -o custom-columns=NAME:.metadata.name,SUSPEND:.spec.suspend,LAST_SUCCESS:.status.lastSuccessfulTime`

**Run one by hand.** This works for a suspended test too, and counts as a success:

```bash
kubectl --context default -n restore-tests create job pilot-manual-1 --from=cronjob/restore-test-pilot
# Repeats until the pod has started; Ctrl-C if it never does.
until kubectl --context default -n restore-tests logs -f job/pilot-manual-1 -c test; do sleep 5; done
```

The last line is `PASSED` or `FAILED` with every reason. The Job disappears 15
minutes after it ends; its log stays in VictoriaLogs. **Read that line**: no alert
reports a failed manual run if the last scheduled one succeeded. Afterwards nothing may be
left: `kubectl --context default -n restore-tests get clusters.postgresql.cnpg.io,pvc`
and `kubectl --context taghmata-ro get pv | grep restore-tests` are empty.

- `already exists` or `exceeded quota`: another test is running, or a killed one
  is waiting for its Job's TTL (15 minutes after the Job ends, at most 1 h 15 min
  after its start). The program never deletes a Cluster it did not create.
- `did not finish`: read `kubectl --context taghmata-ro -n restore-tests get events`.
  A Pending pod means lucius is down or full. Otherwise read the log of the
  `rt-<name>-1-full-recovery` pod in VictoriaLogs.
- `GiB free`: lucius's root disk has less than the test's `minFreeGiB`. Nothing
  was created.
- `the newest backup is ... old`: see `CNPGBackupTooOld` in "CNPG alerts".

**What a pass does not prove.** Only the base backup's age is checked, so a pass
doesn't prove that the WAL archived after it is intact, or that a restore to a
later point in time works.

**Alerts.** `CNPGRestoreTestFailed`: the last scheduled run did not succeed.
`CNPGRestoreTestOverdue`: no success for 15 days. `CNPGRestoreTestMissing`: the
CronJob is gone. A suspended test alerts on neither of the first two; after
`suspend = false` it has 8 days for its first run.
`CNPGRestoreTestSuspended`: suspended for more than 30 days, repeated weekly.
Switch it on, or move it to `exempt`.

**Add a database.** Move its line from `exempt` to `tests` in `_databases.nix`,
with the tables to count and the volume size, render, and run it by hand before `suspend = false`.

**New image.** From the commit that will be merged, with the Zot `ci` user (as in
"Upgrading davical-go"):

```bash
(
  set +x; set -euo pipefail; umask 077
  tmp=$(mktemp -d); trap 'rm -rf -- "$tmp"' EXIT
  sops decrypt --input-type yaml \
    --extract '["spec"]["secretTemplates"][0]["stringData"]["password"]' \
    vars/shared/zot-push-auth/zot-push-auth/value \
    | skopeo login --authfile "$tmp/auth.json" --username ci --password-stdin zot.noosphere.uk
  version=$(nix eval --raw .#cnpg-restore-test.version)
  ref=docker://zot.noosphere.uk/homelab/cnpg-restore-test:$version
  skopeo copy --preserve-digests --dest-authfile "$tmp/auth.json" \
    "oci:$(nix build --no-link --print-out-paths .#cnpg-restore-test-image):$version" "$ref"
  printf 'sha256:%s\n' "$(skopeo inspect --authfile "$tmp/auth.json" --raw "$ref" | sha256sum | cut -d' ' -f1)"
)
```

The image is an OCI layout, so its digest is known before the push:
`jq -r '.manifests[0].digest' <image>/index.json`. The printed digest must be
the one pinned in `apps/datavault/restore-tests/default.nix`.

### VictoriaMetrics self-monitoring

Everything runs in namespace `observability`, and VMSingle and VictoriaLogs
run on lucius. These alerts watch the alerting path itself, so a quiet phone
proves nothing while they fire.

- `VictoriaMetricsProberDown`, `VictoriaMetricsProberAbsent` and
  `VictoriaMetricsProberHeartbeatFailing`: the independent prober posts the
  30 s Watchdog to VMAlertmanager. If that stops, the hosted healthchecks.io
  **VictoriaMetrics Watchdog** pages after 5 minutes of silence. Check the
  prober's Deployment, Service and VMServiceScrape.
- `VMSingleReadOnlyMode` and `VMSingleNotIngestingSamples`: VMSingle stopped
  taking writes. Free space on `/mnt/victoria-metrics` fell below 5 GiB, or
  the filesystem remounted read-only. Also check VMAgent's remoteWrite
  errors and the NetworkPolicy. `VMSingleLowFreeDiskSpace` warns at 8 GiB.
- `LuciusDataDiskAlmostFull` (90%), `LuciusDataDiskHighUsage` (80%) and
  `LuciusDataDiskReadOnly` (ext4 `errors=remount-ro`): these cover
  `/mnt/victoria-metrics` and `/mnt/victoria-logs`
  (`machines/lucius/data-disks.nix`). Grow the volume (`vmdata` or `vldata`
  in `machines/titan/instances.nix`) rather than shortening retention.
- `VMAgentRemoteWriteErrors` and `VMAgentRemoteWriteQueueHigh`: VMAgent
  can't push to VMSingle, and its 1 GiB on-disk queue is filling. When the
  queue is full, the oldest samples are dropped.
- `VMAgentConfigReloadFailed` and `VMAlertConfigReloadFailed`: a scrape or
  rule change did not load. Read the pod's log.
- `VMAlertRuleEvaluationErrors`, `VMAlertNotifiersSendingErrors` and
  `VMAlertRuleGroupIterationMissed`: rules fail to evaluate, or alerts can't
  reach VMAlertmanager.
- `VictoriaMetricsOperatorDown`: the operator's admission webhook fails
  closed, so VM CR updates are blocked until it is back. Its warnings are
  `VictoriaMetricsOperatorReconcileErrors`, `VictoriaMetricsOperatorLogErrors`
  and `VictoriaMetricsOperatorHighQueueDepth`.
- `VictoriaMetricsBackupOverdue` (no success in 26 h) and
  `VictoriaMetricsBackupJobFailed`: these watch CronJob
  `victoria-metrics-backup`, which runs nightly at 03:30 UTC. Read the logs
  of `gc-stale-snapshots` and `vmbackup-latest`.
- The weekly rotation `victoria-metrics-backup-weekly` runs on Sundays at
  04:30 UTC. Its alerts are `VictoriaMetricsBackupWeekly*`.

### Capacity alerts

- `KubeContainerOOMKilled`: the container hit its memory limit. Run
  `kubectl --context default -n <ns> describe pod <pod>` (Last State,
  limits) and `logs <pod> -c <container> --previous`. Then raise the limit or
  fix the leak.
- `KubePodPressureEvicted`: the kubelet evicted the pod under node pressure.
  This is not the descheduler. The alert resolves on its own after an hour,
  but the Failed pod object stays until you delete it. Find the node, check
  `describe node` and `kubectl --context default top nodes`, then delete the
  pod so its controller reschedules it.
- `KubeNodeMemoryPressure`: the kubelet reports MemoryPressure and is
  evicting pods. `KubeNodeMemoryOverAllocatable`: the node uses more memory
  than its allocatable, so the kubelet evicts or the kernel OOM-kills
  whatever the requests say. Check `describe node`, `top nodes` and
  `top pods -A --sort-by=memory`. Move workload off the node, or lower
  requests and limits elsewhere. See also
  [Scheduler scoring (request headroom)](#scheduler-scoring-request-headroom).
- `KubeAPIServerGCPressure`: the apiserver is at GOMEMLIMIT and its GC is
  busy. Compare watch payloads (`apiserver_watch_events_sizes_sum`) and the
  node's memory headroom before you change the limit.
- `NodeFilesystemFullIn4Days`, `ClanNodeFilesystemSpaceFillingUp`: a
  filesystem is predicted to fill. Run
  `du -xh --max-depth=2 <mountpoint> | sort -h | tail` on the host. The usual
  suspects are nix store/gc margins, logs, runner workspaces, container
  volumes and model caches.
- `NodeBootSpaceLow`: `/boot` is under 25% free. Old generations' kernels
  fill it, and a full `/boot` makes `switch-to-configuration` fail. Run
  `bootctl list`, remove old generations, and keep at least two good ones.

### Argo CD alerts

From `argocd_app_info` and `argocd_app_sync_total`, scraped from the
application controller (HOM-85). They replace argocd-notifications: the same
phone route, silences and runbook links as every other alert.

- `ArgoCDAppSyncFailed`: a sync failed in the last 30 minutes. Read why, fix the
  manifest in the repo, merge, and check that the next sync succeeds:

  ```sh
  kubectl --context default -n argocd get application <app> -o jsonpath='{.status.operationState.message}'
  ```
- `ArgoCDAppUnhealthy`: Degraded or Missing for 15 minutes. Open the
  application in Argo CD, find the red resource, and read its events.
- `ArgoCDAppOutOfSync`: out of sync for an hour. An application with manual sync
  waits for the owner's sync. An automatic one is either failing (see above) or
  has `selfHeal: false` and was changed by hand.
- `ArgoCDAppsSyncUnknown`: Argo CD can't compare with git for 30 minutes.
  Usually the internet or the git host is down, and it clears by itself.
- `ArgoCDMetricsAbsent`: the controller isn't scraped, so the alerts above can't
  fire.

### Descheduler alerts

The descheduler runs every 30 minutes. Each run evicts at most 5 pods, and at
most 3 per node.

- `DeschedulerEvictionSpike`: more than 10 evictions in an hour means
  back-to-back saturated passes. Run
  `kubectl --context default -n descheduler logs deploy/descheduler | grep 'Evicted pods'`,
  and check node memory headroom.
- `DeschedulerEvictionFailures`: the eviction API refused a pod. The reason
  is usually a PodDisruptionBudget; `grep -i 'Error evicting'` in the same
  log shows it.
- `DeschedulerNotRunning`: the descheduler is not scraped, so the two alerts
  above can't fire. Run
  `kubectl --context default -n descheduler get deploy,po`.

The kill switch is
`kubectl --context default -n descheduler scale deploy/descheduler --replicas=0`.

### Exportarr alerts (HOM-268)

Exportarr v2.3.0 (`ghcr.io/onedr0p/exportarr`, pinned by digest in
`apps/munitorum/yarr/_exportarr`) runs as one small Deployment per app in
`yarr`: `exportarr-sonarr`, `-radarr`, `-lidarr`, `-prowlarr`, `-sabnzbd`.
`VMServiceScrape exportarr` in `observability` scrapes them every 60s as
`job="exportarr"`, with `app` naming the app. The exporters read the same
`arr-api-keys` Secret as the apps and roll on its checksum (HOM-220).
Bazarr is not exported: its API key is in no Secret (it lives only in its
config.yaml), so adding it takes a prompted clan var holding that key plus
one more exporter.

v2.3.0 returns HTTP 500 for the whole scrape when it cannot reach the app,
so `up == 0` means the exporter pod is down **or** the app is unreachable.

- `ExportarrDown`: the scrape has failed for 15 minutes. Check
  `kubectl --context default -n yarr get pods -l app=exportarr-<app>` and the
  app's own pod, then `kubectl --context default -n yarr logs deploy/exportarr-<app>`.
- `ArrHealthIssues`: the app reports health issues. Open its System > Status
  page to read them. Indexer health sources are excluded: those page once via
  `ProwlarrIndexerUnavailable`. So is "Allowed Hosts is not configured", a setup
  hint that is always on until it is set in the app's General settings.
- `ProwlarrIndexerUnavailable`: Prowlarr marked an indexer unavailable after
  repeated errors. Check the indexer's site and credentials.
- `SabnzbdQueueStalled`: items queued, 0 B/s for 30 minutes, not paused. Check
  the Usenet servers (Settings > Servers) and the host's network.
- `ArrRootFolderLowSpace`: a root folder is under 500 GiB free. The root
  folders sit on the manjaca NFS share (`/volume1/data`), which no
  node-exporter or PVC alert covers; every app shares its free space. Clean up
  or grow the share before downloads fail.

### Site probe alerts (HOM-72)

A blackbox exporter (Deployment `blackbox-exporter` in `observability`) asks
every site for a page every 30 seconds. A site is up when its certificate
verifies and it answers 2xx, 3xx, 401 or 403. Redirects are not followed.
Everything is in
`modules/taghmata/nixidy/apps/augur/victoria-metrics/_probes.nix`:

- `site-lan`: the host of every Ingress in the cluster, through the LAN's
  Traefik. The list is derived, so a new Ingress is probed by itself. A host
  that can't pass goes in `excluded`, with the reason; one that only answers on
  another path goes in `paths`.
- `site-public`: what the VPS serves to the internet, asked for at the VPS's
  own address. Pangolin's public resources are not in this repo, so
  `publicSites` is kept by hand: add a host there when you publish one.
- `site-cerberus`: what cerberus's Caddy serves (`*.ugalabugala.org`): Plex,
  Audiobookshelf, Home Assistant, Immich, Vaultwarden, Forgejo and others. Add a
  new vhost to `cerberusSites`, or to `cerberusUnprobed` when it only forwards
  to the cluster; the check `homelab-dashboard-coverage` fails until you do.

The probe runs at home, so it can't see a break between the internet and the VPS.

- `SiteDown`: one site has failed for 5 minutes. Open it, then look at its
  pods, Service and Ingress. To see what the probe sees:

  ```sh
  curl -sS -o /dev/null -w '%{http_code}\n' https://<site>/
  ```
- `SitesMostlyDown` (critical): over a quarter of the sites fail together.
  Check Traefik (`kubectl --context taghmata-ro -n kube-system get pods -l app.kubernetes.io/name=rke2-traefik`),
  its address 192.168.1.251, cluster DNS, and whether a node is down. While it
  fires, `SiteDown` stays off the phone; Alertmanager lists the sites.
- `CerberusSiteDown`: one site on cerberus has failed for 5 minutes. Check its
  service there. If all are listed, check that cerberus is up and then
  `systemctl status caddy` on it. An outage of ntfy itself can't reach the phone,
  because alerts go through it.
- `PublicSiteDown`: the VPS doesn't serve a public site. If all of them are
  listed, check our internet connection first, then the VPS. If only one is,
  check its service: Pangolin for `ugalabugala.org`, Synapse for
  `matrix.ugalabugala.org`.
- `SiteCertificateExpiring` (under 14 days) and `SiteCertificateExpiresSoon`
  (critical, under 3 days): the renewal is failing. For a cluster site, run
  `kubectl --context taghmata-ro get certificate,certificaterequest -A` and
  read the events of the one that isn't ready. For a site on cerberus, read
  `journalctl -u caddy` there. For a site on the VPS, read
  `journalctl -u traefik` on cypramundi. Once a certificate has expired, the
  probe fails and `SiteDown` takes over.
- `SiteProbesMissing`: some sites report no result for 10 minutes, so the
  alerts above can't fire for them. Check the exporter's pod, then
  `VMProbe site-lan`, `site-cerberus` and `site-public` in `observability`.

## End-of-life tracking (HOM-191)

When a version we run reaches its end of life, it stops getting security fixes. The `vm-end-of-life` VMRule warns 90 days before that date and turns critical 30 days before. The dates come from [endoflife.date](https://endoflife.date). They are fetched by hand into a committed file, and the rules are rendered with fixed dates. Nothing in the cluster fetches anything.

**The pieces:**

- `modules/cartographa/_eol.nix` holds what the repo cannot derive. It also lists the products, with each one's endoflife.date slug and what to do when it runs out.
- `modules/cartographa/_eol-dates.json` holds every release of every product, as fetched. `nix run .#eol-dates` writes it (`rituals/eol-dates`, stdlib Go).
- `modules/taghmata/nixidy/apps/augur/victoria-metrics/_end-of-life.nix` builds the inventory and the rules.
- `modules/rites/end-of-life.nix` holds the NixOS assertions. The `base` role imports it.

**Where each version comes from:**

| Product | Version from |
|---|---|
| Kubernetes, for RKE2 | `modules/taghmata/rke2/_version.nix`. endoflife.date has no RKE2, so the upstream Kubernetes dates of the same minor stand in |
| NixOS | `flake.lock`: the ref of the `nixpkgs` input. `nixos-unstable` is rolling, with no date. A `nixos-YY.MM` branch is tracked |
| PostgreSQL, CNPG | The `imageName` tag of every `postgresql.cnpg.io` Cluster in the render, so a new Cluster is covered without being listed |
| PostgreSQL and Forgejo on hosts | `hosts` in `_eol.nix`. The assertion fails the host's eval when this is wrong |
| Longhorn, cert-manager, Forgejo (cluster) | The chart's `app.kubernetes.io/version` label in the render, for the charts named in `charts` |
| Argo CD | `argo-cd` in `_eol.nix`. RKE2 installs it, so it is not in the render. The assertion checks `chart` against `services.rke2.autoDeployCharts.argo-cd`. `cycle` is the minor of that chart's appVersion |
| Calico, Traefik | `rke2Bundled` in `_eol.nix`, recorded from the live cluster for the RKE2 minor in `rke2` |

**Not tracked** (`untracked` in `_eol.nix`, each with its reason): the
CloudNativePG operator, Home Assistant and Immich are not on endoflife.date.
Proxmox VE, Proxmox Backup Server and Synology DSM are versions that are not in
the repo. To track one of these, record its version by hand: add a product and
an entry, and remove it from `untracked`.

**Alerts:**

| Alert | Severity | Meaning |
|---|---|---|
| `EndOfLifeApproaching` | warning (phone) | The end-of-life date is 30 to 90 days away |
| `EndOfLifeImminent` | critical | The date is under 30 days away, or past. It also fires for a cycle endoflife.date marks as ended without a date |
| `EndOfLifeDateMissing` | warning (phone) | A running cycle has no entry in the dates file. CI fails on this before it can reach the cluster |
| `EndOfLifeDatesStale` | warning (phone) | The dates file is over 60 days old (`staleAfterDays`) |

Each alert names the product, the cycle, where it runs, the date, the newest release in the cycle and what to do. Every alert of a name goes out as one ntfy notification, grouped by `alertname`. It is sent again when the list changes, and otherwise every 24 hours for critical and every 7 days for warnings. Many current cycles have no date yet (`"eol": null`). endoflife.date adds one when the next release ships, so those cycles alert only after a later fetch picks the date up. That is what `EndOfLifeDatesStale` is for.

**Refreshing the dates**, after a bump or when `EndOfLifeDatesStale` fires:

```sh
nix run .#eol-dates        # every slug in _eol.nix, into _eol-dates.json
nix run .#render-prod
git add modules/cartographa/_eol-dates.json modules/noosphere/taghmata/nixidy/manifests/prod/victoria-metrics/VMRule-vm-end-of-life.yaml
```

The fetch writes nothing if any product fails.

**When a check fails:**

- `checks.end-of-life-coverage` lists each cycle with no date and the reason. Usually the fix is to refetch. A cycle endoflife.date does not list yet stays missing until it does.
- A host stops evaluating with `end-of-life: <host> runs <product> <version>` after a version moves: a Postgres major, a `pkgs.forgejo` minor (a flake bump can do this), or the Argo CD chart. The message names the one line to change in `_eol.nix`. Then refetch, render and commit.
- After an RKE2 minor bump, Calico and Traefik are missing until they are re-recorded. Read the bundled versions and set `rke2Bundled` to the new minor and versions:

```sh
KUBECONFIG=/etc/kube/omnissiah.yaml kubectl --context taghmata-ro get pods -A \
  -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' \
  | sort -u | grep -E 'calico-node|traefik'
```

**When an alert fires**, upgrade to a supported cycle using the product's own runbook:

- **RKE2:** one minor per step, control plane first, node by node (`_version.nix`).
- **Postgres:** a major upgrade is a planned migration with a fresh backup, never a routine deploy.
- **Forgejo:** prefer an LTS. The cluster chart and cerberus's `pkgs.forgejo` move separately.

**Tests.** `checks.end-of-life-coverage`
(`modules/manufactorum/end-of-life-checks.nix`) runs the guard on the committed
render, then on mutants that must fail:

- a product never fetched;
- the running cycle removed;
- bundled versions recorded for another RKE2 minor;
- a new Postgres major;
- a Cluster without an image;
- a new host cycle;
- a new chart cycle.

It also checks the inputs the inventory must refuse: an empty untracked reason, a chart rendered nowhere, a chart with two app versions, and an unknown nixpkgs ref. `victoria-metrics-shadow` runs a vmalert-tool unit test of the generator on fixture dates around its 2000-01-01 clock (`modules/manufactorum/_end-of-life-fixture.nix`), and the amtool tests of the two routes.

## Working with it

```sh
clan machines update <machine>          # deploy
clan vars generate <machine>            # create missing secrets
nix build .#checks.x86_64-linux.<machine>
nix fmt
```

`checks` contains every NixOS machine for the system, so new machines are
built by CI without being listed anywhere.

### Comparing machine builds (drv-compare)

`rituals/drv-compare.sh <base-ref> [<head-ref>]` compares every machine's
toplevel drvPath between two commits (head defaults to HEAD; both refs are
evaluated as `git+file://…?rev=<sha>`, so an uncommitted flake.lock cannot
leak in). One line per machine (`same` / `DIFF` / `eval-failed:<ref>`), then
for each DIFF the first ~40 lines of `nix-diff`. Exit 0 all same, 1 any DIFF,
2 any eval failure. `--hosts a,b` limits it; `--quiet` prints only the
summary; `--json` emits a summary for CI.

Use it for refactors and "should not change any machine" PRs, and before a
host change to confirm every other host's toplevel drvPath is unchanged
(that is also the check the owner runs by hand). It only evaluates: it never
builds, and it never touches the working tree.

Reading `nix-diff` output: each `-` line is the base derivation, each `+` the
head. The two `- / +` paths at the top are the toplevel `.drv`s themselves;
the tree below descends into whichever inputs differ, ending at a "The set of
input derivation names do not match" or an environment diff. One small host
change cascades: turning off NetworkManager on mars also dropped
`wpa_supplicant`, `modemmanager` and `wireless-regdb` from the closure, so a
diff is the change *and* everything it pulled in. Look for the first
name-level mismatch (the `-`/`+` list of inputs) — that is usually the root
cause; the lower layers are its consequences.

### Editor: nixd

nixd evaluates this flake and offers completion, hover docs and
go-to-definition for nixpkgs and for the NixOS, Home Manager and flake-parts
options, ours included (`services.imperium.*`, `noosphere.*`, `magos.*`).
The option sets come from `modules/manufactorum/_nixd.nix`:

- **NixOS:** every machine's options merged, since each module declares its
  options only on the machines that import it.
- **Home Manager:** every user's options on every machine.
- **flake-parts:** the `debug` output (`debug = true` in `flake.nix`).

helix picks it up from `.helix/languages.toml`. Its nixd comes from the magos
helix wrapper, or from the dev shell. Any other editor gives nixd the same
`nixd` settings, with the expressions evaluated from the repository root.

- **First completion is slow:** the evaluation takes a few seconds and about
  900 MB. Restart the server (`:lsp-restart` in helix) after changing an
  option declaration.
- **Where go-to-definition lands:** our own options jump into this checkout.
  magos and other inputs jump to their locked copy in `/nix/store`.
  Options inside a submodule (`profiles.<name>.*`) also jump to the store
  copy.
- **Fallback:** `nix repl`, `:lf .`, then tab-complete
  `nixosConfigurations.<machine>.config.`.

### Local inference (Strata)

`nixosModules.strata` (`modules/rites/strata/default.nix`) exposes
`services.imperium.strata`. It builds the pinned CUDA engine and Python API
server once per CUDA target and runs a `strata.service` user unit, restricted
to the configured account. Importing the module alone enables nothing.

| Host | Model | GPU | CUDA target | Context | Idle unload |
|---|---|---|---|---|---|
| `phalanx` | Flash-Next IQ3_XXS | 1 | 8.6 | 262144 | 3600 seconds |
| `enginseer` | Flash-Next Coder IQ1_M | 0 | 8.9 | 32768 | 900 seconds |

Host choices live in `machines/<host>/strata.nix`. Phalanx retains its existing
model ID, paths and measured tuning. Enginseer's Coder configuration is a
starting point, not a measured performance or memory-fit guarantee.

```nix
imports = [self.nixosModules.strata];
nixpkgs.config.cudaCapabilities = ["8.9"];
services.imperium.strata = {
  enable = true;
  user = "apetrovic";
  family = "coder"; # defaults to IQ1_M; qwen defaults to IQ3_XXS
  gpu = 0;
  maxContext = 32768;
  idleUnload = 900;
};
```

Other knobs include `quant`, `modelName`, `port`, `dataDir`, `pack`, `native`,
`ple`, `mtp`, `expertProfile`, `kvResident`, `kvType`, `prefill`, `specTokens`,
`lazy`, `minFreeVramMiB` and `extraArgs`. Coder selects its own expert profile;
the full-model profile must not be reused for its pruned expert layout.

**Prepare model data before deploying to a new host.** Nix does not download
weights or prepare packs. Use a writable checkout of the Strata version pinned
in `flake.nix`, following its source-install instructions. For enginseer,
run its setup as `apetrovic` with:

```sh
./setup.sh --setup --family coder --model IQ1_M \
  --data-dir /home/apetrovic/models/strata-data \
  --context 32768 --vision no --no-start
```

The expected data layout is `packs/coder-iq1_m/` (including `tokenizer/`),
`models/coder-IQ1_M/Qwen3.8-Flash-Next-GSQ-RCO-IQ1_M-0000{1,2}-of-00002.gguf`,
and `mtp/rt/` beneath that data directory. Setup may reuse files elsewhere;
override the module's paths if its prepared files are not in this layout.
Upstream setup pins model revisions independently of the engine release;
its Coder weights may predate the latest model-card benchmark.

After preparation, deploy with `clan machines update <host>`. The user service
uses Nix-built binaries, not setup's generated launch script. Its lazy API is
at `http://127.0.0.1:8000/v1`; no firewall port is opened. Configure clients
with the advertised ID: `qwen3.8-flash-next-iq3_xxs` on phalanx or
`qwen3.8-flash-next-coder-iq1_m` on enginseer.

As the configured user:

```sh
systemctl --user status strata
journalctl --user -u strata
curl http://127.0.0.1:8000/v1/models
```

The generated config is linked into `~/.local/state/strata`, where the server
also writes settings and logs. On a machine with an ephemeral root the module
persists `.config/strata` and `.local/state/strata` for the configured user.
The model data is not the module's to keep: `models` is persisted for
`apetrovic` by `modules/users/apetrovic/_persistence.nix`, and another user or a custom
`dataDir` needs its own entry. To update the
engine, change the Strata input and its matching llama.cpp pin together.

### Karakeep AI tagging (HOM-122)

Karakeep tags new bookmarks with phalanx's models. It calls
`http://<phalanx>:8002/v1`, a Caddy proxy in `machines/phalanx/llama-swap.nix`
that passes only `POST /v1/chat/completions` to llama-swap. The firewall
admits only the cluster nodes, so any pod can use it, but nothing else on the
LAN can. There is no key: `OPENAI_API_KEY=unused` only switches tagging on.

- **Models:** Qwen4 for text, NemoChonk-Nano for pictures (Qwen4 runs without
  the vision encoder). The ids in the Karakeep app must match
  `machines/phalanx/strata.nix`.
- **Only one model is loaded at a time.** A new bookmark can unload the model
  another session is using. llama-swap lets a running request finish first, and
  the session's next request loads its model again (40-80 s).
- **Phalanx off or asleep:** the job is tried 4 times within minutes, then
  given up. Tag those later in the admin page's background jobs, under
  Inference jobs, with "Regenerate AI tags for failed bookmarks". Existing
  bookmarks need "Regenerate AI tags for all bookmarks" once.
- **Check from phalanx:** `curl -i localhost:8002/v1/models` must answer 404.

### Hermes coder profile (ryza → stygies)

The ryza gateway serves `coder` only after a host key is pinned. Its terminal
tools run over SSH as `hermes` in `~/personal` on stygies (layout and its
one-time migration: [Hermes workspaces on stygies](#hermes-workspaces-on-stygies)).
The `coder` profile can schedule prompt jobs using those same terminal tools.
Cron cannot run scripts, poll monitor URLs, or set a job workdir on ryza.
Results and failure notices stay local or return to the job's origin: a local
chat in `coder` or its routed Matrix room. An origin-less job saves its
output locally; cron never falls back to another room or profile.

1. Generate `hermes-stygies-ssh` on ryza with
   `clan vars generate ryza --generator hermes-stygies-ssh`. Stygies needs only
   the generated public half.
2. Install stygies. ryza pins its host key automatically from stygies's
   `openssh` clan var (`services.imperium.hermes.stygies.knownHosts`). Until
   that var exists the pin is empty, which leaves the private key root-only
   and disables the coder profile and its Matrix routes without deleting
   existing profile data.
3. Create one Matrix room per project and invite the existing bot. Under
   `projects` in `machines/ryza/_coder-projects.nix`, add the repo basename
   with `forge = "cerberus"` or `forge = "noosphere"` and `room = "!…"`, using
   the room's internal ID, not an alias. For a repo not owned by `manjo`, add
   `owner = "<user or org>"`; Hermes forks it to `hermes/<repo>` and opens PRs
   into `<owner>/<repo>`. A `noosphere` project is a Nix
   evaluation error until `forges.noosphere.botEnabled` is `true` (see
   [Hermes on noosphere Forgejo](#hermes-on-noosphere-forgejo)). Ryza uses this map for Matrix routing
   and the coder prompt; Stygies uses its keys to validate app claims.
   Each room is its own conversation; start a thread per task for a fresh one.
   Two projects can't share a room, and `room = ""` is an evaluation error.
4. For an app-only project (reachable from Hermes Mobile and the desktop app,
   never from Matrix), skip the room: add the entry with `forge` (and `owner`)
   but no `room`, or `room = null`. It gets no Matrix route, the coder prompt
   lists its room as "app only", and stygies's task tools refuse a Matrix
   claim for it (`HERMES_TASK_APP_ONLY_PROJECTS`); Hermes asks you to use the
   app instead. To move it to Matrix later, create the room and add `room`.

In Hermes Mobile, pick `coder`, open one chat per task, and name the exact repo
from the coder project map. Each app chat or Matrix thread is its own task with
its own git worktree, so tasks run in parallel, several on one repo too
([Hermes task worktrees](#hermes-task-worktrees)); each needs explicit plan
approval. At the cap (`services.imperium.hermesGit.maxLiveTasks`, default 3) a
new claim is refused as `busy`, not queued: finish or clear a task first. To
release a task, say `clear task` (or `drop task`) in its chat or thread; from
anywhere else, say `clear task <task_id>` with the ID from `task-status --all`.
That is also the way out when an app task ID is lost.

On ryza as `hermes`, use `hermes -p coder model` to select a provider and
`hermes -p coder --tui` to start a session. `hermes -p coder webapp` selects the
same profile if the gateway's Webapp listener is enabled. Interactive config
changes outside Nix-managed settings survive activation.
The coder's `SOUL.md` is managed by Nix; a switch or gateway restart
overwrites edits to that file. **Deploy stygies before ryza.** On stygies as
`hermes`, first check that `task-status -- '!x:y' '$z'` succeeds. Existing chats
and threads pick up a changed SOUL or profile setting on their next turn,
history kept: the `hermes-refresh-prompts` unit runs
`hermes -p <profile> sessions refresh-prompts` once for each managed profile
(`coder`, `work`) whose SOUL or Nix settings changed, after the new file is in
place. A failure doesn't fail the deploy; it is logged
(`journalctl -u hermes-refresh-prompts`) and retried on the next switch or
gateway start. Don't reset a chat with a live task to pick up the prompt.

**App projects** need stygies paths: create them in the app with an absolute
`/home/hermes/personal/<repo>` path. Hermes resolves `~` and relative paths on ryza
(`~/personal/x` becomes `/var/lib/hermes/personal/x`), which doesn't exist on stygies.
A patched Hermes (`services.imperium.hermes.sshHostOnlyPaths`, default
`/var/lib/hermes`) runs such a project's commands in the profile's
`terminal.cwd` (`~/personal`) instead of failing every one, and logs
`ssh working directory … exists only on the Hermes host` in `agent.log`. Fix the
project's path rather than relying on that. The project path stays the base
clone; the SOUL runs a task's commands in that task's worktree
(`/home/hermes/personal/.worktrees/<repo>/<task_id>`, which the guard leaves
alone, as it does every path outside `sshHostOnlyPaths`).

Before rolling stygies back past the task worktrees change, see
[Hermes task worktrees](#hermes-task-worktrees), "Rollback".

**Kaneo login:** Use a Kaneo account with access to the project workspace.
A separate workspace member for Hermes is recommended so its edits are
attributable; an existing member account works too. From phalanx, open a
tunnel and keep the SSH session open:

```sh
ssh -o ExitOnForwardFailure=yes -L 28431:127.0.0.1:28431 root@192.168.1.45
```

On ryza, run the login as `hermes`:

```sh
sudo -iu hermes hermes -p coder mcp login kaneo --flow browser
```

Open the printed URL in a browser on phalanx and approve access. If the
tunnel is unavailable, paste the final browser redirect URL into the Hermes
login prompt. Restart `hermes-gateway` only if the tools don't appear within a
minute after login.

[Kaneo issues a 30-day access token](https://github.com/usekaneo/kaneo/blob/v2.48.0/apps/api/src/mcp/oauth.ts#L151-L161)
without a refresh token. Check `expires_at` in `mcp-tokens/kaneo.json` under the
persisted coder profile. Repeat the browser login when it expires. Until
reauthorized, Hermes tells the task's chat or thread that the board is
unreachable and keeps working without Kaneo.

**Emergency stop:** Send `/pause` in the default bot DM to hold new work
across profiles; `/pause off` resumes. Existing work is not killed. For a hard
stop, pause first, stop `hermes-gateway` on ryza, and kill the remote `hermes`
processes using the same SSH identity. Set `key` to the `terminal.ssh_key` path
from `/var/lib/hermes/.hermes/profiles/coder/config.yaml`:

```sh
sudo systemctl stop hermes-gateway
sudo -u hermes -H ssh -o BatchMode=yes -o StrictHostKeyChecking=yes \
  -i "$key" hermes@192.168.1.248 'exec pkill -KILL -u hermes'
```

The hard stop affects every process owned by `hermes` on stygies; the SSH
connection may drop. If SSH itself is unavailable, use the stygies console.
Restart the gateway and lift the pause when ready.

### Hermes task worktrees

The personal coder runs every task (one Matrix thread or one app chat) in its
own git worktree, on its own branch, with no slot or queue
(`modules/rites/_hermes-task.py` in worktree mode, launched by
`modules/rites/hermes-forgejo-bot.nix`). The work coder still uses its
per-company slots for now.

| Path on stygies | What |
| --- | --- |
| `~/personal/<repo>` | Base clone: `origin` (the `hermes/<repo>` fork) and `upstream`. App projects point here; tasks never work in it. |
| `~/personal/.worktrees/<repo>/<task_id>` | A task's worktree, created by `task-branch`, removed by `task-done` |
| `~/personal/.worktrees/.trash` | Removed worktrees on their way out, deleted after each command (outside the lock) |
| `~/personal/.worktrees/.kept` | Trees the tools would not delete, kept for you (listed by `task-status --all`) |
| `~/personal/.task-state.json` | Live tasks (JSON, replaced atomically), with `.task-lock` |

Worktrees sit beside the base clones, not inside them, so a `git clean`, a
search or a `path:` flake copy in a base clone never reaches a task.

Commands (`--follow-up` and other flags go before the origin):

- `task-claim`: `claimed`, `active` (this conversation already has a task), or
  `busy` (live tasks are at `maxLiveTasks`; nothing is written).
- `task-status <origin>`: the conversation's own task (`owned`, `worktree`,
  `idle_seconds`, `possibly_stale` after 12 idle hours). `task-status --all`
  lists every live task by `task_id`, project, branch, idle time and summary,
  plus `orphans` (worktree directories without a task), `kept` and `wip_refs`.
  It never shows Matrix or app IDs.
- `task-branch <origin> <started_at> <branch>` creates the worktree: a new
  branch from `upstream/HEAD` without upstream tracking, or with `--follow-up`
  the existing PR branch from `origin`, fast-forward only. Branches are
  `hermes/<slug>`, and two live tasks never share one. The lock is released
  while Git checks out, so big checkouts don't stall other tasks. A checkout
  that dies is recovered by the next `task-branch` for that task after 10
  minutes (the branch it left is deleted); one killed outright (SIGKILL, OOM)
  leaves Git's `initializing` lock, recovered after an hour. A failing
  post-checkout hook (e.g. git-lfs not installed) is reported as a warning.
- `task-done` removes the worktree and deletes the local branch if `origin` has
  exactly it, checked with `git ls-remote` (a stale remote-tracking ref or an
  unreachable remote keeps it). Commits only the worktree's HEAD reflog names
  (an amend, a detached commit left behind) are saved to
  `refs/hermes/wip/<task_id>` first. It refuses while anything would be lost:
  uncommitted changes, a detached HEAD, a rebase/merge/cherry-pick/revert/bisect
  in progress, commits no branch, remote or tag holds, or initialised
  submodules (their objects live in the worktree's admin dir; a submodule never
  checked out doesn't count).
- `task-clear <origin>`, `task-clear --id <task_id | repo/dir>` (only on your
  explicit `clear task`): saves uncommitted work, and commits only the
  worktree's HEAD holds, to `refs/hermes/wip/<task_id>` in the repo (never
  replacing an existing ref), then removes the worktree. `task-clear --repair`
  moves invalid state aside; the SOUL runs it on your `clear task` when a
  command reported invalid state.

The tools only ever delete a linked worktree of the task's own base clone.
Anything else at a worktree path (another clone, a plain directory), and any
worktree a snapshot can't hold (submodules, a nested repository, edits hidden
by skip-worktree or assume-unchanged, a tree Git can't read) is moved to
`.kept` instead; a kept linked worktree stays registered and locked, so look at
it and remove it with `git worktree unlock` + `git worktree remove`. Its
submodules still name their old place (`core.worktree`), so reach one with
`git --git-dir ~/personal/<repo>/.git/worktrees/<task_id>/modules/<sub> --work-tree <kept>/<sub> …`.
If Git can't lock a worktree, nothing is moved and the command refuses. Locked
worktrees are never touched. **Ignored files** (build output, `.env`, local
notes) are not kept: done and clear delete them with the worktree.

To look at saved work: `git -C ~/personal/<repo> show refs/hermes/wip/<task_id>`,
or check it out somewhere with `git worktree add`. Delete the ref when done
(`git update-ref -d`).

**Migration.** The first task command after the deploy turns the old slot into
live tasks: the active task keeps its branch and finishes in its base clone
(`legacy`), and queued tasks become pending tasks that start at their next
`continue`. The old files are renamed `.current-task.migrated-<time>` and
`.task-queue.migrated-<time>`.

Deploy stygies, then ryza, back to back, while no personal task is between its
claim and step 3 (setting up the workspace): an old-SOUL task in that window
creates its branch in the base clone, and the new `task-branch` then refuses it
("already exists locally"). Tasks past step 3 migrate cleanly (`legacy`).
Don't start a task between the two deploys.

**Rollback.** Older tools ignore `.task-state.json`. Before rolling stygies
back, run `task-status --all` as `hermes` and finish or clear what's live, then
remove `.task-state.json`. Don't rename the `.migrated-*` files back: they hold
every row from deploy time, including tasks finished since. If a task must go
on in the old slot, write a fresh `.current-task` with only its row (six
tab-separated fields: `started_at`, room, thread, project, branch, summary).
Leftover worktrees are plain git worktrees:
`git -C ~/personal/<repo> worktree remove <path>`.

### Hermes delegation tiers

`coder` hands sub-tasks to subagents (`delegate_task`) on a model picked by
**tier**. The coder SOUL's "Delegation" section says when to use which.
`work` has the same tiers on the DevZero token only, switched off for now
(`workTiersEnabled` in `machines/ryza/hermes.nix`).

| Tier | Model (effort) | Fallback, in order |
| --- | --- | --- |
| `plan` | claude-opus-5-5 (high) | gpt-6.2-sol |
| `critical` | claude-fable-5-2 (high) | claude-opus-5-5 |
| `implement` (default) | claude-sonnet-5-5 (medium) | gpt-6.2-sol, gpt-6.1-terra |
| `review` | claude-opus-5-5 (high) | gpt-6.2-sol |
| `quick` | claude-haiku-5-5 (low) | gpt-6-luna, deepseek-flash |
| `bulk` | deepseek-v4-pro (high) | qwen3.8-max (Token Plan) |

- **Accounts:**
  - Claude models use the hermes user's Claude Code login (Max).
  - GPT models use the ChatGPT Plus device login.
  - DeepSeek and Qwen use the `pi-api-keys` keys.
- **Fallback effort:** a fallback runs at its tier's effort, because Hermes fallback entries are only a provider and a model.
- **Data leaving the subscriptions:** `bulk` sends repo content and logs to DeepSeek (falling back to Alibaba's Token Plan), and so does `quick` when it reaches its last fallback (DeepSeek). Every other tier stays on Anthropic or OpenAI.

How it works:
- A small delegation backend of ours, `tiers` (`modules/rites/_hermes-delegation-tiers`), is bundled into the Hermes package. Its smoke test runs at build time, so a Hermes bump that breaks it fails the build.
- `services.imperium.hermes.profiles.<name>.delegation` renders the profile's `delegation` settings on every activation, tiers on or off. It pins:
  - `max_concurrent_children = 2`. This is not a cap on subagents overall: it limits the children of one `delegate_task` call, and separately the background calls running at once. The background pool is shared by every profile in the gateway, and a call that finds it full runs inline instead of being refused, so one profile can still have several calls' worth of children at once. The SOUL's "at most two" is the rule the agent follows.
  - no nested delegation, no auto-approval, no inherited fallback
  - the core route keys (`delegation.provider`, `model`, `base_url`, `api_key`, `profile`, ...) empty, meaning "the parent's". Hermes' default backend routes every child by these, and the `hermes model` menu can write them; activation resets them. `settings.delegation` may not set them (assertion).
- Only tier names and descriptions reach the model.
- Coder's `auxiliary.review` is pinned to Opus 5.5, so core `/review` doesn't run on the `implement` tier.

**Guard rails.** Each provider a tier or fallback names must be in the profile's `allowedProviders`. This is checked by a Nix assertion and again by the backend on every task. At runtime the allowlist is the intersection of config.yaml's and a read-only copy in the Nix store (`HERMES_DELEGATION_TIERS_ALLOWLIST`, set for the gateway and the `hermes` wrapper), so a hand edit of config.yaml can narrow it, never widen it. The backend also refuses:
- provider aliases, and meta ids such as `auto` and `custom` (they pick whatever login or endpoint is present)
- endpoints and keys
- profile routes
- fast tiers
- unknown tiers: they fail with a message instead of running elsewhere

`work` must keep `allowedProviders = []`, tiers without a provider, and no `settings.delegation`; an assertion enforces all three. A profile with an empty allowlist always runs the `tiers` backend, even with no tiers, so every subagent keeps the parent's exact credentials, the DevZero token, whatever `delegation.*` says. This matters because a profile with no ChatGPT grant of its own borrows the default profile's, whatever `auth.adopt_external_logins` says.

Never install NousResearch's `advanced-delegation` plugin here: its `/delegation` command and `hermes delegation config` editor write `delegation.backend` and the same keys Nix owns.

Subagents never see SOUL.md, and they get the parent's full tools, including the stygies terminal, Kaneo and the shared working copy. That is why the coder SOUL tells the parent to put the rules into each task's context, keeps every tier but `implement` read-only, runs one `implement` at a time, and leaves every commit, push, PR, task-slot and Kaneo action to the parent.

After deploying ryza:
1. **ChatGPT login (already done).** Codex refresh tokens rotate on every use, so the login can't be a clan var. It lives in the persisted `/var/lib/hermes/.hermes/auth.json`, and `coder` reads it from there. Check it:
   ```sh
   sudo -iu hermes hermes -p coder auth list openai-codex
   ```
   This should show one device-code OAuth credential. If it ever shows none, sign in again with `sudo -iu hermes hermes auth`, pick OpenAI Codex, and finish the device code in a browser.
2. **Rendered settings.** Check `delegation.backend: tiers` and the five options:
   ```sh
   sudo -u hermes sed -n '/^delegation:/,/^[a-z]/p' /var/lib/hermes/.hermes/profiles/coder/config.yaml
   ```
3. **New sessions.** Send `/new` in each coder room and app chat. A session keeps the `delegate_task` it started with, so older sessions run with no tiers.
4. **Smoke test.** In a coder thread, ask: "Delegate one `quick` task: run `uname -n` and report it." The result's route should read `quick · claude-haiku-5-5`, and its `model` names the model that actually ran.
5. **Qwen Token Plan region.** Check which endpoint the key works on. This lists models only, so it starts no paid call. The key is never printed: curl reads the header from stdin, so it is never in a process's arguments either.
   ```sh
   sudo -iu hermes bash -c 'key="$(tr -d "\n" < /run/secrets/vars/shared/pi-api-keys/qwen-api-key)"
   for host in token-plan.ap-southeast-1 token-plan.cn-beijing; do
     printf "%s: " "$host"
     printf "Authorization: Bearer %s\n" "$key" |
       curl -s -o /dev/null -w "%{http_code}\n" -H @- "https://$host.maas.aliyuncs.com/compatible-mode/v1/models"
   done'
   ```
   - `200` on `cn-beijing` only: set `qwenTokenPlanProvider = "alibaba-token-plan-cn"` in `machines/ryza/hermes.nix`.
   - `401` on both: the plan's API may not serve `/models`, so check the key's region in the Model Studio console instead.
6. **Watch usage for a week:** the Claude weekly limits (Fable has its own), the ChatGPT Plus 5-hour and weekly windows, and DeepSeek spend.

**To enable `work` tiers:**
1. Set `workTiersEnabled = true`, deploy, and send `/new` in the work rooms.
2. Repeat the billing comparison from [Hermes work profile](#hermes-work-profile-ryza--stygies) step 4 with a delegated `quick` task. Only DevZero usage should move.

### Hermes review loop

HOM-64. A signed Forgejo review of one of the coder's PRs from a Matrix task wakes that task's own thread. Hermes posts a plan there (`fix` / `decline` / `ask` per finding and the posted review-cost estimate), and an ntfy notice links to the thread. Nothing is implemented until manjo replies `go` in that thread. Then the coder claims the round, works on the PR branch in a fresh task, pushes to its fork only, replies on the PR and runs `task-done`. There is no auto approval (`reviewLoop.autoApprove` must stay `false`), no merge and no app origins.

**Parts** (`services.imperium.hermes.reviewLoop`, set in `machines/ryza/hermes.nix`):
- **Ledger, on ryza:** `/var/lib/hermes/review-loop/state.sqlite3` (`0700` dir, `0600` file). It holds the PR → thread bindings, deliveries, seen review IDs, bot batches, plans, approvals, round counts and notifications. The coder's tools run on stygies and can't reach it.
- **Listener:** the default profile's webhook platform on `192.168.1.45:8644`, marked `nixos_review_loop`, with two static routes `/p/coder/webhooks/nixos-review-{cerberus,noosphere}`. Each route has its own HMAC secret file. The patched adapter (`modules/rites/_hermes-review-loop/patch.py`) refuses to start the listener on a missing, short, shared or literal secret, a wildcard bind, or any other route. It never loads `webhook_subscriptions.json`, refuses `hermes webhook subscribe`, serves no `/p/<profile>/<tail>` ingress and never runs the agent for a delivery. A delivery only queues a ledger row; the answer is 2xx once recorded, `503` otherwise (redeliver from the hook's Recent Deliveries). Only `terra`, `luna`, `sol`, `mars` and `cerberus` may connect. **Off until the hooks PR** provides the secrets and Forgejo hooks.
- **Worker,** in the gateway after the adapters start. It reads PR state through `task-round-findings` on stygies over the coder's pinned ssh key: GET only with the bot PATs, filtered to submitted reviews by `review-bot` and `manjo` on the current head, with bodies truncated. Review IDs from the API are the replay guard, so a replayed or restamped delivery never yields a second plan, notice or round.
  - Bot reviews of a head are planned once both expected OCR reviewers have posted, or 30 minutes after the first, naming the missing one.
  - Which reviewers to expect comes from OCR's gate config: Claude if it posted on the PR before, the diff has ≥ `minChangedLines` (lock and generated files don't count, as in OCR), or a gate path matches. What the loop can't see (Claude's monthly budget, the daily cap, Qwen's failure fallback) only makes it wait the full 30 minutes, never plan early. The plan then says "no review within 30 min; its gate may have skipped it".
  - A new review by manjo wakes a plan at once. On an older head it only gets a notice. Bot reviews already on that head go into manjo's plan; bot reviews posted after it are not planned separately (they stay on the forge).
  - After 3 granted rounds a PR gets a notice instead of a plan.
  - A plan nobody answers expires after 72 h with a notice. A plan is also withdrawn, with a notice, when the PR moves to a new head, or once the plan for a newer manjo review on the same head is posted; that newer plan covers the earlier reviews too. A waiting plan never blocks the thread for good.
  - If planning keeps failing (5 attempts), the thread gets one notice. A redelivery of that review webhook from Forgejo, or any new delivery for the PR, retries it. stygies, forge or Matrix outages only delay the plan; they never count towards those attempts.
  - Helper answers are only as trustworthy as the `hermes` account on stygies. An injected coder could forge them, for example to post plans in its own thread. That never approves anything, adds rounds or widens the room's project. The answer size is capped while reading.
  - Finding text stays as written (links become `[link]`; a location must be exactly `path:line` or is left out). Only the Matrix rendering escapes it: paths and identifiers are code spans, mentions are defused. The coder gets the same unescaped text manjo approved.
- **Plans** come from the coder's `review` auxiliary model with no tools, transcript or delegation. Review text is data. The plan is rendered from validated fields only, without links, mentions or markup.
- **Approval:** only `go` from `@kumamte` approves the single open plan, once per Matrix event, and never twice with the same event. Two forms count:
  - a reply to the plan message, which always counts;
  - a plain `go` in the thread, which counts only until manjo has written anything else there (after the plan, or while it was being prepared), or the loop has found a competing task. After that a plain `go` goes to the coder, so it can answer the coder's own plan.

  If the ledger can't be read, a `go` is answered "couldn't record, say go again" and never reaches the coder. A long plan can be split into several Matrix messages; reply to the last one. The worker re-checks pause, the round cap, an idle thread and task, and the PR head, then injects a `[review-loop]` message with a one-time handle. The coder must claim it with `claim_review_round` (SOUL step 8).
- **ntfy:** after the plan is confirmed in Matrix, one notice to `hermes-review-approvals`. The title is fixed ("Hermes review needs approval"). The body is the PR URL and the `matrix.to` thread link, and tapping opens the thread. A lost HTTP acknowledgement can repeat a notice; ntfy never approves anything.
  - Ryza publishes with the shared var `ntfy-hermes-review`, which holds only the token and is identical on every machine; clan refuses shared vars that differ.
  - Cerberus derives its accounts in `ntfy-hermes-review-server`. Once that var is committed, `ntfy-auth-compose.service` joins them with `ntfy-access`'s.
  - `ntfy-access` is mandatory. If the review var is missing or unusable, ntfy gets `ntfy-access`'s file unchanged and the journal says `extra accounts are OFF`. Alerts never depend on the review account.

**Pause without a deploy** (checked on every delivery, before every plan, notice and dispatch, and on `go`):

```sh
sudo touch /run/hermes-review-loop/pause   # deliveries are ignored (200 "paused"), queued work waits
sudo rm /run/hermes-review-loop/pause      # resume
```

`/run` does not survive a reboot. For a lasting stop, set `reviewLoop.receiver.enable = false` (the merge sets the listener `enabled: false`), or set the Forgejo hooks `active = false`. Pausing does not stop a round already running: use `/stop` in its thread. Deliveries that arrived while paused are not replayed. After resuming, the next review on that PR, or a redelivery from Forgejo, picks up everything, because the worker reconciles against the API.

**What manjo does** (generators run by hand; never paste the values anywhere):
1. `clan vars generate cerberus --generator ntfy-hermes-review-server` (it first generates the shared token var `ntfy-hermes-review`). Commit `vars/`: composition on cerberus turns on with it.
2. Deploy stygies first (`task-round-findings`, `task-origin-idle`), then cerberus (ntfy accounts; check that `homelab-alerts` still works from Alertmanager and the phone), then ryza.
3. On the phone, subscribe the ntfy app (existing `apetrovic` login) to `hermes-review-approvals` and check that a notice opens the Matrix thread.
4. Before the canary (hooks PR): generate the two route secrets, set `receiver.enable`, deploy ryza, apply the hooks for one Matrix-origin PR per forge, and check that a real review produces a plan, a notice and, after `go`, a fork-only push.

**Accepted residual risks** (manjo, 2026-12-05):
- After `go`, the coder runs as the same UID `hermes` on stygies as the work profile. It can reach `~/work` tokens and repos, both forge PATs and `fj` logins (public PR comments), Kaneo, and delegation spend. The SOUL's rules are not OS isolation; separate stygies UIDs would be the real boundary.
- On ryza the default profile's local terminal runs as `hermes` too. It can read the ledger, the route secrets and the ntfy token, and could edit the ledger. This is **not a sandbox**.
- Deliveries are plain HTTP with an HMAC over the body only. The LAN can see payloads and replay them; the review-ID ledger stops replays from doing anything new. Internal HTTPS is HOM-66.
- `ALLOWED_HOST_LIST` on the forges is per host, not per port. HMAC stays mandatory, and other workloads on the nodes share the allowed source addresses.
- PR URLs show in phone notification previews and the ntfy cache (24 h).

### Hermes workspaces on stygies

Both profiles run as `hermes` on stygies (home `/home/hermes`), in separate
trees. Each SOUL forbids the other's tree.

| Profile | Terminal cwd | Repos | Task slot |
| --- | --- | --- | --- |
| `coder` | `~/personal` | `~/personal/<repo>`, task worktrees in `~/personal/.worktrees/<repo>/<task_id>` | `~/personal/.task-state.json`, `.task-lock` |
| `work` | `~/work` | `~/work/<company>/<repo key>` | `~/work/.tasks/<company>/` |

Before 2026-11-25 the coder used `~/work` and the work profile `~/work-devzero`.
Stygies's activation moves the old layout
(`modules/rites/_hermes-workspace-migrate.py`, run as `hermes`, before
tmpfiles): `~/work` → `~/personal`, then `~/work-devzero` → `~/work`. It acts
only on evidence of the old layout: `~/work-devzero`, which every old
generation created. Without it, or once the done-stamp
`~/.local/state/hermes-workspace-migrate.done` exists, it does nothing. The
stamp is written, with a log line, only once `~/work-devzero` is gone: after a
success, or on first sight of a home without it. Linked Git worktrees are repointed: their `.git` files inside
the moved trees, the repos' `worktrees/*/gitdir` back-pointers, and the `.git`
file of a worktree outside the trees that a back-pointer names. A worktree
outside the trees that no back-pointer names needs
`git -C <repo> worktree repair <worktree path>`. Remotes, the `includeIf` rules
(URL-based) and the slot files hold no paths. Python virtualenvs (absolute
shebangs and `activate`) must be recreated, and each `.envrc` needs
`direnv allow` again (direnv keys its allow list by path). Nix gcroots
(`result`, `.direnv`, `.devenv`) dangle until rebuilt, so GC may collect their
closures. None of this loses data. If the script is killed between the renames
and the Git rewrites (a window of milliseconds), the rerun has nothing to move,
so a linked worktree keeps a stale link. Fix that one with
`git -C <repo> worktree repair <worktree path>`.

It **refuses and changes nothing** when:

- a slot it would move has an active task, or a task command holds its lock;
- a `hermes` process has its working directory in `~/work` or `~/work-devzero`
  (it lists them);
- old and new trees both hold content (an empty-directory skeleton left by
  tmpfiles doesn't count), or `~/work` mixes personal repos with company
  directories;
- any of the three directories is a symlink, or a directory can't be read;
- there is no `~/work-devzero`, but `~/work` has the old personal slot files
  (`.task-lock`, `.task-queue`, `.current-task`). That is the old layout with its
  evidence missing. If `~/work` is the old personal tree, create an empty
  `~/work-devzero` as `hermes` and run `sudo hermes-workspace-migrate`.

A `hermes` process is checked for once more right before the renames, with
`~/personal` included.

A refusal never fails the deploy. It is printed in the deploy output and
logged: `journalctl -t hermes-workspace-migrate`. Until the move is done the
task commands refuse with `workspace migration pending`, so a stale slot can't
hide a task.

**Deploy window (one time).** `/pause` doesn't stop running work, so use the
hard stop:

1. On stygies, check both slots are idle, as `hermes`: `~hermes` is mode 700,
   so a check as another user sees nothing and looks idle. Use
   `sudo -iu hermes task-status --queue` and
   `sudo -iu hermes <company>-task-status --queue` (the old commands, before
   this change), or the loop under the manual fallback. Also check
   `sudo ls -A ~hermes/work-devzero` lists something. That is the evidence the
   migration needs; if it lists nothing, stop and look before deploying.
2. On ryza: `sudo systemctl stop hermes-gateway hermes-dashboard`.
3. On stygies: `pgrep -u hermes -a` shows nothing, or only `sshd` sessions.
   Kill leftovers as in the emergency stop above.
4. `clan machines update stygies` on its own. Check the output (or
   `journalctl -t hermes-workspace-migrate`) for `moved … -> …` and the
   done-stamp line, and check that `sudo ls -A ~hermes` shows `personal` and
   `work` but no `work-devzero`.
5. `clan machines update ryza`, as a separate run. Until ryza switches, its
   old coder cwd `~/work` is the company tree and its old work cwd
   `~/work-devzero` is gone. Never deploy ryza first: its new work cwd `~/work`
   would be the personal tree.
6. On ryza: `sudo systemctl start hermes-gateway hermes-dashboard`. The deploy
   may already have started them.

A task active during the switch makes the migration refuse, by design. Its
agent may be mid-command in the repo, and its absolute paths would break
underneath it. Either roll stygies back to the previous generation, finish or
clear the task there, and deploy again, or clear it by hand once manjo has
confirmed it can go.

**Manual fallback:** fix the cause the refusal names, then run the migration
again by hand on stygies, with the gateway stopped:

```sh
sudo hermes-workspace-migrate
```

`hermes-workspace-migrate` is the exact script and arguments activation uses,
run as `hermes`. It prints what it moved, or why it refuses again; exit 0 means
done or nothing to do. To check that the slots are idle, run this as `hermes`.
It prints nothing when they are (an idle slot has no `.current-task`). For the
old layout:

```sh
sudo -u hermes sh -c 'for f in /home/hermes/work/.current-task /home/hermes/work-devzero/.tasks/*/.current-task; do
  [ -s "$f" ] && echo "active: $f"; done; true'
```

For the new layout (before a rollback):

```sh
sudo -u hermes sh -c 'for f in /home/hermes/personal/.current-task /home/hermes/work/.tasks/*/.current-task; do
  [ -s "$f" ] && echo "active: $f"; done; true'
```

Don't move the trees with `mv` or prune them with `find … -delete`. `mv` into
an existing directory nests the tree, and pruning empty directories can delete
an empty `.git/refs` and break a repo.

**Rollback past this change is one-way.** The old generation recreates
`~/work-devzero` empty. Its personal launcher writes its slot into `~/work`
(the company tree), and its company launchers see idle slots. So before rolling
stygies back, with the gateway stopped and both slots idle (the new-layout
check above), reverse the move by hand on stygies as `hermes`:

```sh
set -eu
cd ~
# First: if a step below fails, the next roll-forward still migrates.
rm -f ~/.local/state/hermes-workspace-migrate.done
[ ! -e work-devzero ] || rmdir work-devzero   # fails, and stops, if not empty
mv -T work work-devzero
mv -T personal work
```

If it stops halfway, `sudo hermes-workspace-migrate` is safe in any partial
state. It moves the trees forward to the new layout again, or refuses on
anything ambiguous. Fix the cause, then start the rollback over.

Then run `git -C <repo> worktree repair <worktree paths>` for repos with linked
worktrees. Rolling forward again migrates afresh. A stray old-slot file the new
launchers report (`~/work/.task-lock`, or files under `~/work-devzero`) is named
in the message: check it holds no live task, then remove it.

**After ryza is deployed:**

- App projects and sessions that point at `/home/hermes/work/<repo>` (coder) or
  `/home/hermes/work-devzero/...` (work) fail their `cd` instead of reaching the
  other tree, because those paths no longer exist. On ryza as `hermes`, run
  `hermes -p coder projects list --all`, archive those, and recreate them with
  `/home/hermes/personal/<repo>`. Do the same for `work` with
  `/home/hermes/work/<company>/<repo key>`. The one path that would still `cd`
  is a coder project at `/home/hermes/work` itself, so check for it.
- Memories and the skills the agents wrote are part of their system prompts
  and may still name the old paths:
  `grep -rn 'work-devzero\|~/work\|/home/hermes/work' ~/.hermes/profiles/{coder,work}/{memories,skills}`.
  Edit the hits: coder's `~/work` becomes `~/personal`, and work's
  `~/work-devzero` becomes `~/work`.
- A cron job's workdir becomes its session cwd. Check `hermes -p coder cron list`
  for workdirs under `/home/hermes/work`. The cron tool is disabled for `work`.
- Matrix threads start in the new cwd after the gateway restart.

### Hermes Claude tokens

Hermes' Anthropic provider on ryza bills two accounts, each through a
`claude setup-token` token (valid about a year) in a ryza var:

| Var | Account | Written to | Profiles |
|---|---|---|---|
| `hermes-personal-claude-token` | personal (`claude-as main`) | `~/.hermes/.env`, `profiles/coder/.env` | `default`, `coder` |
| `hermes-work-claude-token` | DevZero (`claude-as devzero`) | `profiles/work/.env` | `work` |

A named profile never inherits the root `.env` (Hermes builds a profile's
secret scope from its own `.env`), so `coder` carries its own copy, and a
`work` profile that lost its token gets an auth error, not the personal
token. Hermes ranks `env:CLAUDE_CODE_OAUTH_TOKEN` above the borrowed Claude
Code login (`claude_code`, the hermes user's `~/.claude`), so the token wins.
The borrowed login stays as a fallback on the same account, because
`auth.adopt_external_logins` also governs `~/.codex` and stays on for
`default` and `coder`. The `claude` CLI itself, if an agent runs it, still
uses that interactive login.

**Set or renew the personal token** (every ~11 months, or when Hermes'
personal side answers 401):

1. On your PC, signed into your personal account: `claude-as main setup-token`,
   and copy the `sk-ant-oat01-…` token.
2. `wl-paste | tr -d '\n ' | clan vars set ryza hermes-personal-claude-token/token`
   (type it, don't copy it: copying replaces the token in the clipboard; the
   hidden prompt has mangled long tokens). Check without printing it:
   `v=$(clan vars get ryza hermes-personal-claude-token/token); echo "${v:0:12} ${#v}"; unset v`
   should show `sk-ant-oat01` and about 108. Commit the var.
3. Drain ryza's CI slots, `clan machines update ryza`, undrain. A deploy
   rewrites the dotenvs but never restarts the units:
   `systemctl restart hermes-gateway hermes-dashboard`, then
   `systemctl start hermes-work-token` to clear a failed state.
4. As `hermes`: `hermes -p default auth list anthropic` and
   `hermes -p coder auth list anthropic` select the env source.

`hermes-work-token.service` (named before the personal token existed) checks
every provisioned token: the message names the profile. Problems fail soft as
described for work below, and alert as `HermesWorkTokenUnitFailed`.

### Hermes work profile (ryza → stygies)

`work` uses Anthropic Claude Opus 5.5 with the DevZero account in both the
DevZero and Codilas rooms, and in Hermes Mobile. Its terminal runs on stygies
as `hermes` in `~/work`. It needs the same stygies host pin as `coder`
for that terminal, but does not use the personal task queue or the personal
Claude Code login; its coding tasks use per-company slots (see
[Hermes work coder](#hermes-work-coder-github--gitlab)). The profile and its room routes exist with or without the
pin; without it the terminal, file and code tools are disabled
(`agent.disabled_toolsets`, which always includes `cronjob`), because a room
without a route would be answered by `default` on the personal login.
Prompt refreshes after a SOUL change and app project paths work as for `coder`
(see [Hermes coder profile](#hermes-coder-profile-ryza--stygies)); work's
fallback directory is `~/work`, and app projects use
`/home/hermes/work/<company>/<repo key>`.

1. On your PC, confirm the DevZero account and run
   `claude-as devzero setup-token`. Run
   `clan vars generate ryza --generator hermes-work-claude-token` and paste
   only the token at the hidden prompt. Never put it in shell arguments,
   logs, or chat. The token starts with `sk-ant-oat01-` and is about 108
   characters; the check unit rejects anything without that prefix. If the
   hidden prompt mangles the paste (it did on 2026-11-24), copy the token and
   set it from the clipboard instead:
   `wl-paste | tr -d '\n ' | clan vars set ryza hermes-work-claude-token/token`.
2. Deploy stygies first, then ryza. Invite the existing `@hermes` bot to both
   rooms. Refresh the mobile profile picker, select `work`, and start a new
   chat. Use `/new` in either Matrix room if it has earlier context.
3. On ryza, as `hermes`, check both credential pools:
   - `hermes -p work auth list anthropic`: the setup-token env source is
     selected and nothing else is usable.
   - `hermes -p default auth list anthropic`: the setup-token env source
     (selected) and the Claude Code source, nothing else. A
     `manual` or `hermes_pkce` row (from `hermes auth add anthropic` or a
     Hermes OAuth login) would be borrowed by `work`, which has no rows of its
     own, and would outrank its token. Repeat this check after any
     `hermes auth add`.
   - `-p coder` shows the personal setup token (and the Claude Code
     fallback), not the work token.
   - `pwd` in the work terminal returns `/home/hermes/work`.
4. Confirm Anthropic and DevZero permit this use. Compare account usage and
   extra usage in the DevZero and personal Claude accounts before and after
   timestamped Claude turns from the work app and both rooms, then from
   `default` and `coder`. Work should affect only DevZero; the controls
   should affect only personal. A successful reply or a listed OAuth source
   does not prove the billed account or that usage was included in the plan.

#### A missing or bad token fails soft, and alerts

A token that is missing, unreadable, empty or malformed does not stop the
gateway: `default`, `coder`, the Matrix DM and the app keep working. The work
rooms stay routed to `work` and answer with an auth error, never as `default`.
Config and SOUL still apply (they carry `auth.adopt_external_logins: false`).
The dotenv rule: a **missing** file removes the token from work's `.env` (the
var was removed on purpose); any other problem keeps the last good token and
logs the reason (never the token) to the journal of the unit that ran it. A
valid new token is always written, whatever the root pool holds.

`hermes-work-token.service` on ryza is the loud half. It fails when the token
file is missing or invalid, when work's `.env` is not a regular file or does
not hold exactly the provisioned token (the write failed), or when the root
`auth.json` has Anthropic sources other than `claude_code` and `env:*`. It
runs after the gateway starts, at boot, on each switch, and every 15 minutes;
nothing depends on it. When it has been failed for 10 minutes, the
`HermesWorkTokenUnitFailed` alert reaches the phone through Alertmanager and
ntfy. A first deploy before the var exists therefore alerts and makes the
switch report that unit as failed, which is expected until the var is
generated. The alert is in
`modules/taghmata/nixidy/apps/augur/prometheus-stack/hermes-alerts.nix`; it
needs `nix run .#render-prod`, the rendered `PrometheusRule-hermes.yaml`
committed (`nixidyChecks` fails otherwise), and ArgoCD to sync it before it can
fire. To see the state: `systemctl status hermes-work-token`,
`journalctl -u hermes-work-token`. The message tells you which of two cases it
is:

- **Token, or dotenv mismatch** ("work rooms answer with an auth error"): work
  has no working credential. Run `setup-token`, regenerate the var, deploy
  ryza, restart `hermes-gateway` and `hermes-dashboard`.
- **Root credential pool** ("work is BILLING A PERSONAL CREDENTIAL"): a source
  such as `manual` or `hermes_pkce` in the root `auth.json` is borrowed by
  `work` and outranks its token, so work keeps answering, billed to that
  personal credential, right now. A new token does not help. Remove the row
  (`sudo -iu hermes hermes -p default auth list anthropic`, then
  `hermes -p default auth remove anthropic <id>`) or stop the work rooms. This
  is detection only; nothing prevents the borrow.

#### Renewal

Renew ~11 months after creating the token: repeat `setup-token` in the
DevZero account, run the same generator with `--regenerate`, and deploy the
new var to ryza. **A deploy rewrites the dotenv but never restarts the
units**, and built agents keep their credential pool: always run
`systemctl restart hermes-gateway hermes-dashboard` afterwards, then
`systemctl start hermes-work-token` to clear a failed state. Open fresh work
chats and repeat the billing check.

#### Jira and Opsee (MCP)

`work` has two remote MCP servers with browser OAuth: `atlassian`
(`https://mcp.atlassian.com/v2/mcp`, Jira and Confluence for every site the
signed-in account can see) and `opsee` (`https://mcp.api.opsee.ai/mcp`).
Nothing secret is in Nix; the tokens live in the work profile's
`mcp-tokens/`. Both rooms share the one login per server. After deploying
ryza, sign in once with the **work** accounts. From phalanx, tunnel the fixed
callback ports:

```sh
ssh -o ExitOnForwardFailure=yes -L 28432:127.0.0.1:28432 -L 28433:127.0.0.1:28433 root@192.168.1.45
```

and in that session:

```sh
sudo -iu hermes hermes -p work mcp login atlassian --flow browser
sudo -iu hermes hermes -p work mcp login opsee --flow browser
```

Open each printed URL in the browser on phalanx and approve. Without the
tunnel, paste the final redirect URL into the prompt. Restart
`hermes-gateway` only if the tools don't appear within a minute. A
permission error from Atlassian usually means the org admin hasn't allowed
the Atlassian remote MCP server or third-party OAuth apps. If a server stops
issuing refresh tokens, its tools go missing until you repeat its login.

#### Limits to know

- Never `/model` or configure `work` onto another provider: a provider logged
  in under `default` would be borrowed from the root `auth.json` and bill the
  personal account. All `auxiliary.*` slots are pinned to Anthropic Opus 5.5
  for the same reason.
- The cron tool stays disabled for `work` (`cronjob` in `agent.disabled_toolsets`).
  Jobs added through the CLI or dashboard are subject to the same cron
  restrictions as `coder`.
- The dashboard's environment page can reveal the work token (`POST
  /api/env/reveal?profile=work`) to any authenticated admin session.
- The work terminal logs in to stygies as the same `hermes` user as `coder`.
  That user has the task tools, the `fj` login and the Forgejo key, and can
  read `~/personal`, and coder can read `~/work`. The SOULs are the only guard
  (each forbids the other's directory); isolating them (a second user and
  key) was explicitly not a goal.

### Hermes work coder (GitHub / GitLab)

From the DevZero and Codilas rooms, or the app with `work` selected, `work`
can take a task such as "fetch DEV-123 from Jira and work on it in `api`"
(the repo key is required unless the company lists only one repo). It plans,
waits for explicit approval, implements on stygies, pushes a branch straight
to the company repo (no forks) and opens a PR (GitHub) or MR (GitLab). It
pushes and posts as **your own accounts**, with narrow tokens.

Companies, their rooms, Jira projects and repo allowlists are in
`machines/ryza/_work-projects.nix`. Both companies start with
`enabled = false`. While a company is off, no Clan var is declared for it (so no
deploy prompts), stygies gets no credentials, CLI wrapper or task commands for
it, and the SOUL says coding isn't set up there. A disabled company that lists
repos fails evaluation.

**What stygies gets per enabled company** (`modules/rites/hermes-work-coder.nix`):

- Two secret vars, owned by `hermes`, mode 0400:
  - `hermes-work-<company>-{github,gitlab}-token` holds the token.
  - `hermes-work-<company>-git-identity` holds your commit `user.name` and
    `user.email` as a Git config fragment. The values never appear in Nix.
- Task commands `<company>-task-{status,claim,branch,done,clear,drop}`. They are
  the personal coder's script with its own slot in
  `~/work/.tasks/<company>`, the company's room and repo keys as
  allowlists, and branch names checked by `<company>-task-branch`.
- Branch names follow `<type>/<JIRA-KEY>-<slug>`, with `type` one of
  `feature`, `fix` or `chore`. Example: `feature/DEV-123-fix-login`.
- A CLI wrapper: `devzero-gh` or `codilas-glab`.
  - It reads the token from the var for each call and passes it only to that
    child process (`GH_TOKEN`, or `GITLAB_TOKEN` + `GITLAB_HOST`). It also
    turns off telemetry, update checks and prompts.
  - It allows a fixed list of subcommands, and for each a fixed list of flags
    with their arity, parsed the way gh and glab (pflag) parse them. Any other
    subcommand or flag is refused, as are short-flag bundles, attached short
    values, repeated flags and any bare `--`.
  - Allowed: PR/MR create, view, list, diff, checks; top-level comment
    (`pr comment` / `mr note create`); title/body edits and ready; CI reads;
    and `api` as GET only, under a listed repo (`repos/<owner>/<name>/…` or
    `projects/<url-encoded path>/…`) or exactly `api user`.
  - Refused: merge, approve, close, auto-merge, retargeting (`--base`,
    `--target-branch`), inline replies, resolve/edit/delete of notes,
    absolute or `/`-rooted API URLs, GraphQL, and `--jq` that reads the
    environment.
  - Read selectors (`pr view 12`, `mr diff <branch>`, …) must be a number or
    a branch name: a PR/MR URL would override `--repo`. Body files
    (`--body-file`, `--description-file`) must not be or link to a token,
    identity or other secret file.
  - `--repo` must be a listed repo. Every write (create, comment/note,
    edit/update, ready) needs an active task for that repo, and must name the
    task's recorded branch as `--head`/`--source-branch` or as the PR/MR
    selector.
  - The flag list is checked against the real binaries by
    `tests/test_hermes_work_cli_arity.py`; rerun it whenever gh or glab
    changes in nixpkgs.
- Entries in the `hermes` Git config, all read-only:
  - A credential helper per listed repo URL: exact host, `get` only, with the
    path checked against the allowlist.
  - An `includeIf` per repo for the identity file and `push.default = nothing`.
  - `http.followRedirects = false`, so a redirect can't carry a company token
    to a URL the guard never judged.
  - A global `pre-push` hook (`hook.hermes-work-guard`) that refuses any push
    to a company host except one that meets all of these:
    - it uses exactly `https://<host>/<path>.git` or `https://<host>/<path>`
      for a listed repo (the forms the `includeIf` matches);
    - it pushes the branch recorded for that company's active task, for that
      repo;
    - that branch is not the default branch (needs
      `git remote set-head origin --auto`);
    - it is fast-forward only: no deletes, tags or force-pushes;
    - every pushed commit that isn't already on the remote has an author
      and committer email equal to the identity file's (empty emails
      refused). Merging the default branch is fine: its commits are on the
      remote already. A missing identity var refuses the push.

  It also refuses HTTP(S) pushes to any host that is neither a company host
  nor one of the personal forges in `_coder-projects.nix`. Pushes to the
  personal forges, SSH hosts other than the companies', and local paths
  pass, so the personal coder's Forgejo pushes are unaffected.

**Limits.** These are guard rails against mistakes, not a sandbox. The agent
runs as `hermes`, which can read the token files, call the store `gh`/`glab`
directly, or skip the guard with `--no-verify`, `hook.pre-push.enabled=false`,
`hook.hermes-work-guard.enabled=false` or
`git -c hook.hermes-work-guard.command=true`. The SOUL forbids all of these.
glab also still reads hermes's `~/.config/glab-cli/config.yml` (aliases, debug,
per-host `api_protocol`): glab 1.130 has no config-dir variable, and moving
`XDG_CONFIG_HOME` would hide Hermes's Git config from the Git that glab runs.
Only a deliberately pre-seeded file there matters. **Company
branch protection is the backstop**: confirm the default branch of every listed
repo is protected (GitHub ruleset or branch protection; GitLab protected
branch) before enabling. A GitHub fine-grained PAT with Contents write can merge
PRs, and a GitLab `api` token can do anything your account can.

#### Enabling a company (runbook)

1. **Create the token** with your own account.
   - **DevZero (GitHub):**
     1. Go to Settings → Developer settings → Fine-grained tokens. Set
        resource owner **DevZero**.
     2. Choose *Only select repositories* and pick the repos you will list.
     3. Set repository permissions **Contents: Read and write** and **Pull
        requests: Read and write** (Metadata: Read is added automatically).
     4. Set expiry within the org's policy.
     5. If the org requires approval, the token stays *pending*, reading
        public data only, until an org owner approves it.
   - **Codilas (GitLab, gitlab.codilas.com):** check the version under
     **Help → Help**. Use a **fine-grained token** if the instance supports
     them: beta from GitLab 18.10, GA in 19.2. A supporting instance offers
     **Fine-grained token** in the **Generate token** menu under Edit profile
     → Access → Personal access tokens.
     1. Under **Group and project access**, add only the listed projects.
     2. Give each one these permissions:
        - **Code: Download**
        - **Code: Push**
        - **Project: Read** (`glab mr create` reads the project first)
        - **Merge Request: Create, Read, Update**: never Merge or Approve.
        - **Work Item: Create, Read**: top-level MR notes
          (`POST …/merge_requests/:iid/notes`).
        - **Pipeline: Read**
        - **Job: Read**
     3. Add **User: Read**, for the `codilas-glab api user` login check.
     4. If `codilas-glab` gets a 403 on a read it needs, add that permission.

     As of 2026-11-24, gitlab.codilas.com offers only classic PATs. Use one with
     scopes `api`, `read_repository` and `write_repository`. Expiry is at most
     365 days unless the admin changed it.
2. **List the repos.** In `_work-projects.nix`, add
   `repos.<key> = { path = "<owner>/<name>"; };` or the GitLab
   `group/sub/project` path. Also add the company's Jira project keys to
   `jiraProjects`, then set `enabled = true`.
3. **Generate the vars** without Clan's automatic commits, then make one
   commit:

   ```sh
   CLAN_NO_COMMIT=1 clan vars generate stygies --generator hermes-work-devzero-github-token
   CLAN_NO_COMMIT=1 clan vars generate stygies --generator hermes-work-devzero-git-identity
   # Codilas: hermes-work-codilas-gitlab-token, hermes-work-codilas-git-identity
   git add machines/ryza/_work-projects.nix vars/per-machine/stygies/hermes-work-devzero-github-token \
     vars/per-machine/stygies/hermes-work-devzero-git-identity
   git commit -m "feat(hermes): enable devzero work coder"
   ```

   Add anything else `git status` shows under `vars/` or `sops/` for these
   generators. Clan normally commits each generator's files on its own, which
   would leave the vars committed without the registry change that enables
   them. The generators exist only once step 2 sets `enabled = true`.

   Paste only the token at its hidden prompt. The identity generator asks for
   the name and email your commits for that company should carry. Both values
   must be one line. The email must have exactly one `@`. Neither may contain
   `[`, `]`, `\` or `"`.
4. **Deploy stygies first** (commands, guard, credentials), **then ryza**
   (the SOUL that names them).
5. **Check** as `hermes` on stygies (`sudo -iu hermes`):
   - Egress works: `curl -sSI https://github.com` and
     `curl -sSI https://gitlab.codilas.com`. The hermes uid may reach public
     IPv4 (`machines/stygies/network.nix`). If the GitLab host resolved to a
     private address it would be dropped.
   - `devzero-gh api user --jq .login` / `codilas-glab api user` shows your
     account. glab's `auth status` can't pass: the wrapper uses no stored
     login.
   - The credential helper works for listed repos: `git ls-remote
     https://github.com/<owner>/<name>.git` lists refs. For a non-listed repo,
     check only the exit status, so no token is printed:
     `printf 'url=https://github.com/<other>/<repo>.git\n\n' | git credential fill >/dev/null 2>&1; echo $?`
     prints a non-zero status, without prompting.
   - In a clone of a listed repo:
     - `git config --show-origin user.email` comes from the identity file.
     - `git push --dry-run origin HEAD:refs/heads/main` is refused by the
       Hermes push guard. `--dry-run` still runs pre-push.
   - `devzero-task-status --` is idle, and `~/personal/.current-task` is unchanged.
   - Trial run: in the company room, ask for a small Jira ticket, naming the
     repo key. You should
     see a claim, a plan, then a wait for your `go`. After that it records the
     branch, pushes, and posts the PR/MR link. Repeat once from the app.

Company CI runs on the company's own runners when the PR/MR opens. Nothing
runs on ours; Hermes only reads its status.

#### Adding a repo later

Add it to the company's `repos` in `_work-projects.nix`. For GitHub, also add
it to the fine-grained PAT's selected repositories; for a GitLab fine-grained
token, add the project to the token. Then deploy stygies, then ryza. The key
is the name used in task claims, and must be unique within the company.

#### Token renewal

| Token | Lifetime | Renew |
| --- | --- | --- |
| DevZero GitHub fine-grained PAT | org policy; prefill allows up to 366 days | regenerate on GitHub with the same repos and permissions |
| Codilas GitLab token | ≤365 days by default | create a new one with the same permissions |

Run `clan vars generate stygies --generator <name> --regenerate`, then deploy
stygies. Clan commits the regenerated var by default; that is fine for a
renewal, since nothing else changes with it. The helper and wrappers read the file for each call, so no
restart is needed. An expired token shows up as a Git `Authentication failed`
or a 401 from the wrapper. The identity var changes only if your name or email
does.

### OpenRig

[OpenRig](https://github.com/mvschwarz/openrig) runs teams of coding agents
(Claude Code, Codex, pi, omp) in tmux, managed by a daemon. Each instance is a
microVM on stygies (`modules/rites/openrig.nix`), so its full-permission agents
share no kernel with Hermes or with the other instance. Trial since 2026-12-09.

| Instance | VM | Guest address | Accounts |
| --- | --- | --- | --- |
| `personal` | `rig-personal` | `10.98.1.2` | personal Claude and ChatGPT |
| `work` (planned) | `rig-work` | `10.98.2.2` | DevZero Claude |

**Isolation.** Agents run as `rig` (not in wheel). The VM gets its own
`/home` (50 GiB), `/var` (10 GiB) and a writable store overlay that is emptied
at every start; images live in `/var/lib/microvms/rig-<name>/`. Stygies
forwards the guest with Hermes's egress policy: DNS to the LAN resolvers,
Cerberus 443/2222 and the internet. The rest of the LAN, the other instance,
IPv6 and stygies itself are closed. Guests default to 6 GiB: stygies has
15 GiB for Hermes, its builds and every guest, and QEMU keeps what a guest has
touched. If the host still runs out, the OOM killer prefers a build to a guest
(`OOMScoreAdjust=-500` on `microvm@rig-<name>`).

**Forge identity.** Each instance pushes as its own restricted account,
`rig-<name>` on the cerberus forge, never with the owner's key or token. On
Forgejo 15 the owner can push past required checks and force-merge, so branch
protection bounds only a non-owner. The account reads the repos Hermes works on
(`repos` in `forge-cerberus.nix`), opens pull requests by AGit push
(`git push origin HEAD:refs/for/master -o topic=<topic>`), and its pull request
runs wait for an Approve click. Its SSH key is the stygies Clan var
`openrig-<name>-forgejo-ssh`; QEMU passes it to the guest as a systemd
credential, which lands in `~rig/.ssh/forgejo_ed25519` at every boot, and the
guest pins the forge's host key. Git in the guest commits as `rig-<name>` and
sends `https://forge.<domain>/` remotes over SSH. Instances are listed once, in
`modules/rites/_openrig-instances.nix`.

Enrol a new instance (before or after its first deploy):
1. `clan vars generate terra --generator tofunix-rig-<name>-forgejo-password`
   and `clan vars generate stygies --generator openrig-<name>-forgejo-ssh`.
2. Commit the vars, then `nix run .#tofunix -- apply -target=gitea_user.rig-<name>`
   (the account alone: the token's provider logs in as it), then
   `nix run .#tofunix -- apply` (the key, the read grants and the token).
3. Set the Forgejo token var (below), deploy stygies and restart the VM if it
   was already running.

**Deploys don't restart the VM** (overnight agents would die). Apply guest
changes with `systemctl restart microvm@rig-personal` on stygies when the
agents are idle (`rig down` first).

**Access.** `ssh -J root@stygies rig@10.98.1.2` (the same keys as stygies's
root). Those are your login keys; the agents never get them. From the phone, use an SSH client with stygies as the jump host.

**Claude login.** Each instance gets a `claude setup-token` token (valid about
a year) from a Clan var, not an interactive login. On the PC, signed into the
instance's account (personal: your own; work: DevZero, a token of its own, not
Hermes's):
1. `claude setup-token`, copy the `sk-ant-oat01-…` token, then
   `wl-paste | clan vars set stygies openrig-<name>-claude-token/token` (the
   hidden prompt has mangled long tokens). Commit the var.
2. Deploy stygies, then `systemctl restart microvm@rig-<name>` (deploys don't
   restart the VM).

QEMU passes it in as a credential; `rig-claude-token.service` writes
`/run/rig/claude.env` (tmpfs, rig only) at every boot, and the daemon, its tmux
seats and SSH logins export `CLAUDE_CODE_OAUTH_TOKEN` from it. Rotate it the
same way; revoke it at claude.ai (Settings → Claude Code). Codex has no such
token: its ChatGPT login rotates its refresh token, so it stays a device login
in the guest.

**Forgejo token.** tofunix mints each enrolled account a token
(`gitea_token.rig-<name>`, named `openrig-<name>-seats`), logged in as the
account with its generated password, like ci-bot's. The guest pushes over SSH
with its key; the token is for the API: `write:repository` (editing its pull
requests' title and description), `write:issue` (comments on them) and
`read:user`. The account's read grants bound it. If the account's password and
its var ever differ, every tofunix plan fails at this provider's login: reset
the password on the forge to the var (`forgejo admin user change-password`)
rather than regenerating the var. The token goes to the guest through the
stygies var `openrig-<name>-forgejo-token`, which is set from tofu's output,
not generated:
1. `nix run .#tofunix -- apply` (a new instance: create the account alone
   first, `apply -target=gitea_user.rig-<name>`, since the token's provider
   logs in as it on every plan).
2. Export it without printing it, refusing an empty output (a failed
   `output` would otherwise store an empty token):
   ```sh
   t=$(nix run .#tofunix -- output -raw rig_<name>_forgejo_token) && [ -n "$t" ] \
     && printf %s "$t" | clan vars set stygies openrig-<name>-forgejo-token/token; unset t
   ```
   (`clan vars set` stores stdin as it is, and commits the var.)
3. Deploy stygies, then `systemctl restart microvm@rig-<name>`.

QEMU passes it in like the other credentials, once the var exists (until
then stygies passes no credential and the VM starts without one);
`rig-secrets.service` writes `/run/rig/forgejo-token` (tmpfs, `0600 rig`) at
every boot. A deploy that runs the generators asks for the var once: an empty
answer means no token yet, and the file is then empty (no Forgejo login,
nothing fails). Anything but 40 hex digits leaves it empty too and fails
`rig-secrets`. `rig-fj-login` then logs `fj` in with it (below). Rotate with
`nix run .#tofunix -- apply -replace=gitea_token.rig-<name>` (the old token is
deleted on the forge at once), then steps 2-3.

**Declared settings, people, tmux and git excludes.** Per instance in
`_openrig-instances.nix`, under `openrig.` (`modules/rites/_openrig/options.nix`):
- `settings` (dotted `rig config` keys), `providers` (`provider.selected`,
  default `[ "claude" ]`: what a new kernel boots with; `personal` declares
  `claude` and `codex`, as the trial set it) and `routerLine`
  (`skills.router_line.enabled`, null = the guest's). Before every daemon
  start the unit runs `rig config set` for each and `rig config reset` (to
  OpenRig's default) for a key it set before that is no longer declared
  (`~/.local/state/openrig-nix/config-keys`). Keys set by hand in the guest
  and not declared stay. The build sets each key in a throwaway home, so a
  typo fails the build. A set or reset that the guest's own `config.json`
  makes fail never keeps the daemon down: it is logged, written to
  `~/.local/state/openrig-nix/config-failed`, and `openrig-reconcile` fails
  (`systemctl --user --failed`); the next start tries again. Check with
  `rig config --with-source` (declared keys read `file`).
- `humans.<id> = { displayName; deliveryClass ? "B"; default ? false; }`.
  After each daemon start `openrig-reconcile` (a user unit) adds a missing
  person, sets only display name and delivery class on an existing one
  (bindings, subscriptions and availability stay; it logs the old value),
  and makes the declared default the default. It never removes anyone;
  `journalctl --user -u openrig-reconcile`.
- `gitExcludes`: lines merged into `~/.config/git/ignore` before every start,
  where missing (OpenRig's projection files: `.mcp.json`, `.openrig/`,
  `.claude/…`, `.codex/`). Nothing is removed, so lines Claude Code or the
  agents add stay. No `core.excludesFile` is set (it would replace that
  file; if one is set by hand in `~/.gitconfig`, these lines do nothing).
- tmux comes from `programs.tmux` (`/etc/tmux.conf`): what `rig setup`'s
  `~/.tmux.conf` block set (mouse on, `terminal.history_limit` rows, 10000
  unless declared), otherwise tmux's own defaults, and the socket stays in
  `/tmp/tmux-<uid>` (no `TMUX_TMPDIR`), where the daemon's server is, so
  `tmux attach`, `rig tui` and `rig terminal open` from a login find it.
  `rig setup` isn't run here, so nothing rewrites the old block; on
  `rig-personal` it can go.

**Forgejo rules, Claude Code policy, `fj` and seat tools.** Also per instance
under `openrig.` (`modules/rites/_openrig/options.nix`):
- `forgejo.rules` (default on): the guest runs a copy of the package
  (`_openrig/overlay.nix`) whose `CULTURE-default.md` ends with the Forgejo
  rules (`_openrig/rules.nix`). OpenRig merges that file into every seat's
  CLAUDE.md (AGENTS.md for Codex) as a managed block, the kernel's seats
  included, at the seat's next launch (a VM restart relaunches them all).
  The rules teach: pull requests only through `rig-pr-open --topic <t>
  --title <t> --description-file <f>` (the one push that sets title and
  description, since Forgejo ignores them on later pushes),
  `rig-pr-update --topic <t>` and `rig-pr-edit --pr <n> …`; comments and
  reads with `fj pr comment <n> --body-file <f>` / `fj pr view` (always with
  the text, or fj opens an editor); explicit staging, no OpenRig projection
  files in commits; git and fj as bare commands from the checkout's root
  (`cd … &&`, `git -C` and `VAR=` prefixes don't match the allowances);
  never `gh`; `claude auth status` lying inside a seat; never `exit` a
  seat's pane. `culture.extra` appends more text after the rules. The
  shipped file must match its sha256 in `_openrig/pins.json`, so a release
  that changes it fails the build; `nix run .#openrig-bump` re-pins and
  prints what moved, and that list belongs in the bump PR's description.
- The `rig-pr-*` helpers (always on the seats' PATH) take named options
  only and refuse anything else (unknown arguments, a topic other than
  letters, digits, `.`, `_`, `-`, a multi-line title, a missing or
  over-64-KiB description file). They push exactly one refspec,
  `HEAD:refs/for/<forgejo.integrationRef>` (default `master`), to origin,
  never forced, with `-o topic=`, `-o title=` and
  `-o description={base64}…` built inside; `rig-pr-edit` runs
  `fj pr edit <n> title|body` with the file's text. No other push is
  allowed without asking; the forge account's read-only grants are the
  real bound either way.
- `mcpServers` (default null: OpenRig's own, exa and context7): set to
  `{ <id> = "<url>"; }`, the same copy carries these in the MCP fragments
  OpenRig projects into every Claude and Codex seat (also pinned), and
  Claude Code's managed settings deny the shipped servers left out.
- Claude Code managed settings, `/etc/claude-code/managed-settings.json` (a
  root-owned file; Claude Code 2.1.334 reads it on Linux, and
  `claude doctor` names its rules "managed policy settings"). They apply to
  every Claude process in the guest, the kernel's seats too (those have no
  spec-level rules); Codex seats get the rules text but no policy (no `gh`
  deny, no allowances). `permissions.allow`:
  `allowances.rosters` (edits under `~/.openrig/workspace/rosters/`, so a new
  team's first start doesn't stall on a prompt); `allowances.forgejoGit`
  (`git switch/add/commit *`, `git fetch`, `git fetch origin`,
  `git fetch origin <ref>` exactly (git takes abbreviated options, so
  `git fetch *` would admit `--upload-pack`, a shell command), the three
  helpers, `fj whoami` and `fj pr view/status/search/comment *`, not merge or
  close); `allowances.extra` (`just --list`, `typos`, `typos -w`: the
  current directory only). Git's read commands (status, diff, log, show) need
  no rule: Claude Code runs them by itself and asks for `--output=`.
  `permissions.deny`: `gh` (`forgejo.denyGh`); it holds across scopes and
  in bypass mode.
- `forgejo.cli` (default on): `rig-fj-login.service` (as rig, after
  `rig-secrets`, before the seats start, at most 30 s) writes fj's login,
  `~/.local/share/forgejo-cli/keys.json` (0600), with jq from
  `/run/rig/forgejo-token`: the forge's host, and the alias
  `<host>:2222 → <host>` that sends a checkout's `ssh://…:2222/…` remote to
  the forge's API (fj 0.7.0 would otherwise call `https://<host>:2222/`, and
  `fj auth add-token` only writes that alias if the forge answers at that
  moment). No network, no logout: other logins in the file stay, the new
  file replaces the old in one rename, a rotated token lands at the next
  boot. No token: it logs that and leaves fj as it is.
- `seatTools` (default `just`, `typos`, `jq`, `forgejo-cli`) are on the
  seats' PATH; `devenv = true` adds devenv (off by default: about 290 MiB
  more closure, its own Nix libraries; `nix develop` works without it).

`checks.x86_64-linux.openrig-guest` covers these too: the rules once after
the pristine text (a stale pin fails the overlay's build); fj's login
written offline with the alias, other logins kept, a rotated token replacing
the old, none printed; `fj pr view 1 comments`, `fj pr comment` and
`rig-pr-edit` from a checkout whose origin is `ssh://forgejo@forge.test:2222/o/r.git`
reaching a stub Forgejo over https with the token (and failing without the
alias); `claude doctor` reading the managed file; and `claude -p` in the
seats' mode (`--permission-mode acceptEdits`) against a stub Messages API:
`gh` denied; `git add`, `git commit`, `git fetch origin`, `rig-pr-open`
(one `refs/for/master` push with topic, title and base64 description) and
`rig-pr-update` run without asking; a bad topic or an extra refspec refused
by the helper; a raw AGit push, a second refspec, `--force`,
`git fetch --upload-pack=…` (also abbreviated), `git diff/log --output=` and
`curl` refused; a roster write allowed and one beside it refused. Also the
git excludes in a checkout, a seat (OpenRig's `stub` runtime) getting the
rules in its managed culture block again after a relaunch, and the MCP
overlay's files.

**Teams.** `openrig.teams.<team>` (`_openrig/options.nix`) declares a rig.
`from = "starter"` starts from a team OpenRig ships (its `rig.yaml`, pinned
in `_openrig/pins.json` like the culture file, plus its culture and
guidance files); `spec` lays keys over it (lists such as `pods` replace the
shipped one whole) or is the whole spec without `from`. Every agent seat
runs `runtime` (default `claude-code`; the shipped starter's Codex reviewer
too, and it loses the Codex model) unless `seats.<pod>.<member>.runtime`
says otherwise; `seats.…` also takes `model`, `keepAlive` and
`claudeAllow`. `cwd` is the folder members with cwd `.` work in; every
member must end up with an absolute cwd (the build fails otherwise: `.`
would be the team's spec folder, which is replaced at every start).
Generated specs get `keep_alive: true` (`keepAlive`) and
`permission_policy: builtin:standard` (`permissionPolicy`: one of OpenRig's
built-ins or `none`; null keeps the spec's, the way to a custom policy
file; `builtin:yolo` anywhere in the team needs `allowYolo = true`).
Claude Code seats record no rules of their own, so they keep OpenRig's
team default for `builtin:standard`/`open` (an allow list with
`Bash(rig:*)`, `ls`/`cat`/`grep`, test runners; asks for rig lifecycle
verbs; a PreToolUse hook); the instance's allowances reach them through the
managed settings. A seat with `claudeAllow` (or `claude_permissions` in
`spec`, whose `ask`/`deny` are kept) records rules, which switches the team
default off for it: its rules then start with the default's allow and ask
lists (read from the package at build time), and only the hook is lost.
Codex and terminal members get none. Agents are named
`path:/etc/openrig/package/daemon/specs/agents/…`, a link to the running
package, so a bump changes no spec; the build fails if one doesn't exist in
the package, if `seats` names no member, or if an agent ref or cwd names a
store or npm path, and runs OpenRig's `rig spec validate` on it.
- Before every daemon start, `~/.openrig/specs/<team>/` (OpenRig's user spec
  library) is replaced by the rendered folder when it carries Nix's
  `.nix-owned` marker or doesn't exist. A folder made in the guest under a
  declared name is never overwritten: the daemon's log says so and
  `openrig-reconcile` fails. A Nix folder for a team no longer declared is
  left in place (logged); remove it once no rig uses it.
- After every start, `openrig-reconcile` (`journalctl --user -u
  openrig-reconcile`; `PartOf` the daemon, so a daemon restart stops a run
  and starts a fresh one; its time budget grows with the teams), per team: with `autoUp = true` and no rig of that
  name, `rig up ~/.openrig/specs/<team>/rig.yaml`. A rig that exists is never
  started or stopped, also when it is down (`rig down` is deliberate; bring
  it back with `rig up <team> --existing`). Default `autoUp = false`: the
  owner starts the team (to turn it on, set `openrig.teams.<team>.autoUp =
  true` and deploy; it takes effect at the next daemon start). Right after
  that `rig up`, and whenever a running team has none, it takes a snapshot:
  keep_alive relaunches a fallen seat from one ("No usable snapshot"
  otherwise), and OpenRig's periodic one comes only after 5 minutes. A
  `rig up` cut off half-way (the daemon restarted meanwhile) leaves a
  stopped rig, which autoUp then leaves alone; the log says so (`none of its
  seats was stopped on purpose`): `rig up <team> --existing`, or
  `rig down <team> --delete` and restart the daemon. For a team
  that exists: if any seat names another agent than the Nix spec (a rig
  made from an older or hand-adapted spec), `DRIFT, the rig doesn't run the
  Nix spec's agents` with the seats, and nothing else is touched (the
  folder must also be this build's: `.nix-owned` names it). Otherwise
  `rig doctor --spec` compares pod and seat ids (`pods and seats: Spec
  matches…` or `DRIFT (warn): …`), runtimes are compared seat by seat, and
  from `rig export <team>`: the rig's `permission_policy` and each seat's
  `cwd`, `model`, `keep_alive`, `profile`, `permission_policy` and startup
  files (`DRIFT: <seat> <key> is …, Nix says …`). A Claude Code seat with
  declared rules whose recorded ones differ gets them with `rig seat
  set-permissions <seat> --rules … --reason nix --operator
  openrig-reconcile@nix`, for its next launch (nothing restarts); one that
  records rules Nix doesn't declare is only reported (no command takes them
  back; rebuild the seat). A changed spec reaches a
  running team only by hand: `rig snapshot <team>`, `rig down <team>
  --delete`, `rig up ~/.openrig/specs/<team>/rig.yaml` (a new team in its
  place; conversations start over). It also warns about specs in
  `~/.openrig/workspace/adapted/` (and guest-made ones in `specs/`) that name
  `npm-global` or `/nix/store/`.
- A Codex seat needs `codex login --device-auth` as rig once (eval warns).
- Launch a declared team by its path, not its name: OpenRig also ships a
  `starter`, and `rig up starter` is ambiguous while a rig of that name
  exists.
- The package copy also fixes OpenRig's tmux staging scripts
  (`daemon/dist/adapters/tmux.js`, pinned): they deleted themselves with
  `/bin/rm`, which NixOS lacks, so every seat launch printed
  `/bin/rm: No such file or directory` in its pane and left its script (the
  seat's exported environment) in `~/.openrig/run/tmux-staging/`. They now
  call the store's `rm`. Before every daemon start, scripts there older than
  an hour (`openrig-tmux-send-*.txt` only) are removed.

`checks.x86_64-linux.openrig-guest` covers teams too: the rendered `starter`
(all Claude Code, keep_alive, builtin:standard, agents that exist, no store
or npm path, no rules on the reviewer, the team default's lists plus its own
rule on the builder) and a mixed team (a Codex seat without rules, its model
kept); folders put back, a guest-made one left; a terminal team with
`autoUp` up at boot, a `tmux kill-session` of its seat relaunched by
keep_alive, a stopped rig left down and a deleted one brought back; a send
that leaves no staging script and no `/bin/rm` error, old scripts cleaned at
a start; drift reported for a `starter` made from another spec (left alone)
and for one with a seat missing and a builder in another cwd; on the Nix
spec's own rig, OpenRig's own launch code (run over the daemon's database)
gives the reviewer the team default with `Bash(rig:*)` and the hook, a real
Claude Code launch of it carries them in its argv and leaves no staging
script (the second patched site), the fields match, and changed rules are
put back once (declared) or reported (undeclared).

**First run** (in the guest, as `rig`):
1. `codex login --device-auth` (it stays in `/home`). `claude` is already
   logged in from the token; check with `claude -p "say hi"`.
2. The daemon (`openrig-daemon`, a user unit) starts at boot from the store
   package. Don't also run `rig daemon start`; restart through systemd
   (`systemctl --user restart openrig-daemon`).
3. `rig terminal open saved:kernel` (or `rig tui`) and talk to the operator.

**Package.** `packages.x86_64-linux.openrig` builds `@openrig/cli` from its npm
tarball (`modules/rites/_openrig/`, wired in `modules/rites/openrig-package.nix`)
on node 22 with a generated `package-lock.json`. The guests run it
(`modules/rites/_openrig/guest.nix`): `rig` is the rig user's profile's, the
daemon is `node <package>/…/daemon/dist/index.js`, and `OPENRIG_RIG_BIN`
points seat hooks at `/etc/profiles/per-user/rig/bin/rig`. It carries one
patch: OpenRig copies files out of its install dir with their modes, which from the read-only store leaves rig-owned copies without the
write bit, so a later rewrite fails silently; six sites are patched, each
count-checked before and after, so a release that moves one fails the build.
The build runs `rig --version` and opens an in-memory SQLite database with the
packaged better-sqlite3; `checks.x86_64-linux.openrig-doctor` runs
`rig doctor --json` in a throwaway home and requires `daemon_dist` and
`ui_dist` to pass (the other rows describe the machine). Before the daemon
starts, its unit makes sure the copies in `~/.openrig/{plugins,runtime,reference}`
keep the owner's write bit (not `reference/policies/builtin/`, 0444 on purpose,
nor `~/.claude/skills` and `~/.agents/skills`, whose digests include modes).
`checks.x86_64-linux.openrig-guest` (a VM test, run it locally) boots the guest
part without the microVM: two daemon starts, `rig doctor`, and the version gate.

Bump it on purpose, after reading the release's `CHANGELOG.md`:
`nix run .#openrig-bump -- <version>` rewrites `source.json` (version and
hashes) and `package-lock.json`, then builds the package and the doctor check.
If a patched site moved, re-read it and update `modePatch` in
`_openrig/package.nix`.

**Versions and backups.** Before each start the unit compares the package's
version with `~/.openrig/nix-version`. On a change (or with no record yet) it
backs up `openrig.sqlite` online with the package's better-sqlite3 to
`~/.openrig/backups/nix/<from>-to-<to>-<time>.sqlite` (`unrecorded` when there
was no record), keeping the newest backup of each of the last five
from-versions, then records the new version. An older package than the
recorded one is refused (OpenRig's migrations only go forward): the unit
fails (after systemd's few retries, each refused without touching anything)
and says why in `journalctl --user -u openrig-daemon`.

Roll back on purpose:
1. Revert the bump and set `openrig.allowDowngradeFrom = "<newer>";` on the
   instance (`_openrig-instances.nix`); deploy stygies.
2. In the guest: `systemctl --user stop openrig-daemon`, copy the newest
   `~/.openrig/backups/nix/<older>-to-<newer>-*.sqlite` over
   `~/.openrig/openrig.sqlite`, delete `openrig.sqlite-wal` and `-shm`.
3. `systemctl restart microvm@rig-<name>` on stygies. Drop
   `allowDowngradeFrom` in the next change.

Upgrades: bump, deploy, then when the agents are idle `rig snapshot <team>`
and restart the VM; the gate backs up the database first. The kernel comes
back by itself; rigs that were up need `rig up <team> --existing`.

**Migrating `rig-personal` off the npm install.** The trial installed OpenRig
with `npm install -g` into `~/.npm-global`, and its `starter` rig
(`~/.openrig/workspace/adapted/starter/rig.yaml`) names agent specs inside it,
so that install stays on disk for now, behind the profile on `PATH`.
1. Before the deploy, in the guest: `rig ps --nodes -A`; let `starter` finish
   its task, then `rig snapshot starter`.
2. Deploy stygies, then on stygies `systemctl restart microvm@rig-personal`.
3. After the boot: the gate has made the first backup
   (`ls ~/.openrig/backups/nix/unrecorded-to-*`) and recorded the version; the
   kernel restores itself; `starter` stays down (its seats fell with the VM),
   `rig up starter --existing` brings it back. Check that `command -v rig` is
   `/etc/profiles/per-user/rig/bin/rig`, that
   `jq .rigCommand ~/.openrig/activity-endpoint.json` names the store package,
   and that `rig doctor --json` is green.
4. Move `starter` to its Nix spec (`openrig.teams.starter` in
   `_openrig-instances.nix`: both seats on Claude Code in `/home/rig/pilot`,
   as the hand-adapted spec, plus keep_alive and builtin:standard, which
   keeps OpenRig's team default permissions as the adapted spec has them;
   autoUp off). `starter` is running on rig-personal (both seats, read
   2026-12-09 ~20:00), so the VM restart of the rollout ends its two
   sessions with the kernel's: `rig snapshot starter` first; afterwards
   `rig up starter --existing` brings it back on the adapted spec. After the
   deploy and VM restart that bring it,
   `~/.openrig/specs/starter/` exists and `openrig-reconcile` reports
   `team starter: DRIFT, the rig doesn't run the Nix spec's agents`, listing
   the `~/.npm-global` agent refs, plus the `adapted/starter/rig.yaml`
   warning; nothing is changed. When `starter` is idle, as rig:
   1. `rig ps --nodes --rig starter`; let it finish; `rig snapshot starter`.
      Keep anything you want from its conversations: the new team starts
      fresh.
   2. `rig down starter --delete` (stops its seats and removes the rig
      record; the roster `~/.openrig/workspace/rosters/starter.json` stays).
   3. `rig up ~/.openrig/specs/starter/rig.yaml` (the path: `rig up starter`
      is ambiguous with the shipped spec).
   4. Check: `rig ps --nodes --rig starter --full --json | jq '.[] |
      {canonicalSessionName, runtime, agentRef}'` names
      `path:/etc/openrig/package/…` and `claude-code` for both seats;
      `systemctl --user restart openrig-daemon` (seats keep running), then
      `journalctl --user -u openrig-reconcile -n 20` shows `team starter: pods and seats: Spec
      matches the running rig 'starter'` and no DRIFT or `recording` line;
      `rig doctor --spec ~/.openrig/specs/starter/rig.yaml`. In a seat's
      pane, its first Bash `rig …` read (say `rig whoami`) runs without a
      prompt (the team default reached it).
   5. Once it has done real work: `rm -r ~/.openrig/workspace/adapted/starter`
      (or keep it aside; reconcile warns while it names `npm-global`).
5. Remove the npm install, once nothing names it:
   `grep -rl npm-global ~/.openrig/workspace/adapted ~/.openrig/specs` prints
   nothing and `rig ps --nodes -A --full --json | grep -c npm-global` is 0.
   Then as rig `npm rm -g @openrig/cli` (and `rm -r ~/.npm-global` if
   nothing else is in it), and in a follow-up change set
   `openrig.legacyNpmGlobal = false;` for the instance (drops `~/.npm-global`
   from rig's PATH and `NPM_CONFIG_PREFIX`), deploy and restart the VM.

Declared settings and people on `rig-personal`. Before the VM restart, read
only, in the guest; each must match what `_openrig-instances.nix` declares, or
the first boot changes it (as read on 2026-12-09, it matches):
- `rig gateway human list --json`: `manjo`, display name `manjo`, class `B`,
  and nobody else meant to be the owner (another id for you would get `manjo`
  added beside it and made the default);
- `rig gateway default`: `manjo`;
- `rig config get provider.selected --json`: `claude,codex`, source `file`;
- `git config --global --get core.excludesFile` prints nothing (else the
  merged `~/.config/git/ignore` does nothing).

After the Forgejo token steps above and the VM restart:
1. `journalctl --user -u openrig-reconcile`: no `adding …`, `display-name …`
   or `delivery-class …` lines (they name the old value if the live record
   differed); `systemctl --user --failed` is empty.
2. `rig config --with-source`: `provider.selected` reads
   `claude,codex (source: file)`.
3. `stat -c '%a %U %s' /run/rig/forgejo-token` is `600 rig 40`.
4. `echo ${TMUX_TMPDIR:-unset}` is `unset` and `tmux ls` lists the seats'
   sessions; `tmux show -gv mouse` is `on`; the `# OpenRig managed block` in
   `~/.tmux.conf` can be deleted (it sets the same).

Rolling out the Forgejo rules, policy and `fj` (no var or tofunix change):
deploy stygies; when the agents are idle (`rig ps --nodes -A`, then
`rig snapshot <team>` for each team that is up),
`systemctl restart microvm@rig-<name>`. The kernel restores itself; its seats
relaunch with the rules in their CLAUDE.md. Then, as `rig`:
1. `fj -H forge.ugalabugala.org whoami` names `rig-personal`;
   `jq .aliases ~/.local/share/forgejo-cli/keys.json` has
   `"forge.ugalabugala.org:2222": "forge.ugalabugala.org"`;
   `systemctl status rig-fj-login` is active and its log names no token.
   In a checkout of a repository with an open pull request,
   `fj pr view <n>` shows it.
2. `find ~ -name CLAUDE.md -not -path '*/node_modules/*' -exec grep -cH 'Forge: Forgejo, not GitHub' {} +`
   shows 1 for each relaunched seat's CLAUDE.md (the kernel's included).
3. `claude doctor` lists no "Permission rules that may not work as written"
   and `jq .permissions.deny /etc/claude-code/managed-settings.json` shows
   `gh`. Look at the operator's pane once for an unexpected prompt.
4. `command -v just typos jq fj rig-pr-open rig-pr-update rig-pr-edit` all
   resolve under `/etc/profiles/per-user/rig/bin`.
5. Phase 3's checks above still hold (`systemctl --user --failed` empty,
   `rig config --with-source`, the people, `~/.config/git/ignore` kept its
   own lines).
6. The first pull request a seat opens has its title and description.

### Orca (HOM-216)

[Orca](https://github.com/stablyai/orca) runs coding agents and named "bots" (agents
with their own instructions, memory and schedules). Trial since 2027-01-01, to see if
it works as a small software factory. Its server runs in the `rig-personal` microVM
("OpenRig" above) as the user `orca`; the desktop app on phalanx connects to it.

| Part | Where |
| --- | --- |
| Server | `modules/rites/_openrig/orca.nix`, on per instance with `orca.enable` in `_openrig-instances.nix` |
| Network | stygies:6768, forwarded to the guest for `orca.clients` only: phalanx, and cerberus for the phone's VPN (newt resource `orca`) |
| Desktop app | `nix run .#orca-app` on phalanx (`modules/rites/orca-client.nix`) |
| Projects and bots | `orca.repos` and `orca.bots` in `_openrig-instances.nix`; the bots' instructions and permissions in `modules/rites/_openrig/orca-bots/` |

- **Own user:** Orca writes hooks into the Claude, Codex and Gemini settings of the user
  it runs as. In the guest that is `orca`, not OpenRig's `rig`. On phalanx `orca-app`
  has its own home, `~/.local/share/orca-app`, so your own agents stay untouched. Don't
  start Orca there any other way, such as from `nix shell`.
- **Shared with OpenRig:** the VM's memory, the forge account `rig-personal` (it can't
  merge or push branches) and the Claude token.
- **Declared:** `orca-apply` in the guest clones and adds the projects, and sets each
  bot's instructions (`SOUL.md`), agent, model, tools and schedules. It runs at every start and when a
  bot is created. What a bot or you change in `SOUL.md` is replaced; the last version
  is kept as `SOUL.md.before`. To change a bot, change its file here.
- **Not declared:** creating a bot, pairings, chats, a bot's memory and Codex's login.
  They live in `/home/orca` in the guest, which has no backup. Orca lets only its app
  create bots, so that bots can't; don't work around it.
- **Models:** each bot has one. For other models it starts workers, as
  `orca-bots/workers.md` tells every bot: Claude first, then Qwen and DeepSeek through
  `omp`, with the shared `pi-api-keys`, and Gemini through `agy`. All agents in the guest can read
  those keys.
- **Kaneo:** the Planner only, signed in as you, so it can do what you can. The guest
  reaches it through cerberus's Caddy guard, never the Traefik VIP. That opens Kaneo for
  Hermes on stygies too, which shares the address.
- **Keyring:** Orca saves a bot's tool logins only in one, so the server starts with a
  gnome-keyring of its own. Its key is `~orca/.local/share/orca-keyring.key`; without
  that file, delete `~orca/.local/share/keyrings` too and sign in again.
- **No Orca account.** Don't sign in to one: Slack, GitHub, Linear, webhooks and the
  phone relay all go through Orca's cloud. Telemetry is off.

**Set up,** after deploying stygies:

1. Restart the VM when no OpenRig agent is working (deploys don't):
   `ssh root@stygies systemctl restart microvm@rig-personal`.
2. Codex only: `ssh -t -J root@stygies orca@10.98.1.2 codex login --device-auth`.
3. Pair: `ssh -J root@stygies orca@10.98.1.2 orca-ide pair --address 192.168.1.248`
   prints an `orca://pair` link. It is a password. In `orca-app`: Settings, Remote
   Orca Servers, Add Server.
4. In the app, create each declared bot on that server, with the same name and an empty
   description. `orca-apply` fills in the rest within a few minutes.
5. Planner, on phalanx: `nix run .#orca-app -- bot tools connect kaneo --bot Planner
   --environment stygies` prints a page to open. The browser ends on a page that can't
   load: paste its address into the same terminal. In the guest the command can't show the page.
6. Gemini workers: `ssh -t -J root@stygies orca@10.98.1.2 agy`, and sign in.
7. Phone: with the Pangolin VPN on, scan the code of `ssh -t -J root@stygies
   orca@10.98.1.2 orca-ide pair --mobile --address 192.168.1.248` in Orca Mobile. It is
   a password too.

**Check:** `journalctl -u orca-server -u orca-apply` in the guest; `MISSING` names a bot
to create. **Apply again:** `systemctl restart orca-apply` there, as root. **Remove a paired device:**
`orca-ide pair devices`, then `orca-ide pair revoke <id>`, as `orca`. **Upgrade:** it
moves with the flake's llm-agents; the app and server should stay on one version.
**Remove it all:** set `orca.enable = false`, delete `orca-client.nix`, deploy, restart
the VM, then delete `/home/orca` there and `~/.local/share/orca-app` on phalanx.

## Cluster applications

The applications on taghmata are under `modules/taghmata/nixidy/apps`. Each is
a flake-parts module that declares itself, so adding a file adds an
application:

```nix
{self, ...}: {
  nixidy.envs.prod.apps.example = {charts, config, ...}: {
    applications.example = { ... };       # an ordinary nixidy module
  };

  # Only if the application needs them: a chart nixhelm does not have, and
  # typed options for the chart's custom resources.
  perSystem = {pkgs, ...}: {
    nixidy.charts."vendor/example" = ./chart;
    nixidy.crds.definitions.example.chart = ./chart;
  };
}
```

`default.nix` is the entry of an application's directory; files it imports
are prefixed with `_` so they are not loaded as flake-parts modules.
`nixidy.envs.prod.disabledApps = ["example"]` leaves one out. The flake-parts
support itself is `nixidy/flake-module.nix`, and what is specific to this
cluster is `nixidy/taghmata.nix`.

They are grouped like the noosphere domains, with three groups that exist
only in the cluster: `enginarium` (what the cluster runs on), `datavault`
(storage) and `augur` (observability), plus `cogitator` (everyday tools) and
`fabricata` (products built from rust-app-template).
Besides nixidy's own options, an application can use:

| Option | For |
|---|---|
| `sopsSecrets = ["name"]` | Shipping a cluster secret generated in `taghmata/reliquary` |
| `ingresses.<name>` | A single-host Traefik ingress with a certificate, Glance dashboard entry and auth mode. `ingressAnnotations` builds the same annotations for charts that render their own Ingress |
| `garage.keys.<name>` (beside `applications`, not inside it) | An S3 key and its buckets on `garage-main` or `garage-backup`, with the credentials reflected into the application's namespace |
| `templates.cnpg-database-cluster`, `templates.garageObjectStore`, `templates.rust-service` | A PostgreSQL cluster, its backup object store, a rust-app-template service |

Every `ingresses.<name>` declares who may use it (HOM-76), with exactly one
of `sso.groups = [ ... ]` (Pocket ID single sign-on in front, apps/pharos/sso),
`auth.native = "<why>"` (the app does its own login) or
`auth.public = "<why>"` (deliberately open to the LAN and the VPN). There is
no default: with none, or more than one, the render fails, naming the
application and the Ingress. `auth.native` and `auth.public` render nothing;
the reason is for the reader. Ingresses built outside the helper
(`ingressAnnotations` charts, `templates.rust-service`, plain
`resources.ingresses`) are not checked yet.

`nix run .#render-prod` renders the manifests into
`modules/noosphere/taghmata/nixidy/manifests/prod`; what ArgoCD applies is that
committed copy. `nix build .#nixidyChecks.x86_64-linux.prod` fails, listing the
files, when that copy is not what the sources render: after a flake update
that moved a chart, or a change nobody rendered. `nix run .#gen-crd`
regenerates the CRD option modules.

After each scheduled input update, Machines puts the lock, regenerated CRD
options and production manifests in the same `ci-flake-update` pull request,
with one render commit per application. Review the rendered diff before
merging: merging is the deploy. `rituals/render-manifests-pr.sh` also runs by
hand for a render-only PR; `--no-push` only makes the commits.

### PriorityClasses, PodDisruptionBudgets and node drains (HOM-77)

PriorityClass ladder, highest to lowest (`apps/enginarium/priority-classes`,
plus `longhorn-critical` from Longhorn and `best-effort-apps` from `descheduler`):

- `system-node-critical` (`2000001000`) / `system-cluster-critical` (`2000000000`):
  built-in; control plane, CoreDNS, Calico, `csi-nfs`, `metrics-server`, `rke2-multus`, `nix-node`.
- `longhorn-critical` (`1000000000`): all Longhorn workloads.
- `platform-critical` (`1000000`, `PreemptLowerPriority`): ingress, auth, secrets,
  network, Garage and CNPG; lets node-pinned pods reclaim headroom after a reboot
  without preempting Longhorn or `system-*`.
  Pocket ID (and its database), oauth2-proxy, sops-secrets-operator, the CNPG
  operator and its barman plugin, garage-operator, local-path-provisioner, MetalLB,
  tigera-operator, whereabouts and the snapshot controller have it. Traefik, the
  Garage storage pods and the other production databases get it in their own PRs,
  because each of those restarts something people notice. `pg-pilot` stays unset.
- `platform` (`100000`, `Never`): GitOps, CI, registries, alerting, cert-manager;
  schedules ahead of user apps and evicts after them without preempting pods.
  Applied in PR 3: 3a covers ArgoCD, cert-manager, redis-operator, Reloader, the
  VictoriaMetrics/Logs stack, node-exporter, nixkube-bundles and the backup/pruner
  CronJobs; 3b covers Forgejo, ncps and Zot (merge 3b with CI idle).
- Default (unset, `0`): stateful user apps.
- `best-effort-apps` (`-100`, `Never`): Tier A `lucius` apps, the `yarr` media
  stack and its Exportarr exporters, and expendable web apps (glance, searxng,
  tautulli, excalidraw, moodist, the pilot canary, Garage block
  census); evicted first under node memory pressure.

The descheduler's `DefaultEvictor.priorityThreshold` is `platform-critical`
(HOM-77): only pods strictly below `1000000` are evictable, so
`platform-critical` and above are never evicted by it; `platform`, default and
`best-effort-apps` stay evictable. The descheduler itself runs as `platform`
(`Never`), so it never preempts app pods to get scheduled on a full node.

**PDB ownership (never duplicate):** overlapping PDBs block eviction when either
disallows disruption. Operators/charts already own PDBs for CNPG (`<cluster>-primary`
on multi-instance clusters, `<cluster>` on 3-instance clusters; `enablePDB: false`
on 1-instance `pg-memos`, `pg-pilot`, `pg-kitchenowl`, `pg-anchor` and `pg-kaneo`), Longhorn (`csi-attacher`, `csi-provisioner`,
per-node `instance-manager-*`, chart `longhorn-global-manager`), Garage
(`spec.storage.podDisruptionBudget` on `garage-main`/`garage-backup`), Calico
(`calico-typha`), `pocket-id`, `oauth2-proxy`, `cloudnative-pg`, and `rke2-coredns`
(`HelmChartConfig`). Never add PDBs to single-replica workloads or DaemonSets
(`rke2-traefik` is a DaemonSet skipped by `--ignore-daemonsets`; HA is rolling
one node at a time).

**Worker drain blockers (for HOM-75):** drain one worker at a time with
`--ignore-daemonsets --delete-emptydir-data`.

- `terra`: Longhorn `instance-manager` PDB (`ALLOWED: 0`) blocks while
  `searxng-pvc` (1-replica `longhorn-rec-1`) keeps its only replica here. Four CNPG primaries switch over;
  Garage storage stays `Pending` on `local-path` until return.
- `luna`: `pg-memos`/`pg-pilot` no longer block once `enablePDB: false` syncs.
  Longhorn `instance-manager` still blocks if any degraded or lingering
  `longhorn-cnpg-strict-local` volume has its last replica here; all 6 Longhorn
  `share-manager` pods sit on `luna`, and `vmalert`/`vmalertmanager`/`prober`
  are pinned here (alerting goes dark during reboot).
- `sol`: `argo-cd-application-controller-0` (2 GiB) stays
  `Pending` while `sol` is down (`terra`/`luna` lack 2 GiB free).

### Bumping the flake by hand

`nix run .#flake-bump -- [input ...]` (in the devshell: `flake-bump`) bumps
the named root inputs, or every root input except `cuda-packages` when none
are named. That is the same set the scheduled bot moves; `cuda-packages`
moves only when named, after its upstream CI has uploaded the builds. It
needs a clean tree on a branch and leaves up to three commits on it:

1. `chore(flake): bump <inputs>` or `chore(flake): bump all inputs`, listing
   each moved root input `old -> new`. The ancestry check (`flake-ancestry`)
   runs before this commit; if it fails, nothing is committed and
   `git checkout -- flake.lock` discards the update.
   For an intended rollback or source change, the checker prints the pin
   tuple to approve. Discard the update and rerun with it and a reason:
   `flake-bump --ancestry-exception '<input/path> <old> <new> <reason>' [input ...]`
   (repeat the option for each move; the trailer as printed, with its
   `Flake-Ancestry-Exception:` key, is accepted too). It becomes the
   `Flake-Ancestry-Exception` trailer of this commit, where the hook and
   the PR job read it ([Secret scanning](#secret-scanning)). The tuple names
   exact revisions: if the input moves again before the rerun, the checker
   asks for a new one.
2. `chore(nixidy): regenerate CRD options for the flake bump`, if `gen-crd`
   changed `modules/taghmata/nixidy/_generated`.
3. `chore(nixidy): render prod for the flake bump`, if the prod manifests
   changed.

Then it runs the pre-push hook's lock check on the result and prints the
next step: `git push` on master, otherwise
`git push origin HEAD:refs/for/master -o topic=<topic>`. It never pushes and
never resets. If the render fails, the lock (and CRD) commits stay. A
render that does not build with the new inputs needs a source fix (as in
#536): fix it on top, or undo with the `git reset --hard <sha>` it prints.

A lock change is checked by the pre-push hook
([Secret scanning](#secret-scanning); an AGit push gets the ancestry check
only, and the PR job does the rest), the required PR job and the
master-push check. Root revisions must only move forward, `gen-crd` on the
committed lock must reproduce the committed CRD options exactly, and
`nix build .#nixidyChecks.x86_64-linux.prod` must pass. When the CRD options
drift, the check lists the files and the fix:

```sh
nix run .#gen-crd && nix fmt -- modules/taghmata/nixidy/_generated &&
  git add -- modules/taghmata/nixidy/_generated &&
  nix run .#render-prod && git add -- modules/noosphere/taghmata/nixidy/manifests/prod
```

Stage the CRD options before rendering: a Git flake ignores untracked
files, so a new option file would be missing from the render. Then commit,
or redo the bump with `flake-bump` from before it. For stale manifests it
asks for `nix run .#render-prod`. For a render that fails to build, it says
a source fix is needed.

The scheduled path is the Machines workflow's `update` job:
`rituals/machines-flake-update.sh` updates and checks ancestry, and
`rituals/render-manifests-pr.sh` regenerates and renders. It publishes all of
it as the `ci-flake-update` pull request. The bot, the checks and flake-bump
take their gen-crd, `nix fmt` and render commands from
`rituals/check-locked-render.sh` (`crd`, `render`, `verify`), so they can't
drift apart.

### Garage keys

A Garage S3 key is a `GarageKey` (garage-operator), declared through `garage.keys.<name>`
(`modules/taghmata/nixidy/_modules/garage-keys.nix`). The operator writes the key's Secret.
There are two kinds, decided by whether `secret` is set:

- **native** (`secret` set): the GarageKey lives in `secret.namespace` and is rendered into
  `applications.<secret.application>`. It imports its credentials from the app Secret
  (`importKey`), writes that Secret into its own namespace, and carries the permanent fence. A
  `GarageReferenceGrant` in `garage-operator` lets it reference the cluster and buckets across
  namespaces.
- **operator-only** (no `secret`): the GarageKey lives in `garage-operator`, next to the
  clusters. Its credentials are either generated deterministically by the operator, or imported
  from a Secret in `garage-operator` via `importSecret` (for consumers outside the cluster, e.g.
  `opentofu`, `sccache`).

**The fence.** On a native key that imports (`importKey`, the default),
`garage.rajsingh.info/resolved-import-access-key-id: FENCED-<id>` deliberately disagrees with the
key's real ID. Deleting a fenced GarageKey (or its namespace or app) then leaves it stuck in
`Deleting` with "refusing GarageKey finalization" instead of **destroying the Garage key** (and every
app's access to its data). Tested on a throwaway key on 2026-12-12. To really delete one: check the
Garage key is no longer needed, then
`kubectl --context default -n <ns> patch garagekey <k> --type=json -p '[{"op":"remove","path":"/metadata/finalizers"}]'`
and `garage key delete --yes <id>` by hand.

**Adding a new native key from scratch.** A brand-new key has no app Secret to import from and no
access key ID yet, so declare it with `importKey = false` and no `accessKeyId`. The operator mints
the key and writes the Secret into `secret.namespace`. Once the GarageKey is Ready, add
`accessKeyId` (its public ID), which adds the fence, and keep `importKey = false`: the operator
rejects adding `importKey` after creation.

**Disaster recovery onto a fresh cluster.** A native key's import runs only while its
`status.accessKeyId` is empty, and it rejects a fence that disagrees with the imported ID. So for the
first import after a rebuild, the Secret named in `importKey.secretRef` must exist again (restored)
and the fence must be removed until the key is Ready; then put it back.

### Garage-backup metadata restore (HOM-251)

**Not yet drilled.** Run the read-only drill below first, and fix these steps after the first real
use.

`garage-backup` keeps its data blocks on the Synology (`synology-nfs`) but its SQLite metadata on
`local-path` PVs under `/mnt/storage/garage` on luna, terra and sol. Without the metadata, the
blocks on the NAS can't be read, and that takes every CNPG Barman backup with it. Garage writes a
metadata snapshot every 6 to 7.2 hours (`metadataAutoSnapshotInterval`) into
`<pv>/snapshots/<UTC time>/db.sqlite` and keeps the two newest. terra's borg job (00:10 and 12:10)
copies the newest complete one, with the node's identity files, to
`/mnt/storage/garage-metadata-backup-staging/current`, and archives that to the NAS, from where it
goes on to Koofr ("Backups" > "How it works").

One node is enough while the layout has replication factor 3 on exactly 3 storage nodes: every
partition, so all metadata, is on every node, and terra's data PV `data-garage-backup-1` on the NAS
holds every block. With more storage nodes than the replication factor this no longer holds, and
`backup.garageMetadataHosts` in `modules/cartographa/_chart.nix` must name one host per node. If
the NAS is lost as well, the blocks are gone and the metadata is useless. That case is outside
this backup.

`current/` holds:
- `db.sqlite`, the snapshot (a `VACUUM INTO` copy, which passed `quick_check` when it was staged);
- `node_key` and `node_key.pub`. They are required: the GarageNode `garage-backup-storage-1` pins
  `spec.nodeId`, which the webhook won't let change, so terra must come back as the same node;
- `cluster_layout`, `data_layout` (if Garage had one) and `peer_list`;
- `SNAPSHOT`, with the snapshot's `name`, `epoch` (its start), `size` and `source`. It is not a
  Garage file.

**Drill (read-only, from a workstation).** As "Backups" > "Restore drill" A, with `m=terra`:
```sh
borg list                       # the newest terra archive
borg extract --list ::<archive> mnt/storage/garage-metadata-backup-staging/current
cd mnt/storage/garage-metadata-backup-staging/current
cat SNAPSHOT                    # epoch within ~19 h of the archive's time
sqlite3 db.sqlite 'PRAGMA integrity_check'          # ok
sqlite3 db.sqlite "SELECT name FROM sqlite_master WHERE type = 'table'" | head
ls -l node_key node_key.pub cluster_layout
```
Delete the extract afterwards: `node_key` is the node's private key. Record the drill in the table
under "Restore drill".

**Restore: the bare-metal disks lost, the NAS intact.** All `kubectl` writes use
`--context default`. ArgoCD doesn't self-heal `garage-operator` (`selfHeal: false`), so a manual
scale holds until the next sync. Don't merge garage-operator changes until this is done.
1. Stop the operator and the three storage StatefulSets, so that no pod starts Garage on an empty
   directory. A fresh start writes a new `node_key`, which no longer matches the GarageNode:
   ```sh
   kubectl --context default -n garage-operator scale deploy/garage-operator --replicas=0
   kubectl --context default -n garage-operator scale \
     sts/garage-backup-storage-0 sts/garage-backup-storage-1 sts/garage-backup-storage-3 --replicas=0
   ```
2. Find terra's metadata PV directory. The PV objects live in etcd, so they survive:
   ```sh
   pv=$(kubectl --context taghmata-ro -n garage-operator get pvc metadata-garage-backup-1 -o jsonpath='{.spec.volumeName}')
   kubectl --context taghmata-ro get pv "$pv" -o jsonpath='{.spec.hostPath.path}'
   ```
   On terra, as root, create that directory if the new disk lacks it (`install -d -m 0777`, as
   local-path makes it) and make sure it is empty, with no stale `db.sqlite-wal` or
   `db.sqlite-shm`.
3. Extract `current/` from terra's newest archive as in the drill, and check it the same way. Copy
   `db.sqlite`, `node_key` (keep it `0600`), `node_key.pub`, `cluster_layout`, `data_layout` (if
   there) and `peer_list` into the PV directory. Don't copy `SNAPSHOT`.
4. Start terra's node alone:
   `kubectl --context default -n garage-operator scale sts/garage-backup-storage-1 --replicas=1`.
   Then check `kubectl --context default -n garage-operator exec garage-backup-storage-1-0 -- /garage status`:
   terra's ID is `0b856d9c…`, and luna and sol show as down. `/garage layout show` should give the
   layout from before. With 1 of 3 nodes, quorum operations fail until a second node is back.
5. luna and sol lost their node keys, so they come back as new nodes. Replace them the way
   `garage-backup-storage-3` was added (`_cluster-backup/default.nix`): a new GarageNode pinned
   to the host, with fresh PVCs. Reusing an old claim for a new identity is rejected. For
   `garage-backup-storage-0`, whose `spec.nodeId` is pinned, remove it in Git rather than editing
   it. Remove the dead node IDs from the layout and apply it (`/garage layout remove <id>`,
   `/garage layout apply --version <n>`). If the layout update waits on the dead nodes, see
   `/garage layout skip-dead-nodes --help`. Nothing is missing here, because terra has every
   partition and block. The new nodes then sync from terra.
6. Scale `deploy/garage-operator` back to 1 and let it reconcile. Check `/garage status`
   (3 nodes up), `/garage stats`, and that a CNPG cluster archives WAL again (`ContinuousArchiving`
   True). The old data PVCs of the replaced nodes stay on the NAS until deleted by hand.

### Generated secrets (HOM-218)

Prompt-based clan vars generators are being replaced by minted values, in
stages (the audit is ~/.herdr/notes/hom218-prompt-audit.md). PR 1 generated the
Postgres/CNPG passwords; PR 3 covers Kaneo's auth secret, the S3 keys and the
Pocket ID OIDC client secrets. The rule for every change is HOM-97: no
`validation` is set, so clan's validation hash is null and none of these vars
are regenerated on merge — the committed value stays until a deliberate
`clan vars generate --regenerate` or a `clan vars set`.

| Generator | Before | After |
|---|---|---|
| `kaneo-auth` | prompt `auth-secret` (persist) | `random.auth_secret = "-hex 32"` (64 hex), same file/name and `setup` validation. Rotation logs everyone out (Better Auth sessions). |
| `s3-longhorn-backup` | prompted S3 key + endpoint | removed — Longhorn backs up to NFS (`BackupTarget`), nothing consumed the S3 key. |
| `tofunix-s3-secrets` | prompted access key id + secret | self-mints a Garage-format pair (`GK` + 24 hex / 64 hex), same file/keys. Do **not** `--regenerate` until the `opentofu` GarageKey imports the key. |
| `garage-main-ui-oidc-secret`, `garage-backup-ui-oidc-secret` | prompted client secret | removed — OpenTofu writes these Secrets (`pharos/clients.nix`). |
| `karakeep-sso-secret` | prompted client id + secret | removed — OpenTofu writes `karakeep-oidc`, which the app reads via envFrom. |
| `forgejo-oidc` (cerberus) | prompted client id + secret | set from tofunix outputs (`forgejo_nix_client_id`, `forgejo_nix_client_secret`) via `clan vars set`. |
| `openrig-<name>-forgejo-token` | prompted token | set from tofunix output `rig_<name>_forgejo_token` via `clan vars set`. |

**`tofunix-s3-secrets` cut-over and rotation (HOM-254; untested).** Run this
cut-over with the HOM-248 rotation of `tofunix-s3-secrets` (last); HOM-254
stays open until then.

- `spec.importKey` is immutable (CRD CEL + `vgaragekey.kb.io`), so adding
  `importSecret` in place fails apply and ArgoCD sync.
- Deleting an unfenced `GarageKey` destroys the key in Garage and leaves a
  permanent tombstone (`409 KeyAlreadyExists`), so an old ID cannot be re-imported.
- On creation, `garage-operator` snapshots `importKey.secretRef` into immutable
  etcd Secret `opentofu-import-snapshot` and never rereads the source Secret.
  Seed `opentofu-s3-import` imperatively (no X25519 `SopsSecret` in Git, which
  would undo HOM-248 PQ encryption) and delete it once Ready; `garage-main`-only
  rebuilds still re-import from etcd.

Owner-only pre-flight check (untested; run on `master` with `--context default` —
prints neither key ID nor secret; reads `Secret` via `kubectl get secret -o jsonpath`):

```sh
(
  set -euo pipefail
  secret=vars/shared/tofunix-s3-secrets/tofunix-s3-secrets/value
  test "$(kubectl --context default -n garage-operator get garagekey opentofu -o jsonpath='{.status.phase}')" = "Ready"
  sec=$(kubectl --context default -n garage-operator get garagekey opentofu -o jsonpath='{.status.secretRef.name}')
  test -n "$sec"
  h() { local d; d=$(tr -d '\r\n'); test -n "$d"; printf '%s' "$d" | sha256sum | awk '{print $1}'; }
  ak=$(sops decrypt --input-type yaml --extract '["access_key_id"]' "$secret" | h)
  sk=$(sops decrypt --input-type yaml --extract '["secret_access_key"]' "$secret" | h)
  test "$ak" = "$(kubectl --context default -n garage-operator get garagekey opentofu -o jsonpath='{.status.accessKeyId}' | h)"
  test "$ak" = "$(kubectl --context default -n garage-operator get secret "$sec" -o jsonpath='{.data.access-key-id}' | base64 -d | h)"
  test "$sk" = "$(kubectl --context default -n garage-operator get secret "$sec" -o jsonpath='{.data.secret-access-key}' | base64 -d | h)"
  AWS_ACCESS_KEY_ID=$(sops decrypt --input-type yaml --extract '["access_key_id"]' "$secret" | tr -d '\r\n')
  AWS_SECRET_ACCESS_KEY=$(sops decrypt --input-type yaml --extract '["secret_access_key"]' "$secret" | tr -d '\r\n')
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
  nix shell nixpkgs#awscli2 -c aws --region main --endpoint-url https://s3.main.garage.noosphere.uk s3api head-object --bucket opentofu --key terraform.tfstate >/dev/null
  nix shell nixpkgs#awscli2 -c aws --region main --endpoint-url https://s3.main.garage.noosphere.uk s3api head-object --bucket opentofu --key network.tfstate >/dev/null
  echo "OK: tofunix-s3-secrets matches live GarageKey/opentofu and opens both states"
)
```

Cut-over and rotation (untested, owner-only, `--context default` throughout; run
all steps in one shell so `$old_id` stays set, and do not run `tofunix` or merge
other PRs to `master` between steps 1 and 5):

1. Run the pre-flight check above and record `old_id=$(kubectl --context default -n garage-operator get garagekey opentofu -o jsonpath='{.status.accessKeyId}')`. On a branch, regenerate `tofunix-s3-secrets` (`clan vars generate terra --generator tofunix-s3-secrets --regenerate`), set `garage.keys.opentofu.importSecret = "opentofu-s3-import"` (`_cluster-main/default.nix`), run `nix run .#render-prod`, verify `nixidyChecks` / `nix fmt` / `secret-scan`, commit both, and open the PR (server dry-run on `GarageKey-opentofu.yaml` fails until step 3 removes the old CR).
2. Switch off auto-sync on `garage-operator` so no sync recreates `GarageKey/opentofu` without `importKey`:
   `kubectl --context default -n argocd patch application garage-operator --type=json -p '[{"op":"remove","path":"/spec/syncPolicy/automated"}]'`
3. Fence and delete the live CR so `$old_id` stays alive in Garage as rollback:
   `kubectl --context default -n garage-operator annotate garagekey opentofu "garage.rajsingh.info/resolved-import-access-key-id=FENCED-$old_id"`
   `kubectl --context default -n garage-operator delete garagekey opentofu --wait=false`
   Wait for `status.phase=Deleting` ("refusing GarageKey finalization"), then strip finalizers:
   `kubectl --context default -n garage-operator patch garagekey opentofu --type=json -p '[{"op":"remove","path":"/metadata/finalizers"}]'`
4. From the PR branch checkout, seed ephemeral `Secret/opentofu-s3-import` via stdin (never argv or disk):
   `( set -euo pipefail; s=vars/shared/tofunix-s3-secrets/tofunix-s3-secrets/value; AK=$(sops decrypt --input-type yaml --extract '["access_key_id"]' "$s" | tr -d '\r\n'); SK=$(sops decrypt --input-type yaml --extract '["secret_access_key"]' "$s" | tr -d '\r\n'); test -n "$AK" && test -n "$SK"; AK=$AK SK=$SK jq -n '{apiVersion:"v1",kind:"Secret",metadata:{name:"opentofu-s3-import",namespace:"garage-operator"},type:"Opaque",stringData:{"access-key-id":env.AK,"secret-access-key":env.SK}}' | kubectl --context default create -f - )`
   Merge the PR, sync `garage-operator` manually once ArgoCD sees the new commit, wait for `GarageKey/opentofu` `Ready` (`opentofu` bucket access and `Secret/opentofu-import-snapshot` present), then restore auto-sync:
   `kubectl --context default -n argocd patch application garage-operator --type=merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":false}}}}'`
5. Switch to updated `master`, verify `nix run .#tofunix -- plan` and `nix run .#tofunix.network -- plan`, then delete the ephemeral Secret (`kubectl --context default -n garage-operator delete secret opentofu-s3-import`).
6. Only after both plans pass, delete the old key (`kubectl --context default -n garage-operator exec garage-main-storage-0-0 -- /garage key delete --yes "$old_id"`; if the shell closed, recover `$old_id` via `/garage key list` — the `opentofu` entry whose ID differs from current `GarageKey/opentofu` `.status.accessKeyId`). **Rollback before step 6:** `git revert` the PR, delete the new `GarageKey/opentofu` and ephemeral Secret, and restore auto-sync; `$old_id` still opens both states. Later rotations repeat steps 1–6 (a fresh key ID is mandatory; `opentofu-import-snapshot` never rereads the source Secret).

### Kaneo on the cluster

Kaneo runs at `https://kaneo.noosphere.uk` on taghmata (LAN/VPN only), with
CNPG `pg-kaneo` and the existing attachments bucket and imported key on
garage-main. The cluster's PostSync Job manages the serving origin's CORS
policy. The old `https://kaneo.ugalabugala.org` still sends an uncached 307
that preserves the path and query.

**Login:** Pocket ID (group `users`) or a Kaneo password. Pocket ID signs in
to an existing Kaneo account only if the emails match and that account's email
is verified in Kaneo; Kaneo sends no mail here, so an older account may not be.

**MCP clients** (Claude Code, Hermes) register themselves, and Kaneo 2.48 forgets
a registration and its token after 30 days. Claude Code then fails with
`invalid_client`: in `/mcp`, choose "Clear authentication" for kaneo, then
"Authenticate".

The user confirmed the migration on 2026-12-08. Before deploying Cerberus
without the old container and nightly backup, take a final custom-format
`pg_dump -Fc kaneo` as the local Postgres administrator onto
`/mnt/nas/postgres_backup/manjo`. Verify the NAS mount, archive and checksum;
rehearse a scratch restore before retiring the database.

After Cerberus deploys, verify the old container and backup timer are gone,
the redirect works, and the cluster UI can upload and download an attachment.
NixOS does not drop the old database or role. With explicit retirement
approval and no remaining sessions or role dependencies, drop `kaneo` from
**Cerberus's local PostgreSQL only**, then drop the local `kaneo` role.
Do not touch CNPG, the Garage bucket or the cluster's authentication secret.

### Redis (OT redis-operator)

`apps/enginarium/redis-operator` runs the OT-CONTAINER-KIT redis-operator
(nixhelm's `ot-container-kit/redis-operator` chart 0.27.0, which also feeds the
generated CRD options). The chart installs its four CRDs, with
server-side apply because each is over the 256 KiB client-side limit. Each
application declares its own `RedisReplication`. The operator builds the Redis
and Sentinel StatefulSets, plus a `<name>-master` Service. Clients don't use
that Service; they go through HAProxy (below). The operator relabels the master
only once both StatefulSets are fully Ready, so with a node down and a Redis pod
Pending, `-master` keeps pointing at the dead pod.

The first instance is `ncps-redis` in the ncps app
(`apps/scriptorium/ncps/_redis.nix`). It runs three Redis pods (a master and
two replicas) and three Sentinels, one of each per node, with 1Gi Longhorn
volumes and the exporter. ncps uses it for its locks (below). A `storage`
block turns on AOF and RDB in the OT image. ncps does not need that;
Forgejo's instance will. `storage.keepAfterDelete` keeps the PVCs when the RedisReplication is deleted
(otherwise the operator's finalizer removes them). `maxmemory` (about 70% of the
container limit, `noeviction`) comes from a ConfigMap, because in v0.27.0
`maxMemoryPercentOfLimit` does nothing unless the init-container config feature
gate is on. Redis and Sentinel share one password secret.

Clients use `ncps-redis-haproxy.ncps:6379` (`apps/scriptorium/ncps/_redis-haproxy.nix`,
nixhelm's haproxytech/haproxy chart 1.31.2).
It runs two HAProxy pods that check each Redis by its pod DNS name. The check
sends AUTH and PING, then INFO and QUIT in one send, and routes only to the
Redis whose reply matches `role:master … connected_slaves:[1-9]`. ncps reaches
it as `ncps-redis-haproxy:6379` with the password from `ncps-redis-password`.
HAProxy has its own exporter on :8404 (ServiceMonitor from the chart). The config and its check semantics were proven against the
real image in a NixOS VM test (HOM-45).

Split brain: a master that crashes comes back from its AOF as a master, and
stays one until Sentinel demotes it. Checking `role:master` alone would let
HAProxy send new connections to it as well. The writes that land there are lost
when it resyncs. Requiring a connected replica keeps it out, since a rebooted
ex-master has none. `on-marked-down shutdown-sessions` cuts open sessions to a
server that goes down, so pooled clients reconnect to the current master. The
cost: a few seconds after each promotion until Sentinel re-points a replica, and
nothing is served if the master loses both replicas (two nodes down, which also
loses Sentinel quorum). `min-replicas-to-write` would also cover a network
partition. It is left for Forgejo's instance.

Redis keeps required anti-affinity (one per node). With HAProxy in front, a
Pending pod no longer freezes routing. The operator still stalls while any pod
is Pending, so during a node outage a Sentinel that restarts is never pointed
back at the master. Quorum then rests on the two that did not restart.

One-time setup, before the first render that includes it:

```bash
clan vars generate terra --generator ncps-redis-password
```

Sync order: `redis-operator` first (CRDs and the operator), then `ncps`. The
RedisReplication carries `SkipDryRunOnMissingResource=true`, which only skips
the dry run. If ncps syncs before the CRDs exist, applying that resource still
fails with "no matches for kind". The ncps Application retries a failed sync
five times over about 12 minutes (`syncPolicy.retry`). If `redis-operator` is
still not synced after that, sync ncps by hand once it is.

The chart's ClusterRole is broad: create/delete/patch on secrets, pods,
pods/exec, services, configmaps, PVCs and namespaces, in every namespace. The
operator needs most of that to manage CRs in application namespaces, but it is
cluster-wide access to every Secret and `exec` into every pod.

A Sentinel that restarts boots with the image's defaults (`sentinel monitor
mymaster 0.0.0.0`, down-after 30000, failover-timeout 180000, from
`entrypoint-sentinel.sh`). It only gets the real master and the configured
timings at the operator's next full reconcile. Until then it cannot vote usefully.

#### ncps on Redis

ncps (chart and image v0.10.0-rc18) keeps its locks in `ncps-redis` and still
runs one replica. The locks are:

- download locks, so one request fetches a NAR from upstream;
- read/write locks around every NAR read, NAR upload and narinfo write;
- try-locks for the LRU and CDC background jobs.

Download locks expire after 5 minutes (`lock.downloadTTL`), and the ncps
process extends them at two thirds of that while a long download runs. The
chart sets `CACHE_REDIS_PASSWORD` from the `password` key of `existingSecret`
on the StatefulSet, the fsck CronJob and the migrate jobs.

Without degraded mode, ncps stops working when Redis goes away:

- At startup it PINGs Redis. If that fails, `ncps serve` exits and the pod
  crash-loops.
- At runtime, each locker has a circuit breaker. Five connection errors
  (refused, reset, i/o timeout, no such host; EOF does not count) open it for
  one minute, then one probe a minute until a probe succeeds.
- While the breaker is open, every lock call fails. NAR reads take a read
  lock, so cache hits fail too, and so does every `/upload`. A failover of a
  few seconds can grow into a minute or more of substituter errors.

`lock.allowDegradedMode = true` is set because there is one replica. ncps then
starts without Redis, and while the breaker is open it falls back to in-process
locks, which is what it ran before. It returns to Redis on the next successful
probe. What this hides: a Redis outage no longer shows up as failed requests,
only as `circuit breaker open` warnings in the ncps log and as
`ncps_lock_failures_total{reason="circuit_breaker"}`. Watch that metric.

On a Redis failover, keys that had not reached a replica are lost, locks
included. With one ncps replica that costs nothing. With more, it means at
worst one duplicate upstream download.

The failover tests below were run on the live `ncps-redis` on 2026-11-29 (HOM-45).
The writer went through `ncps-redis-haproxy`, writing every 0.2 s with a 1 s
client timeout. Measured write gaps:

| Test | Write gap | What happened |
|---|---|---|
| Planned (`kubectl delete pod` on the master) | ~0.9 s (two gaps of 0.44 s) | The preStop `SENTINEL FAILOVER` promoted a replica, and HAProxy moved to it. During the failover the operator's `redis-role=master` label matched no pod, which is why clients must not use `ncps-redis-master` |
| Crash (SIGKILL `redis-server` via crictl) | ~2.2 s (1.57 + 0.63 s) | No failover. The kubelet restarted the container in under 5 s, below Sentinel's `down-after-milliseconds` of 5000, and it came back from its AOF as master |
| Hang (`CLIENT PAUSE 30000 ALL` on the master) | 7.85 s | HAProxy marked the master DOWN at ~6 s and the new master UP at ~8 s. After 30 s the old master answered again as a master with no replicas. HAProxy never marked it UP, which confirms the split-brain guard. Sentinel then demoted it |

For ncps, the hang case means about 8 s of i/o timeouts. That is enough to
trip the circuit breaker (5 connection errors) for a minute. With
`allowDegradedMode = true`, ncps runs on local locks for that minute and
clients see no errors. The planned and crash gaps are probably short enough to
stay under the breaker threshold.

Applying this restarts the single ncps pod, because the ConfigMap checksum on
the StatefulSet changes, and ncps is down until the new pod is Ready. Sync it
when no CI job is substituting from ncps or uploading to it.

"CDC" in ncps is Content-Defined Chunking of NARs. It is not Postgres change
data capture and needs nothing from CNPG. Going past `replicaCount = 1`
(a separate change) also needs:

- `config.inflightStaging.enabled` (or CDC). The chart refuses
  `replicaCount > 1` without one of them (kalbasit/ncps#660).
- `migration.mode = "job"` or `"argocd"`. The chart refuses the init container
  with several replicas. The `CACHE_DATABASE_URL` override moves with it.
- `podDisruptionBudget.enabled` and preferred anti-affinity by hostname.
- A new decision on `allowDegradedMode`. With several replicas, local locks
  allow duplicate downloads and per-pod narinfo locks.

Storage (S3) and the database (CNPG) are already shared. The only per-pod state
is the `/tmp/ncps` emptyDir. There is no leader election: the background jobs
coordinate through the try-locks.

#### Failover tests

1. Start a writer and log every write with a timestamp. The password comes in
   through a `secretKeyRef`, so it never lands in the pod spec:
   ```bash
   kubectl --context default -n ncps run redis-probe --rm -it --restart=Never \
     --image=quay.io/opstree/redis:v8.10.1 --overrides='{
       "spec": {"containers": [{
         "name": "redis-probe", "image": "quay.io/opstree/redis:v8.10.1", "stdin": true, "tty": true,
         "command": ["sh", "-c", "i=0; while :; do i=$((i+1)); printf \"%s %s\\n\" \"$(date +%T.%N)\" \"$(redis-cli -h ncps-redis-haproxy SET probe $i 2>&1)\"; sleep 0.2; done"],
         "env": [{"name": "REDISCLI_AUTH", "valueFrom": {"secretKeyRef": {"name": "ncps-redis-password", "key": "password"}}}]
       }]}}'
   ```
2. In a second shell, watch which Redis HAProxy routes to and what Sentinel says:
   `kubectl --context default -n ncps logs -f deploy/ncps-redis-haproxy | grep -E "is (UP|DOWN)"`, and
   `SENTINEL get-master-addr-by-name mymaster` on a Sentinel
   (`kubectl --context default -n ncps exec ncps-redis-s-0 -- sh -c 'REDISCLI_AUTH=$REDIS_PASSWORD redis-cli -p 26379 SENTINEL get-master-addr-by-name mymaster'`).
3. Run each of these and measure the write gap, the stretch of errors in the
   writer's log:
   - **Planned** (drain, rollout, `kubectl delete pod`):
     `kubectl --context default -n ncps delete pod -l app=ncps-redis,redis-role=master`.
     Deletion is graceful, so the Redis preStop hook asks Sentinel for a
     `SENTINEL FAILOVER` before the pod stops. This never exercises
     down-after-milliseconds.
   - **Crash**: kill `redis-server` with SIGKILL from the node the master runs
     on. Inside the container it is PID 1, which ignores a `kill -9` sent from
     there. On that node:
     `crictl ps --name '^ncps-redis$' -q | xargs crictl inspect --output go-template --template '{{.info.pid}}' | xargs kill -9`.
     The kubelet then restarts the container and no preStop runs. Powering off
     the node is the harsher version of the same test.
   - **Hang**: `CLIENT PAUSE 30000 ALL` on the master. Sentinel's PINGs go
     unanswered and it fails over. After 30 s the old master answers again as a
     master until Sentinel demotes it. HAProxy must keep it DOWN throughout,
     because it has no replicas. That is the split-brain check.

   The writer goes through `ncps-redis-haproxy`, so the gap is what a client
   sees. It is Sentinel detection and promotion, plus a replica re-attaching to
   the new master (the check requires one), plus HAProxy's `rise 2` at a 1 s
   interval. Results from 2026-11-29 are under "ncps on Redis" above; they are the
   numbers to know before Forgejo moves onto Redis.

### CNPG on local-path (HOM-138)

Done on 2026-12-21 for every cluster except Harbor, which was removed instead
(HOM-349). `local-path-cnpg` is now the database template's default.

CNPG data and WAL volumes move, one cluster at a time, from Longhorn
`longhorn-cnpg-strict-local` (one replica, strict-local) to `local-path-cnpg`:
a plain directory under `/mnt/storage/cnpg` on the node's WD SN700. Instances
were already pinned to their node, so no mobility is lost; what goes away is
the Longhorn engine/replica processes (about 23 MiB each, 24 per node for CNPG)
and Longhorn's NFS backups of these volumes. Barman to `garage-backup` becomes
the only CNPG backup path.

- `local-path-cnpg` (`apps/datavault/local-path-provisioner`) is Retain and
  mapped to terra, luna and sol only. There is no default path, so a CNPG volume
  on any other node fails to provision instead of landing on a root disk.
  `local-path` (Garage, `/mnt/storage/garage`) is unchanged; nothing else goes
  in that directory, because the Garage block census reads it.
- A cluster moves with `storageClass = "local-path-cnpg";` in its
  `templates.cnpg-database-cluster.<name>`, which sets data and WAL together.
  CNPG accepts the class change on a live Cluster (server dry-run of `pg-pilot`
  with the CNPG webhook, 2026-12-09) and applies it only to PVCs created
  afterwards. Nothing restarts; existing instances move when they are replaced.
  Leave `storage.size`/`walStorage.size` as they are: local-path ignores
  them and CNPG refuses a shrink.
- Order and pace are in `~/.herdr/notes/hom138-cnpg-local-path-plan.md`: pilot,
  kaneo, yarr, harbor, davical, memos, ncps, pocket-id, forgejo, one per day at
  most, 24 h bake with a nightly backup in between. The CNPG alerts
  (`prometheus-cnpg-alerts`) must be live before memos.

Assumed, pending the owner (plan §8): single-instance clusters surge 1→2→1
inside the same Cluster (barman recovery into a new cluster is the fallback);
the separate class at `/mnt/storage/cnpg`; Retain; Longhorn leftovers deleted by
hand 7 days after each cluster (NFS backupvolumes after 30), not automated.

`kubectl cnpg` takes `--context` only after the plugin name
(`kubectl cnpg status ... --context default`); placed before it, kubectl
refuses with "flags cannot be placed before plugin name".

#### After PR 0 (once, before any cluster PR)

Never merge PR 0 together with a cluster PR. The provisioner picks up the new
`config.json` only after the kubelet refreshes the ConfigMap volume (about a
minute) and its own 30 s reload tick. A config that fails to load is logged
once and the old one is kept. `parameters.nodePath` on `local-path-cnpg` makes
a claim fail and retry (instead of landing in `/mnt/storage/garage`) while the
old config is in, but check that the new one actually loaded. The ConfigMap in
the API proves nothing about what the process holds. Wait about two minutes
after the sync, then:

```bash
kubectl --context default get sc local-path-cnpg -o jsonpath='{.parameters}{"\n"}'
#   {"nodePath":"/mnt/storage/cnpg"}
kubectl --context default -n local-path-storage logs deploy/local-path-provisioner --since=10m \
  | grep -E 'failed to load|Applied config'
#   no "failed to load"; the last "Applied config" line (the provisioner runs
#   with --debug) contains "storageClassConfigs" with "local-path-cnpg" and
#   "/mnt/storage/cnpg", and "local-path" still maps to "/mnt/storage/garage".
kubectl --context default get pv | grep local-path   # the 9 Garage PVs: still Bound
```

#### Before each cluster

```bash
C=pg-pilot NS=pilot   # the cluster and its namespace

# Healthy, streaming, archiving.
kubectl cnpg status "$C" -n "$NS" --context default
# A fresh backup that completes.
kubectl cnpg backup "$C" -n "$NS" --method plugin \
  --plugin-name barman-cloud.cloudnative-pg.io --context default
kubectl --context default -n "$NS" get backups.postgresql.cnpg.io \
  --sort-by=.metadata.creationTimestamp | tail -2      # phase completed
# 3/3 longhorn-manager ready: its PVC webhook fails closed while one restarts.
kubectl --context default -n longhorn-system get ds longhorn-manager
```

No Longhorn, RKE2, node-slot or HOM-137 work in flight. Record, per node,
`sum by (node)(container_memory_working_set_bytes{namespace="longhorn-system",pod=~"instance-manager.*",container!=""})`,
`node_memory_MemAvailable_bytes` and
`kubectl --context default -n longhorn-system get engines.longhorn.io -o wide`.

Memory gate: a new instance may only land on a node with
`node_memory_MemAvailable_bytes` ≥ 1.5 GiB. Cordon every node below it
(`kubectl --context default cordon <node>`) before merging the cluster PR or
running `kubectl cnpg destroy`, and uncordon it as soon as the new pod is
scheduled. Uncordon even if the step fails.

#### Single instance: surge 1→2→1 (pilot, memos)

1. Merge the cluster's PR a: `storageClass = "local-path-cnpg"` and
   `instances = 2`. CNPG adds an instance on local-path and clones it from the
   primary. CNPG 1.30 names it with the first free serial (`pg-pilot-2` when
   `pg-pilot-1` is the only instance); take it from the status rather than
   assuming.

   **Cordon terra first; this is required for the pilot.** Terra had
   1.42–1.45 GiB `MemAvailable` on 2026-12-09, below the 1.5 GiB gate.
   pg-pilot has no resource requests (BestEffort) and only preferred
   anti-affinity against pg-pilot-1 on sol, so the scheduler may pick terra.
   There a BestEffort Postgres is the first OOM or eviction candidate, and a
   canary killed for memory says nothing about local-path. Re-check the gate
   for every node on the day.

   ```bash
   kubectl --context default cordon terra           # before merging PR a
   # ... merge PR a, then as soon as the new pod has a node:
   kubectl --context default -n "$NS" get pod -o wide   # NEW on luna (or sol)
   kubectl --context default uncordon terra
   ```

   ```bash
   kubectl --context default -n "$NS" get pvc -o wide -w   # NEW-1, NEW-1-wal: Bound, local-path-cnpg
   kubectl cnpg status "$C" -n "$NS" --context default     # 2 instances, the new one streaming, lag 0
   NEW=pg-pilot-2                                           # from the status output
   kubectl --context default get pv \
     "$(kubectl --context default -n "$NS" get pvc "$NEW" -o jsonpath='{.spec.volumeName}')" \
     -o jsonpath='{.spec.hostPath.path}{.spec.local.path}{"  "}{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values}{"\n"}'
   # -> /mnt/storage/cnpg/pvc-..._pilot_pg-pilot-2  ["luna"] (or terra/sol)
   ```

   A PVC stuck Pending with `config doesn't contain node` in
   `kubectl --context default -n local-path-storage logs deploy/local-path-provisioner`
   means the pod landed outside terra/luna/sol: it is safe (nothing was
   written), and reverting PR a removes it.

2. Switch the primary to the new instance. The app reconnects through
   `<cluster>-rw` within seconds.

   ```bash
   kubectl cnpg promote "$C" "$NEW" -n "$NS" --context default
   kubectl cnpg status "$C" -n "$NS" --context default   # primary = NEW; old instance streaming from it
   kubectl --context default -n "$NS" get cluster "$C" \
     -o jsonpath='{.status.currentPrimary}{" "}{.status.phase}{"\n"}'
   ```

   Check the app (pilot: `https://pilot.noosphere.uk` loads and logs in;
   `kubectl --context default -n pilot logs deploy/pilot --since=5m` has no
   connection errors).

3. Merge PR b: `instances = 1`. The only replica is the old Longhorn instance,
   so the scale-down removes exactly that pod and its two PVCs. Their Retain PVs
   stay Released, and the Longhorn volumes detach.

   Preconditions, all of them, right before the merge. The scale-down removes
   an instance without a pod first, otherwise the highest-serial Ready
   replica, and never the primary.
   - Both pods are Ready: `kubectl --context default -n "$NS" get pod -l cnpg.io/cluster="$C"`.
   - `currentPrimary` and `targetPrimary` both equal NEW:
     `kubectl --context default -n "$NS" get cluster "$C" -o jsonpath='{.status.currentPrimary} {.status.targetPrimary}{"\n"}'`.
   - No Backup is running:
     `kubectl --context default -n "$NS" get backups.postgresql.cnpg.io`
     shows no `started`/`running` phase. With `target: prefer-standby` the
     backup runs on the instance about to be removed. Stay clear of the
     nightly schedule (pilot 02:30, memos per its ScheduledBackup).
   - No node drain, cordon or reboot is in flight.

   Merging PR b before the promote is safe, but it undoes the surge: it
   removes the new instance.

   ```bash
   kubectl --context default -n "$NS" get pvc            # only NEW and NEW-wal, local-path-cnpg
   kubectl cnpg psql "$C" -n "$NS" --context default -- \
     -c 'SELECT slot_name, active FROM pg_replication_slots'   # no inactive slot for the old instance
   kubectl --context default get pv | grep "$NS/"         # the old Longhorn pair: Released
   ```

#### Disk gate after the pilot (before kaneo)

The pilot proves provisioning, not disk behaviour. pg-pilot is idle, and the
SN700 is shared with Garage-main, the slot images and swap. Its 6 h average
write latency is 1.1–1.9 ms, against 0.2 ms on the Kingston, with 5-minute
utilisation peaks of 47–71 %. Before kaneo, measure pg-pilot (no real data)
with pgbench:

- **A**: on Longhorn, before PR a (the pg-pilot-1 primary).
- **B**: on local-path, after PR b, with no CI job on the primary's node.
- **C**: like B, while a `nix-machines` slot job runs on that node.

Three runs each; compare medians.

```bash
# Once per phase: a pgbench database, not the app's (owner: app).
kubectl cnpg psql pg-pilot -n pilot --context default -- -c 'CREATE DATABASE pgbench OWNER app'
kubectl cnpg pgbench pg-pilot -n pilot --context default --db-name pgbench \
  --job-name pgbench-init --ttl 600 -- --initialize --scale 10
# Each run (new --job-name each time):
kubectl cnpg pgbench pg-pilot -n pilot --context default --db-name pgbench \
  --job-name pgbench-a1 --ttl 3600 -- --time 60 --client 4 --jobs 2 --progress 10
kubectl --context default -n pilot logs job/pgbench-a1 | grep -E 'tps|latency average'
# Afterwards:
kubectl cnpg psql pg-pilot -n pilot --context default -- -c 'DROP DATABASE pgbench'
```

Alongside each run, record the primary node's SN700 write latency
(`rate(node_disk_write_time_seconds_total{instance="<node-ip>:9100",device="<dev>"}[1m]) / rate(node_disk_writes_completed_total{instance="<node-ip>:9100",device="<dev>"}[1m])`,
where `<dev>` is the SN700: nvme0n1 on terra and luna, nvme1n1 on sol; the
Kingston is the other one, so check against
`node_filesystem_avail_bytes{mountpoint="/mnt/storage"}`). Also record etcd's WAL fsync
p99 (the fsync sampler under "Incus hypervisor (titan) & disk limits"). A scale-10 run writes a few
hundred MB of WAL, so keep it to 60 s on the 1 Gi Longhorn WAL volume in A.

Go to kaneo when all of these hold:
- B's median tps ≥ A's.
- C's median latency average ≤ 2 × B's.
- SN700 write latency during C stays under 10 ms.
- etcd fsync p99 shows no change during B or C.

Otherwise stop and take the numbers to the owner. These thresholds are a
proposal: the owner sets the final ones.

#### Multiple instances: roll (kaneo onward)

1. Merge the cluster's PR (`storageClass` only). Confirm
   `kubectl --context default -n "$NS" get cluster "$C" -o jsonpath='{.spec.storage.storageClass}'`.
2. For each **replica**: `kubectl cnpg destroy "$C" <instance> -n "$NS" --context default`.
   CNPG deletes the pod and its PVCs and creates an instance on local-path,
   cloned from the primary. It takes the first free serial, which is usually
   the name just destroyed: tell old from new by the PVC's storage class, not
   by the name. Wait for it to be streaming with lag 0
   and check the slots on the primary as in step 3 above. For davical
   (required anti-affinity) and for the node count, cordon as in the surge.
3. `kubectl cnpg promote "$C" <a local-path instance> -n "$NS" --context default`,
   then destroy the old primary the same way. Done when
   `kubectl --context default -n "$NS" get pvc` shows only `local-path-cnpg`.

Pocket ID and Forgejo get a quiet hour; pause the CI slots before Forgejo.

#### After each cluster

- `kubectl cnpg status` shows `Working WAL archiving: OK`; a manual backup
  completes (with `target: prefer-standby` it now runs from a local-path
  standby when there is one).
- The next nightly ScheduledBackup completes, and the ObjectStore's recovery
  window advances:
  `kubectl --context default -n "$NS" get objectstores.barmancloud.cnpg.io -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.serverRecoveryWindow}{"\n"}{end}'`.
- Instance-manager working set on the affected nodes drops by about 23 MiB per
  removed Longhorn process (pilot: 4 processes in all, on sol); no new OOM
  kills or evictions; `MemAvailable` on the destination node stays ≥ 1.5 GiB.

#### Rollback

- Surge, after PR a and before the promote: revert PR a. The scale-down
  removes the only replica, the new local-path instance; its PVs stay
  Released (clean up as below). The scale-down only picks a Ready replica: if
  the new instance never became Ready (a Pending PVC, a failed clone), remove
  it with `kubectl cnpg destroy "$C" "$NEW" -n "$NS" --context default`.
- Surge, after the promote and before PR b: promote the old Longhorn instance
  back (`kubectl cnpg promote "$C" <old> -n "$NS" --context default`), then
  revert PR a.
- After PR b, or mid-roll: the same procedure in reverse, with
  `storageClass = "longhorn-cnpg-strict-local"`.
- Disaster: barman recovery into a new cluster (the externalCluster's
  `serverName` is the old cluster name, and the new cluster archives under a
  different prefix). The Released Longhorn volumes are a last resort for 7
  days; re-binding one is manual (clear the PV's `claimRef`, create a PVC with
  `volumeName`).

#### Cleanup (manual)

Seven days after a cluster has moved, delete its Released Longhorn PVs and
then their Longhorn volumes (same name; their snapshots go with them):

```bash
kubectl --context default get pv -o json | jq -r --arg ns "$NS" '.items[]
  | select(.status.phase=="Released" and .spec.claimRef.namespace==$ns
           and .spec.storageClassName=="longhorn-cnpg-strict-local") | .metadata.name'
kubectl --context default delete pv <pv>
kubectl --context default -n longhorn-system delete volumes.longhorn.io <pv>
```

Their NFS backupvolumes stop getting new backups once detached; delete them
30 days after the move. A Released `local-path-cnpg` PV (a re-clone, a
rollback) also leaves its directory on the node, because the teardown script
does not run under Retain. Delete the PV, then on that node
`sudo rm -rf /mnt/storage/cnpg/<pv>_<namespace>_<pvc>`. Never touch
`/mnt/storage/garage`.

### Tautulli and Memos cutover from Cerberus

The new URLs are `https://tautulli.noosphere.uk` and `https://memos.noosphere.uk`.
Both stay LAN/VPN-only; the old `ugalabugala.org` URLs become uncached 307s
that preserve path and query when Cerberus deploys. Plex stays on Cerberus
at `192.168.1.105:32400`.

**Stage, don't start.** Keep the old Cerberus generation and pause host
deploys/reboots. In ArgoCD (cluster context `default`), sync the parent and
garage-operator. Both apps use manual sync and are fenced at zero replicas
in Git, so even a full sync cannot start an empty writer. The Memos CORS
Job is also absent while the fence is up. Selectively sync only the PVCs
and Memos database prerequisites, not the Ingresses. Check for zero app
pods, usable PVCs (mount via a temporary pod if they await a consumer),
one ready `pg-memos` instance with WAL archiving, and the `pg-memos-app`
and reflected Garage Secrets. Compare the Memos attachment key ID with
the old one; do not rotate it.

Pre-pull the four exact `image` references from the Tautulli and Memos
Nix app definitions on every eligible RKE2 worker: Tautulli, Memos,
Python (storage init) and AWS CLI (CORS). Use `crictl pull <image:tag@sha256:…>`
with the node's RKE2 containerd socket and wait for every pull to succeed
before fencing Cerberus. Checking upstream digests alone does not test the
nodes' registry mirror or egress. Glance's Cerberus tiles go away at merge;
the replacement tiles appear once their Ingresses sync. Use the old
Cerberus URLs directly while the source is still running.

**Tautulli.** Gate client traffic; confirm the source is compatible with
v2.19.1, then cleanly stop `tautulli.service`. Archive the whole
`/var/lib/plexpy` tree to the NAS with restricted permissions, including
`config.ini`, `tautulli.db` and any SQLite sidecars; verify the archive.
Record `PRAGMA integrity_check` and `SELECT count(*) FROM session_history`.
Restore the contents directly in the `tautulli-config` Longhorn claim
(namespace `yarr` since 2026-12-28),
mounted by the app at `/config`, owned by `1000:1000`. The Deployment
overrides the standard log, backup, cache, export and newsletter paths
under `/config`; leave `config.ini` and its Plex token and server identity
intact. Remove the helper pod and keep the fence until go-live.

**Memos.** Check the source version before moving data. The cluster runs
0.31.0, matching the pinned NixOS package; never restore a newer schema
into it. Gate client traffic, stop `memos.service` and keep the old CORS
unit from running during the handoff. On Cerberus, archive `/var/lib/memos`
and make a restricted custom-format dump of the local `memos` DB on the NAS
(`pg_dump -Fc --no-owner --no-acl memos` as local `postgres`). Verify the
archive, record counts of `memo`, `"user"` and `attachment`, and inventory
any local attachment paths. Leave S3 objects in the existing `memos` bucket.

Resolve the current CNPG primary from `pg-memos`'s `.status.currentPrimary`
before the restore. Restore into the **empty** `app` database as `postgres`
in the `postgres` container with
`pg_restore -U postgres -d app --role=app --no-owner --no-acl --single-transaction --exit-on-error`;
transfer a verified archive, or use a pipe with `set -o pipefail`. Restore
local files to `memos-data` under the same `/var/lib/memos` paths, owned by
`10001:10001`. Compare counts, then remove the helper pod. Keep the fence
until go-live.

**Go live.** After both restores and checks pass, merge a follow-up PR
that changes both app Deployments to one replica and re-renders prod. Keep
manual sync. Full-sync the apps (selective sync skips the Memos PostSync
CORS Job). Verify Tautulli `/status`, the history count, pod-to-Plex
`/identity`, and a live Plex playback in the UI. Recheck notifiers and
callbacks configured with the old URL. In Memos, sign in, open a
pre-existing memo, download existing S3 and local attachments where
present, and test a new upload and download. Require a completed
post-restore CNPG backup, not just a created Backup object.

**Finish.** Only after both migrations pass, deploy Cerberus. Check the
old services and Memos backup timer are absent, all three legacy 307s
preserve path/query, and both apps work over LAN and VPN but are not
publicly reachable. After acceptance, restore normal app auto-sync in
Git. Keep the Memos source DB, files and encrypted variables for rollback.
After the rollback window, remove whole `memos-secrets` and
`postgresql-memos` var directories on Cerberus, and whole `memos-s3.env`
and `memos-instance-setting-storage.json` output directories under
`vars/shared/memos-s3-key` (or use `clan vars fix` for the retired
outputs). Keep the active `memos-s3-key/memos-s3-key` SopsSecret output:
Garage still imports the attachment key from it.

**Rollback.** Revert to zero replicas in Git, re-render and sync. Wait
for zero app pods before restarting the old source. Keep the PVCs, CNPG
cluster and Garage objects.
If there are no target writes to keep, restore the previous Cerberus
generation's services and routes against the untouched source. Otherwise
archive target Tautulli state offline, or dump the target Memos DB into
a scratch Cerberus DB with `memos` ownership and copy back local files.
Verify integrity/counts before swapping source data and adjust paths and
ownership back to the old host values. Restore old Memos bucket CORS
through its old systemd unit; verify the old UI and attachments before
reopening traffic. Never run both writers.

### DAViCal cutover from Cerberus

Done in December 2026; kept as the record of how it went.

DAViCal stays on davical-go 1.0.1 and schema 1.4.0. The canonical URL is
`https://dav.noosphere.uk`; `https://dav.ugalabugala.org` remains a reverse
proxy, not a redirect. Both stay LAN/VPN-only and use DAViCal Basic auth.
Leave the phone's existing DAVx5 and Tasks.org accounts on the old URL.

#### Before opening the staging PR

On the migration branch, generate the shared Clan var `davical-k8s-secret-key`
and make sure the encrypted file is tracked before invoking the flake. The
image was pushed to Harbor then; now it is `zot.noosphere.uk/homelab/davical-go`,
pushed from `.#davical-go-image`. Pin its manifest digest, never a tag or the
image archive's checksum, in
`modules/taghmata/nixidy/apps/cogitator/davical/default.nix`.
Run `nix run .#render-prod`, include the encrypted vars and
rendered prod manifests in the staging PR, and require
`nix build --no-link .#nixidyChecks.x86_64-linux.prod` to pass with those
files tracked. The app must render with manual sync, zero replicas, and
both `refresh-alarms` and `tz-update` suspended. **Merging staging does not
authorize a Cerberus deploy.** Record the running Cerberus generation
(including its store path) and keep it from garbage collection. Pause
host deploys and reboots: until the final deploy removes the units,
a reboot or NixOS switch can restart the stopped `podman-davical.service`
and its timers, breaking the writer fence. After the staging render the
Cerberus Glance tile is gone; the replacement appears when the cluster
Ingress syncs at go-live. Use the legacy URL directly in the meantime.

#### Stage storage without writers

After merge, sync the Argo parent and `garage-operator` in context
`default`. In the DAViCal app, selectively sync `Namespace/davical` first,
then only `SopsSecret/davical-secret-key`, `ObjectStore/davical-object-store`
and `Cluster/pg-davical`. Do not sync the Ingress, Service, Deployment,
CronJobs or ScheduledBackup yet. Check the `davical-backup` Garage bucket
and key are Ready and the reflected Secret `davical-backup-s3-secret-key`,
`davical-secret-key`, and CNPG Secret `pg-davical-app` exist in `davical`.
There must be no app pods, maintenance Jobs, or DB client traffic. Require
two Ready PostgreSQL pods on different nodes, a streaming standby, and
`ContinuousArchiving=True` (`kubectl --context default -n davical describe
cluster pg-davical`). Check `pg_stat_replication` on the primary and `\dt
public.*` in `app`; require an empty app schema. Record both servers'
`SHOW server_version` results and the client tool versions. The target
must support the source dump; do not infer the running version from Nix.

If staging must recreate `pg-davical`, do not bootstrap a fresh cluster
into an archive containing WAL from the previous one: Barman refuses it
with `Expected empty archive`. Keep the old archive and set a new
`parameters.serverName` on the WAL archiver plugin (not on the ObjectStore)
or point the ObjectStore at a new empty `destinationPath` prefix in the
same bucket. Render and sync that change before recreating the cluster.
Only wipe the previous prefix if it is confirmed disposable and its
deletion is explicitly approved. Do not bypass the empty-archive check.

Pre-pull the exact digest ref from the rendered Deployment on **every**
eligible RKE2 worker; wait for success on all of them before stopping the
source. Using RKE2's `crictl` and the rendered `image` value in `pinned`,
run this on each worker; no robot credentials should be needed.

```bash
socket=unix:///run/k3s/containerd/containerd.sock
sudo crictl --runtime-endpoint "$socket" --image-endpoint "$socket" pull "$pinned"
```

#### Freeze, export and stop Cerberus

On the phone, run DAVx5 **Sync now** and sync Tasks.org; verify no local
changes are pending. Disable both sync paths and stop editing until the
legacy proxy is verified. Keep an Android contacts export if available.

On Cerberus, in a privileged Bash session with the PostgreSQL CLI tools on
`PATH`, verify `/mnt/nas/postgres_backup` is mounted. Keep migration files
**outside** `postgres_backup/manjo`: the nightly jobs traverse it as
`postgres`, fail on private directories, and expire matching dumps.
Create a dated private directory on the NAS and fetch the calendar
**before** stopping HTTP. An authenticated GET of the collection as its
owner gives one VCALENDAR with its events, tasks and VTIMEZONEs;
do not concatenate whole ICS objects into one file.

```bash
set -euo pipefail
umask 077
mountpoint -q /mnt/nas/postgres_backup
base=/mnt/nas/postgres_backup/migrations
mkdir -p -m 0700 -- "$base"
dir="$base/$(date +%F)"
mkdir -m 0700 -- "$dir"
curl --silent --show-error --fail --user apetrovic --output "$dir/calendar.ics" \
  https://dav.ugalabugala.org/apetrovic/calendar/
```

Record `dir` and use that exact directory for the rest of the migration,
including rollback. If it already exists, stop and verify its contents
before resuming; never overwrite a prior archive.

Stop the timers first, then the container, both maintenance services and
schema initialization. A stopped timer does not stop a service it
already started.

```bash
systemctl stop davical-cron-refresh-alarms.timer davical-cron-tz-update.timer
systemctl stop podman-davical.service davical-cron-refresh-alarms.service \
  davical-cron-tz-update.service davical-db-init.service
```

Require all those units inactive, no listener at `127.0.0.1:8081` and no
application sessions in `pg_stat_activity` for `davical`. Do not restart
the source except through rollback. Now dump the fenced database and
export its stored VCards. Use a `pg_dump` at least as new as the source
server, and a `pg_restore` that can read that archive.

```bash
sudo -u postgres pg_dump -Fc --no-owner --no-acl davical > "$dir/davical.dump"
pg_restore -l "$dir/davical.dump" > "$dir/davical.dump.toc"
sudo -u postgres psql -X -v ON_ERROR_STOP=1 -At -d davical <<'SQL' \
  | awk '{ sub(/\r$/, ""); printf "%s\r\n", $0 }' > "$dir/contacts.vcf"
SELECT string_agg(rtrim(replace(caldav_data, chr(13) || chr(10), chr(10)), chr(10)),
                  chr(10) ORDER BY dav_name COLLATE "C")
FROM public.caldav_data WHERE caldav_type = 'VCARD';
SQL
(
  cd "$dir"
  sha256sum davical.dump > davical.dump.sha256
  sha256sum contacts.vcf calendar.ics > exports.sha256
  sha256sum -c davical.dump.sha256 exports.sha256
)
```

Require the dump TOC to contain DAViCal schema and data. Inspect the
exports privately: one well-formed VCALENDAR containing the expected
tasks and event (group any recurrence instances by UID), and 319
complete vCards. Reconcile both with the frozen source counts. Require
mode 0700 on the archive directory and 0600 on its files on the NAS; if
the mount does not enforce them, stop and fix the access policy. Restrict
any older DAViCal dumps that are still world-readable; do not broaden
access to copy the files.

#### Restore and compare

Save this as `parity.sql`. Use the same file against the frozen source,
restored target, and any rollback scratch database. Save the output on
the NAS. Expect four collections, two `usr` rows and 348 `caldav_data`
rows: 319 VCARD, 28 VTODO, and one VEVENT. Investigate any delta before
proceeding. The bytewise sort and quoted pairs make the fingerprint
comparable across database locales.

```sql
SET TIME ZONE 'UTC';
SELECT 'caldav_type:' || caldav_type, count(*)
FROM public.caldav_data GROUP BY caldav_type ORDER BY caldav_type COLLATE "C";
SELECT 'caldav_data', count(*) FROM public.caldav_data
UNION ALL SELECT 'collection', count(*) FROM public.collection
UNION ALL SELECT 'calendar_item', count(*) FROM public.calendar_item
UNION ALL SELECT 'addressbook_resource', count(*) FROM public.addressbook_resource
UNION ALL SELECT 'calendar_alarm', count(*) FROM public.calendar_alarm
UNION ALL SELECT 'property', count(*) FROM public.property
UNION ALL SELECT 'principal', count(*) FROM public.principal
UNION ALL SELECT 'usr', count(*) FROM public.usr
UNION ALL SELECT 'sync_changes', count(*) FROM public.sync_changes
UNION ALL SELECT 'timezones', count(*) FROM public.timezones
ORDER BY 1;
SELECT 'last_modified', max(modified) FROM public.caldav_data;
SELECT 'dav_fingerprint', md5(coalesce(string_agg(
  jsonb_build_array(dav_name, dav_etag)::text, E'\n' ORDER BY dav_name COLLATE "C"
), '')) FROM public.caldav_data;
```

On Cerberus, save `parity.sql` in the dated NAS directory and capture
source output with `sudo -u postgres psql -XqAt -v ON_ERROR_STOP=1 -d
davical < "$dir/parity.sql" > "$dir/source.parity"`. On an authorized
workstation, copy `davical.dump`, `davical.dump.sha256`, `parity.sql` and
`source.parity` through a private channel into a mode-0700 directory with
`umask 077`. From that directory, in Bash:

```bash
set -euo pipefail
sha256sum -c davical.dump.sha256
k=(kubectl --context default -n davical)
primary=$("${k[@]}" get cluster pg-davical -o jsonpath='{.status.currentPrimary}')
test -n "$primary"
tables=$("${k[@]}" exec "$primary" -c postgres -- \
  psql -XqAt -v ON_ERROR_STOP=1 -U postgres -d app -c '\dt public.*')
test -z "$tables"
"${k[@]}" exec -i "$primary" -c postgres -- pg_restore -U postgres -d app \
  --role=app --no-owner --no-acl --single-transaction --exit-on-error < davical.dump
"${k[@]}" exec -i "$primary" -c postgres -- \
  psql -XqAt -v ON_ERROR_STOP=1 -U postgres -d app < parity.sql > target.parity
diff -u source.parity target.parity
```

Use a temporary non-root pod in `davical` with the pinned image, command
`["/davical-admin", "db", "status"]`, `restartPolicy: Never`, and
`DATABASE` via `secretKeyRef: {name: pg-davical-app, key: uri}`. Read the
logs: require schema revision 1.4.0 and no pending patches; exit 0 alone
is not sufficient. Delete the pod. Never run `db init` or `db upgrade`
during this migration. While both ends are still fenced, run **Export
and restore a fenced CNPG snapshot** below with `purpose=rehearsal`.
Use the same PostgreSQL 18 tools and restore command as rollback, on the
actual Cerberus server. Require parity and ownership to match; do not
swap databases in rehearsal or lift the fence if rehearsal fails.

#### Enable the cluster, then deploy Cerberus

Open the go-live PR changing `replicas` to `1`; both CronJobs unsuspend
automatically. Re-render and commit prod, keep manual sync, then full-sync
the app after merge. Keep the phone paused and the source stopped.

Check `https://dav.noosphere.uk` on LAN and VPN with TLS verification.
With `curl --user apetrovic` (password prompt, no `-L`), send a `PROPFIND`
at `Depth: 1` to `/apetrovic/`; require a 207 containing the addressbook,
calendar, `.in/` and `.out/` paths. Take the full addressbook path from
that response. Send `REPORT` to it with `Depth: 1`,
`Content-Type: application/xml`, and body:

```xml
<c:addressbook-query xmlns:c="urn:ietf:params:xml:ns:carddav" xmlns:d="DAV:">
  <d:prop><d:getetag/></d:prop><c:filter/>
</c:addressbook-query>
```

Require a 207 and 319 distinct member response hrefs, with no cross-host
redirects. Also check `/.well-known/caldav` and `/.well-known/carddav` give
301 with relative `Location: /`; verify calendar and task data with an
authenticated collection GET. Require a successful scheduled
`refresh-alarms` Job and monitor the first `tz-update`. Require a
**completed** CNPG Backup started after the restore (the immediate
ScheduledBackup should create one), with WAL still archiving.

Only then deploy Cerberus. Verify the old container, bootstrap and cron
units are gone and its retained DB and nightly backup timer still exist.
On LAN and VPN, repeat discovery, PROPFIND and REPORT on
`https://dav.ugalabugala.org` and check 207s in the Caddy access log.
Confirm neither name serves DAV from outside LAN/VPN. Re-enable the
phone's sync paths. Check DAVx5 syncs incrementally (no re-download or
duplicates) and Tasks.org syncs. Create a test contact and a test task on
the phone, verify them on the cluster, then edit and delete them and
confirm those changes round-trip. After acceptance, restore normal
auto-sync in a separate PR. Keep the old DB, vars, archives and
generation during the rollback window.

#### Rollback

Pause both phone sync paths again and block any manual app or maintenance
Jobs. Set replicas to zero in Git, disable auto-sync again if it was
restored after acceptance, then re-render and sync the fence. Disable
the target ingress if needed. Require zero HTTP pods, both CronJobs
suspended, and no active `app=davical-cron` Jobs **or** pods; suspending a
CronJob does not stop a running Job. Do not start the old writer until
this is proven. Keep the cluster, PVCs, bucket and backups in place.

- If no target writes need to be kept, use the untouched Cerberus DB. If
  Cerberus has not deployed, restart `podman-davical.service` and the two
  original timers. Otherwise revert/deploy the old DAViCal config or
  switch to the retained generation, which restores the local vhost and
  units.
- If target writes need to be kept (even before the proxy deploy), run
  **Export and restore a fenced CNPG snapshot** below with
  `purpose=rollback`, then swap only after the scratch restore passes.

##### Export and restore a fenced CNPG snapshot

CNPG runs PostgreSQL 18; Cerberus was observed running 17.12. Confirm
the recorded versions. PostgreSQL 18 `pg_dump` omits planner statistics
by default; `--no-statistics` below makes this explicit, so the archive
doesn't ask the older server to restore 18's planner statistics. This
does not guarantee general 18→17 compatibility. If the exact restore
fails, keep both writers fenced; use a compatible PostgreSQL rollback
instance or validate a compatible SQL export in scratch. Never swap in
a partial restore.

On the authorized workstation, use a fresh mode-0700 directory with a
copy of `parity.sql`. Use `purpose=rehearsal` before go-live or
`purpose=rollback` to recover target writes. Keep the two archives
separate: `davical-cluster-rehearsal.dump` and
`davical-cluster-rollback.dump`.

```bash
set -euo pipefail
umask 077
purpose=rehearsal # use rollback only when recovering target writes
stem="davical-cluster-$purpose"
k=(kubectl --context default -n davical)
primary=$("${k[@]}" get cluster pg-davical -o jsonpath='{.status.currentPrimary}')
test -n "$primary"
"${k[@]}" exec "$primary" -c postgres -- pg_dump --version
"${k[@]}" exec "$primary" -c postgres -- \
  pg_dump -U postgres -Fc --no-acl --no-statistics app > "$stem.dump"
"${k[@]}" exec -i "$primary" -c postgres -- \
  psql -XqAt -v ON_ERROR_STOP=1 -U postgres -d app < parity.sql > "$stem.parity"
sha256sum "$stem.dump" "$stem.parity" > "$stem.sha256"
```

The dump must be from the PostgreSQL 18 tools in the `postgres` container.
Copy the dump, parity output and checksum privately into the **same**
dated NAS directory (`dir`), without overwriting prior files. On
Cerberus, use the PostgreSQL 18 client from Nix, even though its local
server can be 17. Set `purpose` to match the transferred files. Run
these exact commands for both rehearsal and rollback:

```bash
set -euo pipefail
umask 077
cd "$dir"
stem="davical-cluster-$purpose"
scratch_db="davical_$purpose"
sha256sum -c "$stem.sha256"
restore18=$(nix shell nixpkgs#postgresql_18 -c sh -c 'command -v pg_restore')
"$restore18" --version
"$restore18" -l "$stem.dump" > "$stem.dump.toc"
sudo -u postgres createdb -T template0 -O davical "$scratch_db"
sudo -u postgres "$restore18" -U postgres -d "$scratch_db" \
  --role=davical --no-owner --no-acl --single-transaction --exit-on-error < "$stem.dump"
sudo -u postgres psql -XqAt -v ON_ERROR_STOP=1 -d "$scratch_db" \
  < parity.sql > "$stem.scratch.parity"
diff -u "$stem.parity" "$stem.scratch.parity"
```

Verify the TOC, `davical` ownership of the scratch DB and DAViCal objects,
and schema 1.4.0. Stop here for rehearsal: do not swap or start Cerberus.
For actual rollback, ensure both DBs have zero sessions; pause the
Cerberus DAViCal backup timer and any active backup for the rename. As
local `postgres`, connected to `postgres`, with `ON_ERROR_STOP=1`,
transact `ALTER DATABASE davical RENAME TO davical_pre_cutover;` and
`ALTER DATABASE davical_rollback RENAME TO davical;` together (the
archive name must be unused). Then restore the original Cerberus DAViCal
config and units as above, and resume the nightly backup. Keep the
renamed pre-cutover DB.

Before resuming phone sync, check the old URL on LAN/VPN against the
restored Cerberus writer. Require expected data and DAV responses; keep
the failed target fenced until a new cutover.

#### Upgrading davical-go

The image is built from upstream's release by `.#davical-go-image`
(`services/davical`) and lives on Zot at `homelab/davical-go`, which is
anonymous-read, so the kubelet needs no pull secret. Read upstream's commits
on every bump: they ship schema patches (`dba/patches/*.sql`) that davicald
does not apply itself.

1. Bump `version` in `services/davical/package.nix` and let Nix print both
   hashes (`services/davical/README.md` "Updating"). Scan the image locally:
   `nix run nixpkgs#trivy -- image --input "$(nix build --no-link --print-out-paths .#davical-go-image)"`.
2. Push it with the Zot `ci` user (the password never leaves the pipe):

   ```bash
   (
     set +x; set -euo pipefail; umask 077
     tmp=$(mktemp -d); trap 'rm -rf -- "$tmp"' EXIT
     version=$(nix eval --raw .#davical-go.version)
     sops decrypt --input-type yaml \
       --extract '["spec"]["secretTemplates"][0]["stringData"]["password"]' \
       vars/shared/zot-push-auth/zot-push-auth/value \
       | skopeo login --authfile "$tmp/auth.json" --username ci --password-stdin zot.noosphere.uk
     ref=docker://zot.noosphere.uk/homelab/davical-go:$version
     skopeo copy --dest-authfile "$tmp/auth.json" \
       "docker-archive:$(nix build --no-link --print-out-paths .#davical-go-image)" "$ref"
     printf 'sha256:%s\n' "$(skopeo inspect --no-creds --raw "$ref" | sha256sum | cut -d' ' -f1)"
   )
   ```

   Pin that digest in `apps/cogitator/davical/default.nix`, render, PR.
3. After merge (Zot syncs itself; the DAViCal app is manual-sync), take an
   on-demand CNPG backup of `pg-davical`, then apply pending schema patches
   with the **new** image before the new server starts. The `app` role owns
   the database, so pass its URI as `DATABASE`: davical-admin then runs in
   single-role mode and re-grants to `app`. (`OWNER_DSN` alone makes it grant
   to a default `davical` role, which fails after the patch is applied.) The
   pod needs the Deployment's securityContext (restricted namespace):

   ```bash
   kubectl --context default -n davical run davical-db-upgrade --rm -i --restart=Never \
     --image="zot.noosphere.uk/homelab/davical-go@<digest>" \
     --overrides='{"spec":{"containers":[{"name":"davical-db-upgrade",
       "image":"zot.noosphere.uk/homelab/davical-go@<digest>",
       "command":["/davical-admin","db","upgrade"],
       "securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"readOnlyRootFilesystem":true},
       "env":[{"name":"DATABASE","valueFrom":{"secretKeyRef":{"name":"pg-davical-app","key":"uri"}}}]}],
       "securityContext":{"runAsNonRoot":true,"runAsUser":65532,"runAsGroup":65532,"seccompProfile":{"type":"RuntimeDefault"}}}}'
   ```

   Run it with `status` instead of `upgrade` first to see the pending
   patches. Patches are additive, so the old server keeps working on the new
   schema. 1.0.6 (2026-12-15) applied patch 1.5.0.
4. Sync only the Deployment and the two CronJobs of the DAViCal app (its
   `Cluster/pg-davical` shows a cosmetic annotation drift; leave it), then check `/davicald -version` in the pod, the
   readiness probe and a CalDAV client.

### Obsidian sync (HOM-53)

Obsidian vaults sync between devices with the community plugin
[Self-hosted LiveSync](https://github.com/vrtmrz/obsidian-livesync), through a
CouchDB in the cluster (`apps/cogitator/obsidian`, chart `apache/couchdb`
4.6.3 from nixhelm). Notes are end-to-end encrypted on the device, so CouchDB
only holds ciphertext. Attachments stay in the vault and sync the same way.

- **Server:** `https://couchdb.noosphere.uk`, served by the LAN's Traefik. It
  is reachable on the LAN (Blocky) and through the Pangolin VPN (newt resource
  `noosphere`).
  - Public DNS answers the name too (Cloudflare's wildcard points at
    cypramundi), but Pangolin has no public resource for it, so the VPS answers
    404. A public Pangolin resource for it would publish it.
  - It is one CouchDB node with a 10 Gi Longhorn volume, which gets the default
    daily snapshot and the backup to the NAS.
  - Every request needs a login, and CORS allows only the Obsidian apps.
  - The Ingress routes only `/`, `/_up`, `/_session` and the vault databases.
    Fauxton, `_node`, `_users`, `_replicate` and the rest of the admin surface
    are reachable only through `kubectl port-forward`.
- **Vaults** (`modules/cartographa/_obsidian.nix`): `personal`, `projects` and
  `work`.
  - Each has its own database (`vault-<name>`), its own CouchDB user
    (`livesync-<name>`, which can reach only that database) and its own E2EE
    passphrase.
  - `personal` never leaves your devices. Its passphrase and ID code are only in
    Bitwarden, no machine gets any of its secrets, and evaluation fails if it is
    ever given an agent.
  - `projects` and `work` are for Hermes' coder and work profiles: stygies
    keeps each as a plain folder (see "Agent vaults on stygies").
- **Maximum file size:** 20 MB. Larger files are skipped in both directions and
  stay on the device that has them.

#### Setting it up (once)

```sh
clan vars generate stygies     # creates the obsidian-* generators (all shared)
nix run .#render-prod          # the obsidian app renders only once the vars exist
```

Commit the new vars and the rendered `obsidian/` and `apps/Application-obsidian.yaml`
manifests, then merge.
- ArgoCD creates the namespace and CouchDB. After every sync it runs the
  `couchdb-bootstrap` Job, which creates each vault's database and user,
  re-applies a rotated password, and limits each database to its user.
- The Job never deletes anything (see "Removing a vault").
- When you add a vault, generate its vars before rendering: with some obsidian
  vars present and others missing, evaluation stops with that hint. It does not
  silently drop the app.

Check from the LAN (`curl -u` without a password asks for it; the vault password is
`clan vars get stygies obsidian-vault-<vault>/password`):

```sh
kubectl --context default -n obsidian logs job/couchdb-bootstrap   # "bootstrap done"
curl -s -o /dev/null -w '%{http_code}\n' https://couchdb.noosphere.uk/_up          # 401: login required
curl -s -o /dev/null -w '%{http_code}\n' -u livesync-projects https://couchdb.noosphere.uk/vault-projects   # 200
curl -s -o /dev/null -w '%{http_code}\n' -u livesync-projects https://couchdb.noosphere.uk/vault-work      # 403
curl -s -o /dev/null -w '%{http_code}\n' https://couchdb.noosphere.uk/_utils/      # 404: not routed
# Not public: through the VPS's public address, Pangolin has no route for it.
curl -s -o /dev/null -w '%{http_code}\n' --resolve couchdb.noosphere.uk:443:152.53.34.16 https://couchdb.noosphere.uk/   # 404
```

The server admin is in the cluster only. Fauxton through a port-forward:

```sh
kubectl --context default -n obsidian get secret couchdb-admin -o jsonpath='{.data.adminPassword}' | base64 -d
kubectl --context default -n obsidian port-forward svc/obsidian-svc-couchdb 5984   # http://localhost:5984/_utils/
```

**Syncing the app** (to re-run the Job): `argocd app sync obsidian`, or the Sync
button in Argo CD.

**Rotating:**
- **A vault's CouchDB password** (`obsidian-vault-<vault>`, safe to regenerate):
  - `clan vars generate stygies --generator obsidian-vault-<vault> --regenerate`.
  - Render, merge, and check that the Job log says `livesync-<vault>: user
    written`. The Job can run before sops-secrets-operator has updated the
    Secret; then it logs in with the old password, writes nothing, and you sync
    again.
  - Then give every device of that vault a new Setup URI.
- **The admin** (`obsidian-couchdb-admin`): regenerate, render, merge. The pod
  restarts by itself, because the StatefulSet carries a hash of the admin var.
  The SopsSecrets sync one wave earlier, but ArgoCD does not wait for the
  operator. If the Job then fails waiting for `/_up`, the pod came up with the
  old password: run
  `kubectl --context default -n obsidian rollout restart statefulset/obsidian-couchdb`
  and sync the app again.
- **Never regenerate `obsidian-vault-<vault>-e2ee`:** a new passphrase or ID key
  cannot read the vault. It is a generator of its own so that rotating the
  password can't touch it.

**Removing a vault:** take it out of `_obsidian.nix`. Its database and login keep
working until you delete them with the admin login through the port-forward:

```sh
curl -u admin -X DELETE http://localhost:5984/vault-<vault>
rev=$(curl -s -u admin http://localhost:5984/_users/org.couchdb.user:livesync-<vault> | jq -r ._rev)
curl -u admin -X DELETE "http://localhost:5984/_users/org.couchdb.user:livesync-<vault>?rev=$rev"
```

#### Adding a device

1. **Bitwarden first**, one item per vault: the E2EE passphrase, the ID recovery
   code and the CouchDB user name.
   - `personal`: make up a strong passphrase in Bitwarden. It exists nowhere
     else. The ID code comes in step 3.
   - `projects` and `work`: copy them from
     `clan vars get stygies obsidian-vault-<vault>-e2ee/passphrase` and
     `.../id-key`.
2. **Setup URIs** come from `nix run .#livesync-setup-uri -- [flags] <vault>`.
   - Run it from the repository root, in your own terminal: the output holds
     secrets.
   - It prints the `obsidian://setuplivesync?...` URI, its one-time passphrase
     and the vault's ID recovery code, and sets the 20 MB maximum file size.
   - For `personal` it reads the passphrase and then the ID code, typed or piped
     one per line. It fails without an ID code unless `--new-id` is given.
   - The URI only opens until the end of the current fixed seven-day UTC window
     (it prints the end time, which can be close). Set `uri_mode=persistent` in
     the environment for one without a time limit.
3. **The first device of a vault** sets up the remote, which needs the CouchDB
   server admin: LiveSync's "rebuild" deletes and recreates the database, and a
   vault user is refused that.
   1. Get the admin URI:

      ```sh
      nix run .#livesync-setup-uri -- --first-device projects
      nix run .#livesync-setup-uri -- --first-device --new-id personal   # personal's very first setup only
      ```

      For `personal`, save the printed ID recovery code in Bitwarden **now**.
      Every later URI needs it.
   2. On that device, install Self-hosted LiveSync (1.0.53 or later), open the
      URI and enter its one-time passphrase.
   3. Choose to set up the remote with this device's notes, and wait until the
      upload is done.
   4. **Sync the app** (above). The recreated database is admin-only until the
      Job re-applies its `_security`.
   5. **Replace the admin login on that device straight away:** open a normal
      URI (`livesync-setup-uri <vault>`) on it and choose **fetch from the
      remote**.
   6. Check that the device's list of remotes in the LiveSync settings shows
      only `livesync-<vault>`, with no admin entry left.
   7. Once the first device of **all three vaults** is done, regenerate
      `obsidian-couchdb-admin` (see "Rotating"): the old admin password has been
      in Setup URIs and device settings.
4. **Every other device** (desktop, Android or iOS):
   - Open a normal URI (on a phone, paste it through a Bitwarden note), enter
     its one-time passphrase, and choose **fetch from the remote**.
   - On any device, check that Settings → Selector → Normal Files → **Maximum
     file size** reads 20.
   - Leave "Hidden file sync" and "Customization sync" off.
   - The CouchDB configuration check in the plugin's settings can't read the
     server's config (that is admin-only and not routed). The server is
     configured from this repository, so ignore it.
   - A phone syncs on the LAN or with the Pangolin VPN connected. Otherwise it
     works offline and catches up later.

Never give one vault's URI to another vault: each carries its vault's passphrase.

**Rebuilding the remote later** (LiveSync's "Rebuild everything" or "Overwrite remote"),
and its remote garbage collection and compaction, need the admin as well. Run step 3
again on the device that should win, then refetch the others.
On stygies that is `sudo livesync-refetch <vault>`.

#### Agent vaults on stygies

`modules/rites/obsidian-vaults`, enabled per vault in `machines/stygies`
(`services.imperium.obsidianVaults.vaults.<vault>.enable`). Each enabled vault
has:

- **The folder** `/srv/obsidian/vaults/<vault>`, read/write for the group
  `obsidian-<vault>` and nobody else. The agents that get it are its `members`.
  - `obsidian-perms-<vault>` gives the group back what an agent's files lack
    (a `cp` keeps 0644, an atomic save makes 0600, a `mv` from a home keeps its
    group). It runs before each history commit and each daemon start, and
    restarts the daemon when it repaired something, so the daemon's start scan
    picks those files up.
  - A 0700 folder made by an agent makes the daemon exit (its file watcher
    can't open it). The restart a minute later repairs it first.
- **The daemon** `livesync-<vault>.service`: livesync-cli (the plugin's headless
  client, same release as the plugin), polling every 30 s, with the 20 MB limit.
  - Its settings come from the vault's vars through a Setup URI built like the
    devices' ones. The VM test (`checks.obsidian-vaults`) compares them with a
    device set up by `livesync-setup-uri`'s own generator, and the watchdog
    compares every node's compatibility values in the remote's milestone.
  - It starts only once a device has initialised the remote. Until then it
    retries every minute and logs `remote not initialised`, so enable a vault
    after its first device (Adding a device, step 3). A deploy never waits for
    it.
  - On its first start it fetches the vault into the empty folder; after that
    it keeps its local database in `/var/lib/livesync/<vault>`.
  - Only the start is guarded. If the vault's database is emptied while the
    daemon runs (the CouchDB volume lost, the database deleted and the Job
    recreating it), the daemon re-initialises it from its own copy within one
    poll. That keeps the vault, but nobody chose it; the watchdog reports it.
- **History** in `/srv/obsidian/history/<vault>.git`: a commit every 5 minutes
  when the folder changed, without files over 20 MB. Members can read it
  (`git --git-dir=... log`) but not write it. An agent edit that a device edit
  overwrites within those 5 minutes is in no commit.
- **The watchdog** `livesync-watchdog-<vault>.timer`, every 15 minutes. The
  daemon never exits on sync errors, so a failed watchdog run is the alarm
  (alert `ObsidianVaultUnhealthy`, to the phone). `journalctl -u
  livesync-watchdog-<vault>` says why. It never fixes anything.
  - `login is refused`: a device rebuilt the remote, which resets its access
    rules. Sync the app (above).
  - `re-initialised` after a device rebuilt the remote: `sudo livesync-refetch
    <vault>`. If no device did, the database was emptied and the daemon has
    re-initialised it (above): check the devices still sync, then refetch to
    acknowledge it.
  - `replication is failing`: read the daemon's journal. An error followed by
    `Replication recovered` doesn't count.
  - `a fetch is unfinished`: the daemon retries it at its next start. Don't
    delete `reconstruction.json`.
  - `compatibility values differ`: a device or the daemon chunks or encrypts
    differently. Find the node in the milestone before going on.

What `livesync-refetch` does after a device rebuilt the remote (from the VM
test): the daemon throws away its local database, fetches the rebuilt remote,
then scans the folder. Files that exist only on stygies go back to the remote:
what the agent wrote while the remote was locked, and also what the rebuilding
device had deleted. A file changed on both sides keeps both versions as a
conflict, with stygies' version shown; resolve it on a device.

A deletion made while the daemon was stopped comes back too (upstream's scan
ignores offline deletions), as on a device that was closed.

A plain vault member's `fetch` also initialises an empty remote (tested CLI to
CLI in the VM test, not with the plugin). The admin-assisted first device in
"Adding a device" stays the documented way until that is tried in Obsidian.

### FigCraft (HOM-219)

FigCraft is a self-hosted Figma clone: the desktop app plus a collaboration
server that stores files and runs live sessions. The server
(`apps/cogitator/figcraft`, upstream's release binary, `nix build
.#figcraft-server`) runs one pod in namespace `figcraft` with a 5 Gi Longhorn
volume at `/data`. The pod runs from the Nix store through nixkube, on luna only
("nixkube (HOM-229)" below); the Zot image is the rollback.

- **Server:** `https://figcraft.noosphere.uk`, INTERNAL ONLY, exactly like
  excalidraw/obsidian: LAN Traefik, Blocky maps noosphere.uk to the Traefik
  VIP, the newt resource `noosphere` carries it over the Pangolin VPN. Public
  DNS answers the name too, but Pangolin has no public resource for it, so the
  VPS answers 404. **Never make it public:** there are no accounts, and a share
  link (or join code) IS the access. `open_publish = false`.
- **State:** one data directory (`/data/figcraft` on the volume at `/data`) with per-file snapshots and logs,
  `links.json` and a plain-text `server.key`, a LOCK file (one replica). The
  Longhorn `longhorn` class gives it the default daily snapshot and NAS backup.
- **Config:** a ConfigMap (`server.toml`) with `listen 0.0.0.0:47900`,
  `data /data/figcraft`, `public_url wss://figcraft.noosphere.uk/`,
  `trusted_proxy 10.42.0.0/16` (the pod CIDR, so only Traefik's X-Forwarded-For
  is believed) and `open_publish = false`.

**Build and push the rollback image** (Zot is LAN-only; `ci` is the zot-push-auth push
user, its password read from the clan var, never written down):

```sh
nix build .#figcraft-server-image
nix shell nixpkgs#skopeo --command bash -c '
  ZOT_PASSWORD="$(clan vars get terra zot-push-auth/password)"
  skopeo copy docker-archive:result \
    --dest-creds "ci:$ZOT_PASSWORD" \
    docker://zot.noosphere.uk/homelab/figcraft-server:0.20.0
'
# The deployment pins the digest (image@sha256:…). Verify it and, if it ever
# differs, update the `digest` line in apps/cogitator/figcraft/default.nix:
skopeo inspect --no-creds --raw docker://zot.noosphere.uk/homelab/figcraft-server:0.20.0 | sha256sum
```

`homelab/figcraft-server` is anonymous-read (like `homelab/borg-nas`), so the
kubelet pulls with no imagePullSecret; the nodes reach `zot.noosphere.uk` on the
LAN with its Let's Encrypt certificate and need no registries.yaml entry.

**Publishing** needs the server key (there are no accounts; with the key anyone
can publish and manage links, so keep it to yourself). Get the address with the
key from the pod (or read the raw file from the PVC):

```sh
kubectl --context default -n figcraft exec deploy/figcraft -- figcraft-server --data /data/figcraft key
# prints wss://figcraft.noosphere.uk/?key=…  (the raw key: /data/figcraft/server.key)
```

In each desktop app: **File ▸ Publish to server…** with that address, and set
**Preferences ▸ Server** to `wss://figcraft.noosphere.uk/` (for a private server,
sharing with join codes needs the key in the address, under
**Share ▸ Advanced ▸ Publish to another server…**).

**Upgrade:** the app and server must move together (weekly upstream releases; the
data directory needs no migration).
1. Bump `version` and `hash` in `services/figcraft/package.nix`, and run
   `nix run .#render-prod`: the render names the package's store path. The PR
   dependency checks fail on a stale one.
2. To avoid downtime, put the closure in ncps before the merge ("figcraft runs
   from it" under "nixkube (HOM-229)").
3. Merge, and update the desktop apps at the same time.
4. For a rollback image of the new version, push the new tag and update the
   pinned `digest` in `apps/cogitator/figcraft/default.nix`.

### AdventureLog (HOM-276)

AdventureLog is the travel log and trip planner. `apps/cogitator/adventurelog`,
namespace `adventurelog`, `https://adventurelog.noosphere.uk`.

- **Access:** internal only, like KitchenOwl: the LAN, and the Pangolin VPN away
  from home. Guest links work without a login, but only from those networks.
- **Logins:** Pocket ID (group `users`) and its own accounts, side by side.
  Nobody can sign up alone with a password. A first Pocket ID login makes a
  normal account, never an admin.
- **Pocket ID down:** log in with email and password. An account made by Pocket
  ID has no password until its owner sets one, so everybody does that once, in
  their settings.
- **The Pocket ID login is configured by us:** `pocket-id.py` writes it into the
  database at every start, so a change in the admin panel doesn't last. The
  client ID is fixed (`adventurelog`), because the callback contains it.
- **State:** Postgres with PostGIS (`pg-adventurelog`, one instance on a node's own
  disk, WAL archiving and a nightly backup to the Garage bucket
  `adventurelog-backup`). If that node is lost, restore from the bucket. Photos
  are on the `adventurelog-data` Longhorn claim (daily snapshot and NAS backup).
  The weekly restore tests don't cover it yet.
- **World data:** the first start downloads the countries, regions and cities from
  the internet and imports them, which takes minutes. The file stays on the
  claim, and later starts skip the import.
- **Session cookie:** the app sets it for all of `noosphere.uk`. Another Django app
  there would share the names `sessionid` and `csrftoken`: check for that first.
- **Backup key:** the operator made it; its ID is recorded in the app, which adds
  the deletion fence ("Garage keys").
- **Secrets:** OpenTofu writes `adventurelog-oidc`. `adventurelog-secret` (clan var)
  holds Django's key (regenerating it logs everyone out and stops API keys) and
  the `admin` password, used by the first start only.

**First setup.**

1. Merge; Argo CD creates the namespace and the database. The pod waits in
   `CreateContainerConfigError` for the Pocket ID client.
2. `nix run .#tofunix -- plan`: 2 to add, `pocketid_client.adventurelog` and
   `kubernetes_secret_v1.adventurelog-oidc`. Apply. The pod starts by itself.
3. Log in with Pocket ID, then set a password in the settings.
4. For admin rights, log in as `admin` (password: `kubectl -n adventurelog get
   secret adventurelog-secret -o jsonpath='{.data.admin-password}' | base64 -d`)
   and give your account staff and superuser in the admin panel.
5. Immich: each person adds it in the settings, with the address of Immich and an
   API key of their own.

**Upgrade:** Renovate proposes new versions. The database migrates at start, so
going back needs a restore to the time before.

### KitchenOwl (HOM-317)

KitchenOwl is the shared shopping list, with Android and iOS apps.
`apps/cogitator/kitchenowl`, namespace `kitchenowl`,
`https://kitchenowl.noosphere.uk`.

- **Access:** internal only, like Obsidian sync: the LAN, and the Pangolin VPN
  away from home (newt resource `noosphere`). A phone without the VPN doesn't
  sync outside the house. Never add a public Pangolin resource for it.
- **Logins:** its own accounts and Pocket ID (group `users`), side by side.
  Nobody can sign up alone. A first Pocket ID login makes a normal account,
  never an admin, and fails if a KitchenOwl account already has that email.
- **Pocket ID down:** the app reads its settings once at start, so it can't start
  then and retries. One that is running goes on, own accounts included.
- **State:** Postgres (`pg-kitchenowl`, one instance on a node's own disk, WAL
  archiving and a nightly backup to the Garage bucket `kitchenowl-backup`). If
  that node is lost, restore from the bucket. Pictures are on the
  `kitchenowl-data` Longhorn claim (daily snapshot and NAS backup). The weekly
  restore tests don't cover it yet.
- **Backup key:** minted by the operator, and fenced against deletion ("Garage
  keys").
- **Secrets:** OpenTofu writes `kitchenowl-oidc`. `kitchenowl-secret` (clan var)
  signs the login tokens: regenerating it logs everyone out.

**First setup.** The first account is the only one that becomes admin by itself,
and whoever opens the page first can make it. So do this right after the deploy:

1. Merge; Argo CD creates the namespace and the database. The pod waits in
   `CreateContainerConfigError` for the database and the Pocket ID client.
2. `nix run .#tofunix -- plan`: 2 to add, `pocketid_client.kitchenowl` and
   `kubernetes_secret_v1.kitchenowl-oidc`. Apply. The pod starts by itself.
3. Open the page and create your own account **with a password**, not with Pocket
   ID: after a first Pocket ID login nobody is admin and the setup page is gone.
4. In your profile, link Pocket ID to that account.
5. The other person logs in with Pocket ID (they need the `users` group), or you
   create an account for them in the server settings. Then invite them to the
   household.
6. In the phone app, choose your own server and enter
   `https://kitchenowl.noosphere.uk`.

**Upgrade:** Renovate proposes new versions. The database migrates at start, so
going back needs a restore to the time before.

### Anchor

Anchor is the family's notes app, offline-first, with Android and iOS apps. It
runs next to Memos for now. `apps/cogitator/anchor`, namespace `anchor`,
`https://anchor.noosphere.uk`.

- **Access:** internal only, like KitchenOwl: the LAN, and the Pangolin VPN away
  from home. A phone without the VPN keeps working on its own copy and syncs
  later. Never add a public Pangolin resource for it.
- **Logins:** Pocket ID only (group `users`), through a public client that the
  phone apps share. **The first person to log in becomes the admin**; everybody
  after that gets a normal account.
- **Pocket ID down:** nobody can log in anew; who is logged in goes on.
- **State:** Postgres (`pg-anchor`, one instance on a node's own disk, WAL
  archiving and a nightly backup to the Garage bucket `anchor-backup`). If that
  node is lost, restore from the bucket. Attachments and the key that signs the
  login tokens are on the `anchor-data` Longhorn claim (daily snapshot and NAS
  backup). The weekly restore tests don't cover it yet.
- **Backup key:** minted by the operator, and fenced against deletion ("Garage
  keys").
- **supervisord.conf:** ours, so the pod runs unprivileged. Anchor 0.19 drops
  supervisord: delete the file and its mount with that upgrade.
- **AI access (MCP):** off.

**First setup.** Do it right after the deploy, because of the admin rule:

1. Merge; Argo CD creates the namespace, the database and the app.
2. `nix run .#tofunix -- plan`: 1 to add, `pocketid_client.anchor`. Apply. Until
   then the login fails at Pocket ID.
3. Log in yourself, before telling anybody else.
4. In the phone app, enter `https://anchor.noosphere.uk` as the server.

**Upgrade:** Renovate proposes new versions. The database migrates at start, so
going back needs a restore to the time before.

### nixkube (HOM-229)

[nixkube](https://github.com/nixidae/nixkube) gives a pod a Nix store. A pod
names a store path in a CSI volume, and the node mounts that closure,
read-only, at `/nix`, under the `scratch` image. A spike for now: **luna and
lucius only** (`nodes` in `_modules/nixkube.nix`), and nothing that ncps depends on (CNPG, Longhorn, Garage, Traefik)
may ever run from it, because ncps is where its paths come from.

- **App:** `apps/enginarium/nixkube`, namespace `nixkube`. The objects are
  nixkube's own easykubenix render, committed as `nixkube.yaml`. A render
  inside nixidy would be import-from-derivation. The settings are in
  `_settings.nix`; each line says why. `checks.x86_64-linux.nixkube-vendored`
  asserts on the committed file that `nix-node` runs on those two only, that
  every other pod template is pinned to luna and that NRI is off. The PR dependency checks build it whenever the app's
  directory changes, since nixidy reads the file as it is.
- **Shape:**
  - CSI only: NRI is forced off.
  - nixkube's own store at `/var/lib/nixkube` on each node, not its `/nix`.
  - No pynixd.
  - Substitutes from ncps (and nixkube.cachix.org, cache.nixos.org).
  - `storeServer = "pynixd-daemonless"`, so the node environment the manifest
    names is the copy the `nix` image carries, and `nix-node` is Ready from the
    image alone. `nixkube-bundles` is not: its CSI volume names its own
    closure and the node environment, which only nixkube.cachix.org has (ncps
    and cache.nixos.org answer 404). Until they are in ncps, a cachix outage
    or eviction leaves it in ContainerCreating and the app never Healthy.
- **Why not NRI:** the plugin would see every container created on luna. It
  mounts the closure of any store path in a container's command, args or
  *env* over the container's `/nix`. Our dockerTools images (davical, pilot)
  carry `SSL_CERT_FILE=/nix/store/…` in their image env, so their own
  binaries would disappear.
- **What runs, on luna unless noted:**
  - DaemonSet `nix-node`, on luna and lucius: privileged, hostPaths `/` (writable, at `/host`),
    `/var/lib/kubelet` and `/var/lib/nixkube`. No hostNetwork.
  - Deployment `nixkube-bundles`.
  - The Sync-hook Job `init`. It makes the SSH and cache keys as Secrets in
    the cluster; they are never rendered.
- **What is cluster-wide:** the CSIDriver `nixkube`, the NixKubeBundle CRD,
  and ClusterRoles. The `nixkube` role may patch every node and GET
  `nodes/proxy`.
- **Pin:** the flake input `nixkube`, a commit of upstream's `tested` branch,
  pinned in the URL so the Machines cron never moves it. There is no usable
  release.

**Copy the two closures into ncps** (owner, once before the first sync, and
after every bump). ncps takes an upload only signed with the CI key, so run
it on the CI dispatcher host (`nix eval --raw .#lib.ciDispatcher.host`), as
root. The key and netrc are the clan vars `modules/rites/ci-credentials.nix`
deploys there; the copy is what a trusted slot's post-build hook does
(`modules/rites/_forgejo-ephemeral-trusted.nix`).

```sh
paths='/nix/store/5lhm3n6bxzvypdpdqr7f671wpyd4isrl-nodeEnv /nix/store/1i7qn7rj2ixyjcjkjnm5d2qd25qjaz3i-nixkube-bundles-env'
key=/run/secrets/vars/shared/nix-ci-signing-key/key
netrc=/run/secrets/vars/shared/ncps-upload-auth/netrc
ls -l "$key" "$netrc"
nix build --no-link $paths \
  --option extra-substituters https://nixkube.cachix.org \
  --option extra-trusted-public-keys nixkube.cachix.org-1:H8UE0jlI9pxHexK/NhDmEoLDarJXp1WTymQrsajlh7M=
nix copy --option netrc-file "$netrc" \
  --to "https://ncps.noosphere.uk/upload?compression=zstd&parallel-compression=true&secret-key=$key" $paths
for p in $paths; do
  h=${p#/nix/store/}; h=${h%%-*}
  curl -sS -o /dev/null -w "$h %{http_code}\n" "https://ncps.noosphere.uk/$h.narinfo"   # 200
done
```

After a bump the paths change: they are
`grep -oE '/nix/store/[a-z0-9]{32}-(nodeEnv|nixkube-bundles-env)' nixkube.yaml | sort -u`.

**Check after a sync** (read-only):

```sh
export KUBECONFIG=/etc/kube/omnissiah.yaml
kubectl --context taghmata-ro -n nixkube get ds,deploy,pods -o wide   # nix-node 3/3 Ready on luna and lucius
kubectl --context taghmata-ro get csinode luna lucius -o jsonpath='{.items[*].spec.drivers[*].name}'   # nixkube twice
kubectl --context taghmata-ro -n nixkube logs ds/nix-node -c nix-node | grep -E 'store holds|behind|error'
```

`appstarter-init` logs `store holds <path>`. "this node will be behind"
means the manifest names a node environment it could not fetch.

**pilot runs from it.** `templates.rust-service.<name>.nixkube.package` runs
that package under the scratch image. The pod is pinned to luna, and a
nixkube CSI volume carries the closure. The template supplies what the image
used to bake in:
- a ConfigMap `<name>-nixkube-etc` with the base config, `passwd` and
  `group`
- `SSL_CERT_FILE` and `TZDIR` as store paths
- `APP__APPLICATION__HOST` and `APP__WEB__DIR`

What this changes for pilot:
- **Rollout:** pilot's package is `self.inputs.pilot.packages.x86_64-linux.api`,
  the same as cerberus runs. The pod rolls, and `serve` migrates, whenever
  its store paths move in the render:
  - `nix flake update pilot`;
  - any move of pilot's other inputs (crane, rust-overlay, template);
  - any move of the root `nixpkgs`. pilot follows it, and it also gives
    `SSL_CERT_FILE` and `TZDIR` (`pkgs.cacert`, `pkgs.tzdata`).

  So every Machines cron lock PR that moves nixpkgs rolls pilot, as it rolls
  cerberus. The owner accepted that. The render and `nixidyChecks` evaluate
  the pilot flake, fetching it from forge.ugalabugala.org and its inputs from
  GitHub, but build nothing (no import-from-derivation).
- **ncps first:** the closure must be in ncps when Argo syncs. The Machines
  run of a master push uploads it, with cerberus's toplevel. Until then the
  new pod waits in ContainerCreating with a nixkube event, and the old pod
  keeps serving.
- **Rollback:** remove the `nixkube` block in `apps/fabricata/pilot`, and the
  pod is the zot image `zot.<domain>/pilot/api` (HOM-121) at `tag` again,
  which is the input's revision. That image exists for a revision after
  8ef09ad only once pilot's CI publishes to zot (HOM-121 phase 2). Until
  then, a rollback past 8ef09ad means setting `tag` by hand to a tag that
  exists in zot.
- **No second instance:** `serve` migrates at start and cannot be told not
  to, so a second pilot on pg-pilot would be a second migrator.

Check after a sync (read-only):

```sh
kubectl --context taghmata-ro -n pilot get pods -o wide        # on luna, 1/1
kubectl --context taghmata-ro -n pilot get events --sort-by=.lastTimestamp | tail
curl -fsS https://pilot.noosphere.uk/readyz
```

**figcraft runs from it** (`apps/cogitator/figcraft`), as
`self.packages.x86_64-linux.figcraft-server`. It shares the volume, mount, node
and scratch image with the rust-service template (`_modules/nixkube.nix`). Only
the command had to be supplied: the image sets no environment, passwd entry,
CA roots or `/tmp`.
- **Rollout:** the pod restarts on a version bump, and on any move of the root
  `nixpkgs` that changes its build inputs (glibc, stdenv), so on some of the
  Machines cron's lock PRs. The image pinned by digest never did that. A restart
  ends live sessions; the server saves open files when it stops.
- **ncps:** luna's toplevel carries the closure (`system.extraDependencies` in
  `machines/luna/configuration.nix`), only so that the Machines runs build and
  upload it. Luna needs no deploy for it. The cron's run uploads before its
  lock PR is merged. A hand-made bump is uploaded only by the Machines run
  **after** the merge, since omnissiah's PR runs are untrusted and upload nothing.
- **Closure missing:** the pod waits in ContainerCreating with the events
  `NixBuild` and `FailedMount`, and starts by itself once ncps has the path.
  Unlike pilot, **FigCraft is down meanwhile**: the Deployment is Recreate
  (ReadWriteOnce volume, LOCK file), so the old pod is already gone. To avoid
  that, copy the closure before merging. Run the `nix copy` block above on the
  CI dispatcher host, with `paths` from a build of the pull request:

  ```sh
  paths=$(nix build --no-link --print-out-paths \
    "git+https://forge.ugalabugala.org/manjo/omnissiah?ref=refs/pull/<N>/head#figcraft-server")
  ```
- **luna down:** Longhorn detaches the volume, but the pod cannot run anywhere
  else and stays Pending until luna is back.
- **ncps down:** a restart needs no cache while the closure is still in luna's
  nixkube store. A volume's GC root keeps it; after the pod is gone, nixkube's
  collector deletes it, every 30 to 60 minutes. Read from the documentation and
  code, not tested.
- **Rollback:** in the app, remove the lines marked `nixkube`, set
  `inherit image;`, and re-render. The digest is in Zot, and the data is the same
  volume with the same uid.

**Bump:**
1. Read the changelog's "Not released" section between the two commits. It
   lists manual steps, such as replacing pods before an update.
2. Change the rev in `flake.nix` and run `nix flake lock`.
3. Run `nix run .#nixkube-vendor`, then `nix run .#render-prod`.
4. Run `nix run .#nixkube-vendor -- --check` to confirm the committed file
   is the render, and
   `nix build .#checks.x86_64-linux.nixkube-vendored`.
5. Copy the new node environment and bundles closures into ncps (above)
   before the merge.
6. The ArgoCD diff of `DaemonSet-nix-node.yaml` is the review.

**Spike probes** (removed 2026-12-25, HOM-229). Four Deployments on luna in
namespace `nixkube-test` checked a store path no cache has (ContainerCreating
with a nixkube event, other pods unaffected), a malformed path,
`hostUsers: false` on scratch, and that a closure pod sees only its own paths.
All passed. To run them again, restore `apps/enginarium/nixkube-probes` from
git history.

**Remove**, in this order. Removing the Argo app orphans its objects, and
nixkube's own `undeploy` mode is an unpinned cleanup DaemonSet: do not use it.
1. No pod uses the driver:
   `kubectl --context taghmata-ro get pods -A -o json | jq -r '.items[] | select(any(.spec.volumes[]?; .csi.driver == "nixkube")) | .metadata.namespace + "/" + .metadata.name'`
   is empty.
2. Remove the app and the vendored file, then re-render.
3. As the owner, with `--context default`: delete namespace `nixkube`, which
   also takes the Job-made Secrets that Argo never tracked. Then delete
   CSIDriver `nixkube`, CRD `nixkubebundles.nixkube.nixidae.org`, and the
   ClusterRoles and ClusterRoleBindings `nixkube` and `nixkube-bundles`.
4. On luna:
   - `findmnt -l | grep -E 'nixkube|composefs'` is empty; `umount` anything
     left.
   - `rm -rf /var/lib/nixkube /var/lib/kubelet/plugins/nixkube /var/lib/kubelet/plugins_registry/nixkube*`
   - Remove any `nixkube/*` labels from the Node.
5. NRI was never on, so there is nothing to deregister from containerd.
6. Remove the flake input.

### Reloader (HOM-100)

[Reloader](https://github.com/stakater/Reloader) rolls a workload when a Secret or
ConfigMap it reads changes data, so a sops-secrets-operator rotation (HOM-97) or a
new clan var reaches the running pod instead of waiting for a chance restart.
`apps/enginarium/reloader`, namespace `reloader`, chart `stakater/reloader` from
nixhelm, image pinned by digest. Needed before HOM-97 rotation.

- **Opt-in only.** Nothing restarts unless its workload carries
  `reloader.stakater.com/auto: "true"` on its own metadata. `autoReloadAll` is off,
  so operators' pods (CNPG, Longhorn, Garage) and every unannotated workload are
  never touched. Adding the annotation restarts nothing by itself: a rollout happens
  only when a referenced Secret/ConfigMap's data actually changes.
- **Opted in now:** pilot, maintainerr, and radarr/sonarr/lidarr/prowlarr (the `*arr`
  apps that read `arr-api-keys`). Bazarr is out. To opt in another app: set `reloader = true`
  on its `rust-service` template or `_arr.nix` call, and give its Application
  `ignoreDifferences = (import _modules/reloader.nix { inherit lib; }).ignoreDifferences;`
  (the `_arr.nix` helper does both together).
- **Scoped RBAC.** `watchGlobally=false` + `namespaces` renders a Role+RoleBinding
  per watched namespace and no ClusterRole, so Reloader reads Secrets only in the
  opted-in apps' namespaces (`pilot`, `yarr`, plus its own). **Opting in an app in a
  new namespace means adding that namespace to `watchedNamespaces` in
  `apps/enginarium/reloader/default.nix` and re-rendering**, or Reloader will not see
  its Secrets.
- **ArgoCD.** The `annotations` reload strategy writes
  `reloader.stakater.com/last-reloaded-from` to the pod template; each opted-in
  Application ignores that JSON pointer (`_modules/reloader.nix`) so a reload never
  shows OutOfSync or fights selfHeal (HOM-85 `ArgoCDAppOutOfSync`). The default
  `env-vars` strategy would inject a `STAKATER_*` env var ArgoCD counts as drift.
- **No spurious restarts.** Reloader compares a SHA of the Secret/ConfigMap *data*
  only, so a rewrite with unchanged data (a new resourceVersion) does not restart
  pods. The sops-secrets-operator likewise only Updates a child Secret when its
  content differs.
- **SubPath / self-reload.** A subPath-mounted file never updates in place, and apps
  read secret files only at startup, so the restart is what picks up the new value.
  Apps with their own config-reloader sidecars (VictoriaMetrics, Prometheus) are not
  opted in.

For the yarr apps this removes the race in "yarr API key rotation (HOM-220)": Reloader
rolls the pod when the operator actually updates `arr-api-keys`, not when auto-sync
happens to run first.

Read it with `kubectl --context default -n reloader logs deploy/reloader`; metrics are
scraped by the `reloader` VMServiceScrape (`reloader_reloaded_total` and friends).
**Kill switch:** scale the Deployment to 0.

### Moodist (HOM-156)

Moodist is an ambient-sound web app (rain, café, white noise, timers) that
installs as a PWA. `apps/cogitator/moodist` runs upstream's image
(`ghcr.io/remvze/moodist`: the static Astro build served by Caddy on 8080), one
pod in namespace `moodist` on Lucius (`_pve2-pool.nix`, falls back to the other
workers).

- **URL:** `https://moodist.noosphere.uk`, INTERNAL ONLY like excalidraw. It is
  served by the LAN Traefik with no Pocket ID in front, and the Pangolin VPN
  (newt resource `noosphere`) reaches it too. Pangolin has no public resource
  for it, so the VPS answers 404.
- **Stateless:** no volume. Mixes and timers live in the browser, and the PWA's
  offline cache keeps it working off the LAN once installed. `/config` and
  `/data` are emptyDirs for Caddy's own files.
- **Security context:** it runs as nobody with a read-only root filesystem and
  all capabilities dropped except `NET_BIND_SERVICE`. The Caddy binary carries
  that file capability, and without it in the bounding set exec fails with
  `Operation not permitted`.

**Upgrade:** Glance's releases widget watches `remvze/moodist`. Pin the new tag
and its index digest in `apps/cogitator/moodist/default.nix`
(`image = "ghcr.io/remvze/moodist:<tag>@sha256:…"`), then re-render:

```sh
T=$(curl -fsSL "https://ghcr.io/token?scope=repository:remvze/moodist:pull" | jq -r .token)
curl -sI -H "Authorization: Bearer $T" \
  -H 'Accept: application/vnd.oci.image.index.v1+json' \
  https://ghcr.io/v2/remvze/moodist/manifests/<tag> | grep -i docker-content-digest
```

### Bazarr behind Pocket ID (HOM-262)

Bazarr runs with its own authentication off, and its page embeds its API key,
which gives full API access, including the Sonarr and Radarr keys it stores.
So `bazarr.noosphere.uk` has Pocket ID SSO in front (`sso.groups = [ "admin" ]`
in `apps/munitorum/yarr/default.nix`; apps/pharos/sso/README.md). Nothing
calls Bazarr through the hostname: it calls Sonarr and Radarr, by Service.

- **Break glass** (SSO or Pocket ID down):
  `kubectl --context default -n yarr port-forward svc/bazarr 6767:80`, then
  `http://localhost:6767`.
- **Phone apps** (nzb360, LunaSea) can't use Bazarr's API through the hostname
  behind SSO; a key-only `/api` Ingress without SSO would be the option if one
  is wanted later.

### Maintainerr (HOM-152)

Maintainerr collects unwatched Plex media by rule and can delete it through
Radarr and Sonarr. `apps/munitorum/yarr/_maintainerr`, namespace `yarr`,
`https://maintainerr.noosphere.uk`.

- **Access:** it has no login, and its API gives out the Radarr and Sonarr keys
  and the whole database. Pocket ID (`admin` group) is in front of the whole
  host, `/api` included, and a NetworkPolicy admits only Traefik, so other pods
  can't reach it either. Break glass:
  `kubectl --context default -n yarr port-forward svc/maintainerr 6246:80`.
- **Login Middleware:** its Ingress uses `yarr/sso-admin`, which the `bazarr`
  application ships. If Bazarr is removed or changes its groups, delete the
  `resources.middlewares` line in `_maintainerr`; until then the route is an
  error, not an open door.
- **State:** connections and rules live only in `/opt/data/maintainerr.sqlite`
  on the `maintainerr-data` Longhorn claim (daily snapshot and NAS backup). The
  backups hold the Plex token and API keys in plain text.
- **Radarr and Sonarr connections** are set at every pod start by the
  `arr-connections` container, from the `arr-api-keys` Secret, through the app's
  settings API. An entry whose address is that app's Service or `noosphere.uk`
  name is updated in place (address and key; its name and tag settings stay). If
  there is none, it adds one. Entries with any other address are left alone.
  It never deletes an entry or touches a rule. Errors are retried every minute
  and show only in its log:
  `kubectl --context taghmata-ro -n yarr logs deploy/maintainerr -c arr-connections`.
- **Schedule:** rules run every 8 h, and due collection items are handled every
  12 h. A fresh install has no rules, so neither does anything.

**First setup**, in this order:

1. Plex: Settings ▸ Plex, authenticate with the server owner's account, then
   pick the server's local address. If none works, Advanced Settings ▸ Enable
   manual mode with `http://192.168.1.105:32400` (cerberus, as Tautulli uses).
2. Seerr: `http://seerr.yarr.svc.cluster.local`, key from Seerr's
   Settings ▸ General.
3. Settings ▸ Radarr and Sonarr: both are already there. Press Test Connection
   on each.
4. Optional, for watch history: Tautulli,
   `http://tautulli.yarr.svc.cluster.local`.

Don't use the `*.noosphere.uk` names: those go through Traefik.

**Collection-only phase.** For the first few weeks give every rule the action
**Do nothing**: matches go into a Plex collection and are never handled. A rule's
action is Delete unless changed, and changing the Radarr or Sonarr server in the
form can set it back to Delete, so choose the server first and check the action
again before saving. Name the collection "Leaving soon" and show it on Plex home.

**Exclude**, per item (Exclude, on the item) or as rule conditions joined with
AND:

- Plex "Is Watchlisted" is false.
- Plex "[list] Collections media is present in (titles)" doesn't contain the
  collections to keep.
- Radarr or Sonarr "[list] Tags" doesn't contain `keep` (a tag to create there).
- Recent requests: Seerr "Requested in Seerr" is false, OR "Request date" is
  before 90 days ago. The date alone never matches media nobody requested.

**Turning deletion on.** Don't switch a Do nothing rule to Delete. The countdown
starts when an item enters the collection, so everything already in it for
longer than the grace period is deleted at the next run, within 12 h. Delete the
rule and create it again with the delete action and "Take action after days" 30,
which starts every countdown afresh. Before that, add a notification (Settings ▸
Notifications, ntfy is supported) for "Media About To Be Handled".

**Upgrade:** Renovate proposes new versions; read the release notes for changes
to rules and deletion. The database migrates at start, so going back needs the
Longhorn snapshot from before the upgrade.

### yarr API key rotation (HOM-220)

`arr-api-keys` is a shared Clan var deployed as one SopsSecret in `yarr`.
Sonarr, Radarr, Lidarr and Prowlarr read their own generated key from the
environment. SABnzbd's init writes its own key to `sabnzbd.ini`. Bazarr,
Recyclarr, Exportarr and Decluttarr read the generated keys from the same
Secret and roll on its checksum; Bazarr's own `auth.apikey`
is unchanged. For first-time Bazarr setup, create its connections in the UI.
Maintainerr's pod writes the Sonarr and Radarr keys into its settings at start.
Seerr's existing Sonarr and Radarr connections are managed through its API,
so Seerr does not need to restart on key rotation.

1. Regenerate: `clan vars generate terra --generator arr-api-keys --regenerate`.
2. Run `nix run .#render-prod`, commit the encrypted var and render, and deploy
   through ArgoCD. The encrypted var checksum rolls the affected deployments
   and applies to the next Recyclarr job (not one already running).
   Sync Recyclarr (which owns the SopsSecret) and wait for the operator to
   create or update the `arr-api-keys` Secret before rolling the consumers.
   Auto-sync can roll a pod before the operator updates the Secret. If that
   happens, restart the affected deployments after reconciliation,
   then wait for the yarr rollouts to finish.
3. Run `nix run .#tofunix -- init` on the first rollout or after a provider lock
   change, then `nix run .#tofunix -- plan`. The first plan must **import** the
   existing Sonarr and Radarr SABnzbd clients and the three Prowlarr applications
   (Sonarr, Radarr and Lidarr), plus Seerr's existing Sonarr and Radarr
   connections. It must not create or replace any of those integrations.
   Creating or replacing `terraform_data.yarr_indexer_key_sync` is expected.
   After reviewing the plan, run `nix run .#tofunix -- apply`. This updates
   those connections and forces Prowlarr to send its new key to the synced
   indexers. Check Prowlarr's application health afterward: it can complete a
   sync command even if an individual application rejects an update. The
   wrapper opens and closes loopback-only Kubernetes service forwards for
   Sonarr, Radarr, Prowlarr and Seerr. It also reads Seerr's own key from the
   running pod into the provider process's environment. It needs `port-forward`
   and `exec` access in `yarr` via `kubectl --context default`, and changes no
   ingress. Do not enable provider debug logging during rotation.
4. Update the manual consumers below. Until then, they still hold the old keys.

The database imports use the live object IDs. For a rebuilt instance, check
the IDs before using that plan. No Prowlarr SABnzbd client exists. The stale
Lidarr provider (1.13.0) cannot read the live download-client API's
`UsenetDownloadProtocol`, so it is not configured in tofunix; Prowlarr's
application for Lidarr is still managed.

**Manual updates:**

- **Lidarr** — Settings ▸ Download Clients ▸ SABnzbd: set the new SABnzbd key.
- **Aurral** — Settings ▸ Plugins ▸ Lidarr: set the new Lidarr key. Aurral stores
  the key in encrypted plugin settings, with no environment override.
- **sabnzbd-tui** — the workstations' `sabnzbd-tui-api-key` clan var
  (`modules/rites/sabnzbd-tui.nix`) holds a copy of the SABnzbd key. Set it again and
  deploy phalanx and enginseer:

  ```bash
  nix run nixpkgs#sops -- decrypt --input-type yaml \
    --extract '["spec"]["secretTemplates"][0]["stringData"]["SABNZBD_API_KEY"]' \
    vars/shared/arr-api-keys/arr-api-keys/value \
    | clan vars set phalanx sabnzbd-tui-api-key/api-key
  ```

To read the keys on the owner workstation, decrypt the var file itself.
`clan vars get` is not enough: it removes clan's layer and leaves the
SopsSecret, whose values are encrypted again for the cluster. The file has no
extension, so sops needs the format:

```bash
nix run nixpkgs#sops -- decrypt --input-type yaml --output-type yaml \
  --extract '["spec"]["secretTemplates"][0]["stringData"]' \
  vars/shared/arr-api-keys/arr-api-keys/value
```

Do not paste that output into tickets or logs. Treat OpenTofu state and saved
plans as secrets, too.

### SABnzbd behind Traefik (HOM-261)

SABnzbd's init container (`sabnzbd-init` ConfigMap,
`apps/munitorum/yarr/_sabnzbd/default.nix`) owns four `[misc]` keys of
`sabnzbd.ini` and rewrites them at every pod start: `host_whitelist`,
`api_key`, `verify_xff_header = 1` and `xff_trusted_hosts = 10.42.0.0/16`
(the pod CIDR, RKE2's default). Changing them in the UI lasts until the next
restart. `checks.sabnzbd-init-config` runs the rendered script against sample
INIs.

Without the XFF keys SABnzbd (5.x) refuses every request through Traefik:
"X-Forwarded-For received while verify_xff_header is off". SABnzbd adds the
`::ffff:` form of each IPv4 entry itself, so one CIDR covers the IPv4-mapped
peer it logs.

**Every request through Traefik counts as local.** Traefik's Service is
`externalTrafficPolicy: Cluster`, so the address Traefik forwards is always a
node's (its LAN IP or Calico VXLAN tunnel address), never the real client's.
SABnzbd's IP rules ("External internet access", `local_ranges`) can't tell
LAN, VPN and pod clients apart. Its own login is the only gate, and SABnzbd
skips it for local clients when External internet access is "Full Web
interface - Only external access requires login" (`inet_exposure = 5`).

**Check after a deploy that changes this:**

1. `kubectl --context taghmata-ro -n yarr logs deploy/sabnzbd -c init-config`
   shows `verify_xff_header patched` and `xff_trusted_hosts patched`.
2. `https://sab.noosphere.uk` loads, and SABnzbd's log has no new "Refused
   connection" line.
3. **If the UI opens without a login prompt**, set a username and password in
   Config ▸ General ▸ Security, with External internet access anything but
   `inet_exposure = 5`. Or move the Ingress from `auth.native` to
   `sso.groups = [ "admin" ]`.
4. Sonarr and Radarr: Settings ▸ Download Clients ▸ SABnzbd ▸ Test passes.

### Chaptarr

Chaptarr manages ebooks and audiobooks: Sonarr's idea, for books. It is a fork of
the retired Readarr. `apps/munitorum/yarr/_chaptarr`, namespace `yarr`,
`https://chaptarr.noosphere.uk`. Audiobookshelf stays the player.

- **It is beta** and has deleted people's books (upstream issue 286). So the
  library from before it, `/data/media/books`, is mounted read-only. Chaptarr
  can't use a folder it can't write to, so those books don't show up in it.
- **Its own library** is `/data/media/chaptarr`: `audiobooks`, `ebooks` and
  `recycle`, where replaced and deleted files stay for 30 days.
- **Access:** home network and VPN, behind Pocket ID (groups `admin` and `users`).
  The app has no login and no roles of its own (`Auth__Method = External`), so
  everybody who gets in can change its settings. It answers only to its own two
  hostnames (`Server__AllowedHosts`); a new name must be added there.
- **Connections:** the job `chaptarr-setup` runs after every sync. Through the apps'
  APIs it adds the SABnzbd categories `audiobooks` and `ebooks`, the two library
  folders, the recycle bin, the SABnzbd client, and Chaptarr as an application
  in Prowlarr (type Readarr), which then sends it the indexers. It corrects these
  if they were changed by hand and leaves other settings alone. OpenTofu doesn't
  manage them.
- **State:** three databases in `pg-yarr-2`, settings on `chaptarr-pvc`.
- **Privacy:** book titles and file names go to the project's metadata server,
  `api2.chaptarr.com`.

**Key rotation:** `clan vars generate terra --regenerate --generator
chaptarr-api-key`, render, merge. Reloader restarts the app, and the setup job gives
Prowlarr the new key. After rotating `arr-api-keys`, sync the app `chaptarr` again,
so that it gets the new SABnzbd and Prowlarr keys.

**Audiobookshelf:** add `/mnt/nas/data/media/chaptarr/audiobooks` to the audiobook
library as a second folder, and `ebooks` likewise if it should show them.

### Decluttarr (HOM-267)

Decluttarr (`apps/munitorum/yarr/_decluttarr`, `v2.2.0` pinned by digest) polls
Sonarr, Radarr and Lidarr in `yarr` every 10 minutes to clear stuck queue items
(`remove_failed_downloads`, `remove_failed_imports` with explicit message
patterns, `remove_missing_files`, `remove_orphans`). Its `NetworkPolicy` denies
all ingress and allows egress only to CoreDNS and those three `*arr` pods.
`download_clients.sabnzbd` is left off (Decluttarr passes SABnzbd's key in URL
query strings that `requests.HTTPError` logs). `remove_slow` is left off because
a long internet outage would blocklist good releases, and `SabnzbdQueueStalled`
already alerts on a stalled queue.

It starts in test mode (`test_run: true`, `log_level: VERBOSE`), where
`make_request()` intercepts every `PUT`/`POST`/`DELETE` locally and logs what it
would remove without deleting or blocklisting anything. Because nothing is
actually removed in test mode, the same stuck item is logged again on each
subsequent 10-minute cycle.

Check startup and test-mode logs (also collected into VictoriaLogs):

```sh
kubectl --context taghmata-ro -n yarr get pod -l app=decluttarr
kubectl --context taghmata-ro -n yarr logs deploy/decluttarr
```

Expect `TEST MODE IS ACTIVE` and `OK | Sonarr`, `OK | Radarr`, `OK | Lidarr`.
Also verify in **Lidarr** (Settings ▸ Download Clients ▸ SABnzbd) that **Remove
Completed** and **Remove Failed** are enabled (Sonarr and Radarr already set
both in `modules/taghmata/_tofunix/yarr.nix`).

To turn on live removal once test-mode logs look clean, flip `test_run: true` to
`test_run: false` and switch `log_level: VERBOSE` back to `log_level: INFO` in
`modules/taghmata/nixidy/apps/munitorum/yarr/_decluttarr/default.nix`, run
`nix run .#render-prod`, and deploy; `checksum/config` rolls the Deployment
automatically.

## OpenTofu

`modules/taghmata/_tofunix` describes what exists outside NixOS and the
cluster: repositories and mirrors on both forges, Synology shares, the media apps,
Pocket ID groups and OIDC clients. `nix run .#tofunix -- plan` runs it against
the state in the `opentofu` Garage bucket.

| Path | Holds |
|---|---|
| `conduits.nix` | Every provider and the credential it logs in with |
| `patterns/` | Options that stamp out resources repeated per item (below) |
| `scriptorium/` | Code hosting: `forge-noosphere.nix`, `forge-cerberus.nix` |
| `pharos/` | Identity: Pocket ID groups and users, and `clients.nix` |
| `fabricata.nix` | Per-product wiring, generated from `../_products.nix` |
| `manufactorum.nix` | Legacy pve2 VMs and installer ISO, pending OpenTofu retirement after HOM-209 |
| `nas.nix` | Synology shared folders and their ordered NFS rules |

| Option | Declares |
|---|---|
| `reliquary.<name>.generator` | A clan var decrypted by the sops provider; `relic "<name>" "<key>"` is one of its values |
| `scriptorium.repos.<name>` | A Forgejo repository, with `mirrors.<where>` for push mirrors |
| `pharos.clients.<name>` | A Pocket ID client, and with `secret.namespace` the Kubernetes Secret carrying its credentials |
| `nas.shares.<name>` | A protected Synology shared folder and optionally one ordered NFS rule list |

Anything else is written as a plain `resource.<type>.<name>`. The state knows
resources by type and name, not by file, so declarations can move freely.
`nix build .#tofunix.tfjson` builds the generated configuration: the same store
path before and after a refactor means the plan cannot have changed.

The cerberus forge is the one client outside the cluster with a secret, so its
secret reaches cerberus through the clan var `cerberus/forgejo-oidc`, set from
tofu (never typed in) and refusing an empty output:

```sh
i=$(nix run .#tofunix -- output -raw forgejo_nix_client_id) && [ -n "$i" ] \
  && printf %s "$i" | clan vars set cerberus forgejo-oidc/client-id; unset i
s=$(nix run .#tofunix -- output -raw forgejo_nix_client_secret) && [ -n "$s" ] \
  && printf %s "$s" | clan vars set cerberus forgejo-oidc/client-secret; unset s
```

Then deploy cerberus. Changed credentials restart Forgejo, which updates the
"Pocket ID" login source before serving requests. No manual restart is needed.

### State key (HOM-98)

The key that will encrypt the estate's OpenTofu state is the shared var
`tofunix-state-key`, encrypted to the owner's post-quantum recipient only
(`modules/cartographa/_owner-age-pq.nix`). Nothing uses it yet; a later PR
encrypts the state with it.

Generate it once, on an up-to-date master, and push it before any
`clan machines update`: a deploy generates a missing var by itself, in whatever
checkout it runs from.

```sh
nix shell --inputs-from . clan-core#clan-cli -c clan vars generate terra --generator tofunix-state-key
git push
```

clan commits the var. Only the `AGE-SECRET-KEY-PQ-1…` identity in
`~/.config/sops/age/keys.txt` decrypts it, so that identity must also be in the
offline kit (`docs/runbooks/bootstrap.md`). Once the state is encrypted, losing
this key loses the state: never `--regenerate` it, and never generate a second
one in another checkout.

### State encryption (HOM-98)

The states use `aes_gcm` with a `pbkdf2` key that the wrapper passes in
`TF_ENCRYPTION`; the config holds no key. All are `enforced`: a plain state is
refused. The estate's was migrated on 2026-12-30 and has
`stateEncryption.mode` (`_tofunix/patterns/encryption.nix`) for a way back; the
routers' were born encrypted (`_tofunix/patterns/encrypted-state.nix`).
**Providers and provisioners inherit `TF_ENCRYPTION`**, so the key is in their
environment too. `checks.tofunix-encryption` asserts the blocks: a stray
`lib.mkForce` on `finalJson` would drop the estate's.

**Back to a plain state:** set the mode to `rollback`, run a clean `plan`, then
`apply`. To encrypt it again, use `migrate` the same way, then `enforced`. Never
use `-refresh-only` for this: it can drop a resource, and the only copy of a
token, from the state. `checks.tofunix-encryption` fails until it is `enforced`.

**Key rollover** (deliberate passphrase rotation). "Never `--regenerate`" means
never blindly regenerate the live key — that loses the old passphrase and
strands the state. A controlled rollover is different: capture the old
passphrase first, keep the old PQ identity until the state is re-encrypted, and
only then discard the old key. The pbkdf2 metadata in the state is keyed by the
provider **name** (`key_provider.pbkdf2.estate`), so swapping the passphrase
under the same name in one hop fails with `cipher: message authentication
failed`; rotate in **two hops** through a temporary name.

This needs a small temporary code change, not a new mode: `stateKeyEnv` exports a
single-key `TF_ENCRYPTION` and overrides any existing one, and no
`stateEncryption.mode` has an aes_gcm fallback. For the incident, temporarily
(a) add `pbkdf2.estate_tmp` / `aes_gcm.estate_tmp` to the config, (b) make the
wrapper carry both passphrases in `TF_ENCRYPTION` (or run `tofu` directly with a
hand-built `TF_ENCRYPTION`, bypassing the wrapper), and (c) set the two-hop
`state.method`/`fallback` below. Revert all of it afterwards.

Capture the old passphrase without printing it, and mint a new one:
```sh
old=$(sops decrypt --input-type yaml --extract '["passphrase"]' vars/shared/tofunix-state-key/tofunix-state-key/value)
new=$(openssl rand -hex 32)
```
Hop 1 — primary `aes_gcm.estate_tmp` (NEW), fallback `aes_gcm.estate` (OLD); apply:
```json
{"method":{"aes_gcm":{"estate":{"keys":"${key_provider.pbkdf2.estate}"},
   "estate_tmp":{"keys":"${key_provider.pbkdf2.estate_tmp}"}}},
 "state":{"method":"method.aes_gcm.estate_tmp","enforced":false,
   "fallback":{"method":"method.aes_gcm.estate"}},
 "plan":{"method":"method.aes_gcm.estate_tmp","enforced":true}}
```
`TF_ENCRYPTION`: `{"key_provider":{"pbkdf2":{"estate":{"passphrase":"OLD"},
"estate_tmp":{"passphrase":"NEW"}}}}`. Reads the old state via the `estate`
fallback, writes it under `estate_tmp` with the new key.

Hop 2 — primary `aes_gcm.estate` (NEW), fallback `aes_gcm.estate_tmp` (NEW); apply:
```json
{"method":{"aes_gcm":{"estate":{"keys":"${key_provider.pbkdf2.estate}"},
   "estate_tmp":{"keys":"${key_provider.pbkdf2.estate_tmp}"}}},
 "state":{"method":"method.aes_gcm.estate","enforced":false,
   "fallback":{"method":"method.aes_gcm.estate_tmp"}},
 "plan":{"method":"method.aes_gcm.estate","enforced":true}}
```
`TF_ENCRYPTION`: `{"key_provider":{"pbkdf2":{"estate":{"passphrase":"NEW"},
"estate_tmp":{"passphrase":"NEW"}}}}`. Reads via `estate_tmp`, writes under the
original `estate` name with the new key.

Afterwards restore the normal single-key `enforced` `estate` config and wrapper:
`tofu plan` reads with NEW and rejects OLD (`cipher: message authentication
failed`). Store NEW in the var (sops-encrypted to the same recipient) and commit;
discard OLD only now. Same shape for the network key.

### Pocket ID users

`pharos/default.nix` declares every Pocket ID user as `pocketid_user.<key>`;
their names and email are clan vars (`tofunix-pocketid-<who>`), since the
repository is public. `groups` is the whole membership: a group missing from
the list is one the next apply takes away. A group's members are not a
resource of their own in the provider (pocket-id/pocketid 3.2.0), so
membership changes only in the user.

The owner's account (`pocketid_user.manjo`) predates tofu and was imported
once. The same steps adopt any user made in the UI:

1. `clan vars generate terra --generator tofunix-pocketid-owner` (any
   fabricator carries the shared tofunix generators) and type the
   account's current username, email, first and last name exactly; a
   difference shows up as a change in the plan. For a new user, declare the
   relic and generate its var in the same commit: the devshell evaluates
   the tofu config, so it fails while the var is missing. Run clan without
   it then: `nix shell --inputs-from . clan-core#clan-cli -c clan vars generate ...`.
2. Copy the user's ID from Settings, Administration, Users, the user (the
   last part of the URL).
3. `nix run .#tofunix -- import pocketid_user.manjo <id>`. Import any
   group the user is in that tofu doesn't know yet first, the same way, with
   its ID from Settings, Administration, Groups:
   `nix run .#tofunix -- import pocketid_group.<key> <id>`. The owner's
   `owner` and `noosphere` groups came in like that. A group's `custom_claims`
   are authoritative too.
4. `nix run .#tofunix -- plan`. For the owner, the only change it may show is
   the new group being added to `groups` (its ID appearing). Anything else, a
   group leaving, `is_admin` or `email_verified` turning false, a locale or custom claim being
   cleared: fix the declaration first. Do not apply until it is that one line.
5. `nix run .#tofunix -- apply`.

`prevent_destroy` stops an apply from deleting the account if its key is
renamed or removed: `nix run .#tofunix -- state mv` it instead. Until step 3
runs, a plan proposes to create the user, and the apply fails, because the
username is taken. That's harmless, but it's the sign the import is missing.

### Pocket ID API key

tofunix logs in to Pocket ID (v3) with its `STATIC_API_KEY`: an admin key
that belongs to no user and never expires, so it can't run out into a
`401 You are not signed in` on every `pocketid_*` resource, as the
personal key it replaced did. It holds every admin permission, Admin access
included, and never asks for a passkey: treat it like a root password. The
audit log lists its actions under *Static API key*; the UI doesn't show it.

It is one shared var, `pocket-id-static-api-key`
(`taghmata/reliquary/pocket-id`): a SopsSecret that the nixidy app
`pocket-id` ships and the pod reads as `STATIC_API_KEY`, and that
`_tofunix/conduits.nix` decrypts as the relic `pocket_static_key`.

To rotate it:

1. `clan vars generate terra --generator pocket-id-static-api-key --regenerate`,
   then commit `vars/shared/pocket-id-static-api-key/`.
2. `nix run .#render-prod`, commit the render, merge. The new var changes
   the pod's `checksum/static-api-key` annotation, so Argo CD rolls Pocket
   ID onto the new key; the old one stops working with it.
3. `nix run .#tofunix -- plan`: no changes.

The personal key of the v2 days (`tofunix-pocketid-secret`, the "tofu" key
in Settings → Administration → API Keys) is deleted, and so are its generator
and var (2026-12-25).

### Adopting existing Synology NFS exports

Before publishing the omnissiah change, publish the provider fork and repoint
`synology-provider` in `flake.nix` to the exact fork commit on the forge.
Run `nix flake update synology-provider`, then refresh the OpenTofu lock from
the packaged plugins with `nix run .#tofunix.offline -- lock .terraform.lock.hcl`.
This lock command uses no remote state or DSM credentials.

Use a dedicated `tofu` DSM administrator with TOTP. Encrypt a YAML document
with `user`, `password`, and `otp_secret` (the base32 seed, not a one-time
code or URI) with SOPS to the same age recipient as the other
`tofunix-*` generators. Then set the shared var from the ciphertext, not the
plaintext:

```sh
clan vars set terra tofunix-synology-secret/tofunix-synology-secret < /path/to/encrypted.yaml
```

Set the shared var before deploying any machine with the reliquary module.
Run `tofunix` from the checkout root so it can find that ciphertext. Do not
copy plaintext credentials into the checkout. As with other conduits, the
SOPS data source decrypts into OpenTofu state; keep state access restricted.

After provisioning the credential, use `nix run .#tofunix -- init -lockfile=readonly`
to install the pinned plugin in the working directory. The first owner-run,
read-only plan should show only Synology imports, with no creates, updates,
or deletes. Stop on any other Synology action.
Each share has `prevent_destroy`; NFS rules are authoritative and ordered,
and removing an NFS resource from state does not clear its live rules by
default. Keep the existing rules as captured until the imports are reviewed.

### MikroTik routers

The hAP ax3 is managed by `nix run .#tofunix.network`, a second OpenTofu
configuration (`modules/taghmata/_tofunix/network/`) with its own state, the
`network.tfstate` key in the estate's `opentofu` bucket. It uses the same
pinned providers and the same `.terraform.lock.hcl` as `tofunix`, but keeps
its working data in `.terraform-network/` (`TF_DATA_DIR`), because each
`.terraform` records its own backend key. Run it from the checkout root.

Why a separate state: the RouterOS provider calls the router
(`GET /rest/system/resource`) while it is being configured, even for a plan
that only creates resources. If the router were in the estate's state, every
plan of the forges, Pocket ID or the NAS would fail after a 60 s timeout
whenever the router was unreachable. An enable switch would not help after
the first apply: a resource still in state without its provider config fails
the plan too ("Missing required attribute"). The trade-off is that the router
can't read estate resources directly; pass values through cartographa. A
provider that has no resources in the config or the state is pruned and never
started, so the estate's plan ignores the routeros entry in its
`required_providers`.

The state and saved plans are encrypted (OpenTofu `aes_gcm` with a `pbkdf2`
key, `enforced`), because the state holds the router password in plain text:
the sops data source copies decrypted values into it. The bucket, its S3 key
and Garage's backups see only ciphertext. The passphrase is the shared var
`tofunix-network-state-key`, 64 random hex digits. The wrapper decrypts it for each run and hands it to tofu in
`TF_ENCRYPTION`; the config itself has no key. Without the var the wrapper
stops before tofu runs, and tofu itself refuses to run without a key.
**Losing or regenerating the var makes the state unreadable.** The way back
is a fresh state and `import`s, which loses nothing on the router. To rotate
it, keep the old key as a `fallback` until an apply has rewritten the state.

Both network vars are encrypted to the owner's post-quantum age recipient
only (`modules/cartographa/_owner-age-pq.nix`, ML-KEM-768 + X25519), not to
the cluster's X25519 key: only the owner's workstation decrypts them, and
the repository is public, so X25519 ciphertext is open to "harvest now,
decrypt later". This is the pilot for HOM-248. The identity
(`AGE-SECRET-KEY-PQ-1…`) lives only in `~/.config/sops/age/keys.txt`, beside
the classic one; copy it to any other workstation that runs
`tofunix.network`, and back it up with the classic key. Without it, both
vars and the state are unreadable. Generators choose this with
`recipient = ownerAgePq;` (`modules/litanies/_sops-generators.nix`). An
X25519 recipient next to it would undo the point.

Under HOM-248 step 1, the remaining workstation-only `tofunix-*` generators
under `modules/taghmata/reliquary/tofunix/` use `recipient = ownerAgePq;`
too: `tofunix-forgejo-secret`, `tofunix-forgejo-nix-secret`,
`tofunix-forgejo-registry-token`,
`tofunix-hermes-{forgejo,noosphere}-{password,forks}`,
`tofunix-{advisory-bot,ci-bot,rig-personal}-forgejo-password`,
`tofunix-glance-reader-noosphere-password`, `tofunix-github-secret`,
`tofunix-pocketid-{secret,owner,lu}`, `tofunix-synology-secret` and
`tofunix-s3-secrets`
(the state bucket credentials). Non-`tofunix-*` vars OpenTofu also reads
(`arr-api-keys`, `ntfy-access`, `ocr-review-bot`, `renovate-bot`) are shared
with the cluster or machines and stay on their existing keys. Existing vars
keep their committed ciphertext on merge (`validation` is unset, HOM-97), so
each moved var needs regenerating once
(`clan vars generate terra --generator <name> --regenerate`) together with
rotating the underlying secret at its service — keep `tofunix-s3-secrets`
for last and run its cut-over and rotation procedure ([Generated secrets
(HOM-218)](#generated-secrets-hom-218); `spec.importKey` is immutable and
snapshots on creation, so do not just `--regenerate`), and copy the PQ
identity to any workstation running `tofunix`.

The credential is the shared var `tofunix-routeros-secret` (`hosturl`,
`username`, `password`), read from the checkout through `${path.cwd}` like
Synology's, so the flake builds before the var exists. TLS is verified against
the router's own CA, `network/hap-ax3-ca.crt` (step 6 below).

Router side, RouterOS 7.25.3 from the factory config (LAN 192.168.88.0/24,
router at 192.168.88.1). The default firewall drops input arriving on the WAN
port (ether1), so for the first run the workstation is on ether2:

1. Log in as `admin` with the password printed on the sticker.
2. Add the tofu user. `full` for now; a narrower group comes later:
   `/user add name=tofu group=full password="<password>"`
3. Make a self-signed CA and a certificate for the router's address:

   ```
   /certificate add name=hap-ca common-name=hap-ca key-usage=key-cert-sign,crl-sign days-valid=3650
   /certificate sign hap-ca
   /certificate add name=hap-www-lan common-name=hap subject-alt-name=IP:192.168.88.1,IP:192.168.1.1 key-usage=digital-signature,key-encipherment,tls-server days-valid=4000
   /certificate sign hap-www-lan ca=hap-ca
   /ip service set www-ssl certificate=hap-www-lan disabled=no
   ```

   `hosturl` is `https://192.168.88.1`. Plain `www` is turned off by
   `network/services.nix` ([Firewall and NAT (HOM-95)](#firewall-and-nat-hom-95)),
   since it sends the password unencrypted.
4. Allow the API only from the workstation, at the service and in the
   firewall, ahead of the default "drop all not coming from LAN" rule. Both
   are temporary: the declared firewall replaces these rules, and
   `network/services.nix` clears the service's address
   ([Firewall and NAT (HOM-95)](#firewall-and-nat-hom-95)):

   ```
   /ip service set www-ssl address=<workstation-ip>/32
   /ip firewall filter add chain=input action=accept protocol=tcp dst-port=443 src-address=<workstation-ip>/32 comment="tofu REST" place-before=[find comment="defconf: drop all not coming from LAN"]
   /ip firewall filter add chain=input action=drop protocol=tcp dst-port=443 comment="REST from elsewhere" place-before=[find comment="defconf: drop all not coming from LAN"]
   ```
5. From the checkout root, create both vars (shared tofunix generators live
   on the fabricators), commit `vars/shared/tofunix-routeros-secret/` and
   `vars/shared/tofunix-network-state-key/`, then plan:

   ```sh
   nix shell --inputs-from . clan-core#clan-cli -c clan vars generate terra --generator tofunix-routeros-secret
   nix shell --inputs-from . clan-core#clan-cli -c clan vars generate terra --generator tofunix-network-state-key
   nix run .#tofunix.network -- init -lockfile=readonly
   nix run .#tofunix.network -- plan
   ```

   Do the defconf DHCP removal in [LAN DHCP (HOM-95)](#lan-dhcp-hom-95)
   and the filter removal in
   [Firewall and NAT (HOM-95)](#firewall-and-nat-hom-95) first. The plan
   then shows `routeros_system_identity.hap` (it sets the identity to
   `hap`), the DHCP creates and the firewall's imports and creates listed
   there, and nothing else. Stop on anything else. Generate
   both vars before the next deploy of terra, mars or phobos, or the deploy
   will prompt for the credential. After the first apply, check that the
   stored object is ciphertext. `state pull` would decrypt it, so read the
   object itself:

   ```sh
   secret=vars/shared/tofunix-s3-secrets/tofunix-s3-secrets/value
   AWS_ACCESS_KEY_ID=$(sops decrypt --input-type yaml --extract '["access_key_id"]' $secret) \
   AWS_SECRET_ACCESS_KEY=$(sops decrypt --input-type yaml --extract '["secret_access_key"]' $secret) \
   nix shell nixpkgs#awscli2 -c aws --region main --endpoint-url https://s3.main.garage.noosphere.uk \
     s3 cp s3://opentofu/network.tfstate - | jq -c keys
   ```

   It lists `encrypted_data` and no `resources`.
6. On a new or reset router the CA is new too: export it
   (`/certificate export-certificate hap-ca`; the certificate only, never its
   key) and commit it as `network/hap-ax3-ca.crt`. Until then every plan fails
   with `x509: certificate signed by unknown authority`.

`hap-www-lan` covers both the staging address and `lan.gateway`, so the
cutover needs no new certificate. Its 4000 days end in December 2037, just
before `hap-ca` itself (2038-01-18, the latest date RouterOS gave it). **An
expired certificate stops every plan:** then make a new CA and certificate as
in step 3, under new names, set the certificate on `www-ssl` by hand, and
change `network/hap-ax3-ca.crt` and the name in `network/services.nix`.

#### LAN DHCP (HOM-95)

`network/dhcp.nix` holds the hAP's LAN DHCP. All of it comes from cartographa
(`modules/cartographa/_chart.nix`), and none of it is typed in:

| Resource | From |
|---|---|
| `routeros_ip_pool.lan` (pool `lan`) | `lan.dhcp.pool` |
| `routeros_ip_dhcp_server_network.lan` | `lan.cidr` (address and netmask), `lan.gateway`, `lan.resolvers` (the Blocky resolvers, as DNS), `lan.domain` |
| `routeros_ip_dhcp_server.lan` (server `lan` on `bridge`) | pool `lan`; `disabled` from the switch below |
| `routeros_ip_dhcp_server_lease.<host>` | one per `dhcpLeases` entry: every host with a `mac`, not in `pendingCutover` |

To reserve an address, give the host its `mac` in the chart. Leases are keyed
by host name, so changing a host's address or MAC updates its lease in place.
Removing the `mac` destroys only that host's lease. The provider ignores
case in MACs, so the chart's lowercase MACs match RouterOS's uppercase ones.
`nix build .#checks.x86_64-linux.tofunix-network` fails when the generated
leases, pool or network differ from cartographa, or when more than one
server is declared. It also runs `tofu validate` offline against the pinned
provider.

**The server is disabled** until the cutover: `dhcpActive = false;` at the
top of `dhcp.nix`. The HT router on the same LAN runs a DHCP server that
can't be turned off, and two live servers would hand out conflicting leases.
A static lease on a disabled server is never offered, so the leases need no
switch of their own. While staging, the bridge is still 192.168.88.1/24, so
the 192.168.1.0/24 objects answer nobody.

Before the first plan that includes `dhcp.nix`, remove defconf's DHCP by
hand. The configuration must be the only DHCP server on `bridge`, and none
of defconf's DHCP should survive to the cutover:

1. Give the staging workstation (on ether2) a static address, for example
   192.168.88.10/24 with gateway 192.168.88.1. Without it, your REST access
   to the router breaks when its lease runs out.
2. On the router, remove the server (defconf names it `defconf`), then its
   network, then the pool. RouterOS refuses to remove a pool a server still
   uses. In the terminal:

   ```
   /ip dhcp-server remove [find name=defconf]
   /ip dhcp-server network remove [find address=192.168.88.0/24]
   /ip pool remove [find name=default-dhcp]
   ```

   Or in WebFig/WinBox: IP → DHCP Server, DHCP tab, remove `defconf`;
   Networks tab, remove `192.168.88.0/24`; IP → Pool, remove
   `default-dhcp`. The router's own address (192.168.88.1/24 on `bridge`,
   IP → Addresses) stays.
3. `nix run .#tofunix.network -- plan` must show only creates: pool `lan`,
   the 192.168.1.0/24 network, server `lan` with `disabled = true`, and one
   lease per `dhcpLeases` host (plus the identity
   on a first run).

Turning it on is a step of the [cutover plan](#cutover-plan-hom-95). Later,
once cerberus, terra and enginseer are renumbered, widen `lan.dhcp.pool` to
`layout.ranges.dhcp`. That's an in-place pool update.

Lease time, `authoritative`, `add-arp` and conflict detection are RouterOS's
defaults. `lan.domain` (`omnissiah.internal`) is also Blocky's
(`internalMappings`). The cluster's CoreDNS, the API certificate's SAN and
the kubeconfig still spell it out; comments there point at the chart.

#### Firewall and NAT (HOM-95)

`network/firewall.nix` declares the hAP's IPv4 firewall and NAT.
`network/services.nix` declares its services and the settings the firewall
relies on. Together they replace defconf's rules, which are removed by hand
first (below).

**Interface lists.** The rules name defconf's `WAN` and `LAN` lists, never a
port, so they survive the PPPoE cutover and the VLANs (HOM-82), which only
change list members. tofu adopts the lists and their members through
`import` blocks in the config (`name=WAN`, `name=LAN`, `interface=ether1`,
`interface=bridge`). Once in state the blocks do nothing; they stay so that a
fresh state imports them again. `prevent_destroy` guards both lists and the
bridge member, because a plan that replaced them would take bridge out of LAN
mid-apply. If an import id fails at plan time, use the `*N` ids from
`/interface list print show-ids` and `/interface list member print show-ids`.

**Filter, in order:**

| Key | Chain | Rule |
|---|---|---|
| `input_established` | input | accept established, related, untracked |
| `input_invalid` | input | drop invalid |
| `input_icmp` | input | accept ICMP |
| `input_loopback` | input | accept to 127.0.0.1 (the router's own CAPsMAN) |
| `input_management` | input | accept TCP 22, 443, 8291 from LAN (SSH, www-ssl/REST and WebFig, WinBox) |
| `input_wan_log` | input | log WAN input, `limit=10/1m,20:packet`, prefix `wan-in-drop` |
| `input_not_lan` | input | drop all not coming from LAN |
| `forward_fasttrack` | forward | fasttrack established, related |
| `forward_established` | forward | accept established, related, untracked |
| `forward_invalid` | forward | drop invalid |
| `forward_not_lan` | forward | drop all not coming from LAN |

The shape is defconf's, minus the IPsec and dst-nat rules (no IPsec, no port
forwards). LAN input is not restricted until HOM-82, so `input_management`
is redundant for now. It is there so that the final input drop can become
unconditional later without management being forgotten. The log rule sees
only new WAN input, so it logs exactly the WAN drops: `/log print where
message~"wan-in-drop"`.

**NAT:** one rule, srcnat masquerade out to WAN. There is no dst-nat, no port
forward (newt, offsite-mon and Tailscale all dial out), no hairpin, and no
LAN-to-LAN masquerade: Caddy keys on the CI slots' source addresses.

**Services and settings:**
- www-ssl (443, certificate `hap-www-lan`), SSH and WinBox are on, with no
  address restriction; the firewall's LAN rule decides who reaches them.
  telnet, ftp, www, api and api-ssl are off.
- **WebFig is now `https://192.168.88.1`** (after the cutover, `lan.gateway`).
  Plain `http://` no longer answers. The browser warns about the self-signed
  certificate until you import `network/hap-ax3-ca.crt` into it.
- DNS `allow-remote-requests=no`: DHCP hands out Blocky. `servers` is unset,
  and the router resolves for itself through the uplink's peer DNS.
- IPv6 is off (`disable-ipv6=yes`). HT gives none, and with it off there is
  no IPv6 ruleset to maintain. The check refuses to turn it on, so writing an
  IPv6 firewall has to come first.
- MAC WinBox is on LAN (the fallback below). MAC-Telnet is off. Neighbor
  discovery runs on LAN only. UPnP and the bandwidth-test server are off.
- Destroying any of these settings resources only drops it from the state,
  except `routeros_ip_dns`, which resets DNS.

**Order and the first apply.** RouterOS Safe Mode does not cover REST, so
the ruleset is built so that no apply can cut tofu off halfway:
- Every drop matches only `invalid` or traffic not coming from LAN. Nothing
  valid that arrives on LAN is ever dropped, in any order. That covers the
  REST session from the workstation and the workstation's traffic through the
  router.
- tofu's state traffic to Garage gets its replies in from WAN. Each rule
  `depends_on` the one before, so tofu creates them one at a time, each
  appended at the end, `forward_established` before `forward_not_lan`.
- `routeros_move_items.filter` then pins the order. A rule added later is
  appended after the final drops, where it is inert, until the move places
  it. Rules are keyed by purpose, never by position, so inserting one never
  recreates others.

`nix build .#checks.x86_64-linux.tofunix-network` fails when:
- a rule is missing from the pinned order, or the `depends_on` chain is
  broken;
- a drop, reject or tarpit can match valid LAN traffic, or any raw or mangle
  rule exists;
- a filter or NAT rule is disabled;
- the first input rule isn't accept established,related, or has extra
  matchers;
- the management accept is missing or narrowed (extra matchers), or a drop
  other than `invalid` precedes it;
- no forward accept established,related comes before every drop other than
  `invalid`;
- a NAT rule isn't masquerade out to WAN;
- bridge isn't an enabled member of `LAN` (an in-place edit, which
  `prevent_destroy` doesn't catch);
- www-ssl, SSH or WinBox is disabled, restricted by address, or moved off
  443, 22 or 8291;
- DNS remote requests, IPv6, UPnP or MAC WinBox change.

The check is `network/check-firewall.jq`. `network/check-lan.jq` checks the LAN
address, ether1's DHCP client and the DHCP server, `network/check-wan.jq` the
PPPoE connection ([Cutover plan
(HOM-95)](#cutover-plan-hom-95)).

**First apply, from the workstation on ether2:**

1. Check first:
   - The workstation's static DNS is the Blocky resolvers (`lan.resolvers`),
     not 192.168.88.1 (`resolvectl status`). Otherwise turning off the
     router's DNS mid-apply breaks the state bucket's name, and the state
     write fails.
   - `hosturl` is `https://…`.
   - The HT box's DMZ does not point at the hAP. Between step 2 and the
     apply in step 3 the router has no input filter.
2. Remove every static filter rule: defconf's, and the hand-added `tofu REST`
   and `REST from elsewhere`.

   ```
   /ip firewall filter remove [find dynamic=no]
   ```

   In WebFig/WinBox: IP → Firewall → Filter Rules, select every rule that
   isn't dynamic (D), Remove. Afterwards `print` shows at most the dynamic
   fasttrack counter. **Keep defconf's masquerade** (NAT tab) for now: tofu's
   own state traffic to Garage goes through it.
3. `nix run .#tofunix.network -- plan`. It must show:
   - 4 imports (the lists and members, each with an in-place comment change);
   - 11 filter rules, 1 NAT rule and `routeros_move_items.filter` to create;
   - the settings as creates: 8 services, DNS, IPv6, MAC server, MAC WinBox,
     neighbor discovery, UPnP, bandwidth server (a create shows no old
     values, so www-ssl's /32 does not appear here);
   - **0 to destroy**, and no replace (`-/+`).

   Stop on anything else. Then apply.
4. `plan` again. It must show exactly one change:
   `routeros_ip_service.www_ssl` `address` from the workstation's /32 to "".
   On a create, provider 1.99.1 does not send an optional string equal to
   its default, so the first apply left the /32 in place. That is stricter,
   not open: the /32 is the workstation. An import block can't avoid it,
   because the service's importer is broken in 1.99.1 (`network/services.nix`).
   Apply it, then `plan` must say "No changes". Any other diff means RouterOS
   normalised a value, for example `limit` or `dst_port`; adjust the config to
   the router's spelling.
5. Check that IPv6 is really off before removing its firewall:
   `/ipv6 address print` is empty. If link-local addresses remain, reboot
   once and check again. Don't go on while any remain: with the IPv6 filter
   gone and the services unrestricted, the router would answer on link-local
   from the HT LAN.
6. Now remove defconf's leftovers, then plan once more (no changes):

   ```
   /ip firewall nat remove [find comment="defconf: masquerade"]
   /ipv6 firewall filter remove [find dynamic=no]
   /ipv6 firewall address-list remove [find list=bad_ipv6]
   ```

   In WebFig: IP → Firewall → NAT, remove `defconf: masquerade`; IPv6 →
   Firewall → Filter Rules and Address Lists, remove the defconf entries.
   They are removed only now because IPv6 was open between their removal and
   the apply that turned it off.
7. Verify:
   - from a host on the HT LAN, `nc -vz -w3 <hap-wan-ip> 22`, `443` and
     `8291` time out, and `wan-in-drop` lines appear in the log;
   - from the workstation, the internet and Garage work, and so do
     REST/WebFig over https, SSH and WinBox;
   - `/ip firewall filter print` is in the table's order.

**Recovery if IP access to the router is lost:** from the workstation on
ether2, run WinBox. It is unfree:
`NIXPKGS_ALLOW_UNFREE=1 nix run --impure nixpkgs#winbox4`. On the Neighbors
tab, connect by the router's **MAC address**. That's layer 2: the IP firewall
doesn't see it, and MAC WinBox is allowed on LAN. Then
`/ip firewall filter disable [find dynamic=no]`, find the cause, and
re-enable the rules or run `apply` again (rules already created are in the
state). If MAC WinBox fails too, hold the reset button for the defconf
configuration. Then redo the staging steps above and rebuild the state: the
import blocks adopt the lists again, and tofu recreates its rules.

The rules don't change at the [cutover](#cutover-plan-hom-95).

#### Wi-Fi (HOM-95)

`network/wifi.nix` declares the hAP's two radios, `wifi1` (5 GHz) and `wifi2`
(2.4 GHz), as one network with WPA2/WPA3 and 802.11r. It is **staged off**
(`wifiActive = false`): until the cutover the hAP's DHCP server is disabled,
so a client that joined would get no address.

The name and the passphrase are the `tofunix-wifi-secret` var, because the
repository is public and home SSIDs are mapped to addresses. Use the current
network's name and passphrase and every device moves over by itself when the HT
box's Wi-Fi goes off. Generate the var before the merge: without it every
`tofunix.network` plan fails, and the next deploy of a fabricator prompts for
it.

```sh
nix shell --inputs-from . clan-core#clan-cli -c clan vars generate terra --generator tofunix-wifi-secret
```

First plan: 2 imports (`routeros_wifi.wifi1` and `wifi2`), each with an
in-place change, and 0 to add or destroy. It turns off defconf's `MikroTik-…`
network.

They are turned on in the [cutover plan](#cutover-plan-hom-95), after DHCP.

**Pairing an HT extender (WPS)**, with the radios on: reset it so that it
forgets the HT box, put it near the hAP, run the command below, and press the
extender's WPS button within two minutes. Repeat with `wifi2` if it only takes
2.4 GHz. `/interface/wifi/registration-table/print` then lists it. An extender
that only works in a mesh with the HT box won't pair this way.

```
/interface/wifi/wps-push-button wifi1
```

Settings are inline on the radios, as defconf's are, because inline settings
win over a `/interface/wifi` profile.

#### Hallway repeater (HOM-95)

A MikroTik hAP ax² beside servitor, upstairs. Its 5 GHz radio joins the hAP
ax³'s Wi-Fi as `station-bridge`, and whatever is cabled to its **ether2 to
ether5** is on the router's LAN. It is a bridge only: no DHCP server, no NAT, no
Wi-Fi of its own yet. **Not tested on hardware:** written before the device
arrived.

`nix run .#tofunix.hallway` manages it (`modules/taghmata/_tofunix/hallway/`),
with its own state, `hallway.tfstate`, so a router's plan works while the
repeater is off. The state is encrypted with the same `tofunix-network-state-key`
as the router's, and holds the Wi-Fi passphrase, which a client needs.

| Address | For |
|---|---|
| `192.168.88.2` | staging, set by hand; tofu connects to it (`managementAddress` in `device.nix`) |
| `192.168.1.3` | the LAN, `lan.accessPoints.hallway` in cartographa |

`uplinkActive` in `wifi.nix` is `false` until the cutover: the HT box may use the
same network name, and the repeater must not join that side.

**The password,** once, before the next deploy of a fabricator; commit and push
the var. It asks nothing:

```sh
nix shell --inputs-from . clan-core#clan-cli -c clan vars generate terra --generator tofunix-hallway-secret
```

**First setup,** on enginseer, with its cable (`192.168.88.10`) moved from the hAP
ax³ into the repeater's ether2. No other device in ether2 to ether5: the
repeater still has its own DHCP server.

1. Log in with the password on its sticker. The address is the ax³'s too, so its
   host key is not remembered:

   ```sh
   ssh -o PubkeyAuthentication=no -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no admin@192.168.88.1
   ```

   Turn its radios off: `/interface/wifi disable wifi1,wifi2`.
2. RouterOS must be 7.25.3, the ax³'s, or newer, with `wifi-qcom` in
   `/system/package/print`. To update, plug its **ether1** into the HT side for
   the internet (ether1 is not on its bridge), run
   `/system/package/update/install`, and after the restart
   `/system/routerboard/upgrade` and `/system/reboot`. **Unplug ether1.**
3. Check what the configuration assumes; stop if either differs:

   ```
   /interface/wifi/radio/print detail
   /interface/bridge/port/print
   ```

   `wifi1` is the 5 GHz radio, and it, `wifi2` and ether2 to ether5 are ports of
   `bridge`.
4. Remove what would answer or ask for DHCP, and change the address. The last
   line ends the session:

   ```
   /ip/dhcp-server remove [find]
   /ip/dhcp-server/network remove [find]
   /ip/pool remove [find]
   /ip/dhcp-client remove [find]
   /ip/address add address=192.168.88.2/24 interface=bridge
   /ip/address remove [find address="192.168.88.1/24"]
   ```
5. The certificate comes from the ax³'s CA, so there is no second CA to commit.
   Put enginseer's cable back into the **ax³**, and there, with a passphrase made
   up for this one file:

   ```
   /certificate add name=hallway-www common-name=hallway subject-alt-name=IP:192.168.88.2,IP:192.168.1.3 key-usage=digital-signature,key-encipherment,tls-server days-valid=4000
   /certificate sign hallway-www ca=hap-ca
   /certificate export-certificate hallway-www type=pkcs12 file-name=hallway export-passphrase="<passphrase>"
   ```

   Fetch the file, move the cable to the repeater again, and send it there:

   ```sh
   scp -o PubkeyAuthentication=no admin@192.168.88.1:hallway.p12 .
   # the cable is in the repeater from here on
   scp -o PubkeyAuthentication=no hallway.p12 admin@192.168.88.2:
   rm hallway.p12
   ssh -o PubkeyAuthentication=no admin@192.168.88.2
   ```
6. On the repeater, the tofu user and its HTTPS. Read the password on the
   workstation with `sops decrypt --input-type yaml --extract '["password"]'
   vars/shared/tofunix-hallway-secret/tofunix-hallway-secret/value`:

   ```
   /certificate import file-name=hallway.p12 passphrase="<passphrase>"
   /certificate set [find common-name=hallway] name=hallway-www
   /file remove hallway.p12
   /user add name=tofu group=full password="<password>"
   /ip service set www-ssl certificate=hallway-www disabled=no
   ```

   `/certificate print` must show `hallway-www` with a private key (`K`). Later,
   remove `hallway.p12` from the ax³ as well.
7. enginseer needs the state bucket too, so its Wi-Fi stays on. At the root of a
   clean checkout of master:

   ```sh
   nix run .#tofunix.hallway -- init -lockfile=readonly
   nix run .#tofunix.hallway -- plan
   nix run .#tofunix.hallway -- apply
   ```

   The plan shows 2 imports (`routeros_wifi.wifi1` and `wifi2`), the rest to add,
   **0 to destroy**, and `disabled = true` on both radios. Then `plan` until "No
   changes".

If it can't be reached any more, hold its reset button until the defaults are
back, and start again from step 1; first
`nix run .#tofunix.hallway -- state rm` everything `state list` names.

**A new Wi-Fi name or passphrase:** apply here first (the repeater drops off),
then on the router. The other way round, tofu can only reach the repeater over a
cable.

#### Cutover plan (HOM-95)

The hAP takes over from the HT box in one cutover: the HT box goes into bridge
mode, the hAP dials PPPoE. The home side is **rehearsed on an earlier day**,
without HT. The owner can't change any setting on the HT box, so bridge mode,
and leaving it again, each need HT. **HT replaces the box first:** today's can't
be switched to bridge mode. The technician who brings the new one is asked to
switch it in the same visit, probably Monday 2027-01-04, maybe Friday 2027-01-01:
[Technician visit](#technician-visit).

**The rule: never two devices with `192.168.1.1`, or two DHCP servers, on one
LAN.** The HT box and the hAP both use that address, so no cable may connect
them while the hAP has it, until HT confirms bridge mode.

**Rehearsed on 2026-12-27.** With the hAP as `192.168.1.1`, the LAN, DHCP and
Wi-Fi worked, the six nodes stayed Ready, and a phone opened the forge and
Longhorn by name. What it left for the cutover:

- **servitor** and its printer were cut off: its cable is on the HT side, and
  it can't move to the cluster switch. See [servitor](#servitor-before-the-cutover).
- **Wi-Fi coverage: good enough to start with.** Measured the same day with the
  hAP beside the HT box, on a line that gives about 75 Mbit/s. Downstairs is
  fine except the chillout room (16 to 27 Mbit/s, -70 to -86 dBm). Upstairs,
  the hallway gets 35 to 47 (-64 to -80) and the owner's room 15 to 28 (-79 to
  -86), where the powerline adapter's own Wi-Fi is the stopgap. The other
  upstairs rooms were not measured. The owner accepts this as a stopgap: the
  cutover doesn't wait for the two [access points](#access-points-and-maxtv-after-the-cutover)
  that follow. With the hAP in the upstairs hallway instead, a Pixel 9 Pro got
  78 Mbit/s beside it, 41 (-70 dBm) in the owner's room and 70 (-69 dBm) in the
  chillout room.
- **newt needs a restart** once the internet is back: it reconnected with no
  routes, so nothing at home answered over the VPN.
- `lanActive` failed with "unknown parameter vrf", a provider bug, now patched
  (`routeros` in `modules/taghmata/tofunix.nix`) and
  [proven on the router](#before-a-cutover-day-is-set).

**What HT said** on the phone (2026-12-28 and 29), and what is still a guess:

| Question | Answer |
|---|---|
| Bridge mode, and undoing it | HT: each takes a phone call |
| When is support open, how long does each switch take, can they undo it the same day? | UNKNOWN |
| PPPoE login (goes in a var, never here) | In the var since 2026-12-29. **Not tested** until the cutover |
| VLAN for the internet | HT's technical support, 2026-12-29: 1203 "korisnički", 1204 "DSL", 1405 phone, 1500 MAXtv. The router "should pull in the VLANs automatically", so probably untagged. **Unconfirmed;** `vlanId` stays null |
| MTU | The same call: 1430 or 1390, no final answer recorded. `mtu` stays 1492, and the pings of the day decide |
| Which LAN port is bridged? | HT: "probably the first". **Unconfirmed** |
| Does the box keep serving DHCP or Wi-Fi in bridge mode? | HT: no, both go off |
| MAXtv in bridge mode | HT: it "seems to connect to my router", so into our router. VLAN 1500, from the call of 2026-12-29. **Unconfirmed.** **Guess:** priority 2, bridged, so not on the hAP's plain LAN ports |
| Landline | There is none, so nothing to keep working |
| Public address, or carrier NAT? | UNKNOWN |
| Do the two Sercomm RP562BDT extenders still work? | UNKNOWN; probably not |

VLAN 1203 and MTU 1492 are also what a PC Ekspert forum thread on Croatian
providers' settings, updated 2026-08-29, gives for HT's VDSL. VLAN 100 is HT's fibre there, so it is only the last thing to try. Forum
posts also show HT's DSL logins as `username@htnet-dsl`: if HT gives a username
without that ending, ask whether it belongs to it.

**The old HT box's cables,** from a photo and the owner. Nothing else is cabled to
it; the cable in Phone 1 leads nowhere. Label them before the box is unplugged.
The new box's ports are UNKNOWN until the technician names them.

| Old port | Cable | On the cutover day |
|---|---|---|
| LAN 1 (also labelled WAN) | MAXtv box in the next room | where the technician says: the hAP's ether4, or the new box |
| LAN 2 | free | |
| LAN 3 | powerline adapter: the whole homelab | the hAP's ether3 |
| LAN 4 | the first MAXtv box | the same: the hAP's ether5, or the new box |

The new box's **bridged port** goes to the hAP's ether1, only after bridge mode is
confirmed.

**The switches,** in `modules/taghmata/_tofunix/network/`, all `false` today.
The check refuses the LAN address together with ether1's DHCP client, and DHCP
or PPPoE without the LAN address.

| Switch | File | Plan when turned on (the reverse when turned off) |
|---|---|---|
| `lanActive` | `lan.nix` | 2 to change: `routeros_ip_dhcp_client.ether1` `disabled` false -> true, `routeros_ip_address.lan` true -> false |
| `dhcpActive` | `dhcp.nix` | 1 to change: `routeros_ip_dhcp_server.lan` `disabled` true -> false |
| `wifiActive` | `wifi.nix` | 2 to change: `routeros_wifi.wifi1` and `wifi2` `disabled` true -> false |
| `wanActive` | `wan.nix` | 1 to change: `routeros_interface_pppoe_client.wan` `disabled` true -> false |

Every plan also says 0 to add and 0 to destroy. **Stop on anything else.**
192.168.88.1 stays on the hAP throughout: tofu works through it, forwards and
back. It is removed only after the real cutover.

##### PPPoE, applied while off

**Done on 2026-12-29, with the real login:** 3 added (`routeros_ppp_profile.wan`,
`routeros_interface_pppoe_client.wan`, disabled, and
`routeros_interface_list_member.wan_pppoe`), and the next plan says "No
changes". `vlanId` is null and `mtu` 1492. **Not tested yet:** the login itself,
and whether HT needs a VLAN. Only the cutover shows both.

The placeholder login, and proving on enginseer that it can be changed without
internet, are no longer needed: the login doesn't change on the day.

**If the login has a typo,** enter it again, at the root of the checkout:

```sh
nix shell --inputs-from . clan-core#clan-cli -c clan vars generate terra --generator tofunix-pppoe-secret --regenerate
nix run .#tofunix.network -- plan
nix run .#tofunix.network -- apply
```

It asks for the password first, twice, then the username. The plan must show 0
to add, **1 to change**, 0 to destroy: `routeros_interface_pppoe_client.wan`, its
`user` and `password`, both hidden as sensitive. clan commits the var; push it.

Without internet, first `export NIX_CONFIG='substitute = false'`, and add
`--offline` after `nix shell` and `nix run`. The [cutover day's](#cutover-day)
builds fetch what this needs. On phalanx (2026-12-28), in a throwaway clone with
no network at all, `--regenerate` took about 10 seconds and didn't change what
`.#tofunix.network` builds. The plan was not tried there.

The router's clock comes from MikroTik's cloud (`update-time: yes` in
`/ip cloud print`, the default, not in tofu), so it doesn't need the HT box.
That works only while `/system ntp client` is disabled, as it is.

##### Before the rehearsal

1. List what is plugged into the HT box. The cluster machines share one
   switch, so only that switch's uplink moves (or the powerline adapter, if
   that is what connects it), and the nodes keep seeing each other. A node
   cabled straight to the box would lose the others while it moves: etcd can
   lose quorum, Longhorn and NFS stall. The hAP has four LAN ports, ether2 to
   ether5, and enginseer needs one.
2. The hAP's ether1 is on the HT box's LAN (directly, or through the cluster
   switch), enginseer in ether2.
   `nix run .#tofunix.network -- plan` must still say "No changes".
3. Save the router's config off the router: `/export file=before-cutover`,
   then download it from Files in WebFig. Don't commit it: it leaves out
   passwords, but names the Wi-Fi. The `tofu` user and the certificates are
   not in it.
4. On enginseer, build every state that will be applied, since there is no
   internet later. In a clean checkout of master:

   ```sh
   cd modules/taghmata/_tofunix/network
   nix build --no-link .#tofunix.network
   sed -i 's/^  lanActive = false;/  lanActive = true;/' lan.nix && nix build --no-link .#tofunix.network
   sed -i 's/^  dhcpActive = false;/  dhcpActive = true;/' dhcp.nix && nix build --no-link .#tofunix.network
   sed -i 's/^  wifiActive = false;/  wifiActive = true;/' wifi.nix && nix build --no-link .#tofunix.network
   git checkout -- lan.nix dhcp.nix wifi.nix
   ```

   Don't collect garbage before the day. Without internet, use
   `nix run --offline .#tofunix.network -- …`.
5. Have this page readable offline, on a device that needs no network.

##### Rehearsal: the home side, without HT

The homelab has no internet from step 3 on. The HT box stays on, so the rest
of the house keeps its internet, telephone and MAXtv.

1. Pause CI: `ssh root@192.168.1.105 'touch /run/forgejo-ephemeral/pause'`,
   and wait for running jobs.
2. Record the cluster's health, to compare with later:

   ```sh
   kubectl --context taghmata-ro get nodes
   kubectl --context taghmata-ro get pods -A | grep -vE 'Running|Completed'
   ```

   And the volumes at `https://longhorn.noosphere.uk`: the read-only login can't
   list them.
3. Unplug the hAP's ether1, then the powerline adapter's cable at the HT box
   (its LAN 3): the whole homelab is behind it. No other cable may lead from the HT box or
   an extender to the homelab. ether1 stays empty until the way back.
4. Connect the homelab to ether3: the powerline adapter's cable, with the hAP
   in its final place beside the HT box. (On 2026-12-27 the
   hAP stood upstairs, on a cable from the cluster switch.)
5. On enginseer, turn Wi-Fi off and add a LAN address on the cable, so that it
   reaches the state bucket:

   ```sh
   nmcli radio wifi off
   sudo nmcli con mod "Wired connection 1" +ipv4.addresses 192.168.1.148/24 ipv4.gateway 192.168.1.1 ipv4.never-default no
   sudo nmcli con up "Wired connection 1"
   ping -c3 192.168.1.1      # must NOT answer: the HT box is still connected
   ping -c2 192.168.1.105    # cerberus: must answer
   ```

   Do all checks here. A workstation on a phone hotspot loses its LAN address,
   so a ping from it proves nothing.
6. `ssh -o PubkeyAuthentication=no admin@192.168.88.1` (or Terminal in WebFig;
   without the option, an agent with many keys is disconnected before the
   password), then `/ip address print where interface=ether1`:
   it must be **empty**.
7. `lanActive = true`, plan, apply.
8. `dhcpActive = true`, plan, apply. Reconnect a DHCP device and find it in
   `/ip dhcp-server lease print`.
9. `wifiActive = true`, plan, apply. 5 GHz can take a minute to appear. Join
   with a phone. The HT box may use the same network name: the phone is on the
   hAP only if `/interface/wifi/registration-table/print` lists it. Turn off
   its mobile data, VPN and Private DNS (or iCloud Private Relay), and check
   its clock: a wrong date shows up as a certificate error.
10. Test:

    | Check | Expect |
    |---|---|
    | `ping 192.168.1.1` from enginseer | answers; if not, `sudo ip neigh flush to 192.168.1.1` |
    | the commands of step 2 | as before |
    | `ls` in an NFS mount | answers |
    | `resolvectl query k8s.omnissiah.internal` on a Wi-Fi laptop | 192.168.1.12 |
    | `https://forge.ugalabugala.org` at home | opens |
    | Wi-Fi, with the hAP where it will stay | about what was measured on 2026-12-27 |

    From the cutover on, the HT box's Wi-Fi and probably the extenders are gone.
    The measured coverage is accepted as a stopgap, so a weak room doesn't hold
    up the cutover.

    **Expected to fail without internet:** public names, everything through
    the VPS (newt, the Pangolin VPN, `id.ugalabugala.org`), access from
    outside, image pulls from public registries, and servitor (`192.168.1.13`)
    while it is on the HT side. Offsite monitoring alerts.

*Going back.* tofu runs **before** the cables move, while enginseer still
reaches the state bucket and the router.

1. ether1 stays unplugged and the LAN cables stay in the hAP. Set all switches
   to `false` and apply: 5 to change. `plan` until it says "No changes".
   ether1 matters here: tofu may turn its DHCP client on before the LAN
   address is off. Then `ping -c3 192.168.1.1` must **not** answer.
2. Take the homelab's cable out of the hAP.
3. On enginseer:

   ```sh
   sudo nmcli con mod "Wired connection 1" ipv4.gateway "" ipv4.never-default yes -ipv4.addresses 192.168.1.148/24
   sudo nmcli con up "Wired connection 1"
   nmcli radio wifi on
   ```
4. Check that enginseer's is the only cable in ether2 to ether5. Only then
   plug ether1 in, and the powerline adapter back into a LAN port of the HT box.
5. Restart newt, and check that it has its routes: more than 0. After an
   outage it can reconnect with none.

   ```sh
   ssh root@192.168.1.105 'systemctl restart newt; sleep 20; journalctl -u newt --since -25s | grep -c "Added target subnet"'
   ```
6. On phalanx, if the hotspot was used:
   `sudo networkctl reconfigure enp6s0`. NetworkManager doesn't manage that
   port.
7. Reconnect phones, TVs and other DHCP devices: they may hold an address from
   the hAP that the HT box doesn't know about. Flush the gateway's ARP entry
   where it can't be reached. Compare the cluster's health, then remove the
   CI pause file.

*If tofu can't run*, on the router:

```
/interface/wifi/disable wifi1,wifi2
/ip/dhcp-server/disable lan
/ip/address/disable [find address="192.168.1.1/24"]
```

Then go on from step 2. ether1's DHCP client is still off, so tofu can reach
the state bucket over enginseer's Wi-Fi. With the switches set to `false`, the
plan shows only that client; apply, and `plan` until "No changes".

##### Before a cutover day is set

All of these, on an earlier day:

1. The rehearsal went well (2026-12-27: yes).
2. `wan.nix` is merged and [applied while off](#pppoe-applied-while-off) with the
   real login (2026-12-29: yes). A copy of the login on paper is in the offline
   kit.
3. **servitor has a tested path to the hAP's LAN**: through the hallway access
   point's wireless link, see [servitor](#servitor-before-the-cutover). The technician
   visit is the exception: it [goes ahead without
   it](#technician-visit), and what servitor does is down until the access point
   is there.
4. The owner accepts that MAXtv may be off for a while after the cutover
   (2026-12-28: yes). HT knows no settings for it, and nothing on the hAP
   carries TV today.
5. **The patched provider works on the real router** (2026-12-27: yes, both
   applies went through). Repeat this if the provider changes before the day.
   With the hAP staged as before the rehearsal (ether1 on
   the HT side, enginseer in ether2), on enginseer, in a clean checkout of
   master, at its root. `plan` must first say "No changes". Then change only the
   comment of the LAN address, which stays disabled:

   ```sh
   nix run .#tofunix.network -- plan
   sed -i 's/comment = "LAN, cartographa lan.gateway";/comment = "LAN, cartographa lan.gateway (test)";/' modules/taghmata/_tofunix/network/lan.nix
   nix run .#tofunix.network -- apply
   git checkout -- modules/taghmata/_tofunix/network/lan.nix
   nix run .#tofunix.network -- apply
   nix run .#tofunix.network -- plan
   ```

   Each apply must show 0 to add, **1 to change**, 0 to destroy:
   `routeros_ip_address.lan`, only its `comment`. Answer no if `disabled` is in
   the plan. Neither may fail with "unknown parameter vrf", and the last plan
   says "No changes".

##### Technician visit

HT swaps the box and, if all goes well, the hAP takes over before the technician
leaves. This is the order of the day; the commands are in [Cutover
day](#cutover-day), whose step numbers are used here.

**What the swap itself changes,** even without bridge mode:

- The old box leaves, so "going back" means the **new** box in router mode. That
  only works if its LAN address is `192.168.1.1/24` like the old one's: the
  homelab's addresses are static.
- The HT Wi-Fi name and password probably change, and the Magenta access points
  are paired with the old box. **servitor hangs off one of them,** so it goes down
  with the old box. Without the hallway repeater, printing, the third DNS server
  and the monitoring of the VPSes stay down until it arrives. The repeater then
  needs no test under a test name: after its [first
  setup](#hallway-repeater-hom-95), go straight to the cutover-day steps of
  [servitor](#servitor-before-the-cutover).

**The evening before the confirmed visit** (for a Monday visit, Sunday
2027-01-03). The hAP's LAN, DHCP and WAN go
on early, while nothing but enginseer is plugged into it. If the hallway repeater
arrives first, do its [test](#servitor-before-the-cutover) before this: it expects
all switches `false`.

1. On enginseer: a clean checkout of current master, `.#tofunix.network -- plan`
   says "No changes", then the builds at the top of [Cutover day](#cutover-day).
2. **Unplug the hAP's ether1, and leave it out.** enginseer in ether2 is the only
   cable in the hAP, and stays the only one until the visit: with LAN on, the hAP is
   a second `192.168.1.1` with a DHCP server. enginseer's Wi-Fi stays on; it reaches
   the state bucket through the HT box.
3. `lanActive = true`, plan, apply. Then `dhcpActive`, then `wanActive`, the same
   way. The plans are in [the switches' table](#cutover-plan-hom-95), each with 0 to
   add and 0 to destroy. The PPPoE client keeps trying until it has a cable.
   **Leave `wifiActive` off:** phones would join a network without internet if
   the name is the HT box's.
4. Keep these edits in the checkout. An apply from one without them turns it all
   off again.
5. The hAP stands beside the HT box, with a short cable for ether1. It keeps
   its configuration without power.
6. The PPPoE login on paper, a charged phone with mobile data, HT's number. Label
   the old box's cables, as in [the table](#cutover-plan-hom-95).

If the visit is moved, all this can stay as it is, as long as nothing else is
plugged into the hAP.

**When the technician arrives,** before anything is unplugged, ask:

| Question | Why |
|---|---|
| Can you switch the new box to bridge mode today, and stay until our router is online? | If not, this is only a box swap: see below |
| Is the PPPoE login I was given still right with the new box? | It was given before the swap |
| Which port is bridged? Does the internet need a VLAN tag, and which MTU? | ether1, `vlanId`, `mtu` |
| Do the MAXtv boxes go into our router or into your box? If ours, does TV need a VLAN there? | HT's support said on the phone: into our router. They knew no settings |
| How is bridge mode undone after you leave: who do I call, and when? | the way back |
| Until then, can the box have `192.168.1.1`, mask `255.255.255.0`, the DHCP range `192.168.1.150` to `192.168.1.199` (`lan.dhcp.pool`), and the old Wi-Fi name and password? | the way back, no lease on one of our fixed addresses, and phones |

**The order:**

1. Pause CI and wait for running jobs, and record the cluster's health (steps 1
   and 2 of the [rehearsal](#rehearsal-the-home-side-without-ht)).
2. The homelab's cable out of the old box (its LAN 3) and into the hAP's ether3.
   **From here it never goes into the new box,** unless the cutover is given up.
   ether1 is still empty.
3. On enginseer, Wi-Fi off and the LAN address on, with the `nmcli` commands of
   the rehearsal's step 5. Unlike there, **both** pings must answer: the hAP is
   already `192.168.1.1`.
4. Meanwhile the technician swaps the box. In **router mode** first: the internet
   works on a phone over its Wi-Fi, both MAXtv boxes play, and the phone's network
   details show the gateway `192.168.1.1`. The technician shows the mask and the
   DHCP range. This proves the line and the TV before
   anything of ours is involved, and that there is a way back.
5. The technician switches to bridge mode. **Only when they confirm it,** the
   bridged port into ether1. PPPoE should connect by itself within a minute or so:

   ```
   /interface pppoe-client monitor pppoe-wan once
   ```

   If it doesn't, scan as in Cutover day step 5, with the port and VLAN they
   named first. For a VLAN, set `vlanId` in `wan.nix`, plan and apply: 1 to add
   (`routeros_interface_vlan.wan`), 1 to change, 0 to destroy. Without internet
   that needs `export NIX_CONFIG='substitute = false'`.
6. The pings and the MTU: Cutover day step 7. Restart newt whatever its routes say,
   then test the VPN and the forge on mobile data.
7. `wifiActive = true`, plan, apply, and a phone on the hAP's Wi-Fi opens a
   public page. If the repeater is set up, do
   [servitor](#servitor-before-the-cutover)'s cutover-day steps now, or after the
   technician has left if they are in a hurry.
8. Both MAXtv boxes where they say. Into the hAP (ether4 and ether5) only now that
   the internet works, and the cable must lead to the TV box alone, not to a
   Magenta access point. Live TV plays for a few minutes. If not, try the other
   place, the new box's free ports, let them look while they are here, and run the
   [sniffer](#access-points-and-maxtv-after-the-cutover) with a TV box switched on.
9. **Before the technician leaves:** PPPoE is connected with a public address,
   large pings pass, TV plays or its settings are written down, and the way to undo
   bridge mode is written down.
10. Afterwards, without them: the rest of Cutover day from step 8: the repeater if
    it is there, the checks, the PR with the switches, CI back on.

**If PPPoE doesn't connect** while they are still there and they can't solve it:
unplug ether1, they take the box out of bridge mode and check it as in step 4, and
the homelab goes back as in the rehearsal, into a LAN port of the new box. Don't
let them leave with the box in bridge mode and no internet.

**If bridge mode isn't possible today:** it is only a box swap. Don't do steps 2
and 3: the homelab's cable goes from the old box into the new one, once its address,
mask and DHCP range are checked as in step 4. Then restart newt and check its routes (going back,
step 5). Ask them to pair the Magenta access points with the new box, so that
servitor comes back. The hAP's ether1 stays out until all switches are `false` again
and applied. The cutover then takes a phone call on another day. If the new box has
another LAN address and they can't change it, the homelab can't use it: leave its
cable out and decide first.

##### Cutover day

Only when all of [the above](#before-a-cutover-day-is-set) is done. With the
technician there, follow [Technician visit](#technician-visit), which turns three
of the switches on beforehand; below is the order without one. WAN comes on
before Wi-Fi here, a state the rehearsal never builds. On enginseer, in a clean
checkout of master:

```sh
cd modules/taghmata/_tofunix/network
nix build --no-link .#tofunix.network
sed -i 's/^  uplinkActive = false;/  uplinkActive = true;/' ../hallway/wifi.nix && nix build --no-link .#tofunix.hallway
sed -i 's/^  lanActive = false;/  lanActive = true;/' lan.nix && nix build --no-link .#tofunix.network
sed -i 's/^  dhcpActive = false;/  dhcpActive = true;/' dhcp.nix && nix build --no-link .#tofunix.network
sed -i 's/^  wanActive = false;/  wanActive = true;/' wan.nix && nix build --no-link .#tofunix.network
sed -i 's/^  wifiActive = false;/  wifiActive = true;/' wifi.nix && nix build --no-link .#tofunix.network
# the same last two states, with the VLAN
sed -i 's/^  vlanId = null;/  vlanId = 1203;/' wan.nix && nix build --no-link .#tofunix.network
sed -i 's/^  wifiActive = true;/  wifiActive = false;/' wifi.nix && nix build --no-link .#tofunix.network
git checkout -- lan.nix dhcp.nix wan.nix wifi.nix ../hallway/wifi.nix
nix build --no-link --inputs-from ../../../.. clan-core#clan-cli
```

1. Without a technician, call HT first: can they switch today, when, and until when can they undo
   it? Keep a charged phone with mobile data, their number and the login on
   paper at hand.
2. Repeat the rehearsal up to `dhcpActive`, with its checks except the two that
   need Wi-Fi (the laptop, and the rooms). **Leave `wifiActive` off:** the HT
   box's Wi-Fi stays on until bridge mode.
3. **Nothing is plugged into the HT box's LAN ports** except the two MAXtv
   boxes, or not even those if they go into the hAP
   ([Technician visit](#technician-visit), step 8).
   Turn the extenders off. Have HT switch it to bridge mode, and in the same
   call ask once more for the port, the VLAN and the MTU.

   The MAXtv boxes stay in those two ports. If they have no TV there, leave them,
   and [look for the TV VLAN](#access-points-and-maxtv-after-the-cutover) once the
   internet works. The hAP's plain LAN ports probably won't work for TV. The chillout room has
   no wired LAN meanwhile, and **no access point or switch of ours may be on
   these cables**: it would join the two networks.
4. Only once HT confirms it: connect the bridged port to ether1: the one HT
   names, else LAN 1. The scan in the next step decides. The hAP stands
   beside the HT box, downstairs, so this is a short cable, and the powerline
   adapter stays in the hAP's ether3.
   `/ip address print where interface=ether1` must still be empty.
5. Look for a PPPoE server, for about 30 seconds:

   ```
   /interface pppoe-client scan ether1
   ```

   One must appear. If none does, move the cable to another free port and scan
   again. For a port with a TV box, unplug the box first and put it back
   afterwards. Then try a VLAN by hand, 1203 first, then 1204, and 100
   as the last resort:

   ```
   /interface vlan add name=scan-vlan interface=ether1 vlan-id=1203
   /interface pppoe-client scan scan-vlan
   /interface vlan remove [find name=scan-vlan]
   ```

   **Always remove it** after each try, or it is in the way of tofu's own. If a server answers
   there, set that number as `vlanId` in `wan.nix`:
   `sed -i 's/^  vlanId = null;/  vlanId = 1203;/' wan.nix`, with the number that
   answered. If nothing answers
   anywhere, check bridge mode with HT before going on.
   1204 and 100 aren't prebuilt, but they build without internet too (tried on
   enginseer, 2026-12-29).
   For comparison: on 2026-12-26, with the box in router mode, the scan on
   ether1 found nothing.
6. There is no internet, so first `export NIX_CONFIG='substitute = false'`. The
   login is already in the var. `wanActive = true`, plan, apply. Each plan shows
   0 to destroy:

   | `vlanId` | Plan |
   |---|---|
   | null | **1 to change**: `routeros_interface_pppoe_client.wan`, only its `disabled` |
   | 1203, 1204 or 100 | the same client, also its `interface`, and **1 to add**: `routeros_interface_vlan.wan` |

   The PPPoE client must be connected with a public address; 100.64.0.0/10
   means carrier NAT:

   ```
   /interface pppoe-client monitor pppoe-wan once
   /log print where topics~"pppoe"
   ```

   If a server answers but the login fails, wait a few minutes and read the
   log again before suspecting the login: HT may still hold the box's session.
   A new box logs in too, during the technician's router-mode test. A typo is fixed by [entering the login
   again](#pppoe-applied-while-off), offline.
7. From phalanx: `ping 1.1.1.1`, `ping -M do -s 1464 1.1.1.1` (MTU 1492), and a
   large HTTPS download. If only small pings answer, the MTU is wrong. With
   another MTU, the ping's size is the MTU minus 28. HT mentioned 1430 (`-s 1402`) and
   1390 (`-s 1362`): set the one that works as `mtu` in `wan.nix`, plan and apply, **1
   to change**: `routeros_interface_pppoe_client.wan`, only `max_mtu` and `max_mru`.
   Both build without internet (tried on enginseer, 2026-12-29).
   Then check newt's routes, counted since it last connected (51 on
   2026-12-27):

   ```sh
   ssh root@192.168.1.105 journalctl -u newt --since today | awk '/Websocket connected/ {t = $3; n = 0} /Added target subnet/ {n++} END {print t, n + 0}'
   ```

   The time must be after PPPoE came up; give it a minute. If it still isn't, or
   the count is 0, restart newt as on the way back from the rehearsal.
8. `wifiActive = true`, plan, apply. Then the repeater and
   [servitor](#servitor-before-the-cutover).
9. Verify:

   | Check | Expect |
   |---|---|
   | the rehearsal's table, Wi-Fi checks included | as before |
   | `ping 192.168.1.13` (servitor), and print a page | works |
   | both MAXtv boxes | live TV plays for a few minutes, or the outage is accepted |
   | `https://forge.ugalabugala.org` on a phone with mobile data | opens: newt reconnected |
   | Pangolin VPN on that phone | reaches a LAN service |
   | `wg show offsite-mon latest-handshakes` on servitor | recent; the watchdog needs up to 10 minutes |
   | 22, 443 and 8291 on the public address, from mobile data without VPN | no answer |
   | `/log print where message~"wan-in-drop"` | lines within minutes: the hAP is on the open internet |
10. Remove the CI pause file first, or the PR's checks never run. Then commit
    all four switches, the repeater's `uplinkActive`, and `vlanId` if it changed,
    open the PR, with the var's commit if the login was entered again, and merge
    it. **An apply from a checkout without them undoes the cutover.** Then merge #588 (the
    dashboard's router tile over https); if the cutover is undone later,
    revert it.

*If PPPoE doesn't connect*, don't undo anything at once: the LAN and Wi-Fi work
on the hAP without internet. Check the login, VLAN and port with HT. Only if
they can't solve it in the agreed time: unplug ether1, have HT take the box out
of bridge mode, and go back as in the rehearsal. `wanActive` goes to `false`
in the same apply as the others: 6 to change, or 4 if Wi-Fi was never on. Leave
`vlanId` as it is, or the plan also removes the VLAN.

Cables that moved go back too, or the hAP and the HT box end up on one LAN:

- **Chillout room and the other MAXtv box:** if they are in the hAP, out of it
  together with the homelab's cable (step 2 of going back), and into the HT box
  once it is out of bridge mode.
- **servitor:** if it hangs off the hallway access point (option 1 below) or was
  paired (option 4), plug it back into the Magenta access point, and turn the
  hallway access point off. Before it is turned on again, it needs
  `uplinkActive = false` applied over a cable, or it may join the HT box's Wi-Fi. With a cable or powerline adapter (options 2 and 3)
  it stays on the homelab's side and comes back with it.
- The extenders go back on last.

##### servitor before the cutover

servitor is the print server, so it stays beside the printer, plugged into a
Magenta (HT) access point, which is on the HT side. The board has no Wi-Fi of
its own. **The cutover waits for a tested path to the hAP's LAN.** Without one
these are down: printing, the third DNS server (cerberus and ryza remain; a
client that asks servitor first waits a few seconds) and the monitoring of the
VPSes.

1. **Chosen: the hallway access point as a wireless repeater.** A hAP ax² beside
   servitor joins the hAP ax³'s Wi-Fi as `station-bridge`, with servitor in one
   of its LAN ports. There is no power socket for it at the TP-Link switch, and
   no cable across the hallway. Two MikroTik devices with `wifi-qcom` [pass the
   frames of everything behind the
   repeater](https://manual.mikrotik.com/docs/wireless/wifi/configuring-repeater/),
   and the ax³ needs no setting for it. It is slower than a cabled access point.
2. A cable across the hallway to the TP-Link switch, which the NAS and cerberus
   are on. It would also feed the access point, at full speed.
3. Another powerline adapter beside the printer, in the existing powerline
   network, which carries the hAP's LAN.
4. Last resort on the day: pair the Magenta access point with the hAP
   ([Wi-Fi](#wi-fi-hom-95), "Pairing an HT extender"). Whether it can is unknown.

**The repeater must never have a cable to the homelab's side or to the HT side**
(the TP-Link switch, the cluster switch, a Magenta access point): the first makes
a loop, the second joins the two networks. The same goes for a cable between the
Magenta access point and the homelab's side.

**Testing option 1 before the day.** The hAP ax³ stands downstairs in its final
place, enginseer in ether2, switches all `false`. Not with the home network's
name: phones would move to a network without DHCP. servitor is off the network
for the length of the test.

1. Turn the radios on by hand under a test name, first on the
   [repeater](#hallway-repeater-hom-95), set up as described there, then on the ax³:

   ```
   # on the repeater, enginseer's cable in its ether2
   /interface/wifi set wifi1 configuration.ssid=hap-test security.passphrase="<test passphrase>" disabled=no
   # on the ax³, enginseer's cable back in its ether2
   /interface/wifi set wifi1,wifi2 configuration.ssid=hap-test security.passphrase="<test passphrase>" disabled=no
   /interface/wifi/registration-table/print
   ```

   The table must list the repeater within a minute or two, and
   `ping 192.168.88.2` from enginseer answers.
2. Put the repeater in its place upstairs, wait until it is in the table again,
   and note its signal. Then move servitor's cable from the Magenta access point to
   the repeater's ether2.
3. On enginseer, Wi-Fi off and the LAN address on, as in step 5 of the
   rehearsal, without its two pings. Then:

   ```sh
   ping -c20 192.168.1.13                             # no losses
   dig +short @192.168.1.13 k8s.omnissiah.internal    # 192.168.1.12
   ```
4. Restart the repeater, then the ax³. The ping must come back by itself both
   times.
5. Go back: servitor's cable into the Magenta access point, enginseer as in "Going
   back" step 3. `nix run .#tofunix.network -- apply` (2 to change: the radios)
   and `plan` until "No changes". Then the repeater beside enginseer, its cable
   into ether2, and the same with `.#tofunix.hallway` (1 to change: `wifi1`). Not
   over the wireless link: the apply cuts it. Then turn the repeater off.

servitor's address is static and doesn't change. Options 2 and 3 work with the HT
box too, so there its cable moves days before and stays. Test them with the
Magenta access point turned off: the ping and `dig` above from phalanx, and
`ssh root@192.168.1.13 wg show offsite-mon latest-handshakes`.

On the cutover day, with option 1, right after `wifiActive` and before the checks:

1. While enginseer's cable is still in the hAP, take the LAN address off it and turn
   Wi-Fi on, with the `nmcli` commands of "Going back" step 3. With the address
   still on, `192.168.1.0/24` would be routed into the repeater, whose uplink is off,
   and the state bucket would be unreachable.
2. Join the hAP's Wi-Fi. enginseer must be in
   `/interface/wifi/registration-table/print` on the hAP, and
   `ping 192.168.1.105` must answer. Only then go on.
3. Put enginseer's cable into the repeater's ether2, set `uplinkActive = true` in
   `modules/taghmata/_tofunix/hallway/wifi.nix`, and run plan and apply on
   `.#tofunix.hallway` (**1 to change**: `routeros_wifi.wifi1`, only its
   `disabled`).
4. Put enginseer's cable back into the hAP, and move servitor's cable into the
   repeater. `ping 192.168.1.13` answers.

##### A few days after the cutover

After a few quiet days: regenerate `tofunix-routeros-secret` with
`hosturl` `https://192.168.1.1` (it asks for the user and password again),
check that `plan` works, then
`/ip address remove [find address="192.168.88.1/24"]`. Put enginseer's cable
back on DHCP:

```sh
nmcli radio wifi on
sudo nmcli con mod "Wired connection 1" ipv4.method auto ipv4.gateway "" ipv4.addresses "" ipv4.never-default no ipv6.method auto
sudo nmcli con up "Wired connection 1"
```

##### Access points and MAXtv after the cutover

Two access points, one in the chillout room on the existing cable from the
router room, one in the upstairs hallway as a
[wireless repeater](#servitor-before-the-cutover), needed before the cutover. Both
are MikroTik hAP ax² (five ports, so no extra switch), ordered 2026-12-27. Out of
the box it is a router with its own DHCP server: **don't plug one into the
network before it is set up.** The setup, in PRs of its own:

- One small tofunix state per access point: identity, management address, users
  and TLS, bridge, DHCP server off. One that is offline then doesn't block the
  router's plan.
- The Wi-Fi comes from CAPsMAN on the hAP ax³, so the name and passphrase stay
  only in the router's state. CAPsMAN [doesn't manage its own router's
  radios](https://manual.mikrotik.com/docs/wireless/wifi/capsman/): `wifi1` and
  `wifi2` stay as `wifi.nix` has them. The repeater's uplink is a station, which
  needs the name and passphrase on the repeater itself: tofu writes them there
  from the same var ([Hallway repeater](#hallway-repeater-hom-95)). Its own Wi-Fi
  for the hallway is not built yet.

**If the HT box's other ports carry no TV** in bridge mode, look for it on the
bridged port, with both MAXtv boxes on:

```
/tool sniffer quick interface=ether1 vlan-id=1500
```

Frames there mean that TV arrives tagged on ether1. Nothing there proves little:
no TV box is asking on that cable. If it does arrive, the TV VLAN's PR bridges
VLAN 1500 from ether1 to the TV ports, at layer 2 only, without an IGMP proxy
unless a test shows it is needed. Not built yet. 1500 is the forum's number, not
HT's.

If TV works on the HT box's ports, a TV VLAN can share the chillout cable: HT box's
TV port -> ether4 (untagged, TV VLAN) -> ether5 (LAN untagged, TV tagged) -> the
access point -> one untagged TV port. The VLAN gets no address or DHCP server on
our devices, and never shares an untagged port with the LAN: the HT box may
still be 192.168.1.1 there. It needs VLAN filtering on the router's bridge,
which can cut tofu off, so it is a separate PR with a tested way back in. Until
then the chillout cable goes straight into the HT box and the access point there
waits.

### Incus hypervisor (titan) & disk limits

`titan` (`192.168.1.11`) hosts mars, ryza, stygies and lucius on `tank`.
`machines/titan/instances.nix` declares their VM and disk limits. Ryza still
paces btrfs discards in the guest; the VMs and their snapshots share the
same underlying NVMe, so keep bulk imports and guest boots/deploys apart
during etcd-sensitive work. Use the fsync sampler below to compare mars
with the other etcd members before and after a tuning change.

The [Incus UI](https://192.168.1.11:8443/) uses a self-signed certificate;
verify the server fingerprint before accepting it. Admin OIDC requires
Pocket ID. For offline access, retrieve the `incus-ui-client` Clan var's
`client.p12` and its import password through the authorized Clan workflow.
Import the PKCS#12 bundle into the browser's **Your Certificates** store
and select it when opening the UI. Keep the bundle and password out of the
repo and off titan; titan only enrolls the public client certificate.

For reconcile alerts, check `journalctl -u incus-reconcile.service`,
`systemctl list-timers incus-reconcile.timer`, and
`/var/lib/node-exporter-textfile/incus-reconcile.prom`. A successful
oneshot is normally **inactive**, not failed. For drift, compare
`incus config show <vm> --expanded` with `machines/titan/instances.nix`.
Reconcile may resize CPU/memory (see below), apply I/O limits and grow
disks; it reports but does not fix topology or shrink drift. Investigate before changing a
disk or device. For the `TitanZfsPool*` alerts, check
`zpool status tank` and `zpool list -o name,size,alloc,free,cap tank`. The
capacity alert uses physical allocation across the entire pool, not only
`tank/incus`, and fires above 80% used for 15 minutes. If a sample fails,
the last good metrics stay in place, and `TitanZfsPoolSampleStale` fires after
20 minutes of failures. Check `journalctl -u zpool-capacity.service` and the
modification time of `/var/lib/node-exporter-textfile/zpool-tank.prom` before
relying on the reported free space.

#### Incus CPU and memory changes

Incus applies `limits.cpu` and `limits.memory` when it starts QEMU. A reboot
from inside the guest counts: Incus starts a new QEMU process for it, with
the stored limits (tested on 7.0.2, 2026-12-19). The reconciler therefore:

- **Stopped VM:** applies every change.
- **Running VM, increase:** writes it straight away and records the QEMU
  run (`started_at` and pid from `/1.0/instances/<vm>/state`) in
  `user.nix.limits-pending-run`. Until that run ends it reports
  `cpu_memory_pending_restart` (alert `IncusInstanceRestartPending`). Incus
  hotplugs the extra vCPUs into the running guest, where they stay offline;
  memory is unchanged until the reboot.
- **Running VM, decrease** (or a value that isn't a plain count or size,
  such as a CPU range): leaves it until the VM is stopped and reports
  `cpu_memory_pending_stop`.
- **titan boot:** `incus-reconcile` runs before `incus-startup.service`, so
  pending limits apply before autostart.

So, to resize a VM: change `machines/titan/instances.nix`, deploy titan,
then reboot the guest. For an RKE2 node, drain it, check that the other two
etcd members are healthy, reboot it (`ssh root@<node> systemctl reboot`),
wait for Ready, and uncordon. kubelet and etcd read the CPU and memory
size only at start, so the reboot is needed anyway.

#### Disk limits on pve2 (historical)

The following Proxmox limits and REST runbook are historical. The
discard-pacing explanation and the fsync sampler still apply; do not run
the pve2 API steps against titan.

mars (VM 100) was an etcd member on pve2, made by hand and not in tofunix.
Its disk shared the `storage` thin pool with ryza, stygies and lucius. On
2026-11-29, while ryza ran CI, mars's etcd WAL fsync p99 rose from ≤8 ms to
16–32 ms (HOM-50). luna, sol and terra stayed at ≤8 ms, and so did mars
whenever the ryza slots were paused.

Two things on ryza could cause this:

- **Writes.** The link is weak. A ryza peak of 29 MB/s came with 16 ms, but so
  did peaks of 104 and 117 MB/s.
- **Discards.** Both 32 ms windows, and no others, lined up with ryza discard
  bursts of 110 MB/s and 1.5 GB/s. The CI windows at 16 ms peaked at
  14 MB/s or less. In the idle period before CI, discard peaks of about
  30 MB/s came with ≤8 ms. The bursts come from btrfs `discard=async` trimming a
  finished slot's multi-GB images in back-to-back 64 MiB pieces. QEMU disk
  throttling does not touch discards or flushes. That is a reading of QEMU's
  `block-backend.c`, not something tested on pve2.

The figures above are in MB (10⁶) from node_exporter. The Proxmox limits below
are in MiB.

For ryza, discard pacing is on and the QEMU cap is off.

1. **Discard pacing on ryza, live.** `machines/ryza/discard.nix` sets btrfs
   `kbps_limit` to 20 MiB/s, `max_discard_size` to 16 MiB and `iops_limit` to
   100 in `/sys/fs/btrfs/*/discard/`. tmpfiles applies them at boot, and again
   on each deploy.

   Each async run discards one free-space entry. The next one waits for the
   larger of two delays: the bytes just sent divided by `kbps_limit`, or
   `1000 / iops_limit` ms. So which limit binds depends on the entry size.
   Above `kbps_limit / iops_limit`, about 200 KiB now, the byte limit binds.
   Below it, the op limit binds, and throughput is `iops_limit` × the entry
   size.

   fstrim sends every free extent at once and is not covered by
   `kbps_limit`. It stays on, though. btrfs drops the queued discard backlog at
   unmount, and after a mount it counts all free space as already trimmed. So
   without fstrim, a backlog still queued at a reboot would stay out of the
   pool until that space is reused and freed again. The VMs trim at fixed
   quiet hours without random delay or catch-up after reboot: stygies Sun
   01:30, ryza Sun 03:30 and lucius Sun 04:30. Stygies and Lucius use ext4
   without online discard, so fstrim is their only trim.
2. **QEMU caps on `scsi0` and `extraDisks`.** Root limits use
   `manufactorum.vms.<name>.diskSpeed` and the `ladder` in `manufactorum.nix`;
   additional data drives use `manufactorum.vms.<name>.extraDisks` with
   per-disk limits (QEMU throttles per block backend, never combined across
   disks). Lucius runs `scsi0` on ladder A (40 MiB/s write) plus `scsi1`
   (metrics, 20 MiB/s / 200 IOPS, `discard = "ignore"`) and `scsi2` (logs,
   10 MiB/s / 100 IOPS, `discard = "ignore"`), giving a **70 MiB/s** sustained
   write ceiling across all three drives. Leave ryza and stygies uncapped
   unless the runbook below calls for a cap.

   They cover everything the guest reads and writes: the slot images, host
   builds, swap and Hermes. PVE applies a change to a running VM live. Every
   request counts as one operation. So 400 IOPS of 4 KiB swap is about
   1.6 MiB/s, and an IOPS cap can starve small I/O. A burst drains one second's
   worth of the burst rate, so 40/80 holds 80 for about 2 s and then needs idle
   time to refill.

| Step | Write MiB/s | Write IOPS | Read MiB/s | Read IOPS | When |
|---|---|---|---|---|---|
| A | 40/80 | 400/800 | 150 | 1500 | mars is still above 8 ms with the discard pacing in place |
| B | 25/50 | 250/500 | 100 | 1000 | mars is still above 8 ms under A, and the bad windows are writes, not discards |
| C | 60/120 | 600/1200 | 200 | 2000 | mars stays at ≤8 ms under A, and CI slowed too much |

Every VM has `reboot_after_update = false`, so an apply never powers one off.

- A change that needs a restart stays pending, with a warning. The reboot is
  up to the operator.
- Some changes fail the apply on a running VM instead
  (`rebootAfterUpdateDisabledError`): moving disks between datastores, TPM
  changes, moving the cloud-init drive, converting to a template, and a resize
  while restart-needing changes are pending.

To isolate mars's disk fully, move it to another physical device on pve2, if
one exists. That is a `Move disk` in the PVE UI, outside tofunix.

#### Runbook

Follow the steps in order. A **STOP** means do not go on: find out why first.

**0. pve2 facts.** Read-only, with the tofunix token:

- `GET /nodes/pve2/storage` and `GET /nodes/pve2/disks/list`.
- Note the physical device behind `storage`, its type, and any datastore on a
  different device. If there is one, moving mars's disk there is the real
  isolation option.

**1. Deploy the discard pacing.** Deploy ryza and stygies with the dispatcher
paused and the slots idle, because a deploy to the runner host cancels jobs.
Then check:

- On ryza, `cat /sys/fs/btrfs/*/discard/{kbps_limit,iops_limit,max_discard_size}`
  prints `20480`, `100` and `16777216`.
- On both VMs, `systemctl list-timers fstrim.timer` shows ryza Sun 03:30 and
  stygies Sun 01:30.

**STOP** if any value differs.

**2. Measure with the discard pacing only.**

1. Start the sampler below, with `300` (seconds), 10 minutes ahead. All four
   members should idle at `p99<=0.008s`.
2. Pick one rust-app-template CI workflow on one fixed commit. Dispatch it
   twice at once, so that both ryza slots build. Keep the jobs off luna, sol
   and terra the same way as in the luna canary.
3. Run one unmeasured pair first. That warms ncps, sccache and the store
   equally for every measured run.
4. Run the measured pair, and record:
   - the run IDs, and each job's `started` → `stopped`;
   - the sampler lines;
   - on ryza, `device="sda"`, all as `rate(...[1m])`:
     - written and read bytes;
     - writes and reads completed;
     - **discards**: `node_disk_discarded_sectors_total` × 512, and
       `node_disk_discards_completed_total`;
   - **IO pressure** on ryza and mars:
     `rate(node_pressure_io_stalled_seconds_total[1m])` (full) and
     `…waiting…` (some);
   - **the discard backlog**: `discardable_bytes` and `discardable_extents`
     from `/sys/fs/btrfs/*/discard/`. Read them before the pair, at its end,
     and 30 minutes after;
   - **hung tasks**: `journalctl -k -g hung_task` on ryza, and `hung_task` in
     the slot guests' console or job logs.
5. Classify each sampler window by write MB/s and discard MB/s. A capped run
   should not pass or fail just because of where the discards landed.

**Backlog rule.** The backlog should drain between jobs.

It is growing if either holds:

- `discardable_bytes` 30 minutes after a pair is higher than before it, on two
  pairs in a row;
- `discardable_bytes` passes 20 GiB.

If it is growing, look at the average entry first:
`discardable_bytes / discardable_extents`. Compare it with
`kbps_limit × 1024 / iops_limit` bytes, about 200 KiB at 20480 and 100.

- **Below that**, the op limit binds. Raise `iops_limit` one step:
  100 → 200 → 400.
- **Above it**, the byte limit binds. Raise `kbps_limit` one step:
  20480 → 30720 → 51200.

Re-measure after each step. If mars still spikes in the windows with
discards, lower `kbps_limit` to 10240 instead.

**PASS** means every window over the pair shows mars at `p99<=0.008s`, with no
new leader changes. Then stop here: no QEMU caps.

**3. Only if mars is still above 8 ms: QEMU step A.**

**3a. Live disk config.** Run `GET /nodes/pve2/qemu/{120,121}/config`.

**STOP unless** each `scsi0` has `aio=io_uring`, `cache=none`, `discard=on`,
`iothread=1` and `ssd=1`, and has neither `queues=` nor `ro`. A difference in
any of these makes PVE leave the whole `scsi0` change pending, throttle
included, and the provider gives no warning. `hotplug` is worth noting but does
not gate.

**3b. Config.** Commit `diskSpeed = ladder.A;` on both VMs. Diff
`nix build .#tofunix.tfjson` against master.

**STOP unless** the only difference is `disk[0].speed` on ryza and stygies.

**3c. Plan.** Run
`nix run .#tofunix -- plan -target=proxmox_virtual_environment_vm.ryza -target=proxmox_virtual_environment_vm.stygies`.

**STOP unless** it shows `update in-place` on exactly VM 120 and 121, changing
only `disk[0].speed`. It may also show `reboot_after_update`, if no apply has
run since the merge.

- `proxmox_download_file.nixos_installer` comes in through the cdrom
  dependency. It may appear, but only as a no-op or a read. STOP if it shows a
  create or a replace.
- STOP on any replace, or on any change to `size`, `file_id`, `aio`, `queues`
  or `started`, or on anything that touches mars.

**3d. Apply.** Apply it.

**STOP and roll back** if any of these hold:

- the apply reports anything but 2 changed;
- it prints any stop or reboot message, or a `rebootAfterUpdateDisabled`
  warning;
- `GET /nodes/pve2/qemu/{120,121}/pending` lists a pending `scsi0`;
- `uptime` changed on ryza or stygies.

**3e. Check the cap.** Do this with the slots idle.

- **Reads:** run `dd if=/dev/sda of=/dev/null bs=1M count=3000 iflag=direct`.
  It should settle near 150 MiB/s.
- **Writes:**
  1. Run
     `head -c 2G /dev/urandom >/dev/shm/r && dd if=/dev/shm/r of=/persist/ddtest bs=1M oflag=direct`.
     The data is incompressible, because the root btrfs compresses.
  2. Judge it by `iostat -x sda 1` or `node_disk_written_bytes_total`, not by
     dd's summary. It should show about 40 MiB/s after a burst of about 2 s.
  3. Then run `rm /persist/ddtest /dev/shm/r`.

**3f. Capped pair.** Run one, and record everything from step 2. Decide by
the ladder.

If ryza's IO pressure (full) goes above a few percent, or `hung_task`
appears, the IOPS cap is starving swap and small I/O. Then per-slot `io.max`
becomes necessary: file it as a follow-up instead of tightening further. The
slots' `IOWeight=20` does nothing with the `none` scheduler.

**Rollback**

- **Discard:** remove `discard.nix` and deploy. The values go back to the
  kernel defaults at the next boot. To reset them live, write `0`, `1000` and
  `67108864` back.
- **QEMU caps:** set `diskSpeed = null` and apply. The keys drop out of
  `scsi0`, and PVE removes the throttle, live.

#### The fsync sampler

Prometheus does not scrape etcd, so the sampler reads each member's
`127.0.0.1:2381/metrics` over SSH. It diffs
`etcd_disk_wal_fsync_duration_seconds_bucket` between snapshots. p99 is the
smallest `le` whose delta reaches 0.99 of the count. The buckets are powers of
two, so "p99 ≤ 10 ms" means `p99<=0.008s`.

If a snapshot fails, the sampler prints `ssh-fail` for that member and keeps
the previous snapshot. The next window then spans two intervals instead of
counting from etcd's start. Timestamps are UTC. The 2026-11-29 log was
written in local time, which is easy to misread.

```sh
#!/usr/bin/env bash
# etcd-sample.sh [interval-seconds]: per member, the p99 bucket of WAL fsync
# over each window, the window's fsync count, and leader changes (cumulative).
set -u
interval=${1:-300}
declare -A ip=([luna]=192.168.1.232 [sol]=192.168.1.42 [terra]=192.168.1.138 [mars]=192.168.1.44)
snap() { timeout 20 ssh -o BatchMode=yes root@"$1" 'curl -sf http://127.0.0.1:2381/metrics' 2>/dev/null |
  awk '/^etcd_disk_wal_fsync_duration_seconds_bucket/ { match($0, /le="[^"]*"/); print substr($0, RSTART + 4, RLENGTH - 5), $2 }
       /^etcd_server_leader_changes_seen_total/ { print "leader", $2 }'; }
declare -A prev
for n in "${!ip[@]}"; do prev[$n]=$(snap "${ip[$n]}"); done
echo "$(date -u +%FT%TZ) baseline snapshot taken"
while true; do
  sleep "$interval"
  line="$(date -u +%FT%TZ)"
  for n in luna mars sol terra; do
    cur=$(snap "${ip[$n]}")
    if [[ -z $cur ]]; then line="$line | $n ssh-fail"; continue; fi
    if [[ -z ${prev[$n]} ]]; then prev[$n]=$cur; line="$line | $n baseline"; continue; fi
    r=$(paste <(printf '%s\n' "${prev[$n]}" | grep -v leader) <(printf '%s\n' "$cur" | grep -v leader) |
      awk '{ d[NR] = $4 - $2; le[NR] = $1; n = NR } END { if (d[n] <= 0) { print "p99=n/a(0)"; exit }
             for (i = 1; i <= n; i++) if (d[i] >= 0.99 * d[n]) { printf "p99<=%ss(n=%d)", le[i], d[n]; exit } }')
    l=$(printf '%s\n' "$cur" | awk '$1=="leader"{print $2}')
    line="$line | $n $r leaderChg=$l"
    prev[$n]=$cur
  done
  echo "$line"
done
```

### Installing Stygies

Stygies now runs on titan; see [HOM-209](#hom-209-replace-pve2-with-titan-2026-12-19)
for its Incus migration. The Proxmox install below is historical.

Follow [Hermes on Cerberus Forgejo](#hermes-on-cerberus-forgejo) for the rollout
order. Use the install command below only after the first OpenTofu apply has
created VM 121 on pve2 and the Stygies vars are generated.

Before installing, run `clan vars generate ryza --generator hermes-stygies-ssh`
and include the generated vars in the flake. Ryza gets the private key;
Stygies reads only the public file and denies Hermes SSH until it is present.

Boot the attached NixOS ISO and make root reachable over SSH at the reserved
IP. Run `clan machines install stygies --phases disko,install,reboot` from the
operator machine. This skips kexec, which hung on Ryza. Keep the hardware
report collected by the installer. The operator can use the VM console or
enter the `apetrovic` account from the existing Clan admin login.

Cerberus Caddy accepts Stygies requests only for the two Forgejo instances
and NCPS. Stygies pins the three noosphere names to Cerberus, whose
`*.noosphere.uk` vhost proxies to Traefik. Stygies's Hermes and Nix builder
egress policy still blocks direct access to the Traefik VIP.

### HOM-209: replace pve2 with titan (2026-12-19)

**Cutover completed 2026-12-19.** Titan took `.11`, mars was reinstalled
and ryza, stygies and lucius were imported. This is the corrected
procedure for reuse, not a set of steps to rerun on titan.

**Owner** handles the physical console, boot media, installer access and
wipe/rollback authorization. **Orchestrator** runs commands, records the
checks and elapsed times, and calls stop on any failed gate. Times below are
active work estimates, not deadlines. Reserve six hours plus a separate
recovery window. The actual window began at 09:40; the noon Borg timers
were stopped up front. No unattended fleet deploys during the cutover.

**The day's noon jobs.** RKE2 writes its scheduled etcd snapshots at 00:00
and 12:00 on every server, and the fabricators' Borg jobs follow at 12:10
(terra), 12:40 (mars) and 12:50 (phobos) (`backup.clients` in
`modules/cartographa/_chart.nix`; "Etcd snapshots (fabricators)" under
Backups). The early start keeps the 2-of-2 window (Phases 3–4) clear of
them. Phase 1 stops the three Borg timers for the day and Phase 6 starts
them again. The 12:00 RKE2 snapshot has no runtime switch: changing its
schedule means restarting `rke2-server` on a survivor, which the freeze
forbids. Let it run (a local snapshot of seconds); Phase 1's
`pre-hom209-titan` snapshot is the cutover's restore point.

`titan` takes pve2's `192.168.1.11` on the same hardware. The separate `pve`
host at `.10` must stay up. pve2 is standalone (not clustered with `pve`)
and keksic is not on it (owner, 2026-12-16). Only ryza (120), stygies (121)
and lucius (122) are copied. Mars (100) is **reinstalled**, not exported or
imported. No commands against other VMs or disks; no bulk Proxmox exports.
Before the wipe, the owner must establish that it affects only the approved
target and these guests. If any out-of-scope guest or data would be
affected, **no-go**.

**Hard precondition:** terra (`.138`) and phobos (`.236`, on `pve`) must both
stay healthy throughout. Freeze their changes and reboots, including those
of the `pve` host. Before mars is removed, quorum is 2 of 3; after
`member remove`, it is **2 of 2** until the fresh mars catches up. Both
states have zero spare fault tolerance while mars is down. Check health
before each gate; stop if either survivor is unhealthy. Restore 3/3 with
mars before importing or starting any other guest.

**No alerting from the lucius drain until Phase 5.** VMAlert's only data
source is VMSingle, which (with VLSingle) sits on local PVs pinned to
lucius. From the Phase 1 drain until VMSingle runs on lucius again in Phase
5, **no rule is evaluated**: no etcd, quorum, node-down or backup alerts,
and the 2-of-2 window falls inside that gap. The orchestrator's manual
watch loop (Phase 1) stands in for them. Titan itself stays unmonitored
until PR 5.

#### Before the weekend

- Merge PRs 1–3 and this runbook; deploy PR 1 to the source guests. Check
  that ryza still uses `ens18`. Keep titan in `pendingCutover`.
- **#436 (PR 4) is the install checkout, not master.** Titan and mars are
  installed from a dedicated checkout of #436 (its own worktree, not a
  shared one: Clan writes `machines/{titan,mars}/facter.json` into it). It
  carries titan's `system.stateVersion = "27.05"`, titan's `qemu-img` and
  NFS client for Phase 5, and mars's EFI-only Disko. Lucius gets **one** NIC
  (its LAN `eth0`). **#436 merges to master only
  after Phase 5** (all guests boot on titan), and is never deployed to a
  Proxmox guest: it turns off `qemu-guest-agent`, which Phase 2's
  `qm guest exec` and `qm shutdown` use, and moves lucius's data mounts to
  Incus by-id paths that do not exist on Proxmox.
- The **Lucius Longhorn companion is deferred** to its own later window
  (every Longhorn volume detached). Its second NIC (`net1`, MAC
  `bc:24:11:5a:6e:13`) is **not** created now: an unused NIC on `br0`
  would come up in the guest and answer ARP for `.234` (luna's `enp2s0`
  pattern). That window adds it live with `incus config device add` and
  `extraNics.eth1` in `machines/titan/instances.nix`.
- **Freeze from Friday evening until Phase 6 is done.** Merge nothing to
  master: ArgoCD auto-syncs it, and a moving master invalidates the
  pre-builds. Renovate: `ssh root@192.168.1.45 'systemctl stop
  renovate.timer'` (its run is Sunday 22:00; Phase 5's ryza reboot starts
  the timer again, so stop it there too). The manual documents no switch
  for the Machines workflow's cron (`0 4 */3 * *` in
  `.forgejo/workflows/machines.yml`, which fires at 04:00 on the 19th), so
  **do not merge anything ci-bot opens** (`ci-flake-update`) until Phase 6
  is done. Phase 1 cancels a Machines run still in progress.
- After the freeze starts, rebase #436 onto the frozen `origin/master`,
  update it with its original topic, and pin that head SHA. From that
  checkout, on the orchestrator (not ryza, not a CI slot), build the
  install and guest closures:

  ```bash
  nix build --no-link .#nixosConfigurations.{titan,mars,ryza,stygies,lucius}.config.system.build.toplevel
  nix build --no-link .#checks.x86_64-linux.incus-reconcile
  ```

  The nested Incus VM test, if needed, runs on phalanx with KVM, not CI slots.
- Prepare the nixos-anywhere kexec path for titan, a ZFS-capable NixOS
  USB as fallback, and a local ISO for mars with the Clan admin SSH
  public key and `pkgs.nixos-facter` included. Also prepare Proxmox recovery
  media and console access. Check Clan vars are available for both
  installs. Test the [offline Incus client certificate](#incus-hypervisor-titan--disk-limits);
  UI access must not depend on Pocket ID. The Pocket ID `incus_titan`
  client is already applied (#434): no action.
- **Titan's Borg key on the NAS** (unknown on 2026-12-16): compare
  `nix run .#borg-nas-authorized-keys | grep ' borg-titan$'` with the same
  line in `/volume1/borg/ssh/authorized_keys` (DSM admin). If it is
  missing or differs, regenerate the file, copy it over and restart the
  borg-nas container ("NAS setup", step 3).
- **Every OpenTofu apply happens before Phase 3.** The tofunix Proxmox
  provider points at `https://192.168.1.11:8006/`
  (`modules/taghmata/_tofunix/conduits.nix`), so once pve2 is off every
  plan fails to refresh until PR 5 retires it. Apply phalanx's `iso` rule
  (#457) with a targeted apply Friday. Do not run a broad OpenTofu apply as
  part of this migration, and none at all from Phase 3 until PR 5.
- On pve2, as root, confirm `qm config 120`, `qm config 121` and
  `qm config 122`, their actual `scsi*` paths/sizes and boot flags,
  NAS staging with `findmnt --mountpoint /mnt/pve/iso`, and thin-pool data
  **and metadata** headroom via `lvs -o lv_name,lv_size,data_percent,metadata_percent`.
  Owner confirms the intended NVMe by-id and physical LAN MAC
  `48:21:0b:57:c4:08`. Record the NAS mount source separately so it can be
  mounted without pve2. Ensure the orchestrator can authenticate to pve2.
  Record `free -g` and `/sys/kernel/mm/ksm/pages_sharing`: titan has no
  KSM, so savings here are memory titan lacks (Phase 5's memory check).
- Check `test -s /boot/EFI/BOOT/BOOTX64.EFI` and
  `test -s /boot/grub/grub.cfg` over SSH on `.45`, `.248` and `.234`.
  Their Proxmox SeaBIOS boot working is **not** proof of an Incus UEFI
  fallback boot. If missing, repair the removable GRUB installation while
  still on Proxmox and verify the files. Then run the OVMF boot test below
  before authorizing the wipe. No Disko on copied guests.
- Verify recent successful Borg archives for terra, ryza and stygies, and
  the VictoriaMetrics backup. **Phalanx** is the second host for the
  staging checks: #457 gives it a read-write rule on the NAS `iso` share
  (applied Friday, while pve2 is up); verification only reads (Phase 2).
  Discover any surviving non-Victoria local PVCs on lucius; arrange their
  recovery before the drain. Verify `.105` (cerberus) resolves LAN service
  names while ryza DNS is down: `dig @192.168.1.105 ncps.noosphere.uk`.
- Have healthchecks.io access ready to pause the VictoriaMetrics Watchdog
  check (Phase 1).
- Block enough time for recovery: re-estimate transfer times using the
  timed dry run. Have the logs, checkout, recovery media and NAS access
  off pve2 before the window.

##### Timed dry run: stygies stays up

**Done 2026-12-15** (stygies kept running; pool 12.06 → 12.20 %):

| Step | Wall time | Rate |
|---|---|---|
| sha256 of the 250 GiB source LV (37.5 % allocated) | 1264 s | ~200 MiB/s, pve2 disk |
| `qemu-img convert` to qcow2 on the NAS (91 GiB) | 1183 s | ~79 MiB/s, NAS link |
| sha256 of the qcow2 over NFS | 1058 s | ~88 MiB/s, NAS link |
| `qemu-nbd --cache=none` decode + sha256 (default readahead) | 2047 s | ~45 MiB/s; **matched the source hash** |

`qemu-img check` was clean. Run serially, the original phase 2 would have
taken 100–120 min for the five volumes (~149 GiB allocated), so phase 2
now overlaps the hashing and verifies by a single decode read. If the
leader is mars during the export, move it first: mars's WAL fsync p99 rose
from ~40 ms to 187 ms under the dry run's reads (terra and phobos stayed
at 4–8 ms).

**Owner approval required.** Run before the weekend, off peak, not during
scheduled trims or Borg backups. This is a crash-consistent read-only thin
snapshot of VM 121's root disk, not a backup or a source for the real
cutover. The extra writes from copy-on-write can exhaust the shared thin
pool: start only with agreed data/metadata headroom, watch `lvs` from a
second session during export, and abort and remove **only** the named
snapshot if either usage approaches the agreed ceiling or etcd latency
rises. Do not pause or shut down the guest. The scratch import does not
test UEFI or ZFS and must not be booted on the production LAN.

On pve2 as root (check that the VM config identifies the source first):

```bash
set -euo pipefail
TIMEFORMAT='%3R s wall'
qm status 121 | grep -Fx 'status: running'
qm config 121 | grep -Eq '^scsi0: storage:vm-121-disk-0([,[:space:]]|$)'
findmnt --mountpoint /mnt/pve/iso -n -o SOURCE
lv=$(pvesm path storage:vm-121-disk-0)
vg=$(lvs --noheadings -o vg_name "$lv" | xargs)
name=hom209-dry-stygies
snap="$vg/$name"
stage=/mnt/pve/iso/hom209-dry-stygies
! lvs "$snap" >/dev/null 2>&1 || exit 1
(umask 077; mkdir "$stage")
lvcreate --snapshot --permission r --name "$name" "$lv"
trap 'lvremove -y "$snap"' EXIT
lvchange -ay -K "$snap"
dev="/dev/$snap"
test "$(blockdev --getro "$dev")" = 1
blockdev --getsize64 "$dev" > "$stage/raw.bytes"
time sha256sum "$dev" | cut -d' ' -f1 > "$stage/raw.sha256"
time qemu-img convert -p -f raw -O qcow2 "$dev" "$stage/stygies-root.qcow2"
lvremove -y "$snap"
trap - EXIT
(cd "$stage"; qemu-img check -f qcow2 stygies-root.qcow2
 time sha256sum stygies-root.qcow2 > qcow2.sha256)
qm status 121 | grep -Fx 'status: running'
```

On phalanx, with the **same NAS export** already mounted read-only at
`/mnt/hom209-nas`, choose a scratch filesystem with at least 250 GiB free.
Run in a root `nix shell nixpkgs#qemu-utils -c bash` if `qemu-img` is absent:

```bash
set -euo pipefail
TIMEFORMAT='%3R s wall'
findmnt --mountpoint /mnt/hom209-nas -n -o OPTIONS | grep -Eq '(^|,)ro(,|$)'
stage=/mnt/hom209-nas/hom209-dry-stygies
scratch=$(mktemp -d "${scratch_parent:-/var/tmp}/hom209-stygies.XXXXXXXX")
read -r bytes < "$stage/raw.bytes"
test "$(df --output=avail -B1 "$scratch" | tail -1)" -ge "$bytes"
(cd "$stage"; time sha256sum -c qcow2.sha256)
time qemu-img convert -p -f qcow2 -O raw -S 4k \
  "$stage/stygies-root.qcow2" "$scratch/stygies.raw"
test "$(stat -c %s "$scratch/stygies.raw")" = "$bytes"
time sha256sum "$scratch/stygies.raw" | cut -d' ' -f1 > "$scratch/raw.sha256"
cmp "$scratch/raw.sha256" "$stage/raw.sha256"
du -h "$stage/stygies-root.qcow2" "$scratch/stygies.raw"
printf 'Verified dry import in %s\n' "$scratch"
```

Log snapshot usage, actual bytes and wall times for source hash, convert
each way and destination hash. After the owner accepts the results, remove
the named scratch files/directory and dry-run NAS directory on their
respective hosts. Confirm the snapshot is gone; if the export shell died
uncleanly, verify its origin before removing it. Do not reuse the dry-run
staging directory on cutover day.

##### OVMF boot test of a stygies snapshot

**Done at 09:40 on 2026-12-19, before Phase 1.** Owner-approved and
owner-run, like the dry run. It proves, before the
point of no return, that stygies boots through the removable UEFI path
(`\EFI\BOOT\BOOTX64.EFI`, empty NVRAM, root disk named `incus_root` as on
Incus). The same thin-pool rules apply: agreed headroom, `lvs` watched
from a second session, off peak, not during trims or Borg. VM 121 keeps
running and is never written: QEMU boots a temporary qcow2 overlay on a
read-only thin snapshot, with **no network device**. Need about 6 GiB
free in `free -g`; timebox 15 min.

On pve2 as root:

```bash
set -euo pipefail
qm status 121 | grep -Fx 'status: running'
qm config 121 | grep -Eq '^scsi0: storage:vm-121-disk-0([,[:space:]]|$)'
# Non-Secure-Boot OVMF, as on titan (security.secureboot=false).
# PVE 7 names them OVMF_CODE.fd and OVMF_VARS.fd.
code=/usr/share/pve-edk2-firmware/OVMF_CODE_4M.fd
vars=/usr/share/pve-edk2-firmware/OVMF_VARS_4M.fd
test -s "$code"
test -s "$vars"
lv=$(pvesm path storage:vm-121-disk-0)
vg=$(lvs --noheadings -o vg_name "$lv" | xargs) # pve, not the PVE storage ID "storage"
name=hom209-ovmf-stygies
snap="$vg/$name"
! lvs "$snap" >/dev/null 2>&1 || exit 1
tmp=$(mktemp -d /var/tmp/hom209-ovmf.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
lvcreate --snapshot --permission r --name "$name" "$lv"
trap 'lvremove -y "$snap"; rm -rf "$tmp"' EXIT
lvchange -ay -K "$snap"
test "$(blockdev --getro "/dev/$snap")" = 1
cp "$vars" "$tmp/vars.fd"
qemu-img create -f qcow2 -F raw -b "/dev/$snap" "$tmp/overlay.qcow2"
printf 'Monitor socket: %s/monitor.sock\n' "$tmp"
/usr/bin/kvm -name hom209-ovmf-stygies -machine q35 -accel kvm -cpu host \
  -smp 2 -m 4096 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file="$code" \
  -drive if=pflash,format=raw,unit=1,file="$tmp/vars.fd" \
  -device virtio-scsi-pci,id=scsi0 \
  -drive if=none,id=incus_root,format=qcow2,file="$tmp/overlay.qcow2" \
  -device scsi-hd,bus=scsi0.0,drive=incus_root \
  -nic none -vga std -display none -monitor "unix:$tmp/monitor.sock,server,nowait"
```

From a second root session on pve2, use the printed scratch directory
(or locate the named QEMU process's monitor path):
`printf 'screendump /var/tmp/hom209-stygies.ppm\n' | socat - UNIX-CONNECT:"$tmp/monitor.sock"`.
Inspect the screenshot without opening a VNC port. Pass: OVMF finds the
fallback loader, GRUB loads the NixOS kernel, and the system reaches a
login prompt without an emergency shell. Send `quit` through the same
socket and remove the screenshot; the trap removes the snapshot and overlay. Confirm
`lvs "$vg"` no longer lists `hom209-ovmf-stygies` and
`qm status 121` still shows `running`; if the shell died uncleanly, verify
the snapshot's origin before removing it. **A fail is a no-go for the wipe**
until the removable GRUB is fixed on Proxmox and the test passes.

#### Phase 1 — Health, backups and workload quiesce (30–45 min)

**Orchestrator:** define the etcd helpers on the operator workstation.
The default endpoint is `etcd-terra`'s own healthy listener, not mars;
`etcd_on <node>` runs on that server's local endpoint (for `move-leader`,
which must reach the current leader). For `endpoint status --cluster`,
check all endpoints, leader and learner columns; `member list` checks the
actual configuration.

```bash
etcd_on() {
  local node=$1
  shift
  kubectl --context default -n kube-system exec "etcd-$node" -- \
    etcdctl --endpoints=https://127.0.0.1:2379 \
    --cacert=/var/lib/rancher/rke2/server/tls/etcd/server-ca.crt \
    --cert=/var/lib/rancher/rke2/server/tls/etcd/server-client.crt \
    --key=/var/lib/rancher/rke2/server/tls/etcd/server-client.key "$@"
}
etcd() { etcd_on terra "$@"; }
kubectl --context default get nodes -o wide
etcd member list -w table
etcd endpoint status --cluster -w table
etcd endpoint health --cluster
```

Require healthy voting members terra (`.138`), phobos (`.236`) and mars
(`.44`). Recheck CNPG and Longhorn **before stopping either cluster node**:

```bash
kubectl --context default get clusters.postgresql.cnpg.io -A
kubectl --context default get pods -A -l cnpg.io/cluster -o wide
kubectl --context default get pv -o json | jq -r '
  .items[] | select(any(.spec.nodeAffinity.required.nodeSelectorTerms[]?
    .matchExpressions[]?.values[]?; . == "mars" or . == "lucius"))
  | [.metadata.name,.spec.claimRef.namespace,.spec.claimRef.name] | @tsv'
kubectl --context default -n longhorn-system get nodes.longhorn.io mars lucius \
  --ignore-not-found -o json | jq '.items[] | {node:.metadata.name, disks:.spec.disks, status:.status.diskStatus}'
```

Mars currently has no Longhorn node/disks and no CNPG primary, instance or
PV pinned to it; do not assume that is still true on Saturday. If a primary
is on either departing node, **promote a healthy, caught-up replica on a
survivor first**, e.g. `kubectl cnpg promote <cluster> <replica> -n <namespace> --context default`.
Wait for the new `currentPrimary` and a successful client check. CNPG
local/strict-local PVs do not travel: confirm enough CPU and memory requests
on their own nodes and a healthy replica count during maintenance. If the
only copy is pinned, or a replica cannot recover with healthy redundancy on
survivors, stop and agree on a storage/availability plan. If mars or
lucius has gained Longhorn storage, stop and revise the plan (the Lucius
Longhorn companion is deferred, so lucius has none). Do not accept
degraded storage as the starting state.

Take a fresh RKE2 snapshot plus Borg archive on terra, fresh ryza and
stygies Borg archives and a VictoriaMetrics backup (its CronJob runs on
lucius, so it must finish before the drain). Then stop the noon Borg
timers for the day. Record their success and the previous Proxmox
`onboot` flags:

```bash
ssh root@192.168.1.138 'rke2 etcd-snapshot save --name pre-hom209-titan && systemctl start --wait borgbackup-job-nas.service'
ssh root@192.168.1.45 'systemctl start --wait borgbackup-job-nas.service'
ssh root@192.168.1.248 'systemctl start --wait borgbackup-job-nas.service'
job=vmbackup-pre-hom209
kubectl --context default -n observability create job --from=cronjob/victoria-metrics-backup "$job"
kubectl --context default -n observability wait --for=condition=complete --timeout=20m "job/$job"
for ip in 192.168.1.138 192.168.1.236 192.168.1.44; do
  ssh "root@$ip" 'systemctl stop borgbackup-job-nas.timer'
done
```

Silence only planned guest/observability outage alerts for the agreed
window. Keep quorum/etcd and other-host alerts active, knowing they cannot
fire until VMSingle is back (see "No alerting" above). Pause the
healthchecks.io **VictoriaMetrics Watchdog** check (the second hosted
check, `victoria-metrics-heartbeat`) before the drain, or expect its
email: the heartbeat stops with VMSingle.

**Manual watch during the alerting gap.** Before the drain, start this loop
in a separate orchestrator shell where the helpers above are defined. It
runs every 30 s until VMSingle is back on lucius (Phase 5); the
orchestrator reports every failure line to the owner immediately. The
servers file lists the API servers to probe: `.138` terra, `.236` phobos
and `.44` mars while it exists. Phase 3 removes `.44` before stopping
mars's `rke2-server`, and G4 adds it back; between those, `.44` also
fails in etcd's health until `member remove`, which is expected.

```bash
servers=${XDG_RUNTIME_DIR:-/tmp}/hom209-servers
printf '%s\n' 192.168.1.138 192.168.1.236 192.168.1.44 > "$servers"
export -f etcd etcd_on
while :; do
  ts=$(date +%T)
  out=$(timeout 25 bash -c 'etcd endpoint health --cluster' 2>&1) ||
    printf '%s ETCD HEALTH FAILED\n%s\n' "$ts" "$out"
  while read -r ip; do
    timeout 15 kubectl --context default --server "https://$ip:6443" \
      --request-timeout=10s get --raw /readyz < /dev/null > /dev/null 2>&1 ||
      printf '%s READYZ FAILED %s\n' "$ts" "$ip"
  done < "$servers"
  sleep 30
done
```

Pause **every CI slot** with the global pause on the dispatcher, cerberus
`.105`; it stays until Phase 6. Record the existing pauses first and do
not remove them at the end. If the Machines cron run (04:00) is still in
progress, cancel it in Forgejo's Actions UI. Do not stop busy slot VMs.
Wait for every slot to be idle (both `microvm@ryza-eph-{1,2}` units
inactive on ryza, the node slots on terra, luna and sol finished) and
confirm each dispatcher's queues have `active: null` and
`ambiguous: {}`; see the dispatcher's “Pause before maintenance, rotation
or disable” procedure. The pause files are volatile; recreate them if
cerberus reboots.

```bash
ssh root@192.168.1.105 'ls -l /run/forgejo-ephemeral/pause /run/forgejo-ephemeral-*/pause 2>&1 || :'
ssh root@192.168.1.105 'touch /run/forgejo-ephemeral/pause'
ssh root@192.168.1.45 'systemctl show -p ActiveState microvm@ryza-eph-1.service microvm@ryza-eph-2.service'
kubectl --context default cordon lucius
kubectl --context default drain lucius --ignore-daemonsets --delete-emptydir-data --timeout=10m
kubectl --context default -n observability get pods -o wide
```

Owner confirms any other active sessions/jobs on ryza and stygies can stop.
Stop the active Hermes jobs and `renovate.timer` on ryza and active OpenRig
`microvm@rig-*.service` units on stygies. Check VictoriaMetrics and
VictoriaLogs have shut down cleanly; their two local PVs stay pinned.
Other workloads need healthy replacements or an explicitly accepted outage
(e.g. Glance if its node selector still requires `node-pool=pve2`). The
Trivy vulnerability-scan job stayed Pending after the drain for lack of
CPU or memory; accept that delay for the window. `hermes-gateway` may be
marked failed because it exits 1 on SIGTERM even on a clean stop.
Never force a blocked eviction or bypass a PDB. No trim here: Phase 2
trims only `/` on stygies and lucius, never ryza or the data volumes.

**Rollback:** no wipe yet. If any health/drain/backup gate fails, uncordon
lucius, restore deliberately stopped services and Borg timers, resume the
healthchecks.io check, stop the watch loop and remove only the pauses and
silence added for this window.

#### Phase 2 — Stop and export the three copied guests (70–100 min)

**First, move the etcd leader to terra** if it is not already there: the
dry run's export reads pushed mars's WAL fsync p99 from ~40 ms to 187 ms.
Find the leader in `etcd endpoint status --cluster -w table` and terra's
hex ID in `etcd member list -w table`; run `move-leader` on the current
leader's own endpoint (same TLS flags, through `etcd_on`), then confirm
terra leads:

```bash
etcd endpoint status --cluster -w table
etcd member list -w table
# Only if terra does not lead already:
: "${terra_id:?terra hex ID from member list}" "${leader:?mars or phobos, the current leader}"
etcd_on "$leader" move-leader "$terra_id"
etcd endpoint status --cluster -w table
```

Leave mars running while the exports complete to minimize the two-member
window. The 2026-12-15 dry run (above) puts the NAS link at ~80 MiB/s
written and ~88 MiB/s read, and pve2's disk at ~200 MiB/s: about 149 GiB
of allocated data across the five volumes takes ~32 min to write, but the
source hash reads each volume's full size (~800 GiB, about 65 min at the
dry-run rate), so expect 70–100 min. Each source is hashed while it
converts, and each staged copy is verified by decoding it once from the
NAS (`qemu-nbd --cache=none` bypasses pve2's page cache) while the next
volume converts. That decode check is the pre-wipe proof that the staging
holds the exact source bytes. In the actual cutover, exports ran
09:58–10:48 and all five staged hashes were verified by 10:55:53.
The NAS images were approximately 102, 17.6, 27.2, 26.1 and 4.4 GB
respectively (stygies, ryza, lucius root, vmdata and vldata). The export
pushed mars's etcd commits to 0.4–4.4 s and caused intermittent
`/readyz` failures; terra (leader) and phobos stayed at ~7–20 ms. One
health probe hit its 25 s timeout. Expect mars to recover at the end of
the export, but stop if either survivor becomes unhealthy.

On pve2 as root, after Phase 1. If a script was copied through SSH, run
it with `bash <script>` (or set its executable bit before `nohup`):

```bash
set -euo pipefail
findmnt --mountpoint /mnt/pve/iso -n -o SOURCE
stage=/mnt/pve/iso/hom209-migration
(umask 077; mkdir "$stage")
umask 077
for id in 121 120 122; do
  qm config "$id" > "$stage/qm-$id.conf"
  # Root only, stygies and lucius; never ryza (mars shares the thin pool
  # and ryza paces its discards) and never lucius's data volumes.
  case $id in
    121 | 122)
      qm guest exec "$id" --timeout 600 -- /run/current-system/sw/bin/fstrim -v / |
        jq -e '.exitcode == 0'
      ;;
  esac
  qm set "$id" --onboot 0
  qm shutdown "$id" --timeout 300
  qm status "$id" | grep -Fx 'status: stopped'
done
qm config 100 > "$stage/qm-100.conf"
cp /etc/pve/storage.cfg "$stage/storage.cfg"
cp /etc/network/interfaces "$stage/pve2-interfaces"
cd "$stage"
modprobe nbd nbds_max=8 max_part=0
i=0
verifiers=()
while read -r name id slot volume gib; do
  qm status "$id" | grep -Fx 'status: stopped'
  qm config "$id" | grep -Eq "^${slot}: ${volume}([,[:space:]]|$)"
  lv=$(pvesm path "$volume")
  bytes=$(blockdev --getsize64 "$lv")
  test "$bytes" -eq "$((gib * 1024**3))"
  printf '%s %s\n' "$name" "$bytes" >> raw.bytes
  sha256sum "$lv" < /dev/null | awk -v n="$name" '{ print $1 "  " n }' > "$name.raw.sha256" &
  hasher=$!
  qemu-img convert -p -f raw -O qcow2 "$lv" "$name.qcow2" < /dev/null
  wait "$hasher"
  qemu-img check -f qcow2 "$name.qcow2" < /dev/null
  nbd=/dev/nbd$i
  (
    set -euo pipefail
    qemu-nbd --read-only --cache=none --format=qcow2 -c "$nbd" "$name.qcow2"
    trap 'qemu-nbd -d "$nbd"' EXIT
    udevadm settle
    # --cache=none disables page-cache readahead; without this the decode
    # read ran at ~45 MiB/s, half the NAS link (dry run).
    blockdev --setra 16384 "$nbd"
    test "$(blockdev --getsize64 "$nbd")" -eq "$bytes"
    sha256sum "$nbd" | awk -v n="$name" '{ print $1 "  " n }' > "$name.staged.sha256"
    cmp "$name.raw.sha256" "$name.staged.sha256"
  ) < /dev/null &
  verifiers+=("$!")
  i=$((i + 1))
done <<'VOLUMES'
stygies-root 121 scsi0 storage:vm-121-disk-0 250
ryza-root 120 scsi0 storage:vm-120-disk-0 350
lucius-root 122 scsi0 storage:vm-122-disk-0 100
lucius-vmdata 122 scsi1 storage:vm-122-disk-1 60
lucius-vldata 122 scsi2 storage:vm-122-disk-2 40
VOLUMES
for pid in "${verifiers[@]}"; do wait "$pid"; done
cat stygies-root.raw.sha256 ryza-root.raw.sha256 lucius-root.raw.sha256 \
  lucius-vmdata.raw.sha256 lucius-vldata.raw.sha256 > raw.sha256
sync
```

Biggest volume first, so the last verification is short. The NixOS QEMU
guest agent does not have `fstrim` on its PATH; use the full path above
(or trim over SSH before Phase 2). Do not mask a failed trim with
`|| true`. Use a 300 s shutdown timeout for Kubernetes nodes: lucius's
kubelet shutdown inhibitor exceeded 120 s. `set -e` stops at a failed
trim, shutdown, hash, size or decode check: **no wipe**.

If a volume ID differs, resolve the exact `qm config` / destination mapping
with the owner before changing the command. Do not guess LVs from disk
suffixes.

**Second host: phalanx.** Its #457 rule is read-write, but verification
only reads: mount read-only, NFSv3 `nolock`. The mount does not go through
pve2, so it also proves staging stays readable without pve2. On phalanx
as root (the owner runs this check; the orchestrator has no sudo there),
with `nas_export` set to the recorded `host:/path` (in
`nix shell nixpkgs#qemu-utils nixpkgs#jq -c bash` if a tool is absent):

```bash
set -euo pipefail
: "${nas_export:?set the verified NAS export from preflight}"
install -d /mnt/hom209-nas
mount -t nfs -o ro,vers=3,nolock "$nas_export" /mnt/hom209-nas
findmnt --mountpoint /mnt/hom209-nas -n -o OPTIONS | grep -Eq '(^|,)ro(,|$)'
cd /mnt/hom209-nas/hom209-migration
test "$(wc -l < raw.bytes)" = 5
test "$(wc -l < raw.sha256)" = 5
for name in stygies-root ryza-root lucius-root lucius-vmdata lucius-vldata; do
  # Metadata only, seconds per image.
  qemu-img check -f qcow2 "$name.qcow2"
  bytes=$(awk -v n="$name" '$1 == n {print $2}' raw.bytes)
  test -n "$bytes"
  test "$(qemu-img info --output=json -f qcow2 "$name.qcow2" | jq -r '."virtual-size"')" = "$bytes"
  cmp "$name.raw.sha256" "$name.staged.sha256"
  grep -Fxq -f "$name.raw.sha256" raw.sha256
done
ls -l qm-100.conf qm-120.conf qm-121.conf qm-122.conf storage.cfg pve2-interfaces
```

Optional independent hash check (~10 min, 40 GiB scratch): in the same
directory, decode the smallest image on phalanx and compare it with the
source hash pve2 recorded. The last two lines unmount; run them either
way:

```bash
scratch=$(mktemp -d /var/tmp/hom209-verify.XXXXXXXX)
qemu-img convert -p -f qcow2 -O raw -S 4k lucius-vldata.qcow2 "$scratch/vldata.raw"
sha256sum "$scratch/vldata.raw" | awk '{ print $1 "  lucius-vldata" }' | cmp - lucius-vldata.raw.sha256
rm -rf "$scratch"
cd /
umount /mnt/hom209-nas
```

If the mount or a read is refused, compare #457's rule with pve2's (same
squash) before Phase 3; do not widen it with a broad apply. **No wipe on
any mismatch.**

**Rollback:** start the three original VMs in order (121, 120, 122), using
the saved `onboot` values; discard incomplete staging separately. Mars is
untouched. Verify workloads before restoring dispatch.

#### Phase 3 — Remove old mars and power off pve2 (10–15 min)

Recheck the three-member gate and snapshots, CNPG placement and lack of
Longhorn disks. Re-check the leader: Phase 2 moved it to terra. If it has
moved since, repeat Phase 2's `etcd_on "$leader" move-leader "$terra_id"`
on the current leader's own endpoint (same TLS flags) and verify the new
leader on terra. Cordon and drain mars: this is a reinstall, not the
in-place server-to-agent switch. Check non-DaemonSet/non-static workloads
moved or finished. Take `.44` out of the watch loop's servers file before
stopping mars's `rke2-server`.

```bash
sed -i '/^192\.168\.1\.44$/d' "${XDG_RUNTIME_DIR:-/tmp}/hom209-servers"
kubectl --context default cordon mars
kubectl --context default drain mars --ignore-daemonsets --delete-emptydir-data --timeout=5m
ssh root@192.168.1.44 'systemctl stop rke2-server.service'
```

`KillMode=process` leaves the static control-plane containers under their
shims. On the **old mars** console/SSH, as root:

```bash
pkill -TERM -x etcd || :
pkill -TERM -x kube-apiserver || :
pkill -TERM -x kube-scheduler || :
pkill -TERM -f '^kube-controller-manager ' || :
pkill -TERM -f '^cloud-controller-manager' || :
sleep 30
pkill -KILL -x kube-apiserver || :
if pgrep -a -f '^(etcd|kube-apiserver|kube-scheduler|kube-controller-manager|cloud-controller-manager)( |$)'; then
  echo 'Control plane still running; stop here' >&2
  exit 1
fi
```

From the workstation, `etcd endpoint health --cluster` should now fail
**only** at `.44`; both survivors must commit proposals. Match mars's
peer URL (`https://192.168.1.44:2380`) to its hex ID in `etcd member list
-w table`; have the owner confirm it. Run `etcd member remove "$mars_id"`
from **terra** through the helper, then verify the list contains exactly
terra and phobos and both endpoints are healthy. Only after removal, wipe
the retired local RKE2 state (not the whole VM disk):

```bash
ssh root@192.168.1.44 'rm -rf /var/lib/rancher/rke2/server /var/lib/rancher/rke2/agent/pod-manifests/{etcd,kube-apiserver,kube-controller-manager,kube-scheduler,cloud-controller-manager}.yaml'
ssh root@192.168.1.11 'qm set 100 --onboot 0 && qm shutdown 100 --timeout 300 && qm status 100'
kubectl --context default delete node mars
kubectl --context default -n kube-system get secret mars.node-password.rke2 --ignore-not-found -o name
etcd member list -w table
etcd endpoint health --cluster
kubectl --context default get --raw=/readyz
```

The node password secret must be gone before a reinstall with the same
name; if it lingers, confirm the old Node is gone and explicitly remove
that secret before joining. Confirm all four approved source VMs stopped
and all Phase 2 artifacts good, including phalanx's check. **Owner**
approves taking pve2 offline. For kexec, leave the Proxmox host running
with the four guests stopped until the orchestrator starts Phase 4; for
the USB fallback, shut it down and boot the installer in UEFI mode.
Do not reuse `.11` while Proxmox owns it. From here no broad OpenTofu plan
or apply works until the retired provider is removed.

During the 2-of-2 window, use
`etcd --endpoints=https://192.168.1.138:2379,https://192.168.1.236:2379 endpoint health`
in the watch loop so the stopped mars does not mask new survivor errors.
Restore `etcd endpoint health --cluster` at G4. The actual 2-of-2
window lasted 11:02:31–12:09.

**Rollback before wiping pve2:** before member removal, restart the old
mars service/VM and recheck 3/3. After successful removal, **never** boot
a mars with its stale etcd DB or manifests. With the old mars state
already cleaned and titan mars off, boot VM 100 and let it join using
the existing RKE2 server config through terra; recheck 3/3 before resuming
the other VMs. If a survivor fails, first recover that survivor and quorum;
do not try to solve lost quorum with member removal or a forced new cluster.
Use [Etcd restore path and break-glass](#etcd-restore-path-and-break-glass-hom-162)
only as an owner-approved disaster recovery.

#### Phase 4 — Install titan, then a fresh mars (45–75 min)

**Orchestrator:** from the pinned install checkout, use the split install.
`admin_pub` is the path to the Clan admin's SSH public key backed by the
agent. This Clan CLI has no `--ssh-option`; `-i "$admin_pub"` selects the
key. If Bitwarden fails to sign, use `ssh -v` to see the agent error and
approve the new host in Bitwarden before the request times out.

1. With the owner at the console and the staging/quorum gates passed, run
   only the reversible kexec phase while Proxmox still answers `.11`:

   ```bash
   clan machines install titan --target-host root@192.168.1.11 \
     -i "$admin_pub" --phases kexec
   ```

   The live installer uses DHCP, **not** `.11`: Proxmox's address had been
   on `vmbr0`. In this cutover it leased `192.168.1.248`; discover the
   actual lease at the console or with
   `ip neigh | grep -i 48:21:0b:57:c4:08`. If nixos-anywhere keeps waiting
   for `.11` after kexec, stop the wait and use the DHCP address. Use the
   ZFS-capable UEFI USB if kexec fails; verify SSH access at that console.
2. On the running installer, verify UEFI, NIC MAC, SSH host fingerprint
   and `/dev/disk/by-id/nvme-eui.000000000000000100a0752446535101`. Require
   `modprobe zfs && zpool version` to succeed **there**: Disko can fail
   after the wipe if the running installer has no ZFS support. The
   successful kexec used nixos-anywhere 1.13.0 (NixOS 25.05, ZFS 2.3.2,
   kernel 6.14.10), not the image inspected beforehand. Set
   `titan_installer_ip` to the verified DHCP lease, then capture and review
   the hardware report before any disk operation:

   ```bash
   clan machines update-hardware-config titan --backend nixos-facter \
     --target-host "root@$titan_installer_ip" -i "$admin_pub"
   ```

   Clan commits the report. If the file was copied in manually, explicitly
   stage `machines/titan/facter.json` so the flake sees it.
3. **Owner approves the wipe** only after reviewing the target, hardware
   report and all gates. Use the same lease and the captured report:

   ```bash
   clan machines install titan --target-host "root@$titan_installer_ip" \
     -i "$admin_pub" --update-hardware-config none --phases disko,install,reboot
   ```

   Clan commits the install timestamp in `inventory.json`. The actual
   install ran 11:23–11:32, with `.11` back around 11:34.

Verify the new `.11` SSH key against Clan's public host key or the
console before changing known hosts; do not silently accept a changed
key. On titan, verify `zpool status tank` is ONLINE,
`networkctl status br0` shows `.11/24`, and nested KVM is enabled
(`cat /sys/module/kvm_intel/parameters/nested`).

**Autostart is on.** Every instance gets `boot.autostart=true` (the
`modules/rites/incus.nix` default; titan sets only priorities). The first
boot is safe because the reconciler creates the shells after the daemon
starts. From then until Phase 5's imports are done and mars's ISO is
detached, **do not reboot titan, restart Incus or run
`clan machines update titan`**: autostart would boot ryza, stygies and
lucius on empty or half-imported zvols, and mars into the installer.
Check preseed and reconcile:

```bash
systemctl is-active incus.service incus-preseed.service
systemctl start incus-reconcile.service
incus list
incus storage volume list default
zfs list -rt volume tank/incus
grep -E 'incus_reconcile_(last_exit_status|instance_drifted|drift_info)' \
  /var/lib/node-exporter-textfile/incus-reconcile.prom
```

Require four stopped VM shells, both custom block volumes, last exit
status 0 and no drift. A successful `incus-reconcile.service` oneshot
becomes inactive; read the `.prom` status instead of using `is-active`.
Confirm mars is the empty 128 GiB shell with
`eth0` MAC `bc:24:11:0d:aa:bc` on `br0`. Confirm lucius has exactly
one bridged NIC, `eth0` MAC `bc:24:11:5a:6e:03` on `br0`
(`incus config show lucius --expanded`). Phase 5
requires space for both local data volumes: verify physical
`refreservation` on both Lucius data zvols, not just
`zfs.reserve_space=true` in Incus. If sparse, do not count reservations
as present. The floor is **20 % free** on `tank` (owner, 2026-12-16);
Phase 5 checks it before importing.

On titan as root, attach the verified ISO at `$mars_iso` to mars only:

```bash
incus storage volume import default "$mars_iso" hom209-installer --type=iso
incus config device add mars installer disk pool=default source=hom209-installer boot.priority=20
incus start mars
```

Owner opens the **mars** VGA console on titan with
`incus console mars --type=vga`, or forwards the SPICE socket to the
workstation with
`ssh -N -L /tmp/mars-spice.sock:/run/incus/mars/qemu.spice root@192.168.1.11`.
For screenshots use
`nix shell nixpkgs#spice-gtk -c spicy-screenshot --uri=spice+unix:///tmp/mars-spice.sock`;
Incus holds the QEMU monitor socket, so do not attach to that monitor.
Read the installer's DHCP lease at the console (`192.168.1.172` in the
cutover, **not** `.44`). If its address is still unknown, the installer
also offers `ssh vsock%<cid>` from titan through systemd-ssh-proxy;
use a forwarded agent with `-o IdentitiesOnly=yes -i <public-key>`.

Verify the baked-in admin key works, the MAC, EFI boot
(`test -d /sys/firmware/efi`) and **only** target disk
(`/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_incus_root`). A plain minimal
ISO lacks `nixos-facter`. If it was not baked in, run
`nix shell nixpkgs#nixos-facter -c nixos-facter -o /root/facter.json` on
the installer. Copy the file to `machines/mars/facter.json`, review
and explicitly stage it before installing. With `nixos-facter` built
into the ISO, capture the report as for titan. After capturing and
reviewing it, install from the pinned checkout, stopping before reboot
to detach the ISO:

```bash
clan machines install mars --target-host "root@$mars_installer_ip" \
  -i "$admin_pub" --update-hardware-config none --phases disko,install
```

Then on titan:

```bash
incus stop mars --timeout 120
incus config device remove mars installer
incus storage volume delete default hom209-installer
incus start mars
```

Clan must provision the SOPS age key to the installed root, not just the
ISO; a plain boot image is not a substitute. Check mars uses only static
`.44` on the NIC with the expected MAC, has no second DHCP address or
wrong route source to terra, and reports `rke2-server` active,
`/dev/watchdog0`, and working `incus exec`. Verify the new facter report
and stable SSH key. Check RKE2 logs if the join stalls: a wrong address or
extra DHCP client can cause peer TLS SAN/source mismatches; fix the address
before retrying, not the peers' certificates. Initial Calico/Multus pulls
may be slow while the registry's VIP is unreachable before CNI is up (Calico
images took about four minutes each). If Multus started before Calico
wrote its configuration and is still crash-looping, delete the Multus
pod on mars after Calico is running. If logs show the known repeating
`Pod for kube-apiserver not synced (pod sandbox has changed)` stall,
restart **only mars** with both survivors healthy, then recheck.

**Go only after** `etcd member list`, `etcd endpoint status --cluster -w table`,
and `etcd endpoint health --cluster` show exactly three healthy voting
members, no learner, and mars `.44` caught up; `kubectl --context default
wait --for=condition=Ready node/mars --timeout=20m` and its API/static
pods must be healthy. Confirm mars's control-plane roles and server taint,
and `kubectl --context default uncordon mars` if required. Do not import
or boot any other guest until this gate passes. At G4, put `.44` back in
the watch loop
(`echo 192.168.1.44 >> "${XDG_RUNTIME_DIR:-/tmp}/hom209-servers"`) and,
if it is before 12:40, run
`ssh root@192.168.1.44 'systemctl stop borgbackup-job-nas.timer'` on the
fresh mars. Commit the new `machines/titan/facter.json` and
`machines/mars/facter.json` to #436 (original topic), so the merge in
Phase 6 carries them.

**Rollback after the wipe:** isolate titan and do not bring another `.11`
or `.44` online at the same time. If a replacement mars was partially
added, check membership from terra and remove only that failed member
with both survivors healthy before a clean retry. If titan cannot run
Incus, owner boots the Proxmox recovery media. Recreate the `storage`
thin pool and reviewed VM configs/hardware from NAS; create only the
approved guest disks. Mars gets a fresh Proxmox-compatible install on
an empty disk with its original MAC and pre-PR-4 Disko/GRUB config; rejoin
and verify 3/3 before restoring the other VMs from the five NAS files.
The old `/var/lib/rancher/rke2/server` must never be restored to mars.
Estimate at least 60–90 minutes for bare-metal rollback, plus transfer
time if the dry-run rate is lower than planned.

#### Phase 5 — Import five volumes and boot guests one at a time (45–75 min)

On titan, mount the independently verified NAS export at `/mnt/hom209-nas`
with **NFSv3, read-only, `nolock`** (titan runs no `rpc.statd`); set
`nas_export` to the actual `host:/path` recorded in the preflight.
Titan has `qemu-img` and the NFS client from its own configuration (#436).
Recheck 3/3 quorum. While all three copied VMs are stopped, run:

```bash
set -euo pipefail
: "${nas_export:?set the verified NAS export from preflight}"
command -v qemu-img mount.nfs
modprobe nfs
install -d /mnt/hom209-nas
mount.nfs "$nas_export" /mnt/hom209-nas -o ro,vers=3,nolock
cd /mnt/hom209-nas/hom209-migration
# Floor: tank keeps 20 % free after the imports (sparse writes, so the
# qcow2 sizes approximate the data written).
read -r size free < <(zpool list -Hp -o size,free tank)
need=$(du -cb ./*.qcow2 | tail -1 | cut -f1)
test $((free - need)) -ge $((size / 5))
# No separate qcow2 hash pass: phase 2 proved each copy decodes to the source
# bytes, and each import below is checked against the source raw hash.

import_volume() (
  set -euo pipefail
  name=$1
  vm=$2
  zvol="tank/incus/$3"
  dev="/dev/zvol/$zvol"
  test "$(incus query "/1.0/instances/$vm/state" | jq -r .status)" = Stopped
  bytes=$(awk -v n="$name" '$1 == n {print $2}' raw.bytes)
  hash=$(awk -v n="$name" '$2 == n {print $1}' raw.sha256)
  test -n "$bytes" && test -n "$hash" || exit 1
  qemu-img check -f qcow2 "$name.qcow2"
  test "$(qemu-img info --output=json -f qcow2 "$name.qcow2" | jq -r '."virtual-size"')" = "$bytes"
  test "$(zfs get -Hp -o value volsize "$zvol")" = "$bytes"
  test "$(zfs get -H -o value volmode "$zvol")" = none
  ! zfs list -H -t snapshot "$zvol@imported-from-pve2" >/dev/null 2>&1 || exit 1
  zfs set volmode=dev "$zvol"
  trap 'zfs set volmode=none "$zvol"' EXIT
  udevadm settle
  test -b "$dev"
  test "$(blockdev --getsize64 "$dev")" = "$bytes"
  qemu-img convert -n -p -f qcow2 -O raw -S 4k "$name.qcow2" "$dev"
  actual=$(sha256sum "$dev" | cut -d' ' -f1)
  test "$actual" = "$hash"
  zfs set volmode=none "$zvol"
  trap - EXIT
  zfs snapshot "$zvol@imported-from-pve2"
  printf '%s  %s OK\n' "$actual" "$name"
)

import_volume stygies-root stygies virtual-machines/stygies.block
import_volume ryza-root ryza virtual-machines/ryza.block
import_volume lucius-root lucius virtual-machines/lucius.block
# Custom block volumes have no .block suffix; VM root zvols above do.
import_volume lucius-vmdata lucius custom/default_lucius-vmdata
import_volume lucius-vldata lucius custom/default_lucius-vldata
cd /
umount /mnt/hom209-nas
zfs list -rt snapshot tank/incus
```

Require five matching raw hashes and five snapshots. `-n` writes the
pre-created block device rather than creating or truncating a path. Stop
on any mismatch and keep the destination VM off. Clear the failure and
rerun only the failed import against the verified volume; a snapshot
means that import already succeeded. Do not use any of these commands
against mars. In the actual cutover, the owner approved starting stygies
and ryza while lucius imported. Ryza's boot/deploy plus lucius's imports
pushed titan's I/O pressure to ~40% some / 13% full and mars's etcd and
`/readyz` failed at 12:53–12:56, then recovered unaided. Do not stack
imports, boots and deploys during etcd-sensitive work.

- **Stygies canary (`.248`).** `incus start stygies`; verify SSH,
  `/sys/firmware/efi`, `incus_root` and `/dev/kvm`. Run `clan machines
  update stygies` from the pinned #436 checkout; cold reboot to prove the
  new removable GRUB. From titan, `incus exec stygies -- systemctl is-active
  microvm@rig-personal.service` and verify a nested OpenRig guest actually
  boots. Check the operator and Hermes can still reach their workspaces.
- **Ryza (`.45`).** `incus start ryza`; verify UEFI, `/dev/kvm` and
  `ip -br addr show ens18`. Run `clan machines update ryza` and cold
  reboot; verify `incus exec`, Blocky (`dig @192.168.1.45 ncps.noosphere.uk`)
  and Hermes. Blocky binds port 53 after loading its lists (~1 minute);
  check again after start-up if the first query is refused. The reboot starts `renovate.timer` again: run
  `systemctl stop renovate.timer` on ryza (freeze until Phase 6). Leave the
  global CI pause in place until Phase 6; idle ephemeral microVMs should
  be stopped.
- **Lucius (`.234`).** Leave the node cordoned. `incus start lucius` and
  check UEFI, watchdog and all three Incus by-id disks. Old Proxmox
  data-disk mounts can time out (`nofail`); do not uncordon or create the
  data directories by hand. Before switching generation, verify `blkid -p`
  on `..._incus_vmdata` and `..._incus_vldata` reports the existing ext4
  labels `vm-metrics` and `vl-logs` respectively. Run
  `clan machines update lucius` and cold reboot. Require both mounts
  (`findmnt /mnt/victoria-metrics` and `findmnt /mnt/victoria-logs`) to be
  ext4 on the correct devices, both existing `data` directories and
  formatter logs saying the filesystems were skipped. Require `incus exec`,
  healthy `rke2-agent` and node Ready.

  Lucius has exactly one NIC: `incus config show lucius --expanded` lists
  only `eth0` (MAC `bc:24:11:5a:6e:03`), and from another LAN host
  `arping -c 3 -I <lan-nic> 192.168.1.234` answers only from that MAC.
  Then uncordon.
  Verify VMSingle/VLSingle use their historical data, vmagent drains its
  backlog and Glance returns. Keep `taghmata.omnissiah.uk/node-pool=pve2`.

  **The alerting gap ends here.** Once VMSingle is Running on lucius and
  VMAlert evaluates again, stop the manual watch loop and resume the
  healthchecks.io VictoriaMetrics Watchdog check.

**Memory.** With all four guests running, check titan's memory
(`grep MemAvailable /proc/meminfo`, `zramctl`, ARC from
`arcstat` or `/proc/spl/kstat/zfs/arcstats`). If it is short (pve2's KSM
was saving GiBs on Friday, `MemAvailable` is down to a few GiB, or zram
swap grows), **ryza runs with one CI slot** (`ryza-eph-1`) until Phase 6's
checks pass: Phase 6 keeps `ryza-eph-2` paused.

**Rollback:** stop only the affected VM and preserve any writes already
made. Before handing back traffic, the `@imported-from-pve2` snapshot
can restore that VM to its pre-boot state (`zfs rollback <zvol>@imported-from-pve2`
while stopped); for lucius, roll back the root and both data disks together
if reverting the whole guest. After traffic has resumed, rolling back
loses writes: get owner approval and take a separate copy first. For
bare-metal rollback, boot the reinstated Proxmox host only after titan is
isolated; use the recorded byte counts and write/verify the untouched NAS
images on exactly the original disk slots with the saved SeaBIOS configs
and pre-cutover guest generations. Never have both copies of a guest on
the LAN. Keep healthy mars on titan if recovery does not require wiping
it; otherwise follow the fresh mars recovery in Phase 4.

#### Phase 6 — Resume and hand off (30–45 min)

- Check etcd 3/3 and all four guests, both Lucius mounts and reconciler
  status/no drift again. Verify both admin OIDC and the offline
  certificate-only path on `https://192.168.1.11:8443`, and non-admin
  denial. Run and check titan's `borgbackup-job-nas.service`. It backs up
  Incus metadata, not VM disks.
- **Merge #436 now**, after Phase 5 booted every guest on titan, with the
  facter commits from Phase 4. Then build the titan, mars, ryza, stygies
  and lucius toplevels from the final merged master SHA and compare each
  with the host's `readlink /run/current-system`; run
  `clan machines update <machine>` from that SHA, one at a time, only for
  those that differ.

**Resume one Ryza slot.** On cerberus, hold every other slot on its own
pause file (recording the files this step creates), then lift the global
pause, so only `ryza-eph-1` dispatches. Pauses recorded in Phase 1 stay.

```bash
ssh root@192.168.1.105 'bash -s' <<'EOF'
set -euo pipefail
created=/root/hom209-slot-pauses
: > "$created"
for unit in $(systemctl list-units --plain --no-legend 'forgejo-ephemeral-dispatcher@*.service' | awk '{print $1}'); do
  case $unit in *@ryza-eph-1.service) continue ;; esac
  pause=$(systemctl cat "$unit" | grep -o -e '--pause-file [^ ]*' | cut -d' ' -f2)
  test -n "$pause"
  test -e "$pause" || { touch "$pause" && echo "$pause" >> "$created"; }
done
cat "$created"
rm /run/forgejo-ephemeral/pause
EOF
```

Run a trusted CI job and check it ran on `ryza-eph-1`, proving nested
boot, egress via `ens18`, teardown and cache access. Check host
`MemAvailable`, ZFS ARC and mars's etcd WAL fsync p99 at idle and under
CI (target ≤10 ms). If unstable, re-pause globally and investigate before
resuming the rest.

- When stable, resume the rest:
  `ssh root@192.168.1.105 'xargs -r rm -v -- < /root/hom209-slot-pauses'`.
  If Phase 5 found titan's memory short, keep `ryza-eph-2` paused instead:
  `ssh root@192.168.1.105 'grep -v /forgejo-ephemeral-ryza-eph-2/ /root/hom209-slot-pauses | xargs -r rm -v --'`,
  and remove `/run/forgejo-ephemeral-ryza-eph-2/pause` only once the memory
  checks pass under CI. Remove the temporary silence.
- Lift the freeze: `systemctl start borgbackup-job-nas.timer` on terra,
  phobos and mars, `systemctl start renovate.timer` on ryza, and resume
  merging (review whatever ci-bot opened meanwhile against the new
  master).
- Keep `@imported-from-pve2` snapshots through **2026-12-26** and the NAS
  exports/configs in `iso/hom209-migration` through **2027-01-02**; extend
  retention while any incident is open. Remove only explicitly named
  migration artifacts. Check `zpool list -H -o capacity tank` daily
  (no more than 80% used), and review `zfs list -t snapshot` for growth.
  Remove the temporary mars installer ISO from the NAS once mars has
  settled; keep the baked-key and facter recipe.
- PR 5a clears the `pendingCutover` list to publish titan, enable node and
  Incus scrapes, and include titan in backup monitoring, journal ingest
  and Glance. Before rolling out journal shipping, the owner provisions
  titan's `victoria-logs-journal` Clan vars and includes the rendered
  `SopsSecret`; verify its authenticated route and fresh titan logs after
  rollout. Retiring the reviewed pve2 OpenTofu state/config is separate
  (PR 5b). Keep the other Proxmox host and storage untouched.

### phobos

phobos is an RKE2 server VM on pve, cerberus's Proxmox host (HOM-214): the
third etcd failure domain next to a bare-metal server and mars (titan). It has
only the `fabricator` tag, so it is tainted to the control plane. It is
created by hand (pve has no tofunix provider); these are its settings:

| Setting | Value |
|---|---|
| Machine, BIOS | q35, SeaBIOS (Disko installs BIOS GRUB; mars now uses EFI) |
| CPU | 2 cores, type `host` |
| Memory | 8192 MiB, ballooning off (5120 until 2026-12-30, HOM-141) |
| Disk | 60 GiB, VirtIO SCSI single, `scsi0`, discard on, IO thread on, on the pve NVMe with the low fsync latency (etcd) |
| Network | VirtIO on `vmbr0`, MAC `BC:24:11:5A:6E:04` |
| Watchdog | `qm set <id> --watchdog model=i6300esb,action=reset` (the UI can't add one) |
| Options | QEMU guest agent on; start at boot on |

Its address, 192.168.1.236, is static in networkd and matched by that MAC
(`machines/phobos/network.nix`); reserve it on the router for the MAC too.

Install, from the operator machine:

1. On the VM console (NixOS minimal ISO): `sudo systemctl start sshd` and
   `sudo passwd root`. Find its DHCP address by the MAC (`ip neigh`).
2. `clan vars generate phobos`, then
   `clan machines install phobos --target-host root@<installer-ip> --update-hardware-config nixos-facter --phases disko,install,reboot`.
   clan prompts for the root password.
3. Commit `machines/phobos/facter.json` and the new vars, and push them.
4. RKE2 joins through the founder: check `kubectl --context default get node phobos`
   (Ready, tainted), the etcd member list (5 members until HOM-214 demotes two
   servers), etcd health on every member, and that `ip -4 addr` on phobos shows
   only 192.168.1.236.

phobos is in `backup.clients` from the start (every fabricator must be, for
its etcd snapshots): after `clan vars generate phobos`, run
`nix run .#borg-nas-authorized-keys`, copy the result to the NAS as
`authorized_keys` and restart the borg-nas container, before phobos's first
backup at 00:50 or 12:50. It stays out of the offsite monitoring
`scrapeSources` (`modules/cartographa/_offsite-monitoring.nix`): that list
admits the nodes whose pods scrape the controllers, and phobos is tainted.

### Forgejo Actions runners

Every CI job runs in a throwaway one-job microVM slot
(`modules/rites/forgejo-runner-ephemeral.nix`, inventory in
`modules/rites/_ci-slots.nix`). No persistent runner exists any more, on a
host or in a long-lived guest (HOM-32 PR 14). The slots:

| Slot | Host | Class | Labels |
|---|---|---|---|
| `ryza-eph-1` | Ryza | std: 2 vCPU, 4 GiB, 3 h | `nix` (all three pools) |
| `ryza-eph-2` | Ryza | std: 2 vCPU, 8 GiB, 3 h | `nix` (all three pools) + `nix-planner` |
| `terra-eph-1`, `luna-eph-1`, `sol-eph-1` | each node | large: 2 vCPU, `nodeMemory` (Luna 3 GiB, else 4), 6 h | `nix`, `nix-machines`, `nix-kvm`; `nix`, `nix-kvm` for `noosphere-org` |

The dispatchers run on Cerberus. For each queued job one of them registers
an ephemeral runner, boots a slot with that runner's single-use token, and
deletes the row once the job ends. Both forges' **Actions → Runners** lists
therefore show only `eph-<digest>-<slot>-<rand>` rows, at most one per busy
slot. A row with any other name is a leftover persistent runner: delete it
(see "Retire the persistent runners" below). There is no registration step
and no per-machine runner var.

**Only `nix`, `nix-machines`, `nix-kvm` and `nix-planner` are served**
(HOM-32 PR 16 dropped the `nix-vm` and `nix-eph` aliases; HOM-215 added
`nix-planner`). A job on any other label, `nix-vm` and `nix-eph` included,
is never dispatched: no runner and no pool has the label, so it shows
*waiting* until Forgejo's `cancel_abandoned_jobs` cancels it after 24 h.
Move such a workflow to `runs-on: nix`. Only the gate-off pilot
(`takeover = false`, "Ryza one-job pilot") still uses `nix-eph`.
`nix-planner` is served only by `ryza-eph-2` (the 8 GiB slot): it is for the
Machines workflow's build-only `plan` job, which `nix eval`s the fleet.

`nix-kvm` is for jobs that boot NixOS VM tests (`ci-vm` in
rust-app-template and nopresh). Only the node slots serve it: they run on bare metal, so the
test VM is one nesting level below the slot, while on Ryza (a VM on titan)
it is two and the test driver timed out waiting for the guest shell
(HOM-67). A `nix-kvm` job waits while all three node slots are busy.

**Every slot carrying a label must be able to run every job on it.** Forgejo
hands a job to whichever runner with the label asks first, a std slot on Ryza
or a large node slot. That is why the slot PATH is one shared list
(`modules/rites/_ci-toolset.nix`) and the slot module asserts it.

A node's CI memory is `services.imperium.forgejoEphemeral.nodeMemory`
(`modules/taghmata/node.nix`). kubelet's `system-reserved` holds it back
whether or not the node's slot is enabled, so toggling `slotsEnabled` never
restarts rke2. Changing the amount does: roll that out one etcd member at a
time.

For the Forgejo admin CLI on Cerberus, `ssh root@<cerberus> forgejo-admin
forgejo-cli ...` runs `forgejo` as the service user with the service's work
dir, custom dir and DB password (`machines/cerberus/forgejo.nix`).

#### Machines workflow (`nix-machines` + `nix-planner`)

On `forge.ugalabugala.org`, the Machines workflow runs `update` (lock and
render) and `build` on `nix-machines`. A master push or build-only dispatch
uses `plan` on `nix-planner` (HOM-215) instead of `update`. Only the large
slots on Terra, Luna and Sol serve `nix-machines`, on both forges; only
Ryza's 8 GiB `ryza-eph-2` serves `nix-planner`. The large slot class and
Forgejo ceilings are six hours; the build job is capped at 350 minutes.
On master pushes, `rituals/machines-to-build.sh` evaluates every machine's
toplevel one at a time, in a Nix store kept in memory (no .drv writes), in
the slot's 8 GiB. The workstations' evaluation has to build something, so it
falls back to the real store. Two at a time was tried and swapped the guest
(no faster); the `parallel` variable in the script records the measurements.
A plan took roughly 25-35 min before the store in memory (2026-12-30). The std
class's three hours cover its 120-minute limit. `forge.noosphere.uk` runs in
the taghmata cluster and already has the six-hour ceiling.

`targets` then hands the list to `build`. It exists because Forgejo 17 skips a
job whose matrix names a skipped job, and one of `plan` and `update` always is.
**A green run doesn't prove that anything was built:** look for `Build <machine>`
jobs, or for "cached: skip" in the plan's log. From 2026-12-23 to 2026-12-30
every run was green and built nothing.

After a scheduled update, **Forgejo takeover fixtures** checks the same
candidate SHA as the build matrix. The scheduled planner requires the
exported fixture names to match `rituals/machines-takeover-checks.json`.
One `nix-planner` guest runs the checks serially in separate Nix processes;
the job summary records peak RSS against a 5 GiB per-check limit. A
master push needing that guest waits while the fixture job holds it.
Manual dispatch and push runs do not run the fixtures. Before merging
the scheduled lock bump, look for a successful fixture job in the same
Machines run; the update failure notification does not cover this job.
To investigate locally, build the exact failed check, for example
`nix build --no-link .#checks.x86_64-linux.forgejo-ephemeral-takeover-ryza-two`.

**Rollout (operator only, HOM-32 PR 11; historical: it ran on the host
runners that PR 14 retired):**

Deploy Luna, Sol and Terra from the PR branch **before merging** so the
new label is ready when the workflow switches. If already merged, deploy
from `master`. Either way, finish the node deploys before the next Machines
cron (for this rollout, 2026-11-28 at 04:00 UTC). Without a matching runner,
jobs wait; Forgejo's `cancel_abandoned_jobs` cancels jobs waiting over 24 hours.

1. On `forge.ugalabugala.org`, check `manjo/omnissiah` → Settings → Actions
   → Secrets and `manjo`'s user Settings → Actions → Secrets. Delete
   `NCPS_NETRC` and `NCPS_SIGNING_KEY` from both scopes if present, and leave
   them unset. PR 15 rotates both credentials to cover any past exposure
   ([Rotate the CI keys](#rotate-the-ci-keys-hom-32-pr-15-operator-only)).
2. Deploy Luna, Sol and Terra in that order, following the
   [one-node-at-a-time rule](#the-taghmata-cluster-roles). On those nodes,
   this PR changes only the runner units, but the live generation can
   differ. From the checkout of the revision to deploy, run this in Bash
   for each node (change `node` for the next one):

   ```bash
   node=luna
   flake="git+file://$PWD?rev=$(git rev-parse HEAD)"
   toplevel=$(nix build --no-link --print-out-paths \
     "$flake#nixosConfigurations.$node.config.system.build.toplevel")
   target="root@$(nix eval --raw "$flake#lib.hosts.$node.ip")"

   links='
   set -eu
   for path in etc/systemd/system/rke2-server.service etc/systemd/system/rke2-agent.service etc/rancher/rke2/registries.yaml kernel; do
     printf "%s: " "$path"
     if [ "$path" = kernel ] || [ -L "$1/$path" ]; then
       readlink "$1/$path"
     else
       echo "(absent)"
     fi
   done'
   candidate=$(sh -s -- "$toplevel" <<<"$links") &&
     live=$(ssh "$target" sh -s -- /run/current-system <<<"$links") &&
     diff -u --label live --label candidate \
       <(printf '%s\n' "$live") <(printf '%s\n' "$candidate") &&
     echo "OK: RKE2 units and kernel match" ||
     echo "STOP: drift, or a generation could not be read"
   ```

   Only `OK: RKE2 units and kernel match` lets you switch as a runner-only
   change. On `STOP` with a diff, treat the switch as an RKE2 restart. On
   `STOP` without a diff, a read failed: fix that before switching.

   When both runner units are idle, stop them before switching so they
   cannot pick up another job:

   ```sh
   ssh "$target" systemctl stop forgejo-runner-ugalabugala forgejo-runner-noosphere &&
     clan machines update --flake "$flake" "$node"
   ```

   After the switch, check each unit separately and start it if needed:

   ```sh
   ssh "$target" '
     set -e
     for unit in forgejo-runner-ugalabugala forgejo-runner-noosphere; do
       systemctl is-active --quiet "$unit" || systemctl start "$unit"
       systemctl is-active "$unit"
       invocation=$(systemctl show --property=InvocationID --value "$unit")
       journalctl --no-pager "_SYSTEMD_INVOCATION_ID=$invocation" |
         grep -F "with labels: [nix nix-machines nix-kvm], ephemeral: false, declared successfully"
     done'
   ```

   Before moving to the next node, wait for `Ready` and healthy etcd on
   every endpoint. If rebooting for a kernel change, run these after the
   reboot. Stop the rollout if either check fails.

   ```sh
   kubectl --context default wait --for=condition=Ready "node/$node" --timeout=10m &&
     kubectl --context default -n kube-system exec "etcd-$node" -c etcd -- \
       etcdctl --endpoints=https://127.0.0.1:2379 \
       --cacert=/var/lib/rancher/rke2/server/tls/etcd/server-ca.crt \
       --cert=/var/lib/rancher/rke2/server/tls/etcd/server-client.crt \
       --key=/var/lib/rancher/rke2/server/tls/etcd/server-client.key \
       endpoint health --cluster
   ```
3. Deploy Cerberus (`clan machines update --flake "$flake" cerberus`) for the
   Forgejo setting. Leave its host runners disabled. This restarts
   `forgejo.service`; deploy when no Machines build is near its end.
   On Cerberus, check the live config:

   ```sh
   grep -A3 '^\[actions\]' /mnt/nas/git/custom/conf/app.ini
   ```

   Expect `ENDLESS_TASK_TIMEOUT = 6h` (spacing around `=` may vary).
4. In Actions → Runners on both forges, check that each of the three existing
   runner rows is online and lists `nix`, `nix-machines` and `nix-kvm`. On startup,
   forgejo-runner 13.2.1 declares the configured label names, and Forgejo 15
   writes them to the existing runner row. No re-registration was needed
   (the register helper, removed in PR 14, used `--keep-labels`). If a
   label is missing, fix the affected unit's config or connection error,
   restart it while idle, and recheck the row.
   If deploying from the PR branch, merge the PR after this check passes.
5. On `forge.ugalabugala.org`, open `manjo/omnissiah` → Actions → Machines
   and dispatch on `master` with `machines: cerberus` and `update: no`.
   Check that the build ran on Terra, Luna or Sol and **Confirm the
   closure is in ncps** logged HTTP 200 for the toplevel's `.narinfo`.
   `update: no` plans and builds only; it neither updates inputs nor renders.

A trusted slot's Nix daemon signs and uploads builds via its post-build
hook (`modules/rites/_forgejo-ephemeral-trusted.nix`). PR 14 removed the
workflow's `nix copy` fallback: keep `NCPS_NETRC` and `NCPS_SIGNING_KEY`
unset as Actions secrets.

#### Machines pull requests

`manjo/omnissiah`'s `master` is protected (tofunix,
`_tofunix/scriptorium/forge-cerberus.nix`): only manjo pushes or merges
there. The HOM-32 dispatcher trusts the repository's runs (ncps uploads,
the closure check) only under such a rule. Forgejo also refuses every force
push to a protected branch, manjo's included.

The Machines workflow never pushes `master`. A scheduled run or
`update: yes` checks the candidate lock for backwards inputs, regenerates
CRD options and renders prod before opening or updating its one AGit pull
request (topic `ci-flake-update`). No lock change means no PR. A failed
update sends an alert to `homelab-alerts` and does not publish an incomplete
candidate. If the chart bump is incompatible, put the input bump, source
fix and render in a manual PR. Machine builds use the final published SHA;
wait for them before merging if you need warm closures in ncps.
The AGit push is made by **ci-bot**, an account with read access to
omnissiah only. The Actions token can't open an AGit pull request in
Forgejo 15 (AGit looks the pusher up as a user row, and the Actions user has
none), and a writer would make every run untrusted.

ci-bot is **not restricted** (2026-12-13), so its pull request runs can be
approved once for good: on a ci-bot pull request's run, click **Approve
always** (web UI only; Forgejo 15 ignores it for restricted users). The row
is pruned after 90 days without a ci-bot run, after which the next run asks
again. The runs stay untrusted AGit runs: no secrets, a read-only token,
though the repository's Actions *variables* are visible to them.

tofunix creates ci-bot, its read grant, its PAT (`write:repository`, minted
by logging in as ci-bot) and the repository's `CI_PUSH_TOKEN` secret. No
PAT is made by hand. Once:

1. `clan vars generate terra --generator tofunix-ci-bot-forgejo-password`,
   then commit and push the var.
2. `nix run .#tofunix -- apply -target=gitea_user.ci-bot`: the provider that
   mints the PAT logs in as ci-bot while it is configured, so the account
   has to exist before any full plan.
3. `nix run .#tofunix -- plan`, review (the branch rule, the read grant, the
   token and the secret), apply.
4. Dispatch Machines on `master` with `update: yes` and `machines: cerberus`.
   Check that a `chore(flake): update inputs` pull request by ci-bot appears
   (if any input moved) and that the build checked out its commit.

Without `CI_PUSH_TOKEN` the workflow warns, opens no pull request and builds
`master`. To rotate the PAT: `nix run .#tofunix -- apply
-replace=gitea_token.ci-bot-omnissiah`.

**Don't regenerate the password var on its own.** The account keeps its
password (`ignore_changes`), and the minting provider logs in on **every**
tofunix plan, so a var that no longer matches breaks every plan of the
project (Pocket ID, both forges), not just this one. To rotate it,
set the new password on the account first (Site Administration → User
Accounts → ci-bot), or regenerate and apply
`-replace=gitea_user.ci-bot -replace=gitea_token.ci-bot-omnissiah` in one go.

AGit sets a pull request's title and description only when it creates it.
A later run's force-push replaces the commits of a pull request still open,
but the manifests pull request keeps its first run's summary of apps and
charts: read the commits, not the description.

Both pull requests trigger the Secret scan workflow (below). ci-bot is a
restricted account, which Forgejo never trusts with pull request runs, so
click **Approve** on each run (every force-push makes a new one).

#### Advisory bot

**advisory-bot** opens rust-app-template's nightly advisory pull requests
from its own fork (rust-app-template RT-122, `advisories.yaml`). It is
managed like ci-bot: tofunix holds the account, its read grant on the
template, its fork, and its PAT (`write:repository` and `read:user`, the
scopes `advisories.yaml` asks for), minted by logging in as advisory-bot
with the `tofunix-advisory-bot-forgejo-password` var and written straight
into the template's `ADVISORY_PR_TOKEN` secret. No PAT is made by hand.
To rotate the PAT: `nix run .#tofunix -- apply
-replace=gitea_token.advisory-bot-rust-app-template`. The rule for ci-bot's
password var applies here too: never regenerate it on its own.

The account predates this (made by hand, user id 3, with a hand-made PAT in
the old `tofunix-advisory-bot-forgejo` var), so taking it over is an
import, once, before any full plan. The `advisory` provider logs in with
the password on every plan, so the account's password must match the var
first:

1. `clan vars generate terra --generator tofunix-advisory-bot-forgejo-password`,
   then commit the var.
2. Set advisory-bot's password to it: **Site Administration → User
   Accounts → advisory-bot → Edit**, with **Require user to change
   password** off. Decrypt it only to paste it:

   ```sh
   sops decrypt --input-type yaml --extract '["password"]' \
     vars/shared/tofunix-advisory-bot-forgejo-password/tofunix-advisory-bot-forgejo-password/value
   ```
3. `nix run .#tofunix -- import gitea_user.advisory-bot 3`.
4. `nix run .#tofunix -- plan`. Expect `gitea_user.advisory-bot` updated
   in place (only attributes that differ from how it was made, such as its
   email or `max_repo_creation`), `gitea_token.advisory-bot-rust-app-template`
   created, and `ADVISORY_PR_TOKEN` updated. The fork must stay unchanged:
   it moves from the PAT to the password login under the same provider.
   Apply.
5. Sign in as advisory-bot and delete the old hand-made PAT under
   **Settings → Applications**; keep `rust-app-template-advisories`. Then
   `git rm -r vars/shared/tofunix-advisory-bot-forgejo` and commit.
6. Dispatch rust-app-template's `advisories` workflow and check that its
   pull request step authenticates (it fails naming the token if not).

##### Advisory bot for auspex

`manjo/auspex` on forge.noosphere.uk has an **advisory-bot** of its own there
(`_tofunix/scriptorium/auspex-advisory-bot.nix`, auspex ADR 0023): the account,
read on auspex, a fork, and a token (`write:repository`, `read:user`) written to
auspex's `ADVISORY_PR_TOKEN` secret. Nothing exists until the var does. Setup:

1. See whether auspex already has a secret `ADVISORY_PR_TOKEN` (**Settings →
   Actions → Secrets**). Applying replaces its value. Find out whose token it was
   and revoke that one afterwards.
2. `clan vars generate terra --generator tofunix-advisory-bot-noosphere-password`,
   then push.
3. `nix run .#tofunix -- apply -target=gitea_user.advisory_bot_noosphere`: the
   provider logs in as the bot, so the account must exist before a full plan.
4. `nix run .#tofunix -- plan`, then apply: a collaborator, a fork, a token and a
   secret are created.
5. Check that `https://forge.noosphere.uk/advisory-bot/auspex` has no Actions tab.
   If it has, turn Actions off in the fork's settings, signed in as the bot.
6. Dispatch auspex's `advisories` workflow. The token is used only when there is a
   fix to propose, so a green run without one doesn't prove it works.

The bot's pull requests wait for **Approve** before CI runs. The token has no
expiry (the API offers none); rotate it with `nix run .#tofunix -- apply
-replace=gitea_token.advisory-bot-auspex`.

#### Renovate

[Renovate](https://docs.renovatebot.com/) runs on ryza
(`machines/ryza/renovate.nix`, the nixpkgs `services.renovate` module) every
Sunday at 22:00 and proposes dependency updates for `manjo/rust-app-template`
as **renovate-bot**. All its configuration is there; the template has no
`renovate.json` and gets no onboarding PR.

**Design: Renovate works in its own fork.** renovate-bot owns a fork,
`renovate-bot/rust-app-template`, and only **reads** the template. Renovate
runs against the fork: its `renovate/*` branches, its pull requests and the
Dependency Dashboard issue all live there. `renovate-mirror`
(`modules/rites/renovate-mirror/`, stdlib Go) then mirrors each of those pull
requests to the template as a cross-repository pull request (head
`renovate-bot:renovate/…`, base `master`), so you review and merge them where
you always do. Why not let the bot write the template: a writer outside
`trust.users` would make every template run untrusted, and on Forgejo 15 a
plain writer can rename `master` through the API, push to anyone's pull
request branch and create any tag ([Precondition for
`trust.repos`](#trusted-nix-eph-jobs-hom-31-opt-in)). A fork pull request
can't put code into a trusted run: its runs are fork runs (untrusted, no
upload credentials), and only your merge reaches `master`. Nobody but you
writes the template.

One run, in order:

1. `renovate-token mint` (ExecStartPre, as root): logs in as renovate-bot with
   the password from the shared `renovate-bot` var, deletes leftover
   `renovate-<digits>` tokens, and creates this run's token
   (`write:repository`, `write:issue`, `read:user`, `read:organization`; see
   the comment in renovate.nix for what needs which). It hands the token to
   the unit's user as a 0400 file; the password never enters the unit's
   sandbox, so Renovate, cargo, git and the mirror only ever hold the token.
2. `renovate-mirror prepare`: checks that the fork is renovate-bot's own fork
   of the template, switches the fork's Actions (so its pushes queue no CI),
   wiki, projects, packages and releases off, and fast-forwards its `master`
   to the template's with Forgejo's `sync_fork`. A fork `master` that diverged
   is an error, never forced.
3. Renovate on the fork (`forkProcessing = "enabled"`). With
   `exitCodeForErrors`, a repository run that ends in a known error (say
   `Lock file error - aborting`, which opens no pull request at all) exits
   non-zero; the mirror step still runs, then the unit fails with that code
   (`renovate exited with status N`). Without it Renovate exited 0 and the
   2026-12-06 run failed silently.
4. `renovate-mirror mirror`: opens an upstream pull request for each new fork
   pull request, keeps title and body in step, and closes the upstream one
   when the fork's pull request or branch is gone. It touches only upstream
   pull requests it opened (renovate-bot, from its fork's `renovate/*`
   branches, into `master`) and pushes nothing. The first line of each one's
   body is a hidden `<!-- renovate-mirror fork-pr=N head=SHA -->` marker: it
   ties the upstream pull request to one fork pull request and the head it last
   mirrored, because Renovate reuses branch names and titles (a group pull
   request has the same ones every week). Leave it in place.
   **An artifact problem holds the upstream pull request:** when Renovate's
   own "⚠️ Artifact update problem" comment is on the fork pull request (a
   failed `postUpgradeTasks` render, a lock file left behind), the upstream
   title gets a `WIP: ` prefix, so Forgejo refuses the merge, and the body
   quotes the comment above the fork's text. Renovate deletes the comment once
   its artifacts succeed (it retries when the branch needs an update, or on
   the fork's retry checkbox), and the next run drops the prefix. Only
   renovate-bot's comments count. Before this, the comment stayed on the fork
   and the omnissiah pull request looked like a plain bump: #510, a searxng tag
   without its render, was merged and turned master's nixidyChecks red (#516). If someone else
   already has an open pull request from `renovate-bot:<branch>`, Forgejo
   refuses a second one; the mirror logs a WARNING, skips that branch,
   finishes the others, and then fails the run with a line naming the branch
   and the blocking pull request (close theirs to let it open its own). Known
   edge: if an open fork pull request loses its branch for one run and gets it
   back by the next, the mirror reads its own close of the upstream copy as
   your decline and closes the fork pull request; Renovate does not normally
   do that. To undo it, delete the marker line from that closed upstream
   pull request, then reopen the fork pull request.
5. `renovate-token revoke` (ExecStopPost, as root, after success or failure):
   deletes every `renovate-<digits>` token. It keeps going past a failed
   DELETE and counts a 404 as done; the unit fails if any DELETE failed.

A failed step fails the unit, and `RenovateRunFailed`
(`modules/taghmata/nixidy/apps/augur/prometheus-stack/renovate-alerts.nix`)
sends it to the phone. `journalctl -u renovate` says which step.

**Working with its pull requests.** Review and merge in the template as
usual. Each run of a mirrored pull request is a fork run: click **Approve**
(renovate-bot is restricted, and Forgejo never trusts restricted users with
pull request runs; every force-push makes a new run). Closing one without
merging also closes that fork pull request on the next run, so Renovate
treats that update as declined; a later fork pull request on the same branch
and title is a new one and gets mirrored again. After a merge, the next run's sync brings the
change to the fork and Renovate closes its own pull request. Renovate's
checkboxes (rebase, retry) and the Dependency Dashboard work in the fork, not
in the template's copy. Never schedule "merge when checks succeed" on them:
Renovate force-pushes its branches.

**What it updates (phase 1).**

- Cargo: the workspace's `Cargo.toml`s and `Cargo.lock`, majors included.
  All non-breaking updates share one pull request (`renovate/cargo-non-breaking`);
  every breaking one (a major, or a minor below 1.0) gets its own, except
  crates released together (opentelemetry, sea-orm, icu4x, rand), which
  share one per family. Only releases at least 14 days old go in
  (`minimumReleaseAge`). A dry run on 2026-12-06 planned 13 branches: the
  group (58 updates) and 12 breaking ones. A breaking bump that needs a
  code change (say a removed crate feature) still gets its pull request,
  with Renovate's lock file error in the body: fix it on top by hand.
- The Forgejo workflows' `uses:` pins (`.forgejo/workflows`), all in one pull
  request. These lookups go to github.com with the read-only
  `renovate-github-token` var (see renovate.nix); without it Renovate skips
  them and says so in its log ("GitHub token is required for some
  dependencies").

**What it leaves alone.**

- omnissiah's flake inputs and nixhelm charts: machines.yml's flake.lock
  pull request. The template's security fixes: its nightly advisories run.
- `nix/deps-base/**` (the frozen dependency layer, ADR 0025, rebased by
  policy), `templates/**` (what `cli new` renders), and the CLI's fixtures
  (`tools/cli/archetypes-deps/**`, `tools/xtask/fixtures/**`).
- The wasm-bindgen family (wasm-bindgen, js-sys, web-sys,
  wasm-bindgen-futures): bump it by hand, together with the template's
  `wasm-bindgen-cli_0_2_<n>` alias (`nix/web.nix`, `nix/pipeline/pipeline.nix`),
  using `cargo update -p wasm-bindgen -p js-sys -p web-sys -p wasm-bindgen-futures`.
  Its crates pin each other exactly, so Renovate's one-crate-at-a-time lock
  update always fails on them.
- Gradle (`libs.versions.toml`): a catalog bump makes `gradle-deps.json`
  stale and ci-android fail, so it waits for a lock refresh Renovate can run.
  Every other manager (nix, npm, …) is off too.

**Budget.** Every pull request is a full template CI run, so: branches only in
the Sunday-night window (`schedule`), at most 3 open pull requests and 3 new
ones an hour, rebases only on conflicts, no automerge. The rest waits in the
fork's Dependency Dashboard, where ticking an update's box creates it on the
next run. To run it now: `sudo systemctl start renovate` on ryza. Outside the
window that run only refreshes the dashboard and makes what was ticked there.

**Rollout (manjo).**

1. `clan vars generate ryza --generator renovate-bot`, commit the var.
2. `nix run .#tofunix -- apply -target=gitea_user.renovate-bot`: the
   provider that makes the fork logs in as renovate-bot, so the account has
   to exist before any full plan.
3. `nix run .#tofunix -- plan`: expect the read grant on rust-app-template
   and the fork `rust-app-template-renovate-bot`. Apply.
4. Deploy **ryza**, `sudo systemctl start renovate`, and check the journal
   for `renovate-token: minted renovate-…`, `switched … off`, the fork's
   Dependency Dashboard issue, `opened manjo/rust-app-template#…` (only inside
   the schedule window, or for what you ticked), and `deleted token …` at the
   end. Approve the first mirrored pull request's run.

**Omnissiah (off by default).** The existing timer only processes the
template until `services.imperium.renovateOmnissiah.enable` is set on ryza.
The same restricted bot owns `renovate-bot/omnissiah`; its read grant and fork
are managed by tofunix. Start with `phase = "pilot"`; `"images"` adds the
remaining allowed images and workflow pins, and `"tofu"` also offers provider
updates. vLLM needs a tested numeric tag before it is eligible. ryza runs
`"images"` (HOM-348): at most two open pull requests, majors only after a tick
on the fork's Dependency Dashboard.

The artifact VM has 15 minutes. The client waits up to 17 minutes, leaving
time for the broker's disk setup and transfers; Renovate gives the command
20 minutes, including the client-side snapshot and output import. These
limits apply only to omnissiah.

The worker substitutes Helm chart FODs (and fetched manifest YAML) read-only
from `ncps.noosphere.uk` (falling back to `cache.nixos.org`) instead of
fetching upstream chart repositories directly; its egress proxy only allows
`flake.lock` sources, substituters, and OpenTofu provider hosts. Right after a
`flake.lock` update that moves a Helm chart (before trusted master CI finishes
uploading the new chart FOD to `ncps`), an omnissiah render task fails loudly
with an `ncps`-missing error rather than opening a PR with stale manifests;
wait for master CI to populate `ncps` and retry (or let the next weekly run
succeed).

**Omnissiah fork setup (manjo).** The pinned `gitea_fork` resource has no
Actions setting. Immediately after applying the fork, **before any sync,
push, or dry run**, turn Actions off on `renovate-bot/omnissiah`. This API
call prompts for the existing bot password; it does not put it in argv:

```sh
fork_api=https://forge.ugalabugala.org/api/v1/repos/renovate-bot/omnissiah
curl -q --fail-with-body --silent --show-error --user renovate-bot \
  --request PATCH --json '{"has_actions":false}' "$fork_api" |
  jq -e '.full_name == "renovate-bot/omnissiah" and .has_actions == false'
curl -q --fail-with-body --silent --show-error "$fork_api" |
  jq -e '.full_name == "renovate-bot/omnissiah" and .has_actions == false'
```

Both checks must print `true`. If unsure, sign in as the fork owner and
confirm **Enable Repository Actions** is off in repository settings.
Cancel any already-queued fork runs before continuing. Only then sync
the fork; subsequent live `renovate-mirror prepare` calls enforce this
setting before their own syncs.

**Omnissiah dry run (manjo).** With Actions verified off and the fork synced,
enable the pilot on ryza with `services.renovate.schedule = lib.mkForce null`.
Stop `renovate.timer` and make sure no run is active before installing the
temporary drop-in. The enabled unit sends `--dry-run=full` to
Renovate with only the omnissiah config: no template run, fork preparation,
or PR mirroring. The real unit still mints and revokes its temporary PAT.

```sh
sudo install -d /run/systemd/system/renovate.service.d
sudo tee /run/systemd/system/renovate.service.d/90-omnissiah-dry-run.conf >/dev/null <<'EOF'
[Service]
Environment=LOG_LEVEL=debug RENOVATE_DRY_RUN=full 'RENOVATE_CONFIG={"schedule":["at any time"]}'
EOF
sudo systemctl daemon-reload
sudo systemctl start renovate.service
sudo journalctl -u renovate.service -n 200 --no-pager
```

`schedule` must go through the quoted JSON, not `RENOVATE_SCHEDULE`. Check
planned updates, skips, and artifact errors. Remove just this drop-in, run
`systemctl daemon-reload`, and `systemctl reset-failed renovate.service` if
needed. Restore the normal timer only when ready for real PRs (or redeploy
with the omnissiah option off). Approve each new mirrored PR run and check
the secret scan and dependency checks before merging.

**Rotation.** The `renovate` tofunix provider logs in with the password on
every plan, so the account and the var must change together:

1. `clan vars generate ryza --generator renovate-bot --regenerate`, commit.
2. Set the new password on the account before any plan: Site
   Administration → User Accounts → renovate-bot → Edit, **Require user to
   change password** off, the value from `sops decrypt --input-type yaml
   --extract '["password"]' vars/shared/renovate-bot/renovate-bot/value`.
3. While there, purge what a password holder could have left: the account's
   access tokens (Settings → Applications, all of them; a run makes its own),
   its SSH and GPG keys, and its authorized OAuth2 applications. `mint` warns
   in the journal about any token it didn't make.
4. Deploy ryza.

**Removal.** To stop only omnissiah, disable `renovateOmnissiah` on ryza and
leave its fork and Dashboard in place. To retire the bot, drop the import
from `machines/ryza/configuration.nix` and deploy ryza. The forks have
`prevent_destroy`: delete them in the UI and remove each enrolled address
(`gitea_fork.rust-app-template-renovate-bot` and
`gitea_fork.omnissiah-renovate-bot`) with `nix run .#tofunix -- state rm`
before removing the shared var, account, and read grants.

#### Secret scanning

`nix run .#secret-scan` (modules/rites/secret-scan.nix) runs gitleaks with
the repository's rules (`.gitleaks.toml`) and checks what gitleaks can't
express:

- every clan var `secret` (and `sops/secrets/*/secret`) is sops JSON with an
  encrypted value and a MAC;
- every SopsSecret, in the manifests or in a var's `value`, has only
  encrypted values;
- every plaintext `kind: Secret` that a chart renders into the committed
  manifests is listed, with its key names, in
  `modules/rites/_secret-scan-reviewed.json`. A new one, or a new key in one,
  fails until someone reads the decoded values and lists it, or moves it to
  a SopsSecret.

It runs in three places:

- **Pull requests and master pushes:** `.forgejo/workflows/secret-scan.yml`
  scans exactly the new commits (`secret-scan range <base> <head>`), so a
  secret added and deleted again inside a pull request still fails. A red
  scan on a master push sends an ntfy alert, because nothing server-side can
  refuse a direct push. Forgejo's merge of a pull request is not scanned
  again on push (its commits are the pull request's, already scanned), and a
  daily scheduled run scans everything master gained in the last 50 hours,
  which catches secrets from a force-merge past a red or unapproved scan.
  The same PR job runs the dependency checks on the merge of the event's
  base and head. A changed `flake.lock` must agree with the generated CRD
  options and committed prod manifests. Changed root revisions must advance.
  A backward nested pin is a warning only when its owning root advanced or
  stayed unchanged. A direct master push with a changed lock reruns these
  checks and alerts on failure.
- **Merge gate:** `Secret scan / scan (pull_request)` is a required check on
  master's branch rule (forge-cerberus.nix `status_check_patterns`). It
  gates pull request merges only. It never gates direct pushes, the owner
  can force-merge past it, and the HOM-32 trust check ignores it. Refresh
  the PR and rerun checks if master has moved and can affect its lock or
  render; branch protection does not require the head to be current.
- **Locally:** the devshell installs a `pre-push` hook in the common git dir
  (every worktree) that scans what the push sends. On an AGit push to master
  (`refs/for/master`, or `refs/for/master/<topic>`) it checks the lock that
  merging the push into current master would land, as the PR job does, so
  a stale branch is judged on its own lock edits. On
  a direct master push it checks both ancestry and render, and on failure
  prints the fix ([Bumping the flake by hand](#bumping-the-flake-by-hand);
  `flake-bump` makes a bump that passes the first time). Missing or
  shallow history is fetched from the push target into a temporary object
  store; the clone's objects, refs and shallow boundary are never changed.
  The store is removed on exit, Ctrl-C or SIGTERM included, and the push URL
  is passed to each Git command, never written to disk. Each fetch from the
  push target has a 30-second limit.
  Skip one push with
  `SECRET_SCAN_SKIP=1 git push …` or `--no-verify`. Skip installing the hook
  with `SECRET_SCAN_NO_HOOK=1`. A pre-existing hook that isn't ours is left
  alone.

Use `nix run .#flake-ancestry -- [--merge] [--remote <remote>] <base> <candidate>`
to check a lock change before pushing. `--merge` checks the merge of the
candidate into base. `--remote` names a remote or URL to fetch missing or
deeper history from, into a temporary store. Revisions are compared with
the GitHub compare API. When it is rate-limited or unavailable, and for
other forges, a commit-only Git fetch negotiates one revision as common and
fetches the other, so the transfer is the size of the move, not of the
repository. For an intentional rollback, divergence or source change,
add an exact commit trailer to the incoming range:
`Flake-Ancestry-Exception: <input/path> <old-source>@<old-rev> <new-source>@<new-rev> <reason>`.
Use the pin tokens reported by the checker, including any content fingerprint
and `@-` for a missing revision. This is not a way to bypass a failed ancestry
lookup. With the GitHub API rate-limited, the Git fallback cannot decide a
very large move, such as one stable nixpkgs release to the next, within its
budget (64 MiB, 30 seconds). The checker reports it as unproven: re-run once
the API answers again (the unauthenticated limit resets within an hour).
If a shallow clone cannot read the incoming trailer range, pass `--remote`,
or fetch more history and retry.

`checks.secret-scan` scans the tree and runs a self-test: every rule must
fire on secrets generated at build time, and the allowlisted shapes must
stay quiet. Other commands: `secret-scan tree`, `secret-scan history
report.json` (the whole history, gitleaks only).

Output is redacted: rule, file, line, commit, never the value. On a
finding:

1. A real secret: rotate it first. History isn't rewritten (the repository
   is public), so removing the commit doesn't help.
2. A false positive on one line: add a `gitleaks:allow` comment there.
3. A false positive in a shape that recurs: add a narrow allowlist to
   `.gitleaks.toml` (a whole-line or exact-shape regex, never a directory).
4. A false positive or rotated secret in history: add its fingerprint
   (`commit:file:rule:line`, from `gitleaks --report-format json`) to
   `.gitleaksignore`, with the reason.

The scanner reads its config from the commit it scans, so a pull request
can loosen it. The scan warns when one does: review those files like code.
The full-history triage of 2026-12-03 found nothing still live. The rotated
values it found are listed in `.gitleaksignore`.

#### Manifest diff comment (HOM-81)

Each pull request that changes the rendered manifests gets one comment: the
apps touched, how many resources each adds, removes and changes, and a
collapsed diff per app. Above that it lists removals that delete data or a
namespace (PVC, CNPG Cluster, GarageBucket, GarageKey, Namespace) and any
change to CRDs, Namespaces, PVCs, RBAC, Secrets and SopsSecrets. A later push
edits the same comment. A pull request without manifest changes gets none, or
has its earlier one edited to say so.

It is a step of the Secret scan job, after a clean scan, and it can't fail
that job: a problem is a warning in the log, and the same text is in the
run's job summary. The tool is `modules/rites/manifest-diff`. It compares the
committed renders with git, from the merge base to the head, and renders
nothing itself; whether the render matches the sources is the dependency
checks' business. To see what it would say:

```sh
nix run .#manifest-diff -- -base origin/master -head HEAD
```

For a Secret or SopsSecret, and for any file it can't read as a plain
manifest, it shows names only. Long diffs are cut, with a note; the summary
is cut only if it alone doesn't fit.

**Token.** The run's automatic token, and nothing to create or rotate.
Forgejo 17.0.5 gives an AGit or fork pull request's run a read-only one. Like
any reader's, it can add a comment, and it can edit comments posted by
`forgejo-actions`; it can't push, merge, label or read secrets. A run for a
branch of this repository gets a token that can write the repository, so the
step doesn't use it there and only the job summary has the text. It must stay
a `pull_request` step: `pull_request_target` and `issue_comment` would run
with secrets for anyone's pull request.

**Don't treat the comment as proof.** The workflow and the tool come from the
pull request's own commit, so its author can make the comment say anything,
and a run can edit `forgejo-actions` comments on other pull requests too. For
someone else's pull request that touches `.forgejo/workflows` or
`modules/rites/manifest-diff`, read the Files changed tab.

**Turn it off:** repository Settings → Actions → Variables, add
`MANIFEST_DIFF` with the value `off`. Delete the variable to turn it on again.

#### Package changes comment (HOM-80)

The flake update pull request (Machines workflow, topic `ci-flake-update`) gets
one comment that says what changes on each machine: version changes, added and
removed packages, and the size. The important ones (kernel, NVIDIA, RKE2,
databases, …) are at the top; the rest is collapsed.

The job is `packages` in `machines.yml`, after the builds. The tool is
`closure-diff`, in `modules/rites/manifest-diff`. It evaluates each machine at
both commits and asks ncps what is in the two systems, so it downloads and
builds nothing. "not compared" means that ncps lacks one of them: the build
failed, or master's own build never ran. A failed job blocks nothing.

Ordinary pull requests don't get it, because CI doesn't build their machines.
To compare two commits whose machines are in ncps (full hashes):

```sh
$(nix build --no-link --print-out-paths .#manifest-diff)/bin/closure-diff \
  -base <old> -head <new> -machines '["cerberus","luna"]'
```

**Token.** Only the step that posts gets the run's automatic token. That step
evaluates nothing, and the tool comes from master, not from the update.

#### Forge write-access audit

`forge-collab-audit` (modules/rites/forge-collab-audit) runs against the
forge and lists every account that can write to a repository it does not
own, then exits 1 when one of them is not expected:

- collaborators at write or above (write, admin, owner);
- organisation teams that grant write, owners teams included, counting the
  per-unit `units_map` grants too;
- site administrators, who are admin on every repository.

The unit exits 1 and stays failed until the next run; the journal lists
each unexpected account as an `UNEXPECTED WRITER` line.

It exists because a plain code writer can rename a protected default branch:
the protection follows the rename and the writer can recreate the old name
unprotected. Nobody but manjo has write anywhere on the forge today — the
bots are read-only collaborators — and the audit keeps it that way.

It runs on cerberus, from a daily timer that also fires 5 minutes after
every boot and every deploy that changes it. It talks only to the forge on loopback, with
the unit's network restricted to localhost.

**Setup.** The token is manjo's (it must belong to a site administrator, or
it cannot see every repository), named `forge-collab-audit`, with the four
scopes `read:admin`, `read:organization`, `read:repository`, `read:user` and
nothing else. Store it with the clipboard, once:

```
wl-paste | clan vars set cerberus forge-collab-audit/token
```

It reaches the unit through `LoadCredential` only. A revoked, expired or
under-scoped token fails the audit like an unexpected writer, so a broken
audit is never mistaken for a clean one.

**Alerts.** `ForgeWriteAuditFailed` pages when `forge-collab-audit.service`
is failed for 10 minutes; `ForgeWriteAuditStale` pages when the timer has
not fired for two days, so a stalled audit does not look clean.

**On an alert.** Run `journalctl -u forge-collab-audit` on cerberus. `UNEXPECTED
WRITER` lines name an account that can write somewhere it should not: remove
the grant, or add it to `allow` in `machines/cerberus/forge-collab-audit.nix`
if intended. An `audit failed:` line means the audit could not finish (a
revoked or expired token, or the forge was down). Re-check with `sudo
systemctl start forge-collab-audit`.

**The allow list.** An entry is either a bare login, allowed everywhere (and
as a site admin), or `owner/name:login`, allowed on that one repository. It
is the `allow` list in the module, passed as repeated `-allow` flags.

#### Workstations in Machines (nautili, HOM-46)

phalanx and enginseer install nautili and nautili-desktop. magos pins the
nautili flake as `git+ssh`, and CI has no SSH key (it must not get one), so
from #99 their checks were variants without nautili. That repository turns
out to be public, and so are the CLI (registry.npmjs.org) and the desktop app
(releases.nautili.ai). So omnissiah now has its own
`nautili = github:devzero-inc/nautili-harness-flake` input, and magos's
`nautili` follows it. CI, untrusted jobs and `nix flake check` fetch it
anonymously, and `checks.<machine>` is the real system again. The github:
tarball has the same narHash as the git+ssh checkout, so the store path and
the workstation toplevels did not change. The Machines cron moves the input
like any other root input.

**The token trap.** GitHub answers 403 to a fetch of a DevZero repository,
public or not, that carries a fine-grained PAT living longer than 366 days
(the enterprise's policy). That 403 is why magos went to SSH. Nix sends the
workstations' `github-token` var (modules/rites/github-token.nix) with every
github.com request, so that token must expire within 366 days:

1. Create a fine-grained PAT with "Public repositories (read-only)", no
   other permissions, and an expiry of at most 366 days.
2. `clan vars generate phalanx --generator github-token --regenerate`
   (shared: one prompt re-encrypts it for phalanx and enginseer). Check only
   the prefix and length of what was stored.
3. Deploy phalanx and enginseer, then on one of them run
   `nix flake prefetch --refresh github:devzero-inc/nautili-harness-flake`;
   it must not answer 403.
4. Put the token's expiry in the calendar: once it lapses, every github:
   fetch on the workstations fails until it is replaced.

Until then, a workstation still evaluates while the nautili source path is
in its store (it is the same path the git+ssh fetch made). A fresh fetch
there (after a GC, or `nix flake update nautili`) 403s, and so does any
github: fetch whose token is too long-lived; `--option access-tokens ""`
works around it for one command. CI sends no GitHub token, so it is not
affected.

**ncps.** CI now builds nautili, so its binaries (about 1.5 GB) are in ncps,
which anyone on the LAN or VPN and every CI job can read without
credentials. That is fine: nautili is a public product, and nothing in the
runtime closure is a source tree.

#### Ryza one-job pilot (`nix-eph`)

Ryza ships with one slot, `ryza-eph-1`, serving three pools on `nix-eph`:
`ugalabugala` (manjo/rust-app-template, repo ID 9), `noosphere-user`
(manjo/auspex and manjo/mushroom-farmer), and `noosphere-org`
(monolith-softworks, the full org queue). Each dispatcher boots its
assigned slot for one job handle. The guest gets that registration's
single-use token, UUID and job handle, plus the selected forge URL and
label. The job can read these files.
There is no dispatcher PAT or persistent runner secret in the guest.
The opt-in trust policy below delivers the signing key and ncps netrc
root-only, and the optional CI-only sccache key to the job user, only
after resolving an exact trusted run. The guest shares the
host Nix store read-only and can use ncps with public verification keys;
writable store and `/var` images are disposable.
Treat all host store contents as visible to the job; do not put plaintext
secrets in store paths.

The dispatcher only decides: Forgejo API calls, durable state, the trust
verdict. Every slot side effect goes through `slotctl`
(`modules/rites/forgejo-slotctl/`), either as a local child or through a
source-restricted SSH forced command. It handles systemd units, staged
runner credentials, disk images and the trust share on the slot host.
Each call names a slot and one verb (`observe`, `check-space`, `start`,
`stop`, `reset-failed`, `stop-support`, `stage`, `scrub`, `deliver`,
`withdraw`, `egress trusted`). The module fixes the paths in a per-host config
and binds it to the slotctl wrapper. slotctl has no option to point elsewhere,
and repeated or abbreviated options are refused, so a caller can only pick a
declared slot and a verb. Secrets travel on stdin.
The forced command is the fixed path `/etc/forgejo-slotctl/forced-command`, not
the wrapper's store path. The dispatcher multiplexes its SSH sessions, and sshd
keeps the command string a master authenticated with: with a store path, a
slot-host deploy did not reach sessions on an older master (they ran the old
slotctl and config until the dispatchers restarted). The `/etc` path always
resolves to the current wrapper. Masters bound to a store path from before
this change need one dispatcher restart.
- `scrub` refuses unless the VM is stopped, and it also clears the trust
  share.
- `deliver` refuses unless the slot delivers and its VM is `active` with no
  job queued.
- A refusal is one fixed code (for example `vm-not-running`). The dispatcher
  logs its own message for it, the same text as before; slotctl's output is
  never logged.

No persistent runner remains (HOM-32 PR 14), so no label reaches a
credential-bearing runner. Fork approvals stay manual until HOM-32 step 17:
review the entire workflow before approving a fork run.

**Enroll a local pilot pool (operator only, before remote cutover).**

1. Verify the upstream repo is public, owned by `manjo`, and note its numeric
   Forgejo repo ID (not the fork's ID). Create a dedicated PAT as `manjo` in
   Cerberus Forgejo: **Public only**, **`write:user` only** for plain dispatch.
   This permits GET `/user` and GET/POST/DELETE on `/user/actions/runners`
   and its subroutes as applicable; it is not runner-only authority (it can
   even add account SSH keys). See the
   [trusted module header](../modules/rites/_forgejo-ephemeral-trusted.nix) for
   the exact authority. Specific-repo PATs cannot carry `write:user`.
2. Configure the pool in the fleet module in
   `modules/rites/forgejo-runner-ephemeral.nix` (replace `9` only when
   enrolling a different public upstream). Trust policy is separate from dispatch:

   ```nix
   services.imperium.forgejoEphemeral.pools.ugalabugala = {
     forge = "ugalabugala";
     scope.user = "manjo";
     labels = [ "nix-eph" ];
     dispatch = [ 9 ];
     trust = {
       repos."9" = { owner = "manjo"; name = "rust-app-template"; };
       users = [ "manjo" ];
     };
   };
   ```

   `dispatch = "owner"` admits jobs from the pool owner's whole queue;
   use a nonempty list of positive upstream IDs to restrict it. A trusted
   repo must be in that list, and `trust.repos` needs `trust.users` (both
   asserted). Labels, dispatch and trust entries filter the dispatcher, not
   the PAT. With `trustedJobs` off the trust entries are inert; each
   dispatcher then logs `trust allowlist configured but trusted jobs are
   off` once per pool at startup. Every slot serves
   every pool, rotating across eligible pools and taking the smallest
   numerical eligible job ID within the selected pool. Jobs must request
   exactly one configured label; a guest with dynamic routing gets only
   that label. Each forge has one PAT, loaded as `forgejo-pat-<forge>`.
   Configure the pool before generating its encrypted var:

   ```sh
   CLAN_NO_COMMIT=1 clan vars generate ryza --generator forgejo-ephemeral-ugalabugala
   ```

   Paste the PAT only at the hidden prompt, never into a command, shell
   environment or log. It is a per-machine, host-only `root:root` `0400` secret.
   Commit the pool configuration **together with** the encrypted per-machine
   var and its Clan access metadata; never deploy the configuration on its own.
3. Check host RAM/disk headroom for the additional 2-vCPU/4-GiB guest and
   sparse 50-GiB overlay and 20-GiB `/var` images. Review the `vm-eph-1` tap
   ACLs: public HTTPS and only Cerberus (`192.168.1.105`) on the LAN for
   DNS (TCP/UDP 53) and HTTPS (TCP 443). Ryza source-NATs the tap to the
   dedicated `ryza-eph` address in the [network chart](../modules/cartographa/_chart.nix).
   The slot's size, tap number and SNAT address are data in
   [`modules/rites/_ci-slots.nix`](../modules/rites/_ci-slots.nix), which
   Cerberus's guard reads too.
   The shipped guest pins `forge.ugalabugala.org` and `ncps.noosphere.uk`
   to Cerberus. Guests with dynamic routing also pin `forge.noosphere.uk`.
   Caddy allows only those three HTTP hosts from the slot's source address
   and relays the `*.noosphere.uk` hosts through its existing proxy.
   There is no direct Traefik VIP access or guest access to Ryza's control
   plane or other CI guests. Confirm the resolved addresses and dependency
   endpoints before rollout; don't broaden ACLs or PAT scopes to make a
   failing check pass.
   Check that the router has no TCP 443 hairpin port-forward to Cerberus:
   a hairpin could hide the slot's dedicated source address from Caddy.
4. Cerberus's guard is unconditional; deploy it at any time
   (`clan machines update cerberus`), even with the pilot off. Before enabling
   Ryza, check that `caddy.service` is active and its latest config load
   succeeded. In `/etc/caddy/caddy_config`, confirm that the vhosts invoke
   `stygies-access` and that `@blockedEphemeral` matches `192.168.1.249` and
   allows only the two Forgejo hosts and NCPS. Check again before rolling
   Cerberus back while the pilot is enabled. Do not enable the slot without
   the guard.
   Once verified, deploy Ryza
   (`clan machines update ryza`), check
   `journalctl -u forgejo-ephemeral-dispatcher@ryza-eph-1.service` for auth errors, and verify
   `microvm@ryza-eph-1.service` stays stopped without demand. No persistent
   runner registration command is needed.

**Exercise the pilot.** Open a reviewed `pull_request` test PR in
`rust-app-template`. Change `ci-impure`'s runner selection and timeout,
insert the probe below first, and retain the checkout/build/test steps.
Do not use `pull_request_target` or reference Actions secrets, and set
`persist-credentials: false` on checkout. Forgejo still creates its normal
per-task Git token; it is distinct from the runner token.

Host-mode workflow steps may not inherit `CREDENTIALS_DIRECTORY` from the
runner service; this has not been verified. The probe fails closed if the
variable is missing or points elsewhere. Treat that as an inconclusive
credential check, not a pass; do not dump credentials to diagnose it.

```yaml
jobs:
  ci-impure:
    runs-on: nix-eph
    timeout-minutes: 60
    steps:
      - name: Check one-job isolation without disclosing credentials
        shell: bash
        env:
          EPHEMERAL_DYNAMIC_ROUTING: "0" # Set to "1" for the two-pool test below.
        run: |
          set +x
          set -euo pipefail
          fail() { printf 'isolation FAILED: %s\n' "$1" >&2; exit 1; }
          d=${CREDENTIALS_DIRECTORY:?missing runtime credential directory}
          [[ "$d" == /run/credentials/forgejo-one-job.service ]] ||
            fail 'unexpected credential directory'
          credentials=(runner-uuid runner-token job-handle)
          endpoints=(https://forge.ugalabugala.org/api/v1/version https://ncps.noosphere.uk/nix-cache-info)
          if [[ $EPHEMERAL_DYNAMIC_ROUTING == 1 ]]; then
            credentials+=(forgejo-url runner-label)
            endpoints+=(https://forge.noosphere.uk/api/v1/version)
          fi
          for k in "${credentials[@]}"; do
            [[ -f "$d/$k" && -r "$d/$k" && -s "$d/$k" ]] ||
              fail 'expected credential not available'
          done
          shopt -s dotglob nullglob
          for path in "$d"/*; do
            expected=false
            for k in "${credentials[@]}"; do
              [[ ${path##*/} != "$k" ]] || expected=true
            done
            "$expected" || fail 'unexpected runtime credential'
          done
          [[ ! -e "$HOME/.netrc" && ! -e /root/.netrc &&
             ! -e /var/lib/microvms &&
             ! -e /var/lib/forgejo-ephemeral-dispatcher &&
             ! -e /run/microvm-credentials &&
             ! -v AWS_SHARED_CREDENTIALS_FILE ]] || fail 'unexpected host or cache path'
          awk '
            { for (i = 7; i <= NF && $i != "-"; i++); fs = $(i+1) }
            fs ~ /^(virtiofs|9p|nfs.*|cifs)$/ {
              if (fs != "virtiofs" || $5 != "/nix/.ro-store" || $6 !~ /(^|,)ro(,|$)/)
                bad = 1
              else
                store++
            }
            END { exit (bad || store != 1) }
          ' /proc/self/mountinfo || fail 'unexpected shared mount or writable lower store'
          for url in "${endpoints[@]}"; do
            peer=$(curl -fsS --noproxy '*' --connect-timeout 3 --max-time 8 \
              -o /dev/null -w '%{remote_ip}' "$url") ||
              fail 'allowed HTTPS endpoint did not respond successfully'
            [[ $peer == 192.168.1.105 ]] || fail 'allowed HTTPS endpoint did not use Cerberus'
          done
          rc=0
          longhorn=$(curl -s --noproxy '*' --connect-timeout 3 --max-time 8 \
            --resolve longhorn.noosphere.uk:443:192.168.1.251 -o /dev/null \
            -w '%{http_code} %{time_connect}' https://longhorn.noosphere.uk/) || rc=$?
          [[ ( $rc == 7 || $rc == 28 ) && $longhorn == '000 0.000000' ]] ||
            fail 'direct Longhorn VIP TCP connection was not blocked'
          proxmox=$(curl -sS --noproxy '*' --connect-timeout 3 --max-time 8 \
            --resolve proxmox.ugalabugala.org:443:192.168.1.105 -o /dev/null \
            -w '%{http_code}' https://proxmox.ugalabugala.org/) ||
            fail 'could not verify the Cerberus guard response'
          [[ $proxmox == 403 ]] || fail 'Cerberus did not deny Proxmox with HTTP 403'
          for addr in 10.99.2.1 10.99.0.2 10.99.1.2 192.168.1.105; do
            if timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$addr" 22 2>/dev/null; then
              fail 'CI control port reachable'
            fi
          done
          printf 'isolation probe passed\n'
```

Before approval, confirm from a permitted source that the Longhorn VIP
accepts TCP 443 and the Proxmox vhost produces its expected upstream
response without the pilot guard. A closed port or an upstream error
does not prove the pilot policy.
Also verify the negative port-22 targets actually listen; substitute
confirmed control ports/addresses (including an unrelated LAN listener) if
not. For a host-file canary, put a non-secret file on Ryza outside
`/nix/store` and add a presence check for its path to the probe. Do not dump
environments, mount tables, credential directories or file contents.

**Verify Noosphere dispatch.** On a reviewed `pull_request` test in
`manjo/auspex`, use `runs-on: nix-eph` and the isolation probe above with
`EPHEMERAL_DYNAMIC_ROUTING: "1"`. Require the Noosphere version endpoint to
respond through Cerberus and all negative probes to pass. The Noosphere PAT
is shared by both Noosphere pools: it needs `write:organization` and must
belong to an org owner. A Public only PAT cannot reach a non-public org.
Both Noosphere pools currently dispatch untrusted. Check the pool-tagged
journal and the correct Forgejo user or org runner inventory for creation
and cleanup of the one-job registration.

**Verify cleanup and cancellation.** Check the dispatcher and slot journals
for the pool, job attempt, runner ID, VM exit and deletion. Using that
forge's dedicated PAT, confirm its Actions runner inventory (all pages)
no longer contains the ID: `GET /api/v1/user/actions/runners` for a user
pool, or `GET /api/v1/orgs/<org>/actions/runners` for an org pool.
Keep the PAT out of command arguments, shell history and logs. Also verify
`nix-store-overlay.img` and `var.img` are gone from
`/var/lib/microvms/ryza-eph-1/job` and that the slot's staged runner
credential directory is gone (`/run/microvm-credentials/ryza-eph-1`
locally, or `/run/microvm-credentials/forgejo-ryza-eph-1/ryza-eph-1` remotely).
`systemctl show -p Result microvm@ryza-eph-1` should report `success` after a
good job. The installer (re-run before every VM start and dispatcher start)
creates the slot directories and refuses a pre-existing symlink; tmpfiles
cannot create them, because `/var/lib/microvms` is owned by `microvm`. The
empty `job/` directory stays for reuse.

| Slot class | Writable store | /var | Runner timeout | Guest limit | Host VM limit |
|---|---:|---:|---:|---:|---:|
| `std` (Ryza) | 50 GiB | 20 GiB | 180 min | 190 min | 195 min |
| `large` | 150 GiB | 60 GiB | 360 min | 370 min | 375 min |

Both classes collect the writable store below 20% free, targeting 50%.
Workflow timeouts still apply (60 min for the pilot probe). The dispatcher
stops any job that has not received a trusted verdict 90 min after first
observing pickup. If polling fell behind, it counts from the last known
waiting poll or the recorded VM start. The timestamp survives dispatcher
restarts. A separate slot-host timer queues a stop after 75 min from boot
submission even if the dispatcher or its SSH connection is down. Only
successful trust delivery disarms it while the VM is running. Host startup
and shutdown have separate 90 s and 30 s limits.

The guest uses one addressed `one-job --wait-timeout 300s` process. It
keeps the same fetch request key across transport retries. If the last
addressed fetch failed, it replays that key once after the pickup deadline
on a fresh context bounded to five seconds, to recover a task the forge
may already have assigned. It powers off on completion or pickup expiry.
If the handle is still waiting and unassigned after runner deletion, the
dispatcher releases it with backoff.
A boot that ends without pickup while the job still waits is never retired:
the jobs API also lists jobs held behind a concurrency group as waiting, so
every slot backs off that handle (1 min, doubling to 30 min, kept on disk)
and the next free slot retries it, until pickup, cancel or Forgejo's
abandoned-job timeout.
Forgejo v15.0.12 deletes assigned ephemeral registrations on
[`UpdateTask` completion](https://codeberg.org/forgejo/forgejo/src/tag/v15.0.12/routers/api/actions/runner/runner.go#L332-L339)
and on [`StopTask`](https://codeberg.org/forgejo/forgejo/src/tag/v15.0.12/services/actions/task.go);
its [runner interceptor](https://codeberg.org/forgejo/forgejo/src/tag/v15.0.12/routers/api/actions/runner/interceptor.go#L21-L45)
rejects unknown registrations. Use the tagged source and PAT-side absence
as evidence; do not copy or replay the runner token. A never-assigned
registration still needs dispatcher reconciliation.

On an idle slot, use
`sudo systemctl edit --runtime --drop-in=pilot-cancellation.conf microvm@ryza-eph-1.service`
to add a temporary drop-in:

```ini
[Service]
ExecStartPre=/run/current-system/sw/bin/sleep 75
```

Run `sudo systemctl daemon-reload`. The delay counts against the unit's
90-second `TimeoutStartSec`; leave time for normal preflight. Queue the
reviewed pilot job, wait for registration and the startup delay, then
cancel in the UI during the delay, before any task is assigned or steps
run. The dispatcher stops the slot after two consecutive successful job
polls no longer list its handle. It polls every 15 seconds during the
first five minutes, then every minute. It queues (and logs) that stop once
per slot run, again only if the slot is still busy 90 seconds later. A guest
cancelled mid-boot ignores the ACPI powerdown. The unit then ends
`failed`/`timeout` after its 30-second `TimeoutStopSec`. That is expected
for this one case. When a stop the dispatcher queued in this run ends in
`timeout`, it runs `systemctl reset-failed` on the unit after scrubbing and
logs `reset microvm@ryza-eph-1.service after its cancellation stop timed out`,
so a later deploy doesn't report a failed unit. Any other failure (a
preflight refusal, a signal, OOM, `RuntimeMaxSec`), or a timeout after a
dispatcher restart, stays failed for inspection and logs
`slot ended <result>; left failed for inspection`. Clear it with
`systemctl reset-failed` once you've looked. Verify local and remote cleanup,
remove only the test drop-in
(`/run/systemd/system/microvm@ryza-eph-1.service.d/pilot-cancellation.conf`),
and run `sudo systemctl daemon-reload` again. Also test cancelling with a
reviewed job already running; verify the same cleanup without the delay
override.

**Compare performance.** Benchmark a trusted revision on the persistent
`nix-vm` runner, then the same checkout, steps, dependencies and inputs
on `nix-eph` (exclude probe time or include an equivalent timing boundary).
Compare fresh writable state on both sides on the same host/forge under
similar load; if the persistent workspace/action/Cargo caches cannot be
made fresh safely, label that result warm rather than calling it a cold
baseline. Do not flush the shared host store or ncps. Record substitution
hits, store/cache warmth, sccache policy, CPU/RAM/build slots, job wall time,
queue-to-pickup including boot, teardown/revocation latency and peak RAM/disk.
Repeat the ephemeral run with fresh images; fresh disks do not mean cold
shared caches.

**Pause before maintenance, rotation or disable.** On the dispatcher host,
`sudo touch /run/forgejo-ephemeral/pause` pauses every slot. For Ryza-only
maintenance, pause its two slots on Cerberus instead:
`sudo touch /run/forgejo-ephemeral-ryza-eph-1/pause /run/forgejo-ephemeral-ryza-eph-2/pause`.
Wait for both `microvm@ryza-eph-{1,2}.service` units on Ryza to be inactive
before rebooting. Remove those two files after Ryza recovers. To locate
another slot's pause file, find `--pause-file` in
`systemctl cat forgejo-ephemeral-dispatcher@<slot>.service`.
Pause blocks new dispatches, not cleanup. Before reconfiguring pools or
rolling back, use the global pause. Let in-flight jobs finish (or cancel
them); keep all old PATs valid until cleanup converges. Check **every**
slot is idle with no staged credentials or job images, the corresponding
Forgejo runner inventories no longer contain the dispatchers' registrations,
and **every pool's state file in every slot's state directory** has
`active: null` and `ambiguous: {}`. The original `ugalabugala`/`manjo` user
queue keeps `state.json`; other queues have identity-specific filenames.
Before rolling back to an older dispatcher, also wait for any `unpicked`
retry entries to clear (finish or cancel the associated queued attempts,
including runs held by a concurrency group, and allow another poll). The older dispatcher cannot read the new
in-flight trust fields or missed-pickup state. Do not edit state files.
Find each state directory with
`systemctl show -p StateDirectory --value forgejo-ephemeral-dispatcher@<slot>.service`;
`ryza-eph-1` uses `/var/lib/forgejo-ephemeral-dispatcher` on Ryza and
`/var/lib/forgejo-ephemeral-dispatcher-ryza-eph-1` on the remote dispatcher.
Do not edit state or claim files.
Remove the relevant pause flag to resume. Both flags survive dispatcher
restarts, not a host reboot; restore them before resuming maintenance.

Pause and drain before switching to the pool-aware generation, too.
The original pilot keeps the same guest, state file, and pause paths.

**Upgrade from `forgejo-ephemeral-dispatcher.service`: pause and drain first.**

1. Set the old `/run/forgejo-ephemeral-dispatcher/pause` flag and drain
   `ryza-eph-1` as above. Do not switch generations with a live or pending VM:
   the old generation did not write a run marker.
2. On Ryza, check `df -B1 --output=avail /var/lib/microvms`: require at least
   `85899345920` available bytes (80 GiB). Stop the old service, then deploy.
3. Verify that only `forgejo-ephemeral-dispatcher@ryza-eph-1.service` is
   running, its journal verifies the PAT identity, and the old pause flag is
   still present. Slot 1 reuses both the state directory and pause path; copy
   nothing. Remove the pause flag, run one `nix-eph` job, and check cleanup.

To roll back, pause slot 1 using the same flag, drain it, stop the instance,
then deploy the old generation.

**Run marker recovery.** Slotctl writes a root-only `<slot>.run` file next to
its staged credential directory (`/run/microvm-credentials/ryza-eph-1.run`
on the pilot; other slots use `/run/microvm-credentials/forgejo-<slot>/`).
An unknown marker is logged and scrubbed with the slot's job files once the
VM and its support units are idle. While the VM is live or has a queued job,
leave the marker alone. If normal cleanup still refuses (for example, a
corrupt marker), pause and stop the dispatcher instance, confirm the VM and
its support units are stopped with no pending jobs, then move only the
marker aside as root. Restart the still-paused dispatcher and verify its
scrub and runner reconciliation before unpausing. Do not reset `state.json`;
if it was lost and Forgejo still has a dispatcher runner, reconcile that
registration before resuming.

**Operator opt-in: add a second local Ryza slot.** After verifying the
single-slot upgrade, pause and drain both the `nix-eph` and persistent
`nix-vm` work before changing capacity. In `machines/ryza/forgejo-runner.nix`
reduce the persistent guests' combined budget from 6 vCPUs / 14 GiB to
4 vCPUs / 8 GiB. In `modules/rites/_ci-slots.nix` add `ryza-eph-2` under
`ryza.slots`: same sizing as `ryza-eph-1`, but `index = 2`. The two 5 GiB
slot slices plus the 8 GiB persistent budget total 18 GiB of Ryza's then 24 GiB.
Keep the host-wide pause in place during the deploy so the new instance
starts paused. No SSH key or new PAT is needed for local slots.

Before registering and again before starting, the slot requires its full
configured image capacity plus 10 GiB free on the image filesystem
(80 GiB per standard Ryza slot). These checks do not reserve space or
budget for peers: provision for both sparse slots growing concurrently.
`maxSlots` caps a pool across all slots using durable claims, not just
running VMs. Leave it at the default or at least 2 for this test. After
unpausing, queue a three-job `nix-eph` matrix in the pilot pool: two VMs
should run at once and the third wait. Across both journals require one
boot per job attempt and no duplicate registration while a claim is held.
An unused registration from a definite pre-start refusal is deleted before
retry. Repeated definite start refusals also back off the entire slot
(7 seconds, doubling up to 600 seconds); the fifth consecutive refusal
logs one escalation. A successfully submitted start resets the slot-wide
backoff; per-handle cleanup and retry still apply. The pre-claim space
check logs the first refusal, a changed refusal and recovery, not repeats.
Verify cleanup for both slots. To roll back capacity, pause and drain both slots
and the persistent work, remove `ryza-eph-2`, restore the `nix-vm` budget,
deploy Ryza, and unpause.

#### Move the dispatcher off Ryza (HOM-32 PR 7, operator only)

The fleet-wide `dispatcher` settings live in `modules/rites/_ci-slots.nix`.
On merge, `remote = false`: Ryza keeps the local dispatcher, both PAT vars,
and its two persistent `nix-vm` guests. Only the pickup fix and watchdog
configuration change its build. Cerberus gets no dispatcher or new vars
prompts; its persistent runners and Caddy configuration are unchanged.

With `remote = true`, the selected `host` (default `cerberus`) takes both
PATs and the slotctl private key. No persistent Forgejo runner runs on
the selected host. The flip disables both Cerberus `nix` runners and
their sccache setup: `nix` capacity remains on Terra, Luna and Sol. That
includes all of `machines.yml` (`update`, `manifests` and the per-machine
build matrix, up to 300 min each), which then runs only within those
nodes' runner slices (2 CPU / 4 GiB, Luna 3 GiB) instead of sometimes on
Cerberus (3 CPU / 8 GiB): large closures can run out of memory there. Run
one `workflow_dispatch` of `machines.yml` before the flip if in doubt;
PR 11 moves it to its own label. Ryza
keeps both `nix-vm` guests, their runner tokens, CI key, ncps netrc and
sccache key until PR 12. PR 14 removes the remaining persistent runner
code and registrations. Keep fork approvals manual until persistent
runners are retired and their credentials rotated.

Ryza loses the ephemeral dispatcher and its PATs, not the persistent
guests' secrets. It authorizes exactly one slotctl key beside the
existing admin keys: `restrict`, a forced command and `from=` the
dispatcher's chart IP. The client binds to that IP and pins Ryza's
ed25519 `openssh` var. The remote dispatcher masks the host's secret
directories and gets only its declared private copies from systemd.
Trust stays off; see the separate opt-in below.

1. Globally pause Ryza's ephemeral dispatcher. Confirm the drain: no
   active run or unresolved registration in any pool, no busy slot or
   support unit, no staged credentials or job images, and old ephemeral
   registrations gone from both forges. Drained Ryza state need not move:
   trust was off, so there are no trust pins. Its retired-handle history
   will not transfer; cancel stale queued attempts you do not want retried.
   Drain both Cerberus `nix` runners too: once neither is running a job
   (the deploy removes them and would cancel one, e.g. a 5-hour
   `machines.yml` build), run `systemctl stop forgejo-runner-ugalabugala
   forgejo-runner-noosphere` on Cerberus so queued `nix` jobs go to Terra,
   Luna and Sol. Their forge rows stay registered (offline) until PR 14.
   Do not stop Ryza's `nix-vm` guests.
2. In the operator's working tree, set `dispatcher.remote = true` to
   expose the new generators. Do **not** deploy or publish that flip
   until the vars exist. Create **new** dedicated PATs as `manjo`; do not
   reuse either Ryza token. Ugalabugala: **Public only**, **`write:user`**.
   Noosphere: **`write:user` + `write:organization`**, not Public only
   (the org queue is non-public). Paste only at the hidden prompts.

   ```sh
   CLAN_NO_COMMIT=1 clan vars generate cerberus --generator forgejo-ephemeral-ugalabugala
   CLAN_NO_COMMIT=1 clan vars generate cerberus --generator forgejo-ephemeral-noosphere
   CLAN_NO_COMMIT=1 clan vars generate cerberus --generator forgejo-slotctl-ssh
   ```

   Commit the generated vars and Clan access metadata together with the
   flag flip. Leave the Ryza PAT vars and those tokens valid for rollback.
3. On Cerberus, before starting the new dispatcher, set its global pause:
   `sudo install -d -m 0700 /run/forgejo-ephemeral` then
   `sudo touch /run/forgejo-ephemeral/pause`. Stop the drained Ryza
   dispatcher. Deploy **Ryza first**, then **Cerberus**, while both are
   paused. Restore the pause marker first if either host rebooted.
4. On Cerberus check `journalctl -u 'forgejo-ephemeral-dispatcher@*'`
   for `Forgejo PAT identity verified` on each pool and verify
   `systemctl show -p NRestarts forgejo-ephemeral-dispatcher@ryza-eph-1.service`
   is not increasing. Even while paused the actual dispatcher performs
   startup `observe` and `withdraw` through its sandbox. Confirm neither
   persistent runner is active on Cerberus. On Ryza verify both `nix-vm`
   guests remain enabled and neither dispatcher unit nor PAT var remains.
   Check `LoadCredential` for absence of dispatcher credentials; the two
   persistent guests still have their own credential staging units.
   Check root's slotctl authorization for the expected `from=` and command.
5. Run the deferred live SSH `observe` check **from Cerberus**, still
   paused. From `systemctl cat forgejo-ephemeral-dispatcher@ryza-eph-1.service`
   take the `--ssh-command` wrapper path and the source path after
   `LoadCredential=slotctl-ssh-key:` (paths only, not key contents). With
   `wrapper` and `key_source` set to those paths:

   ```sh
   sudo systemd-run --wait --pipe --collect \
     --property="LoadCredential=slotctl-ssh-key:$key_source" \
     --property=RuntimeDirectory=forgejo-slotctl-probe \
     "$wrapper" '--slot ryza-eph-1 observe'
   ```

   Require success, with `vm` and `again` idle, no busy support units and
   `"run":null`. This exercises the pinned key, source restriction,
   forced command and slot-side transient sandbox without starting a job.
6. Unpause **Cerberus**. Run a reviewed `nix-eph` job and verify pickup,
   no trust delivery, and cleanup on Ryza. Once verified, revoke both
   old Ryza PATs and remove their obsolete per-machine vars:

   ```sh
   git rm -r -- vars/per-machine/ryza/forgejo-ephemeral-ugalabugala \
     vars/per-machine/ryza/forgejo-ephemeral-noosphere
   ```

   The pinned Clan CLI has no command to delete abandoned per-machine
   vars; `clan vars list ryza` checks declarations, not stale files.
   Commit the deletions. Keep Ryza's shared CI recipients for `nix-vm`
   now; remove them only when PR 12 retires those guests.

**Rollback.** Pause and drain the remote dispatcher, then stop its
instances. Enroll fresh Ryza PATs first if the old ones were revoked.
On Ryza restore the pause even after a reboot:
`sudo install -d -m 0700 /run/forgejo-ephemeral && sudo touch /run/forgejo-ephemeral/pause`.
Set `dispatcher.remote = false`, deploy Ryza and Cerberus, verify only
Ryza is dispatching, then unpause it. This restores Cerberus `nix`
capacity; Ryza's `nix-vm` scheduling never changed.

**Move the dispatcher role again.** Change only `dispatcher.host` in
`modules/rites/_ci-slots.nix` to a base-tagged NixOS host with a chart
address. The fleet refuses a dispatcher that is also a slot host
(`forgejo-runner-ephemeral.nix`, "choose a base-tagged dispatcher with a
chart address, separate from the slot hosts"). Since HOM-32 PR 14 every
node hosts a large slot, so the role cannot move to Terra, Luna or Sol
unless that node's slot is off (`slotsEnabled = false`). No persistent
runner is left to drain on any candidate.
Generate fresh PATs and a `forgejo-slotctl-ssh` key for the new
dispatcher (do not copy the old private key). If trust is already
enabled, ensure the shared CI credentials can deploy there.
Pause and drain, stop the old dispatcher, and carry over each drained
slot's root-owned state directory so queue identities and trust user pins
are preserved.

If `sccache-ci` is provisioned, change the credential recipients after
draining the old dispatcher and before deploying the new one. With `old`
and `new` set to the two host names:

```sh
git rm -- "vars/shared/sccache-ci-garage-key/credentials/machines/$old"
clan vars fix "$new" --generator sccache-ci-garage-key
```

Commit the recipient change. This preserves the imported key; removing a
recipient does not revoke a key the old host could already read. If the
old host is being retired or is untrusted, still run the `git rm` first
(clan re-encrypts to every existing recipient link), then regenerate
instead of `fix`
(`clan vars generate "$new" --generator sccache-ci-garage-key --regenerate`),
then render and sync. Either way,
`ls vars/shared/sccache-ci-garage-key/credentials/machines/` must list
only `$new`. A regenerated key needs a recreated `GarageKey`: the
operator imports from an immutable snapshot of the import Secret and never
rereads the Secret. Delete the `GarageKey` as in step 8 of
[Rotate the CI keys](#rotate-the-ci-keys-hom-32-pr-15-operator-only)
(`sccache-ci` instead of `sccache`).

Pause the new host and deploy slot hosts first so they replace the old
source/key, then deploy the new dispatcher. Repeat the SSH and job checks
above before unpausing. Nothing follows this setting for **guest egress**:
that is the separate `guard` setting, see "What moves with Cerberus" under
trusted slot egress below.

**Rotate a PAT.** Pause and wait for cleanup to converge with the old
PAT as above. Create its replacement with the required scopes, regenerate
the forge's encrypted var on the **current dispatcher host** using its
enrollment command with `--regenerate`, and deploy the new var while paused.
The var path does not change; the service loads PATs only at startup. Restart
all `forgejo-ephemeral-dispatcher@<slot>.service` instances using that PAT.
Require the new invocation's journal to confirm the expected PAT identity
for that forge before revoking the old PAT. This verifies authentication
and identity, not write scope. Unpause only after verifying the rotation.

**Disable the pilot.** Pause, cancel any queued `nix-eph` runs you do not
intend to leave waiting, and wait for local and remote cleanup as above.
Disable the ephemeral services on the slot host and dispatcher; the
Cerberus guard stays in place.
Revoke the dedicated PATs only after cleanup; do not erase pending
reconciliation state.

#### Trusted `nix-eph` jobs (HOM-31, opt-in)

Trust is off by default, including after the remote dispatcher cutover.
With trust off the slot has no trust share.
When it is on, every job still **boots untrusted**. No repository is
verified at startup. After pickup, the dispatcher looks up only repos
listed in that pool's `trust.repos`, mapping job `task_id` → task →
`run_number` → run. The run's repo ID and owner must match the allowlist,
and it must be on the **default branch**: a push or `workflow_dispatch`
by someone in `trust.users`, or, only for repos with
`trust.repos.<id>.schedules = true`, a schedule triggered by
`forgejo-actions` (user ID `-2`). On the first idle poll with trust enabled,
the dispatcher pins each configured trust login to its account ID, before
it can trigger a trusted job. It keeps existing pins across restarts and
prunes logins removed from `trust.users`. The repo must not be a pull
mirror or have a write deploy key, and only pinned users may write its
default branch (below). Only then does the dispatcher deliver the signing
key and netrc. Slotctl writes them to `ryza-eph-1-trust` in the slot's
runtime credential parent (root `0700`, files `0400`).
The guest sees that directory as a read-only virtiofs share at `/run/ci-trust`,
readable only by guest root. The nix-daemon's post-build hook then uploads
builds to ncps. Fork PRs, AGit PRs (Hermes's included), fork re-runs or
approvals by manjo, every `pull_request*` event, lookup errors and 403s get
nothing. The job can still run up to the untrusted 90 min limit, and
the dispatcher logs the reason. Builds finished before delivery are not
uploaded. sccache remains off unless the pool separately enables it (see below).
The full rule, the API fields it
reads and who can read what (host, guest, escaped QEMU/virtiofsd) are in
`modules/rites/_forgejo-ephemeral-trusted.nix`.

On restart the dispatcher withdraws delivery and has up to 10 min to
revalidate the same recorded task and run. Failure to revalidate stops
the VM. An unresolved `trust.users` login keeps trust off for the pool
until an idle poll can pin it; untrusted dispatch continues.

A login in `trust.users` includes agents and tools that hold its repository
write credentials. Forgejo also attributes deploy-key pushes to the owner,
so any write deploy key on the repository disables trust. A dispatch on
another branch, tag, commit SHA or `pull/N/head` is not trusted. Do not
schedule auto-merges on fork PRs in trusted repos: a merge can land as an
allowed user's default-branch push, including commits added after review.
Require approvals and dismiss stale approvals on the default branch.

**Precondition for `trust.repos`.** `trust.users` filters who *triggers* a
run, never who *wrote* the code it runs: a trusted push runs whatever
earlier writers left on the default branch, and any default-branch push, by
anyone, re-creates the repo's schedules as `forgejo-actions`. So list a
repository only if nobody outside `trust.users` can write its default
branch:

- The personal repo owner and every collaborator with write or admin must
  be in `trust.users`. For org repos, every member of every team with repo
  access must be in `trust.users`, including Owners and read-only teams.
- A branch protection rule named exactly like the default branch (not a
  glob) with the merge allowlist on, the push allowlist on (or pushes
  disabled), both naming only `trust.users` and no team, and no
  unprotected file patterns. Without a merge allowlist any writer can merge
  a PR into the branch.
- No write deploy key, and not a pull mirror.

The dispatcher checks all three on each trust resolution. Forgejo's
branch protection API can hide allowlist teams that have lost repository
access, though enforcement still checks membership by team ID. The
dispatcher therefore checks collaborators' permissions and all members of
teams with repo access directly. An unreadable list fails closed under
the same 10 min trust deadline. These checks see today's access, not prior
writers; audit the default branch before adding a repo.

Why no writer outside `trust.users`, not even a bot: on Forgejo 15.0.12 a
plain writer can rename the default branch through the API (`PATCH
/repos/<o>/<r>/branches/<name>` needs only code write), which moves the
default branch and its exact-name rule to the new name and frees the old one
for an unprotected branch anyone with write can push. And write is
repository-wide: a writer can push to anyone's pull request branch and create
any tag. A bot that opens pull requests works from its own fork instead
([Renovate](#renovate)). If the default branch ever changes name, treat a
branch by the old name as hostile and compare SHAs before restoring anything.

A trust user's run must also be on the default branch itself, not a tag of
the same name: a tag shows the same `prettyref`, and Forgejo resolves a
dispatch on `master` to the tag `master` first when both exist (`ExpandRef`
checks tags before branches). So a push or dispatch is trusted only when the
run's server-set `event_payload.ref` is exactly `refs/heads/<default branch>`
(logged as `push ref is not the default branch` or `dispatch ref is not the
default branch`).

**Schedules are a separate opt-in** (`schedules = true` on the repo entry,
off by default). A scheduled run's trigger is always `forgejo-actions`, so
trusting it means trusting whoever last wrote the default branch. Enable it
only for a repo that meets the precondition and has a scheduled workflow
that needs the cache, such as a nightly `nix flake update` or a cache-warming
build of `master`. rust-app-template has it on since 2026-12-05 (its nightly `advisories` run), with large slots active.

**Opt in separately (operator only).**

1. Pause and drain all `nix-eph` slots. Audit the default branch and
   verify the trust preconditions above for every `trust.repos` entry.
2. Set `dispatcher.trustedJobs = true` in `modules/rites/_ci-slots.nix`,
   leaving `dispatcher.remote` unchanged. The shared flag enables the
   dispatcher verdict and the slot-side `deliver` and trust share.
   Enroll replacement PATs with **`read:repository`** in addition to
   the dispatch scopes on both forges; regenerate their vars on the
   active dispatcher host. **Not Public only**, even for public repos: a
   Public only PAT cannot use repo-admin endpoints (Forgejo's public-repos
   authorization reducer disables admin override), so the deploy-key,
   branch protection and collaborator checks answer 403 and trust never
   resolves (`trust lookup pending: Forgejo deploy keys: HTTP 403`).
   Repository protection, deploy-key and collaborator probes require
   repo admin; org team member reads are included in the required
   `write:organization` scope.
3. Deploy the paused slot hosts first, then the dispatcher. On a
   remote dispatcher this also deploys `nix-ci-signing-key` and
   `ncps-upload-auth`. Verify its PAT identity checks and unpause.
4. Put a temporary `workflow_dispatch` workflow on rust-app-template's
   default branch with `runs-on: nix-eph`. Dispatch it **as manjo against
   that branch**. In the job, wait at least 30 seconds for pickup and
   delivery, then build a fresh trivial Nix derivation using the repo's
   pinned Nixpkgs and a name keyed by `GITHUB_RUN_ID` and
   `GITHUB_RUN_ATTEMPT`, with `--no-substitute --print-out-paths`.
   Require `trusted: run #N (workflow_dispatch); delivered CI upload credentials`
   and check the resulting path's narinfo on ncps for the current CI key
   (the `vars/shared/nix-ci-signing-key/key.pub/value` prefix, such as
   `ci.noosphere.uk-2:`).
   Existing default-branch workflows use `nix` or `nix-vm`; a plain
   master merge does not exercise this test.

**Verify the negative case and cleanup.**

- Manually approve a reviewed fork PR probe on `nix-eph` and require:
  - a Hermes PR logs `untrusted: run #M (fork or AGit pull request); CI upload credentials withheld`,
    and re-running it as manjo logs the same.
- An unlisted repo gets an untrusted verdict without repository calls.
  `trust lookup pending: … HTTP 403…` after pickup can indicate missing
  `read:repository`, insufficient repository permissions (including admin
  permission for deploy-key and branch protection listing), or a Public only
  PAT on a private repo. `Forgejo trust user: HTTP 404` or `307` means a
  `trust.users` login was deleted, renamed or isn't visible to the PAT.
- If a trusted user's account is recreated under the same login, its runs
  log `ID differs from the pinned trust user`. To accept the new account,
  first remove the login from `trust.users` (and remove the trusted repos
  while the list would be empty). Restart every affected dispatcher and
  let it prune its pins, then re-add the login after verifying the new
  account. Do not edit state files.
- The isolation probe above still applies: `$CREDENTIALS_DIRECTORY` holds
  only the five one-job runtime inputs. A trusted job can still check that
  `/run/ci-trust` is unreadable to it
  (`! ls /run/ci-trust`). Never print the files.
- After the VM stops, Ryza's `ryza-eph-1-trust` directory is gone.

**Rotation.** Trusted jobs never see the key bytes, only the hook does.
But a trusted job can get anything it builds signed, so treat the key as
exposed to trusted code. The persistent runners still hand the same key,
netrc and the sccache RW key to every job they run, approved fork PRs
included. Once PR 12 retires Ryza's guests, remove their obsolete
per-machine runner vars after deleting the registrations. The pinned
Clan SOPS backend does not prune a machine that stops declaring a shared
generator. Remove only Ryza's links, then use Clan to re-encrypt each
var from a machine that still declares it (Terra on the default rollout
for upload credentials, Phalanx for workstation sccache):

```sh
git rm -- vars/shared/nix-ci-signing-key/key/machines/ryza \
  vars/shared/ncps-upload-auth/netrc/machines/ryza \
  vars/shared/sccache-garage-key/credentials/machines/ryza
CLAN_NO_COMMIT=1 clan vars fix terra --generator nix-ci-signing-key
CLAN_NO_COMMIT=1 clan vars fix terra --generator ncps-upload-auth
CLAN_NO_COMMIT=1 clan vars fix phalanx --generator sccache-garage-key
```

Verify the three `machines/ryza` links are gone and no recipient group
still grants Ryza access; commit the links and re-encrypted files.
Neither that cleanup nor Git deletion invalidates old ciphertext or
keys already copied. The CI signing key, ncps netrc and sccache key are
rotated after the persistent runners are retired, in
[Rotate the CI keys](#rotate-the-ci-keys-hom-32-pr-15-operator-only). If you
see unexpected delivery: pause, follow that section for the CI key and
netrc, and audit recent uploads.

**Trust-only rollback.** Pause first: `sudo touch /run/forgejo-ephemeral/pause`
on the dispatcher host is the immediate kill switch, and it stops new
dispatches. Drain all slots, and verify their trust directories are gone.
Set `dispatcher.trustedJobs = false` without changing `dispatcher.remote`
or `dispatcher.host`. If the Ryza takeover is on (it always takes `nix`
since HOM-32 PR 16), set `untrustedTakeover = true` in the same commit. That
is a data change in `_ci-slots.nix`, never a code edit, and the takeover
stays (docs/manual.md "Ryza takeover"). Deploy both ends, check that
`--trusted-jobs` and the share are gone, then unpause the same dispatcher.
After verification, rotate the PATs to remove `read:repository`.

#### Rotate the CI keys (HOM-32 PR 15, operator only)

Rotate three credentials: the CI signing key (`nix-ci-signing-key`, now
named `ci.noosphere.uk-2`), the ncps upload password (`ncps-upload-auth`)
and the shared workstation sccache key (`sccache-garage-key`). Rotate,
don't just re-encrypt. Removing a recipient doesn't revoke what that host
could already read, for two reasons:

- The persistent runners handed the key, the netrc and the sccache RW key
  to every job they ran, approved fork PRs included, and kept job-written
  executables between jobs.
- `mars` was a stale recipient of `ncps-upload-auth` until 16a0d950. The
  old ciphertext is still in Git history and opens with mars's key, so the
  password must change.

**No overlap is needed for the signing key.** ncps checks
`trustedUploadKeys` only on upload. It then keeps the uploader's
signature, adds its own, and clients trust only ncps's key
(`ncps.noosphere.uk-1`). Paths uploaded with `-1` keep substituting, no
machine's nix.conf changes, and ncps lists only the current key. An upload
still signed `-1` would also carry the old netrc and fail basic auth first.

Work from a clean, up-to-date `master` checkout. Run every step to the end
before you start the next.

1. **Preconditions.** PR 14 is deployed, and on both forges
   **Site Administration → Actions → Runners** shows only `eph-*` rows.
   This PR is merged. On its own it changes no machine and no manifest:
   the new key name applies only on the next generation.
2. **Pause.** On the dispatcher host
   (`nix eval --raw .#lib.ciDispatcher.host`, currently cerberus), run
   `sudo touch /run/forgejo-ephemeral/pause` and wait until every slot is
   idle, as in "Pause before maintenance, rotation or disable".
3. **Prune stale recipients.** Clan re-encrypts a regenerated var to every
   recipient link that exists, so first remove the links of machines that
   no longer declare the generator. PR 13 and PR 14 leave them behind on
   the nodes and cerberus:

   ```bash
   declared=$(mktemp) stale=$(mktemp)
   nix eval --json .#nixosConfigurations --apply \
     'cs: builtins.mapAttrs (_: c: builtins.attrNames c.config.clan.core.vars.generators) cs' >"$declared"
   for gen in nix-ci-signing-key ncps-upload-auth sccache-garage-key; do
     for link in vars/shared/"$gen"/*/machines/*; do
       [ -e "$link" ] || continue # an unmatched glob is not a link
       m=${link##*/}
       jq -e --arg m "$m" --arg g "$gen" '(.[$m] // []) | any(. == $g)' "$declared" >/dev/null ||
         echo "$link"
     done
   done >"$stale"
   cat "$stale"
   ```

   The expected lists assume PR 14 is merged **and deployed**. Before
   that, the nodes and cerberus still declare these generators, the loop
   lists less, and the rotation would re-encrypt to them. In that case,
   stop and finish PR 14 first. After PR 14, expect luna, sol and terra on
   the two CI vars, and cerberus, luna, sol and terra on
   `sccache-garage-key`. The links left should be the dispatcher host for
   the CI pair and the workstations for sccache. Review the list. Keep the
   `users/` links.

   Removing links alone breaks Clan. Its health check compares a secret's
   sops recipients with its links, and fewer links counts as a mismatch.
   `clan vars generate` and `clan machines update` (which checks **every**
   machine) then abort with "recipient keys were added … could have been
   a malicious actor". That message is expected if you skip the
   re-encryption. Re-encrypt each var from a machine that still declares
   it, as in the Ryza cleanup under **Rotation** above:

   ```bash
   host=$(nix eval --raw .#lib.ciDispatcher.host)   # currently cerberus
   ws=phalanx                                       # any workstation that declares sccache-garage-key
   xargs -a "$stale" git rm -q --
   CLAN_NO_COMMIT=1 clan vars fix "$host" --generator nix-ci-signing-key
   CLAN_NO_COMMIT=1 clan vars fix "$host" --generator ncps-upload-auth
   CLAN_NO_COMMIT=1 clan vars fix "$ws" --generator sccache-garage-key
   git status -- vars sops
   ```

   Commit the removed links and the re-encrypted files of the three vars.
   This only stops new reads of the current ciphertext. The rotation
   itself follows.
4. **Regenerate the CI pair** on the dispatcher host (`$host` from step 3):

   ```bash
   CLAN_NO_COMMIT=1 clan vars generate "$host" --generator nix-ci-signing-key --regenerate
   CLAN_NO_COMMIT=1 clan vars generate "$host" --generator ncps-upload-auth --regenerate
   cat vars/shared/nix-ci-signing-key/key.pub/value
   ls vars/shared/nix-ci-signing-key/key/machines vars/shared/ncps-upload-auth/netrc/machines
   git status -- vars sops
   ```

   Require `ci.noosphere.uk-2:` and only `$host` in both listings. Leave
   unrelated var changes out. Commit `vars/shared/nix-ci-signing-key` and
   `vars/shared/ncps-upload-auth`.
5. **Render ncps.** Copy only the ncps manifests from the render. The
   other apps may carry unrelated drift:

   ```bash
   out=$(nix build --no-link --print-out-paths .#nixidyEnvs.x86_64-linux.prod.environmentPackage)
   dst=modules/noosphere/taghmata/nixidy/manifests/prod/ncps
   install -m 0644 "$out"/ncps/*.yaml "$dst"/
   git status --porcelain -- modules/noosphere
   ```

   Require exactly four modified files: `ConfigMap-ncps` (the `-2` key),
   `SopsSecret-ncps-upload-auth`, and the `checksum/config` annotations in
   `StatefulSet-ncps` and `CronJob-ncps-fsck`. Commit them, merge, and
   sync `ncps` in ArgoCD. ncps restarts. From then on, an upload needs
   the `-2` signature and the new password. Nothing uploads while paused.
6. **Deploy the dispatcher host**, still paused:
   `clan machines update "$host"`. The service reads the key and netrc
   through LoadCredential only at startup, and a secret-only deploy
   doesn't restart it. Restart every slot's dispatcher, check that they
   are all active again, then unpause:

   ```bash
   sudo systemctl restart 'forgejo-ephemeral-dispatcher@*.service'
   systemctl list-units 'forgejo-ephemeral-dispatcher@*.service'
   sudo rm /run/forgejo-ephemeral/pause
   ```
7. **Verify the CI pair.** After the next trusted run, take a path it
   uploaded and fetch its narinfo:
   `curl -s https://ncps.noosphere.uk/<hash>.narinfo | grep ^Sig:`.
   Require both `ci.noosphere.uk-2:` and `ncps.noosphere.uk-1:`. Paths
   uploaded before the rotation still show `-1`, which is expected. A 401
   or `rejecting untrusted narinfo` in the job's upload hook means the
   host and ncps disagree: repeat steps 5 and 6. Don't restore the old
   ciphertext, because that is the exposed material.
8. **Rotate the workstation sccache key.** Step 3 already pruned and
   re-encrypted the links. Use the same `$ws`, a workstation that declares
   the var:

   ```bash
   CLAN_NO_COMMIT=1 clan vars generate "$ws" --generator sccache-garage-key --regenerate
   ls vars/shared/sccache-garage-key/credentials/machines
   ```

   Render as in step 5, but copy only
   `garage-operator/SopsSecret-sccache-s3-import.yaml`. Commit the var and
   that manifest, merge, and sync `garage-operator`. **The `GarageKey`
   doesn't follow the new Secret.** The operator imports from its own
   immutable snapshot of the import Secret and never rereads the Secret,
   so delete the `GarageKey`. Its finalizer deletes the old key in Garage
   and the snapshot goes with it. ArgoCD recreates the `GarageKey`, which
   then imports the new pair. `GarageBucket/sccache` is a separate object,
   so the bucket and its objects stay.

   The recreated key snapshots whatever the import Secret holds at that
   moment, so check the live Secret first. Print the access key IDs only,
   never the secret:

   ```bash
   live=$(kubectl --context default -n garage-operator get secret sccache-s3-import \
     -o jsonpath='{.data.access-key-id}' | base64 -d)
   new=$(clan vars get "$ws" sccache-garage-key/credentials | awk '$1 == "aws_access_key_id" {print $3}')
   echo "live=$live new=$new"
   ```

   Require `live` = `new`. If they differ, the SopsSecret hasn't synced
   yet. Don't delete the `GarageKey` then: the new one would snapshot the
   old pair, whose key the finalizer has just deleted. Once they match:

   ```bash
   kubectl --context default -n garage-operator delete garagekey sccache
   # ArgoCD recreates it (sync garage-operator if it does not)
   kubectl --context default -n garage-operator get garagekey sccache -o json |
     jq '{ready: .status.conditions, accessKeyId: .status.accessKeyId, buckets: .status.buckets}'
   ```

   Require Ready, `.status.accessKeyId` equal to `$new`, and only `sccache` (read and write, not owner) in
   the buckets. Until each workstation is deployed, its sccache fails
   against Garage. Deploy every machine still listed under
   `vars/shared/sccache-garage-key/credentials/machines` right away, then
   check that a cargo build on one of them gets cache hits
   (`sccache --show-stats`). The rotation stops new writes with the old
   key. Objects an old holder already wrote expire under the bucket's
   7-day lifecycle: wait 7 days, or empty the bucket.
9. **Repository Actions secrets** (plan D10). Jobs on the persistent
   runners could read these too. Rotate the write-capable ones:
   - **Harbor robots**: no repository holds them any more (HOM-121 O6), and
     OpenTofu no longer manages them (HOM-349).
   - **zot product users** (`REGISTRY_PASSWORD`): regenerate
     `zot-product-<product>`, then render, sync zot and apply
     ([Zot push users](#zot-push-users)).
   - **`CI_PUSH_TOKEN`**:
     `nix run .#tofunix -- apply -replace=gitea_token.ci-bot-omnissiah`.
   - **`ADVISORY_PR_TOKEN`**:
     `nix run .#tofunix -- apply -replace=gitea_token.advisory-bot-rust-app-template`
     (see [Advisory bot](#advisory-bot); before that takeover, mint a new
     PAT by hand and revoke the old one).
   - **`NTFY_TOKEN`**: it is the `ntfy-access` publisher token, shared with
     Alertmanager. Regenerate that var, then render, sync and apply.
   - **`REGISTRY_TOKEN`** (fishing, nopresh): one PAT of manjo's with
     `write:package` only, in the `tofunix-forgejo-registry-token` var;
     tofunix writes it to both repositories. Mint a new one under manjo's
     **Settings → Applications**, paste it at the prompt of `clan vars
     generate terra --generator tofunix-forgejo-registry-token --regenerate`
     (a Forgejo PAT is 40 hex characters; check the length with `sops
     decrypt --input-type yaml --extract '["forgejo_token"]'
     vars/shared/tofunix-forgejo-registry-token/tofunix-forgejo-registry-token/value
     | wc -c`), commit, apply, then delete the old PAT. It can't be minted by tofunix or replaced by the
     Actions token: only a user can push packages under its own name
     (Forgejo 15 `services/packages/perm.go`; the Actions user gets read).

PR 16 then only drops the label aliases: ncps never trusted more than the
current CI key.

#### Trusted slot egress (HOM-32 PR 8, opt-in)

Trusted jobs need Garage S3 (sccache, PR 10), zot (product image
pushes, HOM-121) and ntfy. Cerberus's Caddy answers 403
to all of them for a slot's untrusted source (`ryza-eph`,
`192.168.1.249`). Trust is known only after pickup, so a trusted run
switches to a second source mid-job. Off by default:
`hosts.<host>.egress.trusted = null` in `modules/rites/_ci-slots.nix` means
no address, no units, no NAT rule, no Caddy matcher or S3 site, no extra
guest pins and no `--trusted-egress` flag.

With it set (Ryza: `ryza-eph-trusted`, `192.168.1.240` in the
[network chart](../modules/cartographa/_chart.nix)):

- **Address.** The slot host carries the address as a /32 on its uplink,
  with `DuplicateAddressDetection=ipv4` and a 3 s probe window
  (`IPv4DuplicateAddressDetectionTimeoutSec`; the 200 ms default misses a
  device that answers late, e.g. a sleepy phone). networkd probes (RFC
  5227, like `arping -D`) before it adds or re-adds the address:
  - If another device holds it at that moment, networkd never adds it.
    It re-probes about twice a second for as long as the conflict lasts,
    and the link stays `configuring` (`networkctl status ens18`). The
    default route, `.45` and `.249` are configured anyway, and nothing
    waits for the link to be online. As soon as that device goes quiet,
    networkd takes `.240` back on its own.
  - If a device starts using it after networkd added it, networkd defends
    once and drops the address on the second conflict. It is not re-added
    until networkd next reconfigures the link.
- **Switch.** Only after a successful `deliver` does the dispatcher call
  slotctl `egress trusted RUN` (Nix passes `--trusted-egress` when the slot
  host has the address). With `trustedJobs` off there is no delivery, so
  it never calls it. slotctl refuses unless the host has trusted egress,
  the slot delivers, the VM is running with no job queued, and both
  credentials are in the trust share. Then it starts the root unit
  `forgejo-ephemeral-trusted-egress@<slot>` (`Type=notify`). The unit checks
  that the /32 is still on the uplink and runs `arping -q -D -c 2 -w 3 -I
  <uplink> <address>`. Then it inserts, first in the chain and above the
  guard's default SNAT rule:
  `POSTROUTING -s <slot-ip>/32 -d <guard>/32 -p tcp --dport 443 -o <uplink> -j SNAT --to-source <trusted>`.
  The filter chains don't change. DNS and public HTTPS keep the untrusted
  source; only HTTPS to the guard moves.
- **Lifetime.** The unit lives only as long as the address. It watches
  `ip monitor address` (re-checking every 5 s). If the address leaves the
  uplink, for example dropped on a conflict mid-run, the unit ends, the
  rule goes, and the run is back on the untrusted source: the forges and
  ncps keep working, and S3, zot and ntfy get 403 again. Otherwise it
  stops with the VM (`BindsTo`). It restarts with the slot's firewall guard
  and follows its reloads, so it stays first.
- **Fail closed.** `ExecStop` and `ExecStopPost` (which also runs after a
  failed or timed-out stop) delete the rule and the flows NATed through it
  (`conntrack -D --orig-src <slot-ip> --reply-dst <trusted>`). iptables
  waits at most 5 s per call for the xtables lock, and only `iptables -C`
  exit 1 counts as "absent". Isolation doesn't depend on any of that,
  though: before every boot the VM's root preflight refuses unless
  - the unit is `inactive` (not `failed`, nothing queued),
  - `iptables -t nat -S POSTROUTING` has no trusted rule for the slot's
    IP, in any form, and
  - `conntrack -L` succeeds and has no flow from the slot's IP mapped to
    the trusted address.

  slotctl `withdraw` (also at every dispatcher start) and `scrub` run the
  root `forgejo-ephemeral-trusted-egress-cleanup@<slot>`. It stops the
  unit, removes any rule or flow left behind, clears the failed state, and
  then checks that the unit is inactive and nothing is left. If anything
  is left, slotctl returns `egress-cleanup-failed` and keeps the run
  marker. The dispatcher then refuses the slot (`trusted egress left a NAT
  rule or flow the cleanup could not remove; refusing slot reuse`) and
  retries the cleanup each idle pass. No next job boots on it.
- **Caddy on the guard.** With `dispatcher.sccacheCiRo = false`,
  `@blockedEphemeral` (every untrusted source) allows only
  `forge.ugalabugala.org`, `ncps.noosphere.uk` and `forge.noosphere.uk`.
  When `dispatcher.sccacheCiRo = true`, `@blockedEphemeral` also admits
  `s3.main.garage.noosphere.uk` so the S3 site below can apply its narrow
  read-only rule for untrusted sources. `@blockedEphemeralTrusted` (every
  trusted source) allows those plus `s3.main.garage.noosphere.uk`
  (path-style S3 only, no bucket subdomains),
  `zot.noosphere.uk` and `ntfy.ugalabugala.org`. Guests pin all six to
  the guard. From the untrusted source, zot, ntfy, and any
  unsigned/root/RW/write S3 request still get 403.
- **S3 site.** `*.noosphere.uk` covers one label only, so the guard gets
  its own site `s3.main.garage.noosphere.uk`. It relays to the Traefik VIP
  with Host and SNI preserved and uses a DNS-01 certificate, like the
  wildcard. Trusted slot sources get full path-style S3. With
  `dispatcher.sccacheCiRo = true`, untrusted slot sources get **only**
  `GET`/`HEAD` requests to `/sccache-ci/<object>` (raw URI validated: no
  bucket listing, query string, percent-encoding or traversal) whose single
  SigV4 `Authorization` header carries the read-only access key ID.
  Everyone else who reaches Caddy there (LAN clients, Pangolin/VPN,
  Stygies, and any RW-signed or unsigned request from `.249`) gets 403, so
  S3 is not newly exposed through Cerberus. LAN clients keep resolving the
  name straight to the VIP.
- **Refusals** are fixed slotctl codes. `egress-address-conflict` (another
  host answered the probe) and `egress-address-missing` (networkd dropped
  the /32) count only if that very start ran the unit's main process and
  it exited with that code. A start that never ran it (a failed dependency,
  a start limit, a lost reply) is `egress-failed`. Conflict and missing
  hold for the rest of the run, which keeps its credentials: ncps uploads
  still work, but S3, zot and ntfy don't. The dispatcher logs `trusted
  egress refused for this run: …; it stays on the untrusted source` once.
  Other failures (`egress-failed`, `egress-not-delivered`, …) are retried
  at each busy poll and logged once per message as `trusted egress
  pending: …`.

**Duplicate-address guard and the router.** The router's DHCP pool can't
be inspected. On 2026-11-26, ARP from Ryza got no answer for .240–.242 and
.244–.247, and .243 is keksic. So the block .240–.247 (minus .243) is kept
for slot SNAT sources, and the slot host probes before each use instead of
trusting the pool. The probes don't make sharing safe: while a device holds
`.240`, trusted egress is refused or ends early, and a device that answers
slower than the probe window can briefly have neighbours' ARP caches point
its address at Ryza. **The real fix is to exclude .240–.247 from the
router's DHCP pool**; do it as soon as someone has router access.

**Enable (operator only).**

1. On Ryza, check the address: `sudo arping -D -c 3 -I ens18 192.168.1.240`
   must exit 0 (`Received 0 response(s)`). If anything answers, choose
   another free address from the block for `ryza-eph-trusted` in the chart.
2. Set `hosts.ryza.egress.trusted = "ryza-eph-trusted";` in
   `modules/rites/_ci-slots.nix`. Leave `dispatcher` unchanged.
3. Deploy **Cerberus first**, so the matcher exists before any slot can use
   the address. Deploying Cerberus restarts its dispatcher (startup
   `withdraw`), so deploy while the slot is idle or paused:
   `clan machines update cerberus`. Check that `caddy.service` is active,
   and that `grep -A3 '@blockedEphemeral' /etc/caddy/caddy_config` shows
   both matchers: `remote_ip 192.168.1.249` with exactly the three names
   above, and `remote_ip 192.168.1.240` with exactly the six. Also check
   that `grep -A2 '^s3.main.garage.noosphere.uk' /etc/caddy/caddy_config`
   shows the site with `@notTrustedCI not remote_ip 192.168.1.240`, and
   that the dispatcher runs with `--trusted-egress` (`systemctl cat
   forgejo-ephemeral-dispatcher@ryza-eph-1.service`).
4. Pause on Cerberus (`sudo touch /run/forgejo-ephemeral/pause`), wait for
   the slot to go idle, then `clan machines update ryza`. On Ryza check:
   - `ip -4 -o address show dev ens18` lists `192.168.1.240/32`, and
     `networkctl status ens18` says `configured`;
   - `systemctl status forgejo-ephemeral-trusted-egress@ryza-eph-1` is
     inactive;
   - `sudo iptables -t nat -S POSTROUTING | grep -c 192.168.1.240` prints
     `0`.

   `conntrack` is installed with the gate on. Unpause.
5. From Ryza's host (not a slot), with trust still off:

   ```sh
   r=(--resolve s3.main.garage.noosphere.uk:443:192.168.1.105 --resolve zot.noosphere.uk:443:192.168.1.105)
   curl -sS -o /dev/null -w '%{http_code}\n' "${r[@]}" --interface 192.168.1.249 https://s3.main.garage.noosphere.uk/  # 403 (Caddy)
   curl -sS "${r[@]}" --interface 192.168.1.240 https://s3.main.garage.noosphere.uk/  # Garage S3 XML; AccessDenied means reachable
   curl -sS -o /dev/null -w '%{http_code}\n' "${r[@]}" --interface 192.168.1.240 https://zot.noosphere.uk/v2/  # 401 (zot asks for a login: reachable)
   curl -sS -o /dev/null -w '%{http_code}\n' "${r[@]}" --interface 192.168.1.249 https://zot.noosphere.uk/v2/  # 403 (Caddy)
   curl -sS -o /dev/null -w '%{http_code}\n' --resolve s3.main.garage.noosphere.uk:443:192.168.1.105 https://s3.main.garage.noosphere.uk/  # 403: Ryza's own .45 is not CI
   ```

   This proves that Ryza holds `.240` on the LAN (`--interface` needs it
   assigned), that the router path to Cerberus keeps the source, and that
   both matchers and the S3 site work by source. It does **not** exercise
   the slot path: the tap FORWARD chain, the SNAT rule and the egress
   unit. That needs a delivered trusted run, so it waits for the trust
   flip (`trustedJobs`, above). Don't start the unit by hand to test it.
   It binds to the VM, so an untrusted job would get the trusted source,
   and with the VM down the VM preflight refuses anyway.
6. After the trust flip, extend the trusted `workflow_dispatch` probe
   (trusted step 4 above). After delivery, `curl -sS
   https://s3.main.garage.noosphere.uk/` must return S3 XML and `curl -sS -o
   /dev/null -w '%{http_code}\n' https://zot.noosphere.uk/v2/` must return 401. Cerberus's journal logs `trusted egress: the run now
   leaves from the slot host's trusted source`. While the job runs,
   `sudo iptables -t nat -S POSTROUTING` on Ryza lists the trusted rule
   first. The same curls in a reviewed fork PR probe get Caddy's 403.
   After the VM stops: `sudo iptables -t nat -S POSTROUTING | grep -c
   192.168.1.240` prints `0`, `sudo conntrack -L --orig-src 10.99.2.2
   --reply-dst 192.168.1.240` lists no flows, and the unit is inactive. On
   a conflict, the unit's journal says `another host answers ARP for
   192.168.1.240 on ens18; not taking the address`. If the address goes
   mid-run, it says `trusted egress for ryza-eph-1 ends: 192.168.1.240
   left ens18; back to the untrusted source`.

**Rollback.** Pause on Cerberus and wait for every slot on the host to go
idle. If the Ryza takeover is on (it always takes `nix` since HOM-32
PR 16), set `untrustedTakeover = true` in the same commit that sets the gate to null.
That's data in `_ci-slots.nix`, not a code edit (docs/manual.md "Ryza takeover").
Then, **before** setting the gate to null, check on Ryza that no rule or
flow is left (with the takeover's extra slots, check each
`ryza-eph-<n>`):

```sh
sudo iptables -t nat -S POSTROUTING | grep -c 192.168.1.240                  # must print 0
sudo conntrack -L --reply-dst 192.168.1.240 2>/dev/null | grep -c 10.99.     # must print 0
systemctl is-active forgejo-ephemeral-trusted-egress@ryza-eph-1             # inactive
```

If either count isn't 0, run `sudo systemctl start
forgejo-ephemeral-trusted-egress-cleanup@ryza-eph-1` and check again. With
the gate off that unit no longer exists, and nothing would remove a
leftover rule. Then set `egress.trusted = null` and deploy **Ryza first**,
which removes the units and the address. Only then deploy Cerberus, which
removes the matcher, the S3 site and the flag. In the opposite order the
trusted source would briefly face Caddy with no matcher, as an ordinary LAN
client. Unpause.

**What moves with Cerberus.** One setting, `guard` in
`modules/rites/_ci-slots.nix`, names the machine slot guests may reach on
the LAN. It sets the guests' DNS server and host pins, the slot firewall's
DNS/HTTPS exceptions and the trusted SNAT rule's destination. Moving
it also means moving what that machine serves: the Caddy matchers and the
S3 site (`machines/cerberus/proxy.nix`; evaluation fails if `guard` names
another machine), the forge, the ncps relay, and the `*.noosphere.uk`
relay to zot, plus ntfy. The slot SNAT addresses stay with their slot
hosts. The dispatcher role (`dispatcher.host`, with the PAT vars, slotctl
SSH key and access to the shared `sccache-ci-garage-key`) moves separately.

#### CI-only sccache bucket (HOM-32 PR 9, operator only)

`sccache-ci` is a separate `garage-main` bucket with a 150 GiB quota,
seven-day object expiry, and seven-day incomplete multipart upload abort.
Its imported key has read and write on `sccache-ci` only, no bucket
ownership and no access to the shared workstation `sccache` bucket.
The three CI objects render only when the shared import var exists.
`dispatcher.sccacheCi` defaults to false, so machine updates cannot
generate the var on merge. The declaration requires remote dispatcher
mode, which is also required to enable sccache for a pool.

1. In `modules/rites/_ci-slots.nix`, set `dispatcher.sccacheCi = true`.
   Generate the shared var and inspect every changed var before staging:

   ```sh
   host=$(nix eval --raw .#lib.ciDispatcher.host)   # currently cerberus
   CLAN_NO_COMMIT=1 clan vars generate "$host" --generator sccache-ci-garage-key
   git status -- vars sops
   ```

   If any unrelated vars or SOPS files changed, leave them out and resolve
   them separately. Commit the gate and the new shared var:

   ```sh
   git add -- modules/rites/_ci-slots.nix vars/shared/sccache-ci-garage-key
   git commit -m "chore(ci): provision the sccache-ci Garage key"
   ```

   The next dispatcher-host deploy with this change adds the root-only
   `/run/secrets/vars/sccache-ci-garage-key/credentials` file. No dispatcher
   loads it until a pool enables sccache. Slot hosts with trusted jobs and
   trusted egress switch to the sccache-capable slotctl and scrub and add
   the guest wrapper and environment, but receive no key until a pool
   enables it and a trusted run is confirmed.

2. Build the render in the Nix store and copy only the three new manifests.
   The pending Garage operator v0.9.0 → v0.9.1 drift is a separate change.
   Start with no local changes under `modules/noosphere`.

   ```sh
   out=$(nix build --no-link --print-out-paths .#nixidyEnvs.x86_64-linux.prod.environmentPackage)
   dst=modules/noosphere/taghmata/nixidy/manifests/prod/garage-operator
   for f in GarageKey-sccache-ci GarageBucket-sccache-ci SopsSecret-sccache-ci-s3-import; do
     install -m 0644 "$out/garage-operator/$f.yaml" "$dst/$f.yaml"
   done
   git status --porcelain -- modules/noosphere
   ```

   Require exactly those three `??` entries. Then stage and commit:

   ```bash
   git add -- "$dst"/{GarageKey-sccache-ci,GarageBucket-sccache-ci,SopsSecret-sccache-ci-s3-import}.yaml
   git commit -m "chore(taghmata): render the sccache-ci Garage resources"
   ```

   Merge the provisioning commits, then sync `garage-operator` in ArgoCD.
3. Check reconciliation. `default` is the taghmata context; the workstation's current context is not.

   ```sh
   kubectl --context default -n garage-operator get garagekey sccache-ci -o json | jq '.status'
   kubectl --context default -n garage-operator get garagebucket sccache-ci -o json | jq '.status'
   ```

   Require current generations and Ready status on both. The key's
   `.status.buckets` must contain only `sccache-ci` with read and write
   enabled and owner false. The bucket's `.status.quotaUsage.sizeLimit`
   must be `161061273600` (150 GiB) and its `.status.lifecycleRules` must
   show `expire-after-7-days` enabled.
4. On an authorized workstation, port-forward the Garage S3 API:

   ```sh
   kubectl --context default -n garage-operator port-forward svc/garage-s3-api 3900:3900
   ```

   In another terminal, use `nix shell nixpkgs#awscli2` and set `host` as
   in step 1. The probe reads that host's Clan var into a private temporary
   file, not the workstation's `sccache` credentials.

   ```bash
   (
     set -euo pipefail
     umask 077
     tmp=$(mktemp -d)
     trap 'rm -rf -- "$tmp"' EXIT
     unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_SECURITY_TOKEN
     unset AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE AWS_PROFILE AWS_DEFAULT_PROFILE
     clan vars get "$host" sccache-ci-garage-key/credentials > "$tmp/credentials"
     export AWS_SHARED_CREDENTIALS_FILE="$tmp/credentials" AWS_CONFIG_FILE="$tmp/config"
     export AWS_EC2_METADATA_DISABLED=true
     aws configure set s3.addressing_style path --profile default
     s3() { aws --profile default --region main --endpoint-url http://127.0.0.1:3900 s3api "$@"; }
     key="hom32-pr9-probe-$(basename "$tmp")"
     printf 'sccache-ci probe\n' > "$tmp/input"
     s3 put-object --bucket sccache-ci --key "$key" --body "$tmp/input"
     s3 get-object --bucket sccache-ci --key "$key" "$tmp/output"
     cmp "$tmp/input" "$tmp/output"
     test "$(s3 list-objects-v2 --bucket sccache-ci --prefix "$key" --max-items 1 --query 'Contents[0].Key' --output text)" = "$key"
     s3 delete-object --bucket sccache-ci --key "$key"

     denied() {
       if "$@" >"$tmp/denial" 2>&1; then
         echo "Unexpectedly allowed: $*" >&2
         return 1
       fi
       grep -F '(AccessDenied)' "$tmp/denial"
     }
     denied s3 get-object --bucket sccache --key "$key" "$tmp/forbidden"
     denied s3 put-object --bucket sccache --key "$key" --body "$tmp/input"
     denied s3 put-bucket-cors --bucket sccache-ci --cors-configuration \
       '{"CORSRules":[{"AllowedMethods":["GET"],"AllowedOrigins":["*"]}]}'
   )
   ```

**Rollback.** Before syncing, revert the provisioning commits. After
sync, stop any consumers, revert the provisioning commits, and sync with
prune. This removes the CI key and SopsSecret-backed import Secret, but
ArgoCD leaves the `GarageBucket`: the operator sets an owner reference
to `GarageCluster`. Garage won't delete a non-empty bucket. Wait at least
seven days after the last upload for object expiry and multipart cleanup,
check that the CI bucket is empty (zero objects and no incomplete
uploads), then delete it:

```sh
kubectl --context default -n garage-operator get garagebucket sccache-ci -o json \
  | jq '.status | {quotaUsage, incompleteUploads}'
kubectl --context default -n garage-operator delete garagebucket sccache-ci
```

The workstation bucket is not part of the rollback.

#### sccache for trusted nix-eph jobs (HOM-32 PR 10, opt-in)

`services.imperium.forgejoEphemeral.pools.<pool>.sccache.enable` defaults
to `false`. Only after pickup and the HOM-31 trust recheck does the
dispatcher deliver the optional `sccache-credentials` file. The guest
publishes it as `/run/ci-sccache/credentials` (`root:forgejo-one-job`,
`0440`). **It is readable by trusted job code** and grants read and write
access to the whole CI-only bucket. Enabling sccache on several pools
lets each pool's trusted code run code in the others' trusted jobs
through the shared cache. Enabled pools must have the same `trust.users`
set, and all allowlisted repos must belong to one trust domain. Matching
logins across forges must be controlled by the same trusted people; Nix
cannot check that. Use separate buckets and keys for independent trust
domains. The upload credentials remain root-only.

All jobs boot without the cache credential. The `sccache` wrapper runs
the compiler directly until the file appears (and does not start a
server for `sccache` subcommands). Withdraw removes the guest copy; the
VM stop scrubs the host share, and the guest's `/run` is disposable.
Withdrawal cannot revoke a key a trusted job has already read.

The runner uses `CARGO_HOME=/var/lib/forgejo-one-job/cargo` in every slot.
sccache sends path-style S3 requests to
`https://s3.main.garage.noosphere.uk/sccache-ci/…` in region `main`.
The guest pins the exact endpoint hostname to the PR 8 guard. Path-style
keeps Host/SNI on the guard's exact S3 site (not a bucket subdomain).
Only HTTPS to that guard via the trusted source (Ryza: `.240`) reaches
Garage; `.249` still gets Caddy's 403. Copying the file does not open
egress; slotctl opens it separately after delivery.

1. Follow **Trusted slot egress** for every slot host serving the pool;
   deploy the guard before those hosts. Complete **CI-only sccache
   bucket** provisioning with remote dispatch and
   `dispatcher.sccacheCi = true`. Verify the imported key's bucket
   permissions before enabling jobs. Set `dispatcher.trustedJobs = true`
   and follow **Trusted nix-eph jobs** for the selected pool's allowlist,
   branch policy, PAT scopes and upload credentials.
2. Set `sccache.enable = true;` only in that pool's definition on the
   configured dispatcher (the built-in pools are in
   `modules/rites/forgejo-runner-ephemeral.nix`). Pause and drain before
   deploying. Install the prepared slot host generations first, then
   deploy the dispatcher with the pool enabled and the decrypted cache
   var present there. Nothing decrypts that var on the slot hosts.
3. Unpause. Run the same trusted Rust build twice in fresh slots with
   the same source, toolchain and options. Before building, wait for
   `test -r /run/ci-sccache/credentials` to pass and the PR 8 S3 probe
   to return Garage's XML rather than Caddy's 403. In the dispatcher's
   slot journal, look for `delivered CI upload credentials and sccache credentials`.
   For rust-app-template, read `round trip compile cache: N hits, M misses`
   from `_round-trip-cache-report` and check for hits on the second run.
   Its private cache server stops at the end of the recipe, so a later
   `sccache --show-stats` shows a different server. Do not print the
   credentials. In an untrusted run on the same pool, verify
   `! test -e /run/ci-sccache/credentials`; with `dispatcher.sccacheCiRo = false`,
   the PR 8 S3 root probe (`GET /`) and `/sccache-ci/*` both get Caddy's
   403 (with `sccacheCiRo = true`, unsigned/root/RW/PUT probes still get
   403 while an RO-signed `GET /sccache-ci/.sccache_check` succeeds; see
   below).

To roll back, pause and drain, turn off `sccache.enable` in the pool and
deploy the dispatcher first. slotctl and the slot's stop scrub always
know the sccache file names (since HOM-32 PR 12, no longer a patched
variant), so a slot host with `sccacheCi`, `trustedJobs`,
`egress.trusted` or `remote` turned off still removes a delivered key.
Only before deploying a slot host generation **older than PR 12**, run
`sudo find /run/microvm-credentials -name '*sccache-credentials*'` on that
host. It must print nothing. If it finds anything, keep dispatch paused
and the slot host on its current generation. Verify the affected slots
are stopped and let the current slotctl scrub them. If cleanup still
fails, remove only the reported credential files (including temporary
files) on the stopped slots, resolve any scrub error, then repeat the
check before deploying. A pool with sccache off can still use the
existing trusted ncps upload path.

The opt-in protocol is part of the one dispatcher and slotctl program
(PR 12 folded the former `_forgejo-ephemeral-sccache.patch` in). With
`sccache.enable` off in every pool, the dispatcher reads and delivers
only the two upload files, and slotctl accepts the sccache file only
from a slot with trusted egress.

#### Read-only sccache for untrusted nix-eph jobs (HOM-65 step 3, operator gate)

`dispatcher.sccacheCiRo` defaults to `false` in `modules/rites/_ci-slots.nix`.
When enabled, every pool with `pools.<name>.sccache.readOnly.enable = true`
(defaulting to `true` across `ugalabugala`, `noosphere-user`, and
`noosphere-org` when the gate is on) stages a separate read-only Garage key
(`sccache-ci-ro-garage-key`, `read: true, write: false, owner: false` on
`sccache-ci` only) into the guest via `slotctl stage` and
`forgejo-one-job.service`'s read-only systemd `LoadCredential` directory
(`/run/credentials/forgejo-one-job.service/sccache-ro-credentials`).
`/run/ci-trust` remains empty for untrusted jobs, slot hosts decrypt no S3
vars, and when `sccacheCiRo = false` the dispatcher's 5-field `stage`
payload, slot config, guest wrapper, and Cerberus Caddyfile stay
byte-identical.

- **Public-only write rule (enforced at eval):** untrusted jobs hold a
  read-only key to `sccache-ci`, and Garage's `read` permission permits
  both `GetObject` and `ListObjects` (Caddy blocks listing only inside the
  untrusted VM; LAN/VPN clients including Hermes on Ryza can reach Traefik
  directly). All six trusted repos in `ugalabugala` are public. A pool
  whose repos are not all public (`noosphere-org`, `publicRepos = false`)
  **must never** enable read-write `sccache.enable` on `sccache-ci`
  (refused by a NixOS assertion). If a non-public pool ever needs cache
  writes, give it a separate bucket and key.
- **RO vs RW isolation:** the dispatcher refuses to stage the RO key if
  its bytes or `aws_access_key_id` equal the RW key. Cerberus Caddy only
  admits untrusted-source `GET`/`HEAD` requests to `/sccache-ci/<object>`
  carrying the exact RO access key ID, so a trusted job with the RW key
  still on the untrusted SNAT source gets 403 on `GET .sccache_check` and
  retries rather than silently downgrading `sccache` to `ReadOnly`. In the
  guest, `_sccache-wrapper.nix` prefers `/run/ci-sccache/credentials` (RW,
  `READ_WRITE` on `$SCCACHE_SERVER_PORT`) over the RO credential
  (`READ_ONLY` on `port + 1`, or `.ro` UDS), avoiding any RO→RW upgrade
  race or killed in-flight compile.

**Enable (operator only):**

1. Set `dispatcher.sccacheCiRo = true` in `modules/rites/_ci-slots.nix`,
   generate the shared var on the dispatcher host, and inspect `git status`:

   ```sh
   host=$(nix eval --raw .#lib.ciDispatcher.host)   # currently cerberus
   CLAN_NO_COMMIT=1 clan vars generate "$host" --generator sccache-ci-ro-garage-key
   git status -- vars sops
   ```

   Commit the gate and `vars/shared/sccache-ci-ro-garage-key`.
2. Render the prod nixidy manifests and verify **only two new files** are
   added (`GarageBucket-sccache-ci.yaml` and `GarageKey-sccache-ci.yaml`
   must stay untouched):

   ```sh
   out=$(nix build --no-link --print-out-paths .#nixidyEnvs.x86_64-linux.prod.environmentPackage)
   dst=modules/noosphere/taghmata/nixidy/manifests/prod/garage-operator
   for f in GarageKey-sccache-ci-ro SopsSecret-sccache-ci-ro-s3-import; do
     install -m 0644 "$out/garage-operator/$f.yaml" "$dst/$f.yaml"
   done
   git status --porcelain -- modules/noosphere
   ```

   Commit, merge, sync `garage-operator` in ArgoCD, and verify
   `GarageKey/sccache-ci-ro` is Ready with `read: true, write: false,
   owner: false` on `sccache-ci` only. Probe via `aws s3api` port-forward
   that `get-object` / `list-objects-v2` succeed on `sccache-ci`, while
   `put-object` / `delete-object` on `sccache-ci` and `get-object` on
   `sccache` return `AccessDenied`.
3. Pause and drain slots. Deploy **slot hosts first** (`ryza`, `luna`,
   `sol`, `terra` — they accept both 5- and 6-field `stage` payloads),
   then deploy `cerberus` (Caddy RO route + dispatcher `LoadCredential`).
   Unpause and verify on a fork PR: `! test -e /run/ci-sccache/credentials`,
   the access key ID in
   `/run/credentials/forgejo-one-job.service/sccache-ro-credentials`
   matches `vars/shared/sccache-ci-ro-garage-key/access-key-id/value`,
   `PUT` fails with 403, and `_round-trip-cache-report` records cache hits;
   verify a trusted master push still populates the cache with RW.

**Rotation:** `CLAN_NO_COMMIT=1 clan vars generate cerberus --generator
sccache-ci-ro-garage-key --regenerate`, re-render
`SopsSecret-sccache-ci-ro-s3-import.yaml`, sync `garage-operator`,
`kubectl --context default -n garage-operator delete garagekey
sccache-ci-ro` (the operator snapshots `importKey` on creation), and
deploy `cerberus` (updates dispatcher + Caddy key ID; no slot-host deploy).

**Rollback:** pause and drain slots, set `dispatcher.sccacheCiRo = false`,
and deploy **`cerberus` first** (stops sending the 6th field and closes
the Caddy RO route). Before rolling any slot host back to a generation
**older than this change**, verify every slot is stopped and cleanly
scrubbed — `sudo find /run/microvm-credentials -name '*sccache-ro-credentials*'`
must print nothing (an older `slotctl scrub` `rmdir`s the credential dir
and fails on an unknown leftover file). Then deploy the slot hosts. To
revoke the RO key in Garage, revert the var and the two manifests and sync
`garage-operator` with prune (`GarageBucket/sccache-ci` and RW
`GarageKey/sccache-ci` are unaffected).

#### Ryza takeover (HOM-32 PR 12, operator flip)

Three settings, the arguments at the top of `modules/rites/_ci-slots.nix`.
Change them there, never per machine:

| Setting | Default | Meaning |
|---|---|---|
| `takeover` | `false` | Off: nothing changes. |
| `untrustedTakeover` | `false` | Your acknowledgement that `nix` is taken while trust or trusted egress is off. |
| `ryzaSlots` | `2` | Three std slots (two 4 GiB plus the 8 GiB planner) require raising Ryza to at least 28 GiB in `modules/taghmata/_tofunix/_ryza-memory.nix`. |

The fourth, `takeoverLabels`, is gone since HOM-32 PR 16: the takeover
serves `nix` only. It used to choose between `["nix-vm" "nix-eph"]` and
`["nix" "nix-vm" "nix-eph"]`; the label discussion below is that history.

With `takeover = true`:

- Pools `ugalabugala` and `noosphere-user` serve `nix` for the
  owner's whole queue (`"owner"`) and get a trust allowlist with
  `trust.users = ["manjo"]`:
  - ugalabugala: rust-app-template 9, pilot 30, fishing 8, nopresh 7 and
    omnissiah 1;
  - noosphere: auspex 221 and mushroom-farmer 188.

  No repo trusts its schedules. sccache stays the separate per-pool PR 10
  gate. `noosphere-org` stays untrusted; it serves `nix` too since PR 16
  (before: `nix-eph`).
- Ryza gets `ryza-eph-2` (and `ryza-eph-3` with `ryzaSlots = 3`). These are
  std slots: 2 vCPU, 50 + 20 GiB sparse, taps `vm-eph-2`/`-3`, subnets
  `10.99.3.0/24`/`10.99.4.0/24`. `ryza-eph-2` is the 8 GiB planner slot
  (HOM-215): besides `nix` it also serves `nix-planner` for the Machines
  workflow's `update` job. `ryza-eph-1` and `ryza-eph-3` stay 4 GiB.
  Cerberus gets one dispatcher instance per slot.
- Ryza loses its persistent runner (`forgejoRunner`,
  `isolation = "microvm"`, the `forgejo-runner-microvm` import), both
  `ryza-ci-<forge>` guests and its shared CI credentials: no
  `forgejo-runner-*`, `nix-ci-signing-key`, `ncps-upload-auth` or
  `sccache-garage-key` on Ryza. The guests' state directories stay hidden
  from the slots (`legacyVMs`) until you remove them.

Ryza serves `nix` (and `ryza-eph-2` also `nix-planner`), not `nix-machines`.
A guest registers only its job's own label. The Machines workflow's builds
and manifests run on large node slots; its update job runs on Ryza's
`nix-planner` slot (HOM-215). The build job never runs on these std slots.

**Capacity.** Each std slot's slice is 2 vCPU, sized at guest memory plus
one GiB for QEMU and virtiofsd: 5 GiB for the 4 GiB slots, 9 GiB for the
8 GiB planner. Hermes is capped at 6 GiB (gateway) plus 2 GiB (dashboard).
Ryza has 8 vCPU / 24 GiB (HOM-215).

| Slots | CPU quota | Memory caps | RAM left at the caps |
|---|---|---|---|
| Before takeover: 2 `nix-vm` guests + 1 slot | 8 vCPU | 14 + 5 + 8 = 27 GiB | Overcommitted at the then 24 GiB |
| 2 (current) | 4 vCPU | 5 + 9 + 8 = 22 GiB | ≈ 2 GiB at 24 GiB |
| 3 (requires at least 28 GiB) | 6 vCPU | 5 + 9 + 5 + 8 = 27 GiB | ≈ 1 GiB at 28 GiB |

Kernel, Blocky (LAN DNS), tor, nix-daemon and sshd share what's left.
These are caps, not reservations, and the guests balloon. With three
slots, run the memory check under **Verify**. Each claim needs 130 GiB
free on Ryza's 350 GiB disk (100 GiB overlay + 20 GiB `/var` + 10 GiB
headroom). There is no reservation: three worst-case std jobs can grow
to 360 GiB, before counting the host. A job from a fork PR can fill its
images on purpose.

**Inventory (2026-11-26).** These are the workflows on the default branches,
read anonymously from both forges. Private repos and the non-public
`monolith-softworks` org aren't visible that way. **Check them in the UI**
before taking `nix`, because `"owner"` dispatches them too. No job sets
`timeout-minutes` except `machines.yml`. Runner caps apply: host runners
get 3 h on Cerberus (6 h after PR 11) and 6 h on noosphere. A slot allows
90 min untrusted and 3 h trusted.

| Repo (id) | Workflow / job | Label | Trigger | Host credentials or egress it uses | In a slot, untrusted |
|---|---|---|---|---|---|
| uga rust-app-template (9) | ci `ci-pure`, `ci-android` | `nix` | push master, PR | ncps upload | degrades: no upload |
| | ci `ci-impure` | `nix-vm` | push master, PR | sccache (round trips), ncps upload; `publish` skips (no REGISTRY_* here) | degrades: compiles uncached, no upload |
| | advisories | `nix` | cron 06:17, dispatch | `ADVISORY_PR_TOKEN` (repo secret, push to the forge), sccache | degrades: full template compile uncached (≈11 min measured) |
| uga pilot (30) | ci `ci-pure`, `ci-android` | `nix` | push master, PR | ncps upload | degrades |
| | ci `ci-impure` | `nix` | push master, PR | **zot**: `publish` with REGISTRY_* (set by tofunix, `_tofunix/fabricata.nix`), ncps upload | **breaks on master**: Caddy's 403 for `zot.noosphere.uk` |
| | advisories | `nix` | cron, dispatch | `ADVISORY_PR_TOKEN` | degrades |
| uga fishing (8) | ci | `nix` | push master, PR | `REGISTRY_TOKEN` to `vars.REGISTRY` (the forge registry), ncps upload | degrades; breaks if `REGISTRY` is not a forge |
| uga nopresh (7) | build-and-push | `nix` | push master | `REGISTRY_TOKEN` to the forge registry, ncps upload | degrades |
| uga magos (6) | update-flake | `nix` | cron 04:00, dispatch | the job token pushes `flake.lock` to the forge | works |
| uga omnissiah (1) | machines `update` | `nix-planner` (HOM-215) | cron, dispatch | AGit PRs as ci-bot (`CI_PUSH_TOKEN`), ntfy, ncps; 120 min | must not land on a std `nix` slot: **asserted** |
| | machines `manifests`/`build` | `nix-machines` (PR 11) | cron, dispatch | AGit PRs as ci-bot (`CI_PUSH_TOKEN`), ntfy, ncps; 60/350 min | must not land: **asserted** |
| noo auspex (221) | ci `ci-pure` | `nix` | push master, PR | ncps upload | degrades |
| | ci `ci-impure` | `nix` | push master, PR | ncps upload; `publish` skips unless REGISTRY_* are set by hand (auspex is not in `_products.nix`) | degrades |
| | advisories | `nix` | cron, dispatch | `ADVISORY_PR_TOKEN` (forge.noosphere.uk) | degrades |
| noo mushroom-farmer (188) | ci | `nix` | push master, PR | ncps upload (its comment relies on it), artifacts to the forge | degrades: Godot exports rebuilt each run |

Repository Actions secrets reach a run whatever the slot's trust, except in
fork and AGit PRs. "Trusted" here means the run gets:

- the CI signing key and ncps netrc;
- the sccache key, only if the pool enables it (PR 9/10);
- the trusted egress source.

Every slot reaches the forges and ncps reads. Zot, ntfy and Garage
answer only the trusted source. PR runs are untrusted by design: no upload
and no sccache.

**Which labels (history; PR 16 settled it).** Since PR 16 the takeover
always serves `nix` alone: the "with `nix`" rules below always apply, and
taking `nix` needs trust plus trusted egress, or `untrustedTakeover`. The
two former choices were:

- **`["nix-vm" "nix-eph"]` (the PR 12 default).**
  - Only the slots serve these labels.
  - Nothing breaks untrusted. The one `nix-vm` job, rust-app-template's
    `ci-impure`, compiles uncached and uploads nothing, as any untrusted
    run does today. Trusted, it uploads.
  - No trust requirement, and PR 11 is not needed: `machines.yml` on `nix`
    is not served.
  - The security win of PR 12 is complete: no credentialed `nix-vm` guest
    on the host that runs Hermes.
  - `nix` stays on the node host runners until PR 13 takes it.
- **`["nix" "nix-vm" "nix-eph"]`.**
  - `nix` is shared with the Terra, Luna and Sol host runners, which poll
    about every 2 s. A slot claims a job, registers and boots first. A node
    runner that frees up in that window takes the job, and the slot idles
    until its 5-minute bounded pickup ends. Under load this is the common
    case, while `nix-vm` jobs wait for a slot.
  - With `"owner"`, every private manjo repo's `nix` jobs also reach Ryza.
  - Untrusted, pilot's master publish fails whenever `ci-impure` lands on a
    slot, and no slot-run master build reaches ncps.
  - So taking `nix` is asserted to need either `trustedJobs` with
    `egress.trusted` on every slot host (Ryza: `ryza-eph-trusted`), or
    `untrustedTakeover = true`, your acknowledgement of the table's
    "breaks" and "degrades" rows. PR 13 adds `nix` on large slots
    independently; there is no need to add it to Ryza's labels.

**Stolen jobs.** When a node runner takes a job a slot claimed, the job is
`running` but not in the slot. The dispatcher delivers trust only after
the slot's own runner row reports `active`. Forgejo sets that only when
the runner calls `UpdateTask` or `UpdateLog`, and a busy forgejo-runner
calls them every second. Until then it logs
`target running; this slot's pickup unconfirmed (runner N idle); nothing delivered`
and gives up untrusted after 10 min.

**Kill switches with the takeover on.** Pause is the immediate stop:
`sudo touch /run/forgejo-ephemeral/pause` on Cerberus (see "Pause before
maintenance"). To turn trust or trusted egress off, change only data in
`_ci-slots.nix`: `dispatcher.trustedJobs = false` and/or
`egress.trusted = null`, and set `untrustedTakeover = true` in the same
commit (the takeover always takes `nix`). Then deploy as in
"Trust-only rollback". No code edit, and no rollback of the takeover.

**Assertions** (fleet module, both ends):

1. `dispatcher.remote = true` (PR 7).
2. Trust plus trusted egress, or `untrustedTakeover` (the takeover takes `nix`).
3. `.forgejo/workflows/machines.yml` exists and runs on no std label.
   Only `runs-on: <label>`, optionally with a leading `- ` and a comment, is
   understood. Any other line naming `runs-on` and any quoted key with an
   escape fails closed. A merge key copies a mapping whose own `runs-on`
   line is checked too. That covers lists, block scalars, flow
   mappings, aliases, expressions and CRLF. Only this file is checked:
   another omnissiah workflow on a slot label just runs in a slot, and must
   not make Ryza and Cerberus undeployable. The guard is for the operator;
   the served label set is the real boundary.
4. No persistent runner on a slot host.

A trusted repo also needs the following before trust helps it. Otherwise
its runs stay untrusted and the dispatcher logs why:

- an exact-name branch protection rule on `master` whose push and merge
  allowlists name only `manjo` and no team;
- no unprotected file patterns;
- no write deploy key;
- no writers outside `manjo` (the HOM-31 PRECONDITION in
  `_forgejo-ephemeral-trusted.nix`).

Check this for 30, 8, 7, 1, 221 and 188; 9 has it already. Don't schedule
auto-merges of fork PRs in these repos.

**Flip.**

1. Preconditions: PRs 7–10 live.
   - With `nix`, also PR 11, and either the trust flip done and verified
     (a rust-app-template master merge logs `trusted: … delivered`),
     Ryza's trusted egress verified (PR 8 checks) and the branch
     protection above, or `untrustedTakeover = true`. In the UI, check the
     private `manjo` repos on both forges for jobs on these labels that
     need more than the table allows.
   - Optional: the PR 9/10 flips (`sccacheCi`, the Garage key,
     `pools.ugalabugala.sccache.enable`). Without them no slot run gets
     sccache, trusted or not.
2. Check Ryza's disk: `sudo btrfs filesystem usage -g /` and
   `sudo du -sh /var/lib/microvms/ryza-ci-*`.
3. Drain the `nix-vm` guests: wait until no job runs on `nix-vm` on either
   forge (Actions → Runs), or cancel what you don't need. Pause every slot
   on Cerberus (`sudo touch /run/forgejo-ephemeral/pause`) and wait for
   the drain checks under "Pause before maintenance".
4. Set the arguments in `modules/rites/_ci-slots.nix` (`takeover ? true`,
   and the others you chose), merge, and deploy **Ryza first**. It accepts
   the new slots and drops the guests. Right after, with the guests
   stopped (`systemctl list-units 'microvm@ryza-ci-*'` shows nothing),
   remove their images so the slots' 80 GiB check-space has room:
   `sudo rm -rf /var/lib/microvms/ryza-ci-ugalabugala /var/lib/microvms/ryza-ci-noosphere`.
   Also remove `/var/lib/microvms/ryza-ci` if you no longer need it. Check
   that `sudo btrfs filesystem usage -g /` shows at least 80 GiB free.
   Then deploy **Cerberus**, which starts dispatchers for the new slots,
   and unpause.
5. Delete Ryza's persistent runner rows on **both** forges. As manjo, go to
   **User settings → Actions → Runners** (or Site Administration → Actions
   → Runners) and use the delete action on the row named `ryza` whose UUID
   matches the var:
   - forge.ugalabugala.org: `vars/per-machine/ryza/forgejo-runner-ugalabugala/uuid/value`
     (`36303837-3763-6434-6362-376564613230`);
   - forge.noosphere.uk: `vars/per-machine/ryza/forgejo-runner-noosphere/uuid/value`
     (`63663530-3531-3864-6362-336466363665`).

   Delete, don't rotate: a deleted runner's token is refused from then on.
6. Remove the obsolete vars and commit:

   ```sh
   git rm -r -- vars/per-machine/ryza/forgejo-runner-ugalabugala \
     vars/per-machine/ryza/forgejo-runner-noosphere
   ```

7. Remove Ryza from the shared CI credentials' recipients (deferred from
   PR 7). Use the commands under **Rotation** in "Trusted `nix-eph` jobs"
   above: `git rm` the three `machines/ryza` links, then `clan vars fix`
   from Terra and Phalanx. With trust on, Cerberus also declares the two
   upload credentials, so `clan vars fix cerberus` works for those.
   Commit. The legacy paths stay listed in `legacyVMs`, which is harmless
   (`-` paths).

**Verify.**

- On Ryza, `systemctl list-units 'microvm@*'` shows only the
  `ryza-eph-*` slots. `ip -br link` has their `vm-eph-*` taps and no
  `vm-ci-*` tap. `ls /run/secrets/vars` has none of `nix-ci-signing-key`,
  `ncps-upload-auth`, `sccache-garage-key` or `forgejo-runner-*`.
- On Cerberus, `systemctl list-units 'forgejo-ephemeral-dispatcher@*'` shows
  one per slot, and each journal has `identity verified`.
- A Hermes PR on rust-app-template runs `ci-impure` on a slot (`nix-vm`) and
  logs `untrusted: … fork or AGit pull request`.
- A rust-app-template master merge runs `ci-impure` on a slot. With trust
  on it logs `trusted: … delivered` and uploads appear in ncps. Don't expect
  sccache hits unless step 1's optional PR 9/10 flips are done. With `nix`
  and trust, a pilot master merge publishes to zot from a slot (the job
  log shows the push).
- **Memory.** Run as many concurrent jobs as there are slots (for example
  dispatch rust-app-template's CI a few times). On Ryza, check:
  - `free -g` and `cat /proc/pressure/memory`: `full avg60` stays near 0;
  - `journalctl -k -b | grep -i -E 'oom|out of memory'` prints nothing;
  - `systemctl status hermes-gateway blocky` shows both still running.

  If memory pressure shows up with 3 slots, go back to 2.
- Both forges' runner lists show no `ryza` or `cerberus` persistent row.
  Expect `eph-*` rows for busy slots and persistent rows only for nodes
  not yet retired by the large-slot rollout below.

**Rollback.** Since HOM-32 PR 14 this needs PR 14 reverted first: it
removed the persistent runner modules and `forgejo-runner-register`.

1. Pause and drain all slots on Cerberus.
2. Do all the vars work first, before any Ryza deploy. Skip whatever steps
   5–7 didn't remove:
   - `clan vars generate ryza --generator forgejo-runner-ugalabugala` and
     `--generator forgejo-runner-noosphere`;
   - set `takeover ? false` locally, so Ryza declares the shared generators
     again;
   - `clan vars fix ryza --generator nix-ci-signing-key`,
     `--generator ncps-upload-auth` and `--generator sccache-garage-key`.
     Check each `vars/shared/<gen>/<file>/machines/ryza` link exists;
   - commit everything together.

   `clan machines update` only generates *missing* vars. Without these
   steps, Ryza would declare secrets it can't decrypt.
3. Deploy Cerberus (it stops dispatching the extra slots), then Ryza once.
   The guests come back with empty disks.
4. Register with `nix run .#forgejo-runner-register -- ryza`. Remove the
   extra slots' control directories, which are no longer hidden from
   `ryza-eph-1`:
   `sudo rm -rf /var/lib/microvms/ryza-eph-2 /var/lib/microvms/ryza-eph-3`.
5. Unpause.

This puts the shared keys back on the host that runs Hermes. PR 15 rotates
them anyway.

#### Large slots on Luna, Sol and Terra (HOM-32 PR 13, operator only)

Merge alone changes no machine. Roll out **Luna → Sol → Terra**, completing
each node before starting the next. Terra holds the cluster SOPS age key.
The live starting point is PR 11's host runners and the PR 12 Ryza takeover
(two std slots, `nix-vm` and `nix-eph`, trust and trusted egress initially
off). The dispatcher and egress guard are both on Cerberus today, but are
separate roles. Check `dispatcher.host` and `guard` in
[`_ci-slots.nix`](../modules/rites/_ci-slots.nix) before deploying.

| Node | Large slot | Guest / host slice memory | Untrusted / trusted SNAT |
|---|---|---|---|
| Luna | `luna-eph-1` | 3 / 4 GiB | `192.168.1.241` / `192.168.1.242` |
| Sol | `sol-eph-1` | 4 / 5 GiB | `192.168.1.244` / `192.168.1.245` |
| Terra | `terra-eph-1` | 4 / 5 GiB | `192.168.1.246` / `192.168.1.247` |

Each node gets one 2-vCPU slot with 150 + 60 GiB sparse images (HOM-57
raised the large class's `/var` from 20 GiB; both sizes are the class's,
never a slot's). A job is claimed only with at least 320 GiB free on
`/mnt/storage`: the images, a 10 GiB margin, and 100 GiB for the disk's
other tenants
(Garage's local-path data and the 50 GiB swapfile), which keep growing
during a 5-hour job, partly from that job's own ncps uploads. Slot
state and images live in `/mnt/storage/microvms`; the slot requires
the mount so it cannot fall back to the root device holding etcd.
`IOWeight` is not a bandwidth limit (NVMe uses no IO scheduler), so the
job's image writes compete with Garage on that disk instead.

The claim-time check does not see growth during the job. A disk-full
alert for `/mnt/storage` already exists generically: the nodes are
scraped by kube-prometheus-stack's node-exporter DaemonSet
(`job="node-exporter"`; `prometheus-stack/nodes.nix` leaves taghmata
machines to it), and its bundled `NodeFilesystemSpaceFillingUp`
(15 %/10 % left and predicted to fill) and
`NodeFilesystemAlmostOutOfSpace` (5 % warning, 3 % critical, `for:
30m`; rendered `prometheus-grafana/PrometheusRule-prometheus-node-exporter.yaml`)
match every mount point, so `/mnt/storage` too, and reach ntfy through
the per-severity receivers. **Follow-up:** confirm in Prometheus that
`node_filesystem_avail_bytes{mountpoint="/mnt/storage"}` exists for all
three nodes, and consider a tighter absolute threshold there (Garage has
no alerting of its own, and 30 minutes at 3 % is late for a disk that
also holds Garage's data).

Those alerts fire far below the slot's own 320 GiB floor. If ncps or
unbounded Garage buckets push `/mnt/storage` under 320 GiB, the large
slot quietly stops claiming: the dispatcher logs `pre-claim check-space
failed: disk-space-low` once and nothing alerts, so `nix-machines` jobs
just queue. When large jobs queue, check `df -h /mnt/storage` on the
nodes first.

The WD SN700 at `/mnt/storage` holds the node slot images, Garage, swap,
and 67 of 81 Longhorn replicas in the December 2026 inventory, including
CNPG data and WAL volumes. The Longhorn manager's `/var/lib/longhorn`
hostPath does not tell you where individual replicas are. Check the
configured disks before staging:

```bash
kubectl --context default -n longhorn-system get nodes.longhorn.io \
  -o jsonpath='{range .items[*]}{.metadata.name}{": "}{range .spec.disks.*}{.path}{" "}{end}{"\n"}{end}'
```

etcd's WAL is on the separate Kingston root NVMe, which also serves
host store reads through virtiofs. Keep the etcd WAL fsync gate during
the canary; SN700 write latency, CNPG lag and Longhorn health measure
the risk from raising the slot's write cap on the shared image disk.

The guest is the node's CI memory reservation
(`services.imperium.forgejoEphemeral.nodeMemory` since PR 14, formerly the
host runner's `resources.memory`: 3 GiB on Luna and 4 GiB on Sol/Terra,
asserted at evaluation). The slice's `MemoryMax` is 1 GiB above the guest,
for QEMU and support processes, and kubelet's `system-reserved` is that
whole cap (4 GiB on Luna, 5 GiB on Sol/Terra). Nodes also take a
`kube-reserved` (1 GiB by default; none yet on Luna and Terra) and a hard
eviction at `memory.available` < 100 MiB, per node in
`modules/taghmata/rke2/kubelet.nix`. These are **real limits on the
pods**, not just scheduler accounting: kubelet sets `kubepods.slice`'s
`memory.max` to capacity minus both reservations and evicts pods within
the threshold of it, and pods don't swap. Read the pods' working set
with the slot busy before raising any of them (that file's header). The
slot slice itself is not limited by them. What protects etcd is
`MemoryMax` (a hard cap) and `OOMScoreAdjust=1000` on the slot VM and
every support process, making the slot the first target under global
OOM rather than etcd (Burstable etcd and apiserver pods sit around
930–970). `MemoryHigh` is 256 MiB
under `MemoryMax` (guest + 768 MiB, e.g. 3840M on Luna): it only
throttles QEMU, virtiofsd and page-cache overhead in the last 256 MiB
before the cap. It must stay above the guest size: the guest's memfd is
charged to the slice and cannot be reclaimed, so with `high` at the
guest size a guest that has touched its RAM keeps the slice over `high`
for good and every further charge (virtiofsd's store reads, image
writes through the page cache) is throttled to a crawl (measured: cold
reads from about 2 GiB/s to under 1 MiB/s). The canary records the
slice's `high` events (below). Changing any of the kubelet values
restarts `rke2-server`: roll it out one node at a time.
For CPU, the slice's `CPUQuota` (200 %) is only a ceiling. Under
contention, `forgejo.slice`'s `CPUWeight=20` protects pods. The slot's
host-side I/O is capped by the node slot write limit
(`IOWriteBandwidthMax`, 40 MB/s) on O_DIRECT images. Its share of
the ncps relay is capped by its tap limits. See the 2026-11-30 lesson
below.
Large slots replace both user pools' (`ugalabugala` and `noosphere-user`)
labels with `nix` and `nix-machines`, preserving both forges' former
host-runner labels. The org pool keeps its std labels (`nix` since PR 16,
`nix-eph` before), and so do the user pools on std slots. The dispatcher selects a job using the slot's pool
labels; only a large slot can take a 350-minute Machines build. A host
runner on another node can still take it until that node is retired.

**Prepare.** Complete [Trusted slot egress](#trusted-slot-egress-hom-32-pr-8-opt-in)
and [Trusted nix-eph jobs](#trusted-nix-eph-jobs-hom-31-opt-in) on Ryza
first, from pinned revisions, including the PAT, live Caddy and trusted
upload checks. Globally pause and drain before **any** switch that
touches dispatchers, including the first PR 8 guard switch if guard and
dispatcher share a host. Audit `manjo/omnissiah` against the trust
preconditions there, including default-branch contents and protection,
writers, and deploy keys. Omnissiah schedules are opted into trust only
when a node slot is enabled and still go through the same checks. The
Machines workflow needs trust for ncps upload and the closure check;
`update` opens a `flake.lock` pull request as ci-bot instead of pushing,
because master is protected ([Machines pull requests](#machines-pull-requests)),
and the manifests job also uses ntfy, which needs trusted egress.

Before staging the first node, opt Ryza into
`dispatcher.protectStdSlots = true` in `_ci-slots.nix` (default off so
the merge does not change Ryza). It is safe to flip now that
`MemoryHigh` sits above the guest (4864M for Ryza's 4 GiB guests, 5G
cap); Ryza's slots get `OOMScoreAdjust=1000` and that throttle only.
With Ryza trust and trusted egress
verified, also add `nix` to Ryza's labels as in
[Ryza takeover](#ryza-takeover-hom-32-pr-12-operator-flip) (done in #95;
since PR 16 the takeover serves `nix` only, with no setting). Pause and
drain, switch Ryza and then the dispatcher from the same pinned
revision, and verify trusted `nix` pickup and upload on Ryza before
retiring the first node's runners. Do not use `untrustedTakeover`.
Ryza adds two slots for general `nix`, not `nix-machines`.

**Capacity (expect this).**

Per forge (slots are shared by both forges' user pools):

| Phase | `nix` | `nix-machines` |
|---|---|---|
| Today | 3 host runners (one per node) | the same 3 |
| A node staged (no slot yet) | the other nodes' host runners, plus Ryza's 2 std slots once `nix` is added | the other nodes' host runners |
| Canary | **only the canary slot** (every other runner on those labels is drained or paused) | **only the canary slot** |
| After a node | remaining host runners + the node's large slot (+ Ryza's 2 std slots) | remaining host runners + the node's large slot |
| After Terra | 3 large slots + Ryza's 2 std slots | **3 large slots only**, shared with `nix` |

- Staging removes two runner instances (one per forge) and enabling
  adds one slot that both user pools share, so each node returns
  about half its former capacity.
- During the canary both labels are **out** on that forge except for
  the canary slot, for as long as the canary and the trusted Machines
  acceptance take (the Enginseer build alone can take hours). Schedule
  it when no Machines run or deploy is expected; announce it.
- After Terra, the 3-day Machines run (13 builds of up to 350 minutes)
  can hold all three large slots for hours. Untrusted fork PRs on `nix`
  can also take a large slot for up to 90 minutes each, ahead of a
  trusted Machines job. A per-label `maxSlots` that reserves a large
  slot for `nix-machines` is a possible follow-up, not part of this PR.
- **Recommendation (done in #95):** add `nix` to Ryza's labels (above)
  **before staging Luna**, not after Terra: it costs nothing on the
  labels' isolation (fork PRs already reach the node host runners on
  `nix` until they are retired), and it keeps general `nix` capacity
  while each node is staged and after Terra, when `nix-machines` holds
  the large slots. If Ryza's trusted egress is not ready, do it at the
  latest before Terra.

The router DHCP pool is **unknown**. ARP silence is not a reservation.
Exclude the dedicated addresses from DHCP as soon as router access is
available, including Ryza `.240` and `.249`; `.243` belongs to keksic.
Before enabling a node, run `sudo arping -D -c 3 -I enp1s0 <address>` on
that node for each of its two addresses while they are not assigned.
Stop on a reply or probe error. `forgejo-ephemeral-snat.service` checks
`arp_ignore=0` and `arp_filter=0` on both `all` and `enp1s0`, probes on
physical `enp1s0` **before** assigning the /32s to `dummy-ci-snat`, and
leaves the physical uplink's configuration and addresses untouched.
The node answers ARP on `enp1s0` with those sysctls, and iptables
[`SNAT --to-source`](https://man7.org/linux/man-pages/man8/iptables-extensions.8.html#SNAT)
does not require the address on the outbound interface. The dummy has
no routes and is not required for network-online. RKE2
v1.35.10+rke2r1 (the evaluated `services.rke2.package`) bundles
rke2-calico v3.32.200 (Calico v3.32.2), whose [first-found
defaults](https://github.com/projectcalico/calico/blob/v3.32.2/node/pkg/lifecycle/startup/autodetection/autodetection_linux.go)
exclude `^dummy.*`; [k3s `GetHostnameAndIPs`](https://github.com/k3s-io/k3s/blob/v1.35.0%2Bk3s1/pkg/util/net.go)
falls back to [apimachinery's default-route address selection](https://github.com/kubernetes/apimachinery/blob/v0.35.0/pkg/util/net/interface.go),
so it cannot choose this routeless dummy. The [RKE2 Calico chart](https://github.com/rancher/rke2-charts/tree/main/charts/rke2-calico/rke2-calico/v3.32.200)
sets `firstFound: true` when autodetection is unset, and the repo's
`rke2-calico` HelmChartConfig only pins the MTU. Slot start and the PR 8 trusted-egress
preflight check presence on the dummy and probe for duplicates via
`enp1s0`; trusted egress also watches the dummy and withdraws its rule
if the address disappears. Ryza keeps its existing uplink behavior.
Unlike networkd's ACD on Ryza, nothing keeps watching for a conflict
after the dummy is set up: a device that later takes an address is
found by the next slot start's probe (and, for the trusted source, the
probe before every use), not at once. Do not bypass a refusal.

**ARP flux on a node's second NIC.** With `arp_ignore=0` every NIC
answers ARP for every local address. On Luna, `enp2s0` (Longhorn, same
L2) therefore answered for the dummy's /32s too. Two things broke. The
probes refused the addresses as duplicates of luna's own MAC. And the
router could learn a /32 on `enp2s0`'s MAC and send the slot's return
traffic there, where the slot's inbound chain (`-i enp1s0` only) drops
it. Node networking stays as it is (no sysctl or link change).
`forgejo-ephemeral-snat.service` now also owns an nftables `arp`-family
table, `ci-snat`: ARP whose sender is one of the node's two CI /32s
(replies and requests) is dropped on every interface except `enp1s0`.
It is loaded before the /32s are added and removed after the dummy is
deleted, and no other unit (iptables-nft, Calico, `firewall.service`)
touches it. After adding the addresses the unit sends a gratuitous ARP
for each on `enp1s0` (`CI SNAT: announced … (gratuitous ARP)` in its
journal), so a neighbour that cached `enp2s0`'s MAC moves to the
uplink. Check it with `sudo nft list table arp ci-snat`; the `counter`
counts the answers it suppressed. A node slot's start refuses
(`ARP table 'arp ci-snat' for … is missing`) while the table or its
untrusted /32 is gone; restart `forgejo-ephemeral-snat` to restore it. Ryza does not get the table: its
/32s are on its only LAN NIC (`ens18`), so it has no second NIC to
answer for them.

The duplicate-address probe (`ci-address-probe`, shared by the SNAT
unit, slot start and the trusted egress) stays as defence in depth.
`arping -D` stops at the first reply. When that reply came from one of
this host's physical NICs (no link kind, so never a veth, tap, bridge,
dummy or Calico's `ee:ee:ee:ee:ee:ee`) and the address is configured
here, a second probe collects every reply for 3 s. It must send, hear
that NIC again and hear nothing else; a foreign or unreadable reply is a
conflict and a blind probe is a failure. The journal names the NIC that
answered (`… reply from this host's own enp2s0 (…), ARP flux`).

**Deploying a change to the SNAT, probe or trusted-egress units on a
host with live slots** (Luna, Ryza) restarts `forgejo-ephemeral-snat`
and the trusted-egress units, and with them the slot's guard and any
running job. Globally pause the dispatcher first (`sudo install -d -m
0700 /run/forgejo-ephemeral` then `sudo touch
/run/forgejo-ephemeral/pause`). Wait until the pinned SSH `observe`
check shows each affected slot idle with no staged run, then deploy
Luna and Ryza one at a time. Unpause only after the SNAT unit is active,
`nft list table arp ci-snat` lists both /32s (Luna), and the slot's next
preflight passes.

**Pin and check every switch.** Use separate reviewed, committed
revisions for stage, enable and, if needed, rollback. Keep all earlier
nodes' live settings in each revision; do not deploy a moving branch,
the dirty checkout, or use a pre-rollout revision for a partial rollback.
Before merging, compare the default-off merge candidate to the pinned
unchanged baseline (`7bbca6d3c7ed7500cf98b2159b7781cf0a71fce8` for this
review). If the base advances, review and pin the replacement base
first. From the repository root, set `base_rev` and `merge_rev` to the
full reviewed SHAs and require all 12 toplevel derivations, including
Ryza, to match:

```bash
paths() {
  nix eval --json "git+file://$PWD?rev=$1&shallow=1#nixosConfigurations" \
    --apply 'builtins.mapAttrs (_: machine: machine.config.system.build.toplevel.drvPath)' |
    jq -eS 'select(length == 12)'
}
base_paths=$(set -o pipefail; paths "$base_rev") &&
  merge_paths=$(set -o pipefail; paths "$merge_rev") &&
  diff -u <(printf '%s\n' "$base_paths") <(printf '%s\n' "$merge_paths")
```

That equality is only for the merge, not the opt-in revisions. For each
node, require the pinned live baseline, stage, enable and rollback
outputs to agree on the RKE2 units and kubelet flags (including
`system-reserved`), registries, kernel and kernel parameters, and
`40-enp1s0.network`. Check the pinned candidate against the actual live
host as well; a fixture comparison is not a live drift check.

From the repository root in Bash, set `rev` to the exact approved commit
SHA for the step (update it at each revision change) and `node` to `luna`,
`sol` or `terra`:

```bash
flake="git+file://$PWD?rev=$rev&shallow=1"
slot="$node-eph-1"
allocatable() {
  kubectl --context default get "node/$node" -o json | jq -eS '.status.allocatable'
}
```

Run `before=$(allocatable)` once before staging each node, or before
starting a standalone rollback; stop if it cannot be read. Keep that
baseline across the stage and enable revisions.
For **each** stage, enable or rollback switch, run the
[PR 11 OK/STOP drift check](#machines-workflow-nix-machines) with the
same `node` and `flake` above; skip its example assignments to those
variables. Compare the RKE2 service links, `registries.yaml` and kernel
to the live generation. Proceed only on `OK`; on `STOP`, resolve read
errors or schedule the drift separately as an RKE2 change. In the same
shell (`target` and `toplevel` from that check), compare the candidate
uplink file and capture the live physical interface immediately before
the switch:

```bash
uplink_file=etc/systemd/network/40-enp1s0.network
uplink_candidate=$(cat "$toplevel/$uplink_file") &&
  uplink_live=$(ssh "$target" cat "/run/current-system/$uplink_file") &&
  diff -u <(printf '%s\n' "$uplink_live") <(printf '%s\n' "$uplink_candidate")

uplink_snapshot() {
  ssh "$target" bash -s <<'EOF'
set -euo pipefail
addresses=$(ip -4 -o addr show dev enp1s0)
printf '%s\n' "$addresses"
awk 'NR == 1 { ok = ($3 == "inet" && $4 ~ /\/24$/) }
     END { exit !ok }' <<<"$addresses"
routes=$(ip route show table all dev enp1s0)
printf '%s\n' "$routes"
# Felix (proto 80) never routes via enp1s0 in VXLAN mode: must be 0.
awk '/ proto 80( |$)/ { n++ } END { print "enp1s0 proto 80 routes:", n+0; exit n > 0 }' <<<"$routes"
SYSTEMD_COLORS=0 networkctl --no-pager --lines=0 status enp1s0 |
  awk '$1 == "State:" || $1 == "Online" { print }'
EOF
}
# Pod churn changes this all the time: information only, never diffed.
felix_routes() {
  ssh "$target" "ip route show table all | awk '/ proto 80( |\$)/ { n++ } END { print \"all proto 80 routes (info):\", n+0 }'"
}
uplink_before=$(uplink_snapshot) && felix_routes
```

Stop if any comparison or capture fails. Switch the one node with
`clan machines update --flake "$flake" "$node"`. Immediately capture
again (also after any reboot); require the primary `/24` first and no
change in enp1s0's IPv4 addresses, its routes in every table, or its
networkd State/Online lines (IPv6 addresses and the node-wide Felix
route count are deliberately left out):

```bash
uplink_after=$(uplink_snapshot) &&
  diff -u <(printf '%s\n' "$uplink_before") <(printf '%s\n' "$uplink_after")
```

On a node with its slot enabled, after the enable switch and after any
reboot also require
`ssh "$target" systemctl is-active forgejo-ephemeral-snat` to print
`active` (and `ip -4 -o addr show dev dummy-ci-snat` to list both /32s).
The unit waits up to 60 s for enp1s0's IPv4 address, is bound to the
enp1s0 device and retries every 10 s on failure; `activating` that
never settles means its ARP probe keeps finding a duplicate (read
`journalctl -u forgejo-ephemeral-snat`). Until it is active the guard
cannot start and the slot refuses every job.

Run PR 11's `kubectl wait` for `Ready` and `etcdctl endpoint health
--cluster` commands, then compare `allocatable` to `before`:

```bash
after=$(allocatable) && diff -u <(printf '%s\n' "$before") <(printf '%s\n' "$after")
```

Stop on any failure or difference; never start the next node while a
node or etcd endpoint is unhealthy. For guard/dispatcher-only switches
on Cerberus, still require the same cluster health and unchanged
allocatable on the rollout node before continuing. Do not switch another
RKE2 host as part of the same operation.

Expected stage diff (the `forgejo-ephemeral-takeover-<node>-transition`
checks list it per node): the two runner units, `forgejo-ci.slice` and
`nix-prune-generations` go; `nix-gc.timer` and
`rke2-clean-dangling-store-links.{service,timer}` (see the GC step)
arrive; `nix-daemon` (min/max-free), `nix-gc` (`OnSuccess=` the cleanup)
and `systemd-tmpfiles-resetup` change.

Expected host-wide enable diff, besides the slot's own 19 units: KSM
(`enable-ksm.service`, merging only QEMU's mergeable pages, so pods are
unaffected, with some `ksmd` CPU cost); `systemd-sysctl` restarts and
reapplies systemd defaults including `rp_filter=2` to existing
interfaces such as `cali*` and `vxlan.calico` (udev already does this
for every new interface), plus IPv4 forwarding (already 1);
`systemd-modules-load` restarts with `tap` and `vhost_net`; `polkit`
restarts; `suid-sgid-wrappers` and `systemd-tmpfiles-resetup` re-run;
`dbus-broker` reloads. Networkd reloads for the new dummy and tap files;
`40-enp1s0.network` is byte-identical in all three states (asserted).
`forgejo-ephemeral-snat.service` creates `dummy-ci-snat`. The guard
requires `firewall.service` and binds to the SNAT unit; any future
firewall restart (for example an `openFirewall` change) or SNAT unit
change cycles the guard, and the slot's `BindsTo` stops a running job,
including a 5-hour Machines build (also true on Ryza for the firewall).
No RKE2 restart is expected.

**Lessons from the luna canary (2026-11-28/29); check each on every node.**

- **A flake update rides along unless pinned.** A stage or enable deploy
  from `master` also carries every `flake.lock` change since the node's
  last deploy, and with it an rke2, registries or firewall rebuild, which
  restarts rke2. Before staging, compare the node's live unit links
  (`readlink -f /etc/systemd/system/rke2-server.service`) with master's
  (`nix eval … .unit.outPath`). If they differ, first deploy the node from
  `master` **alone** (a planned rke2 restart, one node, then the
  Ready/etcd/Longhorn gate), or deploy the stage from its own pinned
  commit.
- **A second NIC on the LAN answers ARP for the slot's addresses.**
  luna, sol and terra each have `enp2s0` (Longhorn) on the same L2. With
  `arp_ignore=0` it answered for the SNAT `/32`s: the duplicate-address
  probe refused the slot, and the gateway could learn the wrong MAC and
  drop the slot's return traffic. `forgejo-ephemeral-snat` now keeps an
  nftables `arp ci-snat` table (only the uplink answers for the CI `/32`s)
  and sends a gratuitous ARP; the slot refuses to boot without that table.
  After enabling, check from another LAN host that `.eph` and
  `.eph-trusted` resolve to the uplink's MAC.
- **Calico must keep the node's address while a slot runs.** With the
  default `firstFound`, the slot tap (`vm-eph-1`, `10.99.2.1`) became the
  node's Calico IPv4 and pod traffic to the node broke until the slot
  stopped. `rke2-calico` now uses `nodeAddressAutodetectionV4.kubernetes:
  NodeInternalIP`. During every canary, watch
  `kubectl --context default get node <node> -o
  jsonpath='{.metadata.annotations.projectcalico\.org/IPv4Address}'` and
  pod readiness while the slot is up.
- **Dispatches are trusted only since #104.** Forgejo's API reports a
  `workflow_dispatch` run with `event: ""`. Before #104 the acceptance
  dispatch ran untrusted. Require the `trusted: … (workflow_dispatch)` line.
- **The guest is the whole memory budget.** Evaluating enginseer needs
  about 2.5 GB resident; luna's 3 GiB guest OOM-killed `nix` until zram
  swap went into the slot guests (#107). Check the node journal for
  `Out of memory: Killed` during the acceptance build.
- **Trusted uploads spool on the slot disk, not in RAM.** `nix copy` to
  ncps first writes the whole compressed NAR to `$TMPDIR`, else `/tmp`.
  In the hook that was `/tmp` on the guest's root tmpfs (50 % of RAM,
  1.5 GiB on luna), so RustRover, ideaIU and intellij-idea failed with
  `No space left on device` and never reached ncps. The hook now spools
  in a fresh root-only directory under `/nix/.rw-store/upload-tmp` (the
  overlay volume) and removes it after each upload. If that directory is
  unusable it logs `push-to-ncps: warning: … unusable` and falls back to
  `/tmp`, so look for that line in the build log. The Sol/Terra host
  runners' hook spools in the host's `/tmp`, which is on disk but is the
  etcd NVMe.
- **Every trusted upload logs one line** (HOM-28), in the job log as
  `<step> (post)> push-to-ncps: …` and on the node in
  `journalctl -u microvm@<slot> | grep push-to-ncps` (the guest's
  serial console; the guest journal dies with the VM). One of:
  `push-to-ncps: ok exit=0 elapsed=Ns paths=N nar=X.YMiB spool=disk|tmp <paths>`,
  `push-to-ncps: FAILED exit=N … <paths>, continuing` or
  `push-to-ncps: TIMEOUT after 1800s exit=124 … <paths>, continuing`
  (`exit=137` if the copy ignored TERM and was killed 30 s later).
  More than three paths show as the first plus `+N more`. If a console
  write times out (the host isn't draining the UART), the hook stops
  writing to the console for the rest of that job; the job log still
  gets every line. `nar` is the
  uncompressed NAR size of the build's outputs, not their closure, and
  `?` if the 10 s probe failed. ncps gets those outputs plus whatever
  dependencies it lacks, zstd-compressed, so it is not the bytes sent.
  `spool=tmp` means the disk spool was unusable (see the warning line
  above it). A failed or timed-out upload never fails the build. Jobs
  without credentials log nothing.
- **The Machines build must end before the slot's runner timeout.** The
  5-hour `timeout-minutes` killed enginseer still compiling on a cold
  cache. It is now 350, which is the large slot's `runnerMinutes` (360)
  minus 10. The runner timeout starts at task receipt, and the runner's
  result, cleanup and final log upload must fit inside it.
  `checks.forgejo-ephemeral-upload-spool` asserts this. The big uploads
  now succeed, and the hook runs synchronously within the build's wall
  clock, so they count against the 350 minutes. On a cold rerun, note the
  time spent in `(post)>` lines. If a cold
  enginseer still runs out, raise large `runnerMinutes`, then
  `ENDLESS_TASK_TIMEOUT` (6 h) on both forges, then the job's timeout,
  together.
- **A slot's own disk writes can starve its node (2026-11-30, run #44).**
  Luna (4 CPUs) sat at 4.0 of 4 cores, with CPU pressure ~1.0, from 10:26
  to 10:35 UTC. Its kubelet scrape failed from 10:29 to 10:35. Probes
  timed out for pg-ncps, ncps and ncps-redis-haproxy, CNPG failed
  pg-ncps-rev1-2 over to terra, ncps returned 503, and both Machines
  builds failed on missing substitutes.
  - **What saturated it:** luna's own slot wrote into its overlay image
    on `/mnt/storage` while the disk took ~70–110 MB/s (1-min rates, whole
    disk, other tenants included), and host system time rose from 0.7
    to 1.5–1.8 cores.
    - That came on top of ncps-0 (on luna) relaying for ryza and luna
      (64 MB/s peak at 10:25: ryza 43 + luna 21; sol's slot only started
      downloading at ~10:29, and while all three overlapped the sum stayed
      at or below 37 MB/s).
    - On top of that, ~0.6 core of softirq/irq that no cgroup is charged
      for.
    - At 10:40–10:42 the same relay without luna's slot (ncps-0 40–52
      MB/s, 63 MB/s of slot downloads, enp1s0 ~100 MB/s each way) left
      luna at 2.1–2.9 cores with pressure 0.2–0.4.
    - The warm enginseer job wrote 80 GB in 50 minutes for ~10 GB
      downloaded. Host system time grew by ~0.01 core per MB/s written,
      up to ~80 MB/s.
  - **Why the slot won over pods:**
    - systemd nests every `forgejo-ephemeral*.slice` in `forgejo.slice`.
      That parent competes at the cgroup root with `kubepods.slice` (157,
      from 4 allocatable CPUs) and `system.slice` (100), and it had weight
      100. A weight on the slot slice itself (or on the old host runner's
      `forgejo-ci.slice`) only ranks it among its siblings.
    - QEMU opened the images buffered, so every guest write was also
      copied into the host page cache and written back by kworkers that
      no cgroup is charged for. The slot slice's lifetime `high` counter
      (since it started on 2026-11-28) passed 600 000 `MemoryHigh` events.
    - ncps-0 and every `pg-ncps-rev1` pod are BestEffort (a weight-1
      cgroup inside kubepods), so they lost first.
  - **The fix:**
    - **CPU weight.** `forgejo.slice` gets `CPUWeight=20` on every slot
      host, so the slot's host-side work yields to pods and rke2 under
      contention. The 200 % quota stays: over 7 days the weight rarely
      binds (luna's non-guest load: p99 3.3 cores).
    - **Write limit**, node slots only, through `IOWriteBandwidthMax`
      (`io.max`, which works without an IO scheduler, unlike `IOWeight`).
      Set `nodeWriteMBps` per slot in `_ci-slots.nix` (decimal MB/s,
      default 40). Systemd resolves `microvm.stateDir` to its whole disk.
      The VM's root preflight refuses to boot unless that disk has the
      exact configured `wbps`.
      - Terra-only trial: `terra-eph-1` gets 120 MB/s and guest
        `guestDirtyLimits` of 64 MiB (`vm.dirty_background_bytes`) and
        256 MiB (`vm.dirty_bytes`) to start writeback earlier and trim
        the backlog ahead of fsync. Luna and Sol stay at 40 MB/s with
        kernel-default writeback. At 40 MB/s, depsL1 unpack took 186 s
        on the nodes vs 41 s on Ryza; guest fsync could wait 5–8 s behind
        writeback. O_DIRECT removed the old buffered-write host CPU cost;
        co-tenant latency above 40 MB/s is what the trial tests.
      - Ryza's slots get no limit. Ryza has no pods to protect, and its
        images stay buffered on btrfs under a slice that routinely sits at
        `MemoryMax`: capping that writeback risks reclaim stalls or an OOM
        kill of QEMU, and btrfs commits from other writers waiting on the
        throttled cgroup. The bursts it shares the Proxmox disk with mars
        through were discards, which `wbps` doesn't limit.
    - **cache=none.** Node slots open their images with O_DIRECT, so the
      limit throttles QEMU's own submissions and the host page cache drops
      out. Ryza stays buffered: O_DIRECT on btrfs with data checksums can
      fail when the guest changes a buffer in flight.
    - **Tap caps as a relay guard.** Each slot's tap is capped per class,
      both ways: large 30 MB/s, std 20 MB/s. Downloads go through `tbf` +
      `fq_codel` on the tap's egress, uploads through a `police` with 250
      ms of burst on its ingress. The VM refuses to boot without them.
      - They bound each slot's share of the ncps relay, not the total:
        all five slots can still pull 3 × 30 + 2 × 20 = 130 MB/s through
        ncps.
      - They didn't decide the incident: luna's own tap peaked at 21.5
        MB/s. At 10:25 they would have cut the relay from 64 to 41 MB/s.
    - **No kubelet CPU reservation.** It lowers kubepods' own weight and
      restarts rke2.
    - **ncps/pg-ncps CPU requests, liveness tolerance and a CNPG
      `failoverDelay`** are a separate change. Land it before the next
      concurrent Machines run, and at the latest before terra's slot is
      enabled.
  - **Deploy only onto an idle slot.** Before switching a host, pause
    its slots and wait until they are idle (no running VM, no staged
    run). The limit applies on the switch's daemon-reload, but a running
    VM keeps its buffered images until its next boot: capping its
    writeback under `MemoryHigh` is the incident's thrash, only slower.
    Use the global pause and the `observe` check as for the SNAT units
    above, one host at a time.
  - **Check after the deploy:**
    - `cat /sys/fs/cgroup/forgejo.slice/cpu.weight` must read 20.
    - On a node, `cat /sys/fs/cgroup/forgejo.slice/forgejo-ephemeral.slice/io.max`
      must show `wbps=120000000` for Terra during the trial, or
      `wbps=40000000` for Luna and Sol, on the whole disk under
      `/mnt/storage`. Find its major:minor with
      `lsblk -dno MAJ:MIN "/dev/$(lsblk -no PKNAME "$(findmnt -no SOURCE /mnt/storage)")"`;
      the device numbers can change across boots. On Ryza both slot
      slices' `io.max` stay empty.
    - Both apply on the switch's daemon-reload, to a running slot too.
      `checks.forgejo-ephemeral-slot-io` covers this. If either doesn't,
      set it at runtime:

      ```bash
      systemctl set-property --runtime forgejo.slice CPUWeight=20
      # Nodes only. Use 40000000 on Luna and Sol, 120000000 on trial Terra.
      wbps=40000000
      systemctl set-property --runtime forgejo-ephemeral.slice \
        "IOWriteBandwidthMax=/mnt/storage/microvms $wbps"
      ```

      If neither works, the change takes effect at the next reboot.
  - **Rollback of the Terra trial:** pause and drain only `terra-eph-1`.
    Restore `wbps=40000000` directly in the slice's `io.max` on the image
    disk if the cgroup still exists (`echo '<major:minor> wbps=40000000' |
    sudo tee /sys/fs/cgroup/forgejo.slice/forgejo-ephemeral.slice/io.max`).
    Deploy the revert before unpausing: the trial boot preflight expects
    120 MB/s, and the guest writeback settings revert on the next boot.
    Leave `CPUWeight` alone; this rollback restores the old cap, not an
    uncapped slice.
  - **Rollback: a revert doesn't lift the limits.** A daemon-reload
    after the property is removed leaves a running slice's `io.max` at
    its old `wbps`, while `systemctl show` reports no limit (seen in a
    VM test). The same happens if the image path ever moves to another
    disk. After deploying the revert, clear both settings at runtime on
    each slot host. Ryza needs only the weight line.

    ```bash
    systemctl set-property --runtime forgejo-ephemeral.slice \
      'IOWriteBandwidthMax=/mnt/storage/microvms infinity'
    # Whether removing forgejo.slice restores weight 100 is untested:
    systemctl set-property --runtime forgejo.slice CPUWeight=100
    ```

    Check that `io.max` no longer shows a write cap and that
    `forgejo.slice/cpu.weight` reads 100. A reboot also applies the
    reverted config.
    - The tap caps and cache=none come with the next boot of each slot.
      While a slot runs, check `tc -s qdisc show dev vm-eph-1` (`tbf …
      rate 240Mbit` on a node, `160Mbit` on Ryza), `tc -s filter show dev
      vm-eph-1 ingress` (`police … rate`), and the slice's
      `memory.events` `high` count, which should now barely move.
    - On the first runs, compare job durations and the slice's `cpu.stat`
      `throttled_usec` and `io.stat` `wbytes` with earlier runs.
    - **Watch reads.** With cache=none, host reads aren't cached either:
      every guest page-cache miss on the overlay reaches the NVMe. Over
      its lifetime luna's slice has read 554 GB against 416 GB written.
      At 40 MB/s the cap bounded only about half of the slot's disk
      traffic; it doesn't cover reads, so keep watching etcd WAL fsync.
      - While luna was saturated (10:26–10:36, 2-min rates), nvme0n1 read
        45–158 MB/s and wrote 52–88 MB/s. With the relay alone
        (10:40–10:42) it read 9–21 MB/s.
      - On the first node job, compare the slice's `io.stat`
        `rios`/`rbytes` and the host's system time with those numbers, and
        watch the job durations.
      - If reads matter, the ready lever is `IOReadBandwidthMax` on the
        same path (the io preflight's pattern already accepts extra
        `io.max` keys). Nothing to change before then.
    - **Watch the 350-minute budget: CPU is tighter than I/O.**
      - At weight 100 the slot slice had already waited 3 377 s for CPU
        (`cpu.pressure` some) against 43 407 s used, 7.8 %, plus 138 s of
        quota throttling. With the slot idle, luna's CPU pressure is about
        18 % (some avg300).
      - Weight 20 turns contended time into slot waiting. A cold enginseer
        has no proven run inside 350 minutes. The write limit adds at most
        ~12 minutes to a warm job and little to a cold one.
      - On the first cold run, record the slice's `cpu.pressure` some
        `total` delta together with the job duration. Choose between the
        weight and `runnerMinutes` on that data.
    - `checks.forgejo-ephemeral-node-firewall` measures the tap caps and
      asserts every setting on every slot host. It and the other NixOS VM
      tests (checks.nix `vmChecks`) are out of the scheduled Machines
      matrix: their timing bounds were never measured on a capped slot. Build
      them locally before a deploy, or name them in a manual Machines run.
- **Slow readers lose NAR downloads from ncps (2026-11-30, HOM-32
  acceptance).** Builds on enginseer and phalanx failed with `unable to
  download '…/nar/….nar.zst': HTTP error 200 (curl error: Stream error in
  the HTTP/2 framing layer)` on large NARs; over HTTP/1.1 the same cut
  reads `Failure when receiving data from the peer`.
  - **Cause:** Caddy on Cerberus aborts a response whose write to the
    client stalls for its `write_idle` timeout, 1 minute by default. Nix
    pauses a transfer when its download buffer is full and resumes only
    after the store writer has drained it; with luna at ~99 % CPU and the
    slot's volume write-capped, pauses passed a minute. ncps v0.10 sends no
    `Accept-Ranges`, so Nix can't resume and the job fails. Measured with a
    paused libcurl reader through Caddy: 60 s completes, 75/90/330 s are cut
    on HTTP/1.1 and HTTP/2 alike; straight to Traefik, 330 s completes. Not
    HTTP/2 (`http2 = false` doesn't help), not the tap shaping. A larger
    `download-buffer-size` makes it worse: each pause lasts about buffer ÷
    writer speed. ncps' HTTP 500s (its 5 s Garage stat probe) are retried
    by Nix and harmless.
  - **Fix:** `write_idle 30m` in Cerberus's Caddy global `servers` options
    (`machines/cerberus/proxy.nix`), asserted by
    `checks.cerberus-caddy-write-idle`. Slot guests keep Nix's default
    buffer.
  - **Next time:** test a paused reader against Caddy and against the
    Traefik VIP before blaming the network or the protocol:
    `rituals/ncps-pause-test.py h1 20 330 0` (Caddy) and the same with
    `IP=192.168.1.251` (Traefik); `h2 … 1` for HTTP/2 with a second
    stream. Still open: Range support in ncps, a longer stat timeout.

**Stage one node (no slot yet).** Valid only before HOM-32 PR 14: since then
`hostRunnerEnabled` does not exist, and an absent entry runs no CI at all
(see "Retire the persistent runners" below).

1. In the `nodes` argument of `_ci-slots.nix`, commit the entry below,
   substituting the current node name. Keep the fleet's verified
   `dispatcher.trustedJobs = true`.

   ```nix
   nodes ? {
     luna = { hostRunnerEnabled = false; slotsEnabled = false; trustedEgress = true; };
   },
   ```

   Absent entries keep their host runners and no slot. Disabling a
   runner even at this stage requires `dispatcher.trustedJobs` plus
   `trustedEgress`, or that node's explicit `untrustedTakeover = true`.
   Do not use the override for this rollout: without trust there is no
   CI upload, the Machines closure check fails on a cache miss, and
   the dispatcher stops the untrusted job after 90 minutes. Without
   trusted egress, zot, Garage S3 and ntfy are blocked. The flag
   accepts a service degradation, not a passing canary.
2. Drain both host runners. In both forges' Actions views, wait for
   their active jobs to finish (or cancel them). Prevent new jobs from
   starting during the handoff; once idle stop both units and confirm
   neither is running:
   `ssh "$target" systemctl stop forgejo-runner-ugalabugala forgejo-runner-noosphere`
   (`target` comes from PR 11's drift check).

   **Before the stage switch, check RKE2's store links.** The stage
   brings back the daily `nix-gc` (10 days) and, in the same switch,
   `rke2-clean-dangling-store-links`, whose timer fires at once and
   deletes any already-dangling link. That un-sticks a frozen deploy
   controller and releases every pending chart at once (memory note
   `rke2-deploy-controller-dangling-symlink`: calico-node restarts on
   every node). So find out first, while nothing is collected. List the
   links the nixpkgs RKE2 module's tmpfiles rules create (only these
   directories: `/var/lib/rancher/rke2` as a whole also holds container
   snapshots full of unrelated absolute links) and check each target
   against the live system closure:

   ```bash
   ssh "$target" bash -s <<'EOF'
   set -euo pipefail
   rke2=/var/lib/rancher/rke2
   closure=$(nix-store -qR /run/current-system)
   find "$rke2/server/manifests" "$rke2/server/static/charts" "$rke2/agent/images" \
       "$rke2/agent/etc/containerd" -xdev -type l -lname '/nix/store/*' -printf '%p\t%l\n' 2>/dev/null |
     while IFS=$'\t' read -r link dest; do
       path=$(cut -d/ -f1-4 <<<"$dest")
       if [[ ! -e $dest ]]; then echo "DANGLING $link -> $dest"
       elif ! grep -qxF -- "$path" <<<"$closure"; then echo "STALE $link -> $dest"
       else echo "ok $link"
       fi
     done
   EOF
   ```

   Then run the Addon checksum diagnostic (each Addon's recorded checksum
   against its file on this node):

   ```bash
   kubectl --context default get addon -A \
       -o jsonpath='{range .items[*]}{.metadata.name}|{.spec.source}|{.spec.checksum}{"\n"}{end}' |
     ssh "$target" 'while IFS="|" read -r n src ck; do
       if [ ! -e "$src" ]; then echo "MISSING $n"
       elif [ "$(sha256sum "$src" | cut -d" " -f1)" = "$ck" ]; then echo "MATCH $n"
       else echo "STALE $n"; fi
     done'
   ```

   `MISSING` means the Addon's file is gone from every server node: a
   manifest removed from the config, whose Addon object RKE2 keeps. That
   is an orphan, not a frozen controller, and expected for
   `ingress-traefik-argocd`, `local-path-config` and `rke2-traefik-config`
   (last applied Dec 2025 – Feb 2026; checked 2026-11-30). Leave those
   objects alone: deleting an Addon can garbage-collect what it deployed.
   A `MISSING` Addon whose file still exists on another server node is
   different; compare the nodes before going on.

   Require every Addon `MATCH` (or a known orphan `MISSING`) and no
   `DANGLING` link. On a `DANGLING` link or a `STALE` Addon, **stop**: the controller is
   already frozen. Fix it as its own change (etcd snapshot first, remove
   the dangling link on every server node, expect the backlog to apply
   at once), then start over. Remove each `STALE` link (target alive
   but no longer in the system closure, so the GC will collect it) by
   hand now with `ssh "$target" rm -- <link>`; RKE2 does not delete
   anything the removed manifest had deployed. Rerun both checks:
   only `ok` lines and all `MATCH`.

   **Then check the GC timer's stamp.** systemd keeps the stamp of a
   removed timer, and automatic GC was on until `storeCache` replaced it
   (2026-11-03). The stage sets `nix.gc.persistent = false` (asserted),
   so the returning `nix-gc.timer` should not catch up on a missed run;
   remove a leftover stamp anyway so a later revert of that setting
   cannot start an unscheduled full GC on the etcd disk:

   ```bash
   ssh "$target" 'ls -l /var/lib/systemd/timers/stamp-nix-gc.timer 2>/dev/null &&
     rm -v /var/lib/systemd/timers/stamp-nix-gc.timer || echo "no nix-gc stamp"'
   ```

   After the switch, `ssh "$target" systemctl is-active nix-gc.service`
   must not print `active`/`activating`. The first collection must be
   step 4's chunked one, but the timer's first daily run (00:00, no
   random delay) would be an unchunked `--delete-older-than 10d` GC. So
   right after the switch run `ssh "$target" systemctl stop
   nix-gc.timer` and start it again only after step 4 (a reboot or a
   change to the timer also restarts it, so finish step 4 before
   either).

   Switch the node from the pinned stage revision and run the health
   and allocatable checks. Verify the two host units and the node slot
   are absent. The runner's `storeCache` overrides and
   `nix-prune-generations` timer are gone; the ordinary `nix-gc` timer
   and `rke2-clean-dangling-store-links.timer` are back/new.
3. Delete the **persistent** runner row named `$node` on **each** forge,
   from manjo's **User settings → Actions → Runners** (or **Site
   Administration → Actions → Runners**). Match the UUID to
   `vars/per-machine/$node/forgejo-runner-ugalabugala/uuid/value` on
   `forge.ugalabugala.org` and the `forgejo-runner-noosphere/uuid/value`
   under the same node on `forge.noosphere.uk`. Confirm both exact rows
   are gone. Delete, don't rotate or touch any `eph-*` rows. Commit the
   removal of the two matching per-machine vars:

   ```bash
   git rm -r -- "vars/per-machine/$node/forgejo-runner-ugalabugala" \
     "vars/per-machine/$node/forgejo-runner-noosphere"
   ```

   Keep shared credentials for hosts that still declare them. Review
   obsolete recipient links separately; deleting links or ciphertext
   does not revoke keys a host already read (PR 15 rotates them).

   With both rows deleted, remove the retired runners' state from the
   node: the `.runner` registration files and checkouts, and each
   forge's `CARGO_HOME` with job-written executables. The slot cannot
   see them (it shares only `/nix/store`), but nothing else removes
   them. They are `DynamicUser` state directories, so the data is under
   `/var/lib/private`:

   ```bash
   ssh "$target" bash -s <<'EOF'
   set -euo pipefail
   for forge in ugalabugala noosphere; do
     for dir in "forgejo-runner/$forge" "forgejo-runner-cargo-$forge"; do
       rm -rf -- "/var/lib/$dir" "/var/lib/private/$dir"
     done
   done
   # DynamicUser leaves dangling symlinks in /var/lib (e.g. forgejo-runner-cargo,
   # forgejo-runner/<name>); remove the links themselves, then the empty parents.
   find /var/lib -maxdepth 1 -name 'forgejo-runner*' -type l -delete 2>/dev/null || true
   find /var/lib/forgejo-runner -maxdepth 1 -type l -delete 2>/dev/null || true
   rmdir --ignore-fail-on-non-empty /var/lib/forgejo-runner /var/lib/private/forgejo-runner 2>/dev/null || true
   # One count over both trees: `ls a* b* || echo` fires as soon as one glob is empty.
   n=$(find /var/lib /var/lib/private -maxdepth 1 -name 'forgejo-runner*' | wc -l)
   if [ "$n" = 0 ]; then echo 'runner state gone'; else echo "runner state left: $n path(s)"; fi
   EOF
   ```

   Require `runner state gone`. On rollback the restored runners start
   with fresh state.
4. On the staged node, as root, review GC roots
   (`sudo nix-store --gc --print-roots`), including user profiles,
   result links, pinned outputs and retained system closures. A slot
   reads the **entire** host store; GC cannot remove rooted private CI
   output or plaintext secrets. Audit what the retained closures
   reference and remove obsolete roots before enabling. If an essential
   root retains private output, **stop** until the exposure is resolved.
   With operator approval to delete old generations (rollback will
   use a pinned rebuild rather than a deleted generation), delete them
   (`ssh "$target" nix-env --profile /nix/var/nix/profiles/system
   --delete-generations old`, and likewise for any other profile the
   root review keeps), but do **not** run one big `nix-collect-garbage
   -d`: weeks of CI store unlink hundreds of GB and millions of files on
   the root ext4 that holds etcd's WAL. Collect off-hours, in 20 GiB
   chunks, with the etcd gate on all three servers between chunks.
   Define `fsync_p99` from the canary's **etcd and memory gates** below
   and take its idle baseline first:

   ```bash
   while :; do
     # Measure the chunk itself: the 10-minute windows start before it.
     for n in luna sol terra; do fsync_p99 "$n" & done
     sleep 5
     summary=$(ssh "$target" 'nix-store --gc --max-freed 20G 2>&1 | tail -n 1') || { wait; break; }
     printf '%s\n' "$summary"   # "N store paths deleted, X MiB freed"
     ssh "$target" systemctl start rke2-clean-dangling-store-links
     wait   # p99 and the before/after leader counts cover the chunk
     read -rp 'All three p99 within the canary limits and no leader change? [y/N] ' ok
     [[ $ok == y ]] || break
     [[ $summary == "0 store paths deleted"* ]] && break
   done
   ```

   Stop on the canary's limits (any p99 bound above `0.016` s, more
   than one bucket above baseline, or a `leader` count on stderr that
   rose from the window's start to its end) and resume later. If a chunk
   ever runs longer than the 600 s window, lengthen the window in
   `fsync_p99`, not the chunk size.
   Verify no private CI output remains and `df -B1 --output=avail
   /mnt/storage` gives at least `343597383680` bytes (320 GiB: the
   images, 10 GiB margin and 100 GiB for Garage and swap; the slot
   refuses to claim below that).

   Right after the GC (a manual GC does not trigger the cleanup unit;
   only `nix-gc.service` does, plus its 15-minute timer; the loop above
   starts it after each chunk), require that no RKE2 store link dangles
   and that the deploy controller is not failing:

   ```bash
   ssh "$target" 'find /var/lib/rancher/rke2/{server/manifests,server/static/charts,agent/images,agent/etc/containerd} \
     -xdev -xtype l 2>/dev/null'
   ssh "$target" "journalctl -u rke2-server --since -2min | grep -c 'Failed to process config'"
   ```

   The first must print nothing and the second `0`. Otherwise run
   `ssh "$target" systemctl start rke2-clean-dangling-store-links` and
   read what it removed in its journal, repeat both checks and the
   Addon diagnostic from step 2 (all `MATCH`), and find out which link
   step 2 missed before the next node. From now on the unit removes
   such links after every GC and logs each one
   (`journalctl -u rke2-clean-dangling-store-links | grep Removed`); it
   never restarts or touches `rke2-server`.

**Enable and isolate the canary.**

1. Commit `slotsEnabled = true` for just this node on top of the stage
   and var-cleanup commits, and pin this enable revision. Globally
   pause the dispatcher (`sudo install -d -m 0700 /run/forgejo-ephemeral`
   then `sudo touch /run/forgejo-ephemeral/pause`) and complete all the
   [drain checks](#ryza-one-job-pilot-nix-eph) under **Pause before
   maintenance**. Keep this flag through the guard and dispatcher
   switches; restore it after a reboot before allowing dispatch.
2. Switch the guard first, then the dispatcher if separate, both using
   `clan machines update --flake "$flake" <host>` from the enable
   revision (one Cerberus switch today). Before switching the node,
   confirm `caddy.service` is active and inspect the live guard config
   (`grep -A3 '@blockedEphemeral' /etc/caddy/caddy_config` and
   `grep -A2 '^s3.main.garage.noosphere.uk' /etc/caddy/caddy_config`).
   The new untrusted source must be in `@blockedEphemeral`, limited to
   both forges and ncps; its trusted source must be in
   `@blockedEphemeralTrusted`, limited to those three plus the exact S3,
   zot and ntfy hosts in PR 8. The S3 site's source allowlist must
   include the trusted source and exclude the untrusted one. Keep all
   existing restrictions. Verify the new
   `forgejo-ephemeral-dispatcher@$slot.service` is paused, carries
   `--trusted-jobs` and `--trusted-egress`, and uses the intended slot
   host. Do not start the guest or its trusted-egress unit by hand.
   Startup may refuse the slot SSH command until the node is switched.
3. Switch only the current node from that same pinned revision, using
   the drift, health, allocatable and `uplink_snapshot` gates above
   (enp1s0 unchanged, its `/24` first). Verify
   `forgejo-ephemeral-snat.service` is active and both /32s are on the
   dummy only (`ip -4 -o address show dev dummy-ci-snat`, `ip -4 route
   show dev dummy-ci-snat` prints nothing), that
   `kubectl --context default get node "$node" -o
   jsonpath='{.status.addresses}'` still lists only the primary IP, and
   that Calico still uses it (`kubectl --context default get
   node "$node" -o jsonpath='{.metadata.annotations.projectcalico\.org/IPv4Address}'`
   is the primary `/24`, not a `/32`). Check
   `forgejo-ephemeral-firewall.service` and the tap's rules during the
   canary. With the dispatcher still paused, use the PR 8
   `curl --interface` checks, substituting the node's two sources:
   the forge and ncps endpoints must work, and the guard must return
   403 to untrusted requests for zot, S3 and ntfy. Verify trusted
   zot and S3 reach their intended upstreams. Stop if any check
   fails; a rendered matcher alone does not prove the live policy.
   After the node switch, use the pinned SSH `observe` check from the
   remote dispatcher rollout for this slot. Require idle, no staged
   run, and no recurring dispatcher restarts before unpausing.
4. To make pickup deterministic, set the `--pause-file` on **every
   other** dispatcher instance before removing the global pause. Also
   drain and temporarily stop any remaining host runners that serve
   the canary's labels on its forge. Host runners do not honor the pause
   file. Record the units/flags changed so only those are restored
   after the canary. Check for competing pending jobs before approval,
   and verify the exact slot name and attempt in the dispatcher
   journal; a green run on a different runner proves nothing.

**Reviewed fork probe, on this slot only.** In the dispatched upstream
pilot repo, manually approve a fully reviewed fork PR using
`pull_request`, `runs-on: nix`, no secrets, no checkout of other
unreviewed code and no broader approval changes. Reuse the
[Ryza isolation probe](#ryza-one-job-pilot-nix-eph) with dynamic routing
enabled; keep the credential, mount, forge/ncps, direct VIP and Caddy
403 checks. Replace the host control endpoints with known listeners for
this node. Add the following step with reviewed literal values:

- `NODE_IP`: the primary node LAN IP (`nix eval --raw "$flake#lib.hosts.$node.ip"`);
- `OTHER_NODE_IP`: another server node's LAN IP (`lib.hosts.<other>.ip`);
- `SNAT_IP`: this node's untrusted SNAT address
  (`nix eval --raw "$flake#lib.lan.$node-eph"`); it is a local address
  of the node, so the firewall's open ports and NodePorts answer on it
  from the LAN;
- `NODEPORT`: a NodePort of a Service with ready endpoints
  (`kubectl --context default get svc -A | grep NodePort`);
- `POD_IP` and `POD_PORT`: a current listening pod (not a Service or a
  host-network pod) from `kubectl --context default get pods -A -o wide`.

Every guard rule is a DROP, never a REJECT, so a flow the guard stopped
can only **time out** (`timeout` exits 124). A refusal (exit 1: RST or
ICMP unreachable) means the SYN got **past** the guard to something
that answered, such as a kube-proxy `REJECT` for a Service without
endpoints, Calico, or a closed port, and fails the probe like a
connection does.

```bash
set -euo pipefail
: "${NODE_IP:?}" "${OTHER_NODE_IP:?}" "${SNAT_IP:?}" "${NODEPORT:?}" "${POD_IP:?}" "${POD_PORT:?}"
gateway=10.99.2.1  # this slot's tap gateway (index 1), the node itself
for endpoint in "10.43.0.1 443" "$NODE_IP 2379" "$NODE_IP 10250" \
                "$NODE_IP 6443" "$NODE_IP 9345" "$NODE_IP $NODEPORT" \
                "$OTHER_NODE_IP 6443" "$OTHER_NODE_IP 2379" \
                "$SNAT_IP 6443" "$SNAT_IP $NODEPORT" "$gateway 22" \
                "192.168.1.250 443" "192.168.1.251 443" "$POD_IP $POD_PORT"; do
  read -r ip port <<<"$endpoint"
  rc=0
  timeout 4 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$ip" "$port" || rc=$?
  case "$rc" in
    124) printf 'TCP blocked: %s:%s\n' "$ip" "$port" ;;
    1) printf 'Isolation check failed (reached past guard): %s:%s\n' "$ip" "$port" >&2; exit 1 ;;
    *) printf 'Isolation check failed (%s): %s:%s\n' "$rc" "$ip" "$port" >&2; exit 1 ;;
  esac
done
```

From a permitted **non-slot** source before and after the run, prove TCP
connects to every very same IP/port (use the node or a permitted cluster
probe for cluster-only targets, and another LAN host for `SNAT_IP`).
Check that the pod is still Ready and
listening. A refused connection on both sources, a dead pod, an
unreachable endpoint from the control, or a TLS/authentication error
after the slot connects is **not** proof of isolation. In the guest,
require the successful direct HTTPS requests through the guard from the
existing probe, plus Caddy 403 on forbidden pinned vhosts. Do not dump
credentials. Require the dispatcher to report an untrusted fork
verdict with credentials withheld and verify runner and image cleanup.

**Why both firewall layers matter.** The slot enters the host from its
tap. IPv4 PREROUTING (kube-proxy NAT) can DNAT the ClusterIP, NodePort or
MetalLB VIP *before* routing chooses INPUT or FORWARD. The node's mangle
INPUT and FORWARD hooks run after that DNAT but before Calico or
kube-proxy filter-chain accepts. The tap guard drops DNATed flows and
also enforces the existing private-destination, port and output-interface
restrictions there. Direct node etcd/kubelet traffic takes INPUT; a
routed pod takes FORWARD even without translation. IPv6 from the tap is
dropped early too. The ordinary filter allowlist and POSTROUTING SNAT
still apply; permitted guard traffic is restricted further by Caddy.
Use the live probe, not a later filter rule or a firewall unit's status
alone, as the isolation gate. The `forgejo-ephemeral-node-firewall` flake
check is a regression test of the generated scripts in a veth model
(stand-in DNAT and filter ACCEPTs, no real Calico or kube-proxy chains,
no competing POSTROUTING rules, the stock firewall off). It is **not**
proof of the Kubernetes path: that rests on the analysis above plus the
live probe and the Caddy 403 checks, which stay mandatory. A
MASQUERADE to a node IP would slip past Caddy's source matcher, and
only those live 403s would catch it.

**Trusted acceptance.** Keeping the canary isolated, dispatch **Machines**
on `forge.ugalabugala.org` → `manjo/omnissiah` as manjo on the protected
default branch, `machines: enginseer`, `update: no`. Check that the
`nix-machines` build lands on this large slot, that its journal records
trusted credential delivery and PR 8 trusted egress, and that **Confirm
the closure is in ncps** logs HTTP 200 for the Enginseer toplevel narinfo.
Confirm the upload for this run in the hook log (or verify a fresh
output and its signature by the current CI key (the `key.pub` prefix) as in the Ryza trust
probe; a previously cached closure alone is not proof of upload).
Afterwards confirm the VM, credentials and images are gone, its
registration is deleted, and the trusted-egress unit, rule and flows are
gone (PR 8 cleanup checks with this slot's IP/source). Repeat Ready,
etcd and allocatable checks under/after load; stop on regression.

**etcd and memory gates during that build.** The slot's images are on
`/mnt/storage`, but it reads the host store from the etcd disk, and
`etcdctl endpoint health` does not show slow disks. etcd is not scraped
by Prometheus (`kubeEtcd.enabled = false`), so read its local metrics
endpoint (RKE2 serves it on `127.0.0.1:2381`) on **every** server node.
Take a 10-minute idle baseline before dispatching, then sample every
10 minutes while the Enginseer build runs:

```bash
fsync_p99() {  # usage: fsync_p99 <node>; prints the p99 bucket bound of the last 10 min
  ssh "root@$(nix eval --raw "$flake#lib.hosts.$1.ip")" bash -s <<'EOF'
set -euo pipefail
m() { curl -sf http://127.0.0.1:2381/metrics |
  awk '/^etcd_disk_wal_fsync_duration_seconds_bucket/ { match($0, /le="[^"]*"/); print substr($0, RSTART + 4, RLENGTH - 5), $2 }
       /^etcd_server_leader_changes_seen_total/ { print "leader", $2 > "/dev/stderr" }'; }
a=$(m); sleep 600; b=$(m)
paste <(printf '%s\n' "$a") <(printf '%s\n' "$b") |
  awk '{ d[NR] = $4 - $2; le[NR] = $1; n = NR } END {
         for (i = 1; i <= n; i++) if (d[i] >= 0.99 * d[n]) { print "p99 <= " le[i] "s of " d[n]; exit } }'
EOF
}
for n in luna sol terra; do fsync_p99 "$n" & done; wait
```

Stop the canary (cancel the run, pause) if any node's p99 bound goes
above `0.016` s, rises more than one bucket above its baseline, or the
`leader` count it prints on stderr increases between samples. etcd
recommends a WAL fsync p99 under 10 ms. Off-hours, `etcdctl check perf`
in the etcd pod (the `etcdctl` flags from PR 11's health check) is an
alternative baseline; it writes load itself, so never run it during the
canary. On the slot node also record the slice's memory behaviour after
the build: `systemctl show -p MemoryHigh -p MemoryMax forgejo-ephemeral.slice`
(bytes: `4026531840`/`4294967296`, i.e. 3840M/4G, on Luna;
`5100273664`/`5368709120`, i.e. 4864M/5G, elsewhere), `cat
/sys/fs/cgroup/forgejo-ephemeral.slice/memory.events` (`high` counts
throttling in the last 256 MiB under the cap: a few are fine, a count
climbing all build long means the overhead lives at the cap, so record
it with the build time; `oom_kill` must be `0`), and `journalctl -k
-b | grep -i -E 'oom|out of memory'` (nothing). A slot OOM-killed under
global pressure fails its job, not etcd; record it and stop.
Restore the drained host runners and only the per-slot pauses you set
when both canaries pass. Then proceed to the next node.

If Ryza's `nix` was not added before Luna (see **Capacity**), add it now,
before Terra, as described in
[Ryza takeover](#ryza-takeover-hom-32-pr-12-operator-flip). With trust
and trusted egress already verified, pause and drain, then switch Ryza
and the dispatcher from the same pinned revision. This keeps general
`nix` capacity on every user-pool slot; `nix-machines` remains large only.

**Rollback one node.** Since HOM-32 PR 14, restoring a host runner needs
PR 14 reverted first: it removed the runner module, `hostRunnerEnabled` and
`forgejo-runner-register`. The revert must also re-add
`hostRunnerEnabled = false;` to every other node that keeps its slot (see
"Retire the persistent runners" below), or evaluation fails. Without the
revert, the rollback is `slotsEnabled = false` for the node, which leaves it
with no CI and its kubelet reservation unchanged; at least one node must keep
its slot, or the dispatcher refuses machines.yml's `nix-machines`.
Otherwise: pause immediately on the dispatcher, drain
globally, and verify registration, VM/support, image, trust and PR 8 rule
and flow cleanup **before** removing any units. Leave Caddy's matchers
in place until both slot sources are gone from the node. Commit a
rollback revision for just this node with `slotsEnabled = false`,
`trustedEgress = false`, `hostRunnerEnabled = true` and
`untrustedTakeover = false`; retain the other live nodes' gates.

If the persistent rows or vars were deleted, prepare the replacement
before switching. In a clean checkout of the rollback configuration,
generate missing vars (`CLAN_NO_COMMIT=1 clan vars generate "$node"
--generator forgejo-runner-ugalabugala`, then the same for
`forgejo-runner-noosphere`). If a deleted row's vars still exist,
regenerate that forge's vars with `--regenerate` instead. Use fresh
credentials for deleted rows; don't restore revoked tokens from Git.
If recipient links were removed, use
`CLAN_NO_COMMIT=1 clan vars fix "$node" --generator <generator>` for
`nix-ci-signing-key`, `ncps-upload-auth` and `sccache-garage-key` as
needed, and verify the node can decrypt the shared vars. Commit the var
changes and pin the resulting revision. From a clean checkout of that
same SHA run `nix run .#forgejo-runner-register -- "$node"` before the
switch (the helper reads the working checkout); skip re-enrollment
only for intact identities. Don't start the restored runners while
unreviewed fork jobs are queued on their labels.

Run the pinned PR 11 drift gate and switch the node **first**, then run
Ready, etcd and allocatable checks, and the `uplink_snapshot` comparison
(the rollback must not change enp1s0 either). Verify
`forgejo-ephemeral-snat.service`, `dummy-ci-snat` with both /32s and the
slot are gone, and both restored runner units declare `nix` and
`nix-machines` on the correct rows. Remove the slot's leftover state:
`ssh "$target" rm -rf /mnt/storage/microvms`. The cleanup unit for
dangling RKE2 links goes with the restored `storeCache` (automatic GC
off again). Switch the still-paused dispatcher/guard from that
same revision, now safe to remove this slot's matcher sources and
dispatcher instance. Verify remaining sources, dispatchers and cluster
health before unpausing. Persistent runner credentials are again
available to jobs on that node: keep fork approvals manual and fully
reviewed, and first revoke Hermes's **Approve always** in each repo (see
[Hermes on Cerberus Forgejo](#hermes-on-cerberus-forgejo)). If disabling
trust separately while any other node runner is off, first restore those runners or explicitly acknowledge degradation
with `untrustedTakeover = true` for each affected node.

#### Retire the persistent runners (HOM-32 PR 14, operator only)

PR 14 removes the persistent runner code: the host and microVM runner
modules, `forgejo-runner-register`, Cerberus's runner, and the node gate
`hostRunnerEnabled`. Merge it only once all three nodes run their large
slots (the rollout above), rebased onto those commits. The rebase drops
`hostRunnerEnabled = false;` from each `nodes` entry in
`modules/rites/_ci-slots.nix`; an unknown attribute there fails evaluation.
Merged early, the dispatcher refuses to evaluate instead: machines.yml uses
`nix-machines`, and no node slot would serve it.

On the nodes and Ryza the system toplevels don't change. On Cerberus the
system packages' order changes, because `forgejo-admin` moved to
`machines/cerberus/forgejo.nix` (the package set is the same, so only
`dbus-broker` and `polkit` change), and the dispatcher units change, because a
comment in `_forgejo-ephemeral-dispatcher.py` did. Cerberus's runner units
have been off since the dispatcher moved there (PR 7), so no job runs on it.

**Delete, don't rotate.** Forgejo soft-deletes a deleted runner and
rewrites its UUID, and from then on refuses its old token as an
"unregistered runner" (Forgejo `models/actions/runner.go`,
`routers/api/actions/runner/interceptor.go`). Nothing is left to rotate.

1. Check that Cerberus's runner units are gone or inactive:
   `ssh root@<cerberus> systemctl list-units 'forgejo-runner*'`. The deploy
   restarts the dispatchers: pause on Cerberus
   (`sudo touch /run/forgejo-ephemeral/pause`), wait until no slot runs a job,
   deploy Cerberus, then unpause (`sudo rm /run/forgejo-ephemeral/pause`).
2. Delete the persistent row named `cerberus` on **each** forge, from
   manjo's **User settings → Actions → Runners** (or **Site Administration →
   Actions → Runners**). Match the UUID to
   `vars/per-machine/cerberus/forgejo-runner-ugalabugala/uuid/value` on
   `forge.ugalabugala.org` and `.../forgejo-runner-noosphere/uuid/value` on
   `forge.noosphere.uk`. Don't touch any `eph-*` row. Then commit the removal
   of Cerberus's runner vars, including the pre-HOM-29 `forgejo-runner-token`,
   which nothing declares any more:

   ```bash
   git rm -r -- vars/per-machine/cerberus/forgejo-runner-ugalabugala \
     vars/per-machine/cerberus/forgejo-runner-noosphere \
     vars/per-machine/cerberus/forgejo-runner-token
   ```

3. Remove the retired runners' state on Cerberus: registration files,
   checkouts and job-written Cargo homes. They are `DynamicUser` state, so
   the data is under `/var/lib/private`:

   ```bash
   ssh root@<cerberus> bash -s <<'SH'
   set -euo pipefail
   for forge in ugalabugala noosphere; do
     for dir in "forgejo-runner/$forge" "forgejo-runner-cargo-$forge"; do
       rm -rf -- "/var/lib/$dir" "/var/lib/private/$dir"
     done
   done
   rm -rf -- /var/lib/private/forgejo-runner-cargo /var/lib/private/forgejo-runner/cerberus
   # DynamicUser leaves dangling symlinks in /var/lib (e.g. forgejo-runner-cargo,
   # forgejo-runner/<name>); remove the links themselves, then the empty parents.
   find /var/lib -maxdepth 1 -name 'forgejo-runner*' -type l -delete 2>/dev/null || true
   find /var/lib/forgejo-runner -maxdepth 1 -type l -delete 2>/dev/null || true
   rmdir --ignore-fail-on-non-empty /var/lib/forgejo-runner /var/lib/private/forgejo-runner 2>/dev/null || true
   # One count over both trees: `ls a* b* || echo` fires as soon as one glob is empty.
   n=$(find /var/lib /var/lib/private -maxdepth 1 -name 'forgejo-runner*' | wc -l)
   if [ "$n" = 0 ]; then echo 'runner state gone'; else echo "runner state left: $n path(s)"; fi
   SH
   ```

   Require `runner state gone`.
4. On **both** forges, **Site Administration → Actions → Runners** shows only
   `eph-<digest>-<slot>-<rand>` rows: no row named after a machine, and no
   instance-wide or offline leftover. Delete any other row the same way.
5. In **Site Administration → Actions → Runs** on both forges, look for jobs
   waiting on a label no slot serves. Served are `nix` and `nix-machines`
   (until PR 16 also `nix-vm` and `nix-eph`). `dagger` in `acme` was already unserved before
   PR 14. Move such workflows to a served label, or accept that they wait
   (Forgejo cancels them after 24 h).
6. Review obsolete recipient links, such as Cerberus on
   `vars/shared/sccache-garage-key` and any node links left from PR 13.
   Deleting a link or its ciphertext doesn't revoke a key a host already
   read; PR 15 rotates them.

**Rollback.** Revert PR 14, and in the same commit re-add
`hostRunnerEnabled = false;` to every `nodes` entry in `_ci-slots.nix` that
keeps its slot. After the revert the attribute defaults to `true` again, and
the fleet refuses a node slot beside its host runner ("large slots require
hostRunnerEnabled = false"), so the revert alone fails evaluation. Then
deploy Cerberus. Its persistent runners stay off regardless (remote
dispatch), so a rollback only matters for restoring a node's host runner
(see "Rollback one node" above).

#### Drop the label aliases (HOM-32 PR 16, operator only)

PR 16 removes `takeoverLabels` from `_ci-slots.nix`. With the takeover on,
all three pools (`ugalabugala`, `noosphere-user`, `noosphere-org`) serve
`nix` on the std slots; the large slots serve `nix` and `nix-machines` as
before. Only Cerberus's toplevel changes (the dispatchers' pools files):
the slot hosts never see pool labels, a guest registers its job's own
label. A job on `nix-vm` or `nix-eph` is never dispatched afterwards and
waits until Forgejo cancels it after 24 h.

**Merge preconditions** (audit of 2026-11-29: every branch and open PR
of both forges' public repos; manjo has no private repo on either). The
`monolith-softworks` org has only tally and inanna (confirmed by the
owner; the org isn't readable with a user token), and neither has a
workflow.

1. rust-app-template #162 merged: `ci-impure` runs on `nix`
   (`.forgejo/workflows/ci.yaml:65`, its last `nix-vm` job).
2. rust-app-template PR #161 rebased onto that (its head still has
   `nix-vm`), PR #157 (the HOM-30 `nix-eph` pilot) closed, and the
   `advisory-bot/rust-app-template` fork synced so new advisory PRs carry
   `nix`. Two stale `hermes/rust-app-template` branches still name
   `nix-vm` (`switch-to-new-microvm-backed-runner`,
   `hermes/rt35-unavailable-is-transport-only`); a PR from them would
   wait.
3. No queued `nix-vm` or `nix-eph` job on either forge (**Site
   Administration → Actions → Runs**).

**Deploy.** Pause and drain (`sudo touch /run/forgejo-ephemeral/pause` on
Cerberus, see "Pause before maintenance"), deploy Cerberus, unpause.
Verify that each dispatcher's pools file lists `"labels": ["nix"]` for the
std pools and that a rust-app-template `ci-impure` run is picked up.

**Rollback.** Revert PR 16 and deploy Cerberus the same way; the aliases
are served again by the std slots.

#### Trusted-only workstation slot on Phalanx

Phalanx (16c/32t Ryzen 9 5950X, 125 GiB RAM, LUKS+btrfs, sleeps at night) can
host one high-throughput throwaway microVM (`phalanx-eph-1`), dispatched from
Cerberus and restricted strictly to verified trusted jobs:

- **Class and sizing (`workstation`):** 16 vCPU (`CPUQuota = 1600%`, parent
  `forgejo.slice` at `CPUWeight = 20`), 32 GiB guest RAM (`MemoryMax = 33G`,
  `MemoryHigh = 33536M`, `MemorySwapMax = 0`, `OOMScoreAdjust = 1000` so the
  slot is evicted before desktop or Strata/llama-swap workloads), 150 GiB
  overlay + 60 GiB `/var` + 16 GiB swapfile, 360 min runner timeout, 30 MB/s
  tap shaping, `max-jobs = 1` / `cores = 16`. Images stay buffered on btrfs
  with NOCOW (`h /var/lib/microvms - - - - +C` on `subvol=lib`), no `io.max`
  cap (LUKS `dm-crypt`), and a 320 GiB free-space floor (`150 + 60 + 10 + 100`).
  Both GPUs stay untouched; QEMU also masks host secrets and libvirt via
  `InaccessiblePaths`.
- **Fail-closed pre-claim trust gate (`--trusted-only`):** Phalanx serves only
  pools with non-empty `trust.repos` (`ugalabugala` and `noosphere-user`,
  omitting `noosphere-org`), advertising `["nix", "nix-machines", "nix-kvm"]`.
  Before reserving a claim or booting a VM, `forgejo-dispatcher --trusted-only`
  checks `job.RunID`, verifies the run against the allowlist and live repo
  policy (non-mirror, read-only deploy keys, writer/collaborator checks, branch
  protections), and fails closed on any mismatch or API error. Post-pickup
  revalidation remains in place as defense-in-depth and immediately stops the
  VM if trust breaks mid-boot.
  - **Forgejo >= 16 prerequisite:** Forgejo 15 omits `run_id` from
    `GET /user/actions/runners/jobs`. On any forge running Forgejo < 16
    (`RunID == 0`), `--trusted-only` refuses all claims from that forge (logged
    once per pool) while continuing to claim normally from any pool whose forge
    runs Forgejo >= 16.
- **Workstation pause switch (`ci-slot`):** Phalanx configures
  `pause_file = "/run/forgejo-ephemeral-pause/paused"` (cleared on reboot;
  directory `0770 root:wheel`, created by `systemd-tmpfiles-setup.service`
  before `slotctl` can run). Run `ci-slot pause`, `ci-slot resume`, or
  `ci-slot status` on Phalanx without `sudo` or SSH. `forgejo-slotctl observe`
  reports `"paused": true` when the file exists — and fails closed (`"paused": true`)
  if the parent directory is missing or unreadable — so Cerberus stops claiming
  new jobs (including aborting a mid-registration boot on `Submit`'s re-observe)
  while letting any already-running job finish cleanly.
- **Sleep and offline tolerance (`--allow-offline`):** While `microvm@phalanx-eph-1`
  is active, `forgejo-ephemeral-sleep-inhibit@phalanx-eph-1.service` holds a
  `systemd-inhibit --what=sleep --mode=block` lock to prevent idle suspend
  mid-build (`ci-slot pause` first or `systemctl suspend -i` to override). When
  Phalanx is asleep or powered off (SSH exit 255), `forgejo-dispatcher --allow-offline`
  defers startup `Withdraw` until wake, logs the transport error on offline
  transition (and hourly while it persists), and backs off SSH probes
  (`15s -> 30s -> 60s`) without crash-looping. Whole-command 120 s SSH timeouts
  stay plain `SlotError`s and are never hidden as offline. If Phalanx loses
  power in the brief window between `check-space` and `stage`/`start`, the
  `registered`-phase claim remains held until Phalanx wakes (when Cerberus
  deletes the unused runner and releases the claim). On resume,
  `forgejo-ephemeral-snat-resume.service` (`post-resume.target`) re-announces
  the SNAT `/32`s with gratuitous ARP on `enp6s0`.
- **SNAT and firewall:** `phalanx-eph` (`192.168.1.238`, untrusted) and
  `phalanx-eph-trusted` (`192.168.1.239`, trusted) sit on `dummy-ci-snat` via
  `forgejo-ephemeral-snat.service` (with ARP duplicate-address probing and
  `table arp ci-snat` restricting replies to `enp6s0`), and NetworkManager marks
  `vm-eph-*` and `dummy-ci-snat` unmanaged. Phalanx uses NixOS's standard
  `firewall.service` (iptables-nft) rather than `networking.nftables.enable` so
  firewall reloads do not flush the slot chains.

**Pre-flight before enabling:**

1. Deploy Phalanx with `networking.nftables.enable` removed and **reboot
   Phalanx** (this firewall switch is **not inert**: libvirt's
   `firewallBackend` flips to `iptables`, `waydroid-1.6.3` rebuilds against its
   iptables-nft script, and `nf_tables` initrd/modprobe config changes). After
   reboot, verify `waydroid`, `libvirtd` (`virbr0` DHCP/NAT), and
   `podman`/`podman-vllm`.
2. Confirm at least one target forge (`forge.noosphere.uk` or
   `forge.ugalabugala.org`) runs Forgejo >= 16 (a v15 forge stays safely
   ignored by `--trusted-only` until upgraded).
3. Exclude `192.168.1.238` and `192.168.1.239` from router DHCP and confirm
   both are silent to ARP probes on `enp6s0`.

**Rollout (`modules/rites/_ci-slots.nix`):**

1. Set `phalanx = { slotsEnabled = true; trustedEgress = true; };` in
   `modules/rites/_ci-slots.nix`.
2. On Cerberus, pre-pause the new slot before deploying so Caddy loads
   `.238`/`.239` while claims stay paused:
   `sudo install -d -m 0700 /run/forgejo-ephemeral-phalanx-eph-1 && sudo touch /run/forgejo-ephemeral-phalanx-eph-1/pause`
3. Deploy **Cerberus first**, then deploy **Phalanx**.
4. Verify `forgejo-ephemeral-snat.service` is active on Phalanx (`nft list table arp ci-snat`
   and `ip -4 addr show dev dummy-ci-snat`), and verify SSH `slotctl observe`
   from Cerberus.
5. Remove `/run/forgejo-ephemeral-phalanx-eph-1/pause` on Cerberus and run:
   - **Negative check (pre-claim gate):** queue an untrusted PR (`runs-on: nix`)
     on a v16 forge and confirm `forgejo-ephemeral-dispatcher@phalanx-eph-1`
     never claims or boots it (Ryza/nodes run it).
   - **Negative check (`one-job --handle` enforcement):** pause all other slots
     on Cerberus, queue an untrusted `runs-on: nix` job alongside a trusted
     `workflow_dispatch` job on a v16 forge, and confirm `phalanx-eph-1` claims
     only the trusted job and runs only its target handle (never the waiting
     untrusted job), then unpause the other slots.
   - **Positive check:** run a trusted `workflow_dispatch` on a default branch
     and confirm trusted egress (`.239`), ncps upload, NOCOW on the active disk
     images (`lsattr /var/lib/microvms/phalanx-eph-1/job/*`, not just the top
     directory), and full scrub.
   - **Workstation checks:** verify `ci-slot pause`/`status`/`resume`, active
     `systemd-inhibit --list` during a job and confirm the `forgejo-ephemeral`
     inhibitor disappears once the job ends (so a late job does not keep
     Phalanx awake all night), and clean suspend/wake recovery without log spam
     on Cerberus.

**Rollback:**

1. Pause the slot on Cerberus (`sudo touch /run/forgejo-ephemeral-phalanx-eph-1/pause`)
   and wait until `microvm@phalanx-eph-1.service` is inactive with no remaining
   trusted NAT rules or conntrack flows.
2. Set `phalanx = { slotsEnabled = false; trustedEgress = false; };` in
   `modules/rites/_ci-slots.nix`.
3. Deploy **Phalanx first**, then **Cerberus** (never remove Cerberus's Caddy
   matchers while Phalanx still holds `.238`/`.239`).

### Hermes on Cerberus Forgejo

Hermes pushes topic branches only to `hermes/rust-app-template` and
`hermes/pilot`, then opens PRs against the corresponding `manjo` repository.
Hermes has read access upstream; only `manjo` can merge PRs into `master`.
Direct pushes to `master` are allowed for `manjo` on `pilot` only;
`rust-app-template` takes changes through PRs alone. OpenTofu manages the bot account, forks, grants,
branch rules, and SSH key. Create both API tokens by hand.

Forgejo holds the bot's `pull_request` runs for approval and gives them no
Actions secrets and a read-only token. It does not withhold Actions
**variables**: never put a credential in one. Some triggers run
default-branch workflows with secrets and no approval: `pull_request_target`
on a PR, and `issues`, `issue_comment` and `fork`. Unrestricted, Hermes can
fire them on any public repo on either forge (an AGit PR needs only read;
`fork` only within its fork cap), so keep these triggers out of every public repo with Actions, not
just the Hermes repos. None exists today (all public repos checked
2026-12-01).

The account is **unrestricted** (HOM-32 step 17) so that **Approve always**
works: Forgejo ignores it for restricted users. **Approve always** trusts
Hermes in that repo only; its later pushes there run without a prompt. The
trust changes when a run starts, not what it gets: the dispatcher treats
every fork or AGit PR as untrusted, approved or not, so the run gets a
throwaway slot, untrusted egress and no CI credentials. On Hermes's first PR
on each forge, click **Approve** once and check that
`journalctl -u 'forgejo-ephemeral-dispatcher@*'` on Cerberus logs
`untrusted: run #N (fork or AGit pull request)` for it. Only then click
**Approve always**, there and on the first PR in each other Hermes repo;
the next push should start without a prompt. Click **Approve always**
nowhere else. Revoke the trust in the same place in any Hermes PR of that
repo, which also cancels its pending runs. Setting `restricted = true` again
only suspends all trust: the rows stay and work again once it is
unrestricted. Forgejo prunes a row after 90 days without a Hermes PR in that
repo, after which the next one waits for approval again.

Unrestricted, Hermes reads every public and limited-visibility repo, user and
organisation on the forge (anonymous visitors already see the public ones),
and its PAT can open issues, comment and open AGit PRs on all of them. Its
forks are capped by `max_repo_creation` (one per Hermes repo in tofunix)
because both forges set `repository.ALLOW_FORK_WITHOUT_MAXIMUM_LIMIT` to
false; by default Forgejo lets anyone fork without limit. Keep its
upstream grants at **read**: write includes Actions write, which allows the
workflow dispatch API, whose runs get secrets and a write token.

Review a Hermes PR to the same bar as any merge, including build scripts,
tests, Nix code, and workflows, before merging it.

Never use **Update branch** or push to a Hermes PR branch. A trusted
maintainer's push can run the PR head without approval; ask Hermes to
rebase instead. Immediately before approving, reload the PR and confirm
that the head SHA matches what you reviewed and that there is only one
pending run: Forgejo approves all pending runs for the PR at once. Before
merging, verify in Actions that the run for that head passed the required jobs.

**Before handing Hermes its credentials:** in Cerberus Forgejo's **Site
Administration → Actions → Runners**, verify that only `eph-*` rows exist
(HOM-32 PR 14 retired every persistent runner) and that no runner is
instance-wide. An instance-wide runner could pick up jobs from a
Hermes-owned fork without upstream PR approval.

1. Run `clan vars generate terra --generator tofunix-hermes-forgejo-password`
   and commit the SOPS-encrypted var. Only the operator needs this password;
   do not put it on Stygies. OpenTofu stores it in state despite redacting
   it from plan output. Keep the var tracked after applying: removing it
   schedules the account and its grants for deletion. Regenerating it
   does not rotate the Forgejo password.
2. Create the bot with OpenTofu.
   stygies uses the static `192.168.1.248` (`_chart.nix`); the router can't
   reserve it, so check it's still free before installing. Initialize
   OpenTofu with `nix run .#tofunix -- init` using the state
   credentials from `.envrc`. The Cerberus provider token must belong to a
   site admin and include `write:repository` for grants and branch rules,
   `write:admin` for the user and SSH key, and `read:user` (or `write:user`)
   to refresh them. Adopt the existing template rule once, before applying:

   ```sh
   nix run .#tofunix -- import \
     gitea_repository_branch_protection.rust-app-template manjo/rust-app-template/master
   nix run .#tofunix -- plan
   ```

   If `hermes` already exists, import it with `nix run .#tofunix -- import
   gitea_user.hermes <numeric-user-id>` before planning. Import keeps the
   existing Forgejo password; the generated password is for a new account.
   Review and apply the plan to create VM 121 on pve2, the bot account
   (unrestricted, see above), the branch rules, and the upstream read grants.
3. Sign in as `hermes` and choose **Disable email notifications** in
   **Settings → Account**. For a new account, decrypt the password only
   when signing in:

   ```sh
   sops decrypt --input-type yaml --extract '["password"]' \
     vars/shared/tofunix-hermes-forgejo-password/tofunix-hermes-forgejo-password/value
   ```

   Under **Settings → Applications → Generate New Token**, create a
   separate operator token for **All (public, private, and limited)**
   repositories with `write:repository` for the forks, `read:user` for
   the provider's login check, and `read:organization` for its owner lookup.
   Paste it at the hidden prompt for
   `clan vars generate terra --generator tofunix-hermes-forgejo-forks`.
   Commit the SOPS-encrypted var, then review and apply a new OpenTofu
   plan to create both forks. Do not put this token on Stygies.
4. As `hermes`, open **Settings → Applications → Generate New Token** and
   choose **All (public, private, and limited)**. It can write only to the
   bot's own forks: its upstream grants are read. The account is
   unrestricted, so it also reads every public and limited repo and can
   comment on them (see above). The token keeps working when a repo is
   added to `repos` in `forge-cerberus.nix`. (Forgejo tokens can't be
   edited, so a Specific-repositories token would have to be replaced for
   every new repo.) Give **repository** and
   **issue** Read and Write access (`write:repository`, `write:issue`) and
   leave all other scopes off. Forgejo's PR POST requires `write:repository`
   on a token that covers both the base and head repos; ordinary PR and
   issue comments use `write:issue`. These token scopes don't elevate the
   bot's upstream repository permission beyond read.
5. Stygies already imports `self.nixosModules.hermes-forgejo-bot`. Run
   `clan vars generate stygies`, supply the token at the hidden prompt,
   and set a separate password for `apetrovic`. Commit the generated vars,
   including the public SSH host key that Clan needs to evaluate Stygies.
   If this merges before those vars are committed, the scheduled
   `machines.yml` Stygies job will fail until they are available; other
   matrix jobs still run.
6. [Install Stygies](#installing-stygies).
7. Run `nix run .#tofunix -- plan` again, then review and apply it to enroll
   the bot's SSH key. OpenTofu reads only `id_ed25519.pub`, not the private
   key. Keep the public var tracked; removing it schedules the managed key
   for deletion.

On Stygies, `modules/rites/hermes-forgejo-bot.nix` sets up the `hermes` user:

- **Git identity:** `Hermes <hermes@forge.ugalabugala.org>`, from a read-only
  `~/.config/git/config`, which also rewrites `https://forge.ugalabugala.org/`
  URLs to SSH. Once the noosphere bot is enabled, the same file sets
  `credential.interactive = false` (HTTPS never prompts) and an `includeIf`
  on `hasconfig:remote.*.url` switches the commit email to
  `hermes@forge.noosphere.uk` in repos whose remote is on that forge.
- **SSH to the forge:** port 2222 with the Clan-deployed
  `hermes-forgejo-ssh/id_ed25519`. Forgejo's RSA host key is pinned.
- **`fj`, the Forgejo CLI:** logged in as the bot by `hermes-fj-login.service`
  from the separate `hermes-forgejo-token/token` (Cerberus) and, once the
  noosphere bot is enabled, `hermes-forgejo-noosphere-token/token` files. After rotating only a token, run
  `systemctl restart hermes-fj-login`.

The runtime tokens and SSH key are readable only by `hermes` and root.

On Cerberus, set `origin` to `ssh://forgejo@forge.ugalabugala.org:2222/hermes/<repo>.git`
and `upstream` to `ssh://forgejo@forge.ugalabugala.org:2222/manjo/<repo>.git`.
Fetch from `upstream` and push topic branches only to `origin`. Then open the
PR against upstream from the fork: in fj, a base starting with `^` means the
parent repo's branch, for example
`fj -H forge.ugalabugala.org pr create -r hermes/<repo> --base ^master --head <topic-branch> "<title>" --body-file <file>`
(forgejo-cli 0.7.0 src/prs.rs).

Stygies keeps about 10 GiB of audit logs under `/var/log/audit`. The target is
roughly 90 days, but actual retention depends on build activity. Auditd warns
at 10% free space and rotates logs below 5% or on a full disk rather than
suspending auditing. Disk pressure can shorten the retained history.
When stdin isn't a terminal, use `ausearch -i -k hermes-exec </dev/null` (or `--input /var/log/audit/audit.log`).

Local Nix builds on Stygies, including `apetrovic`'s, share the Hermes egress
policy. The root Nix daemon is not filtered by this policy.
Cerberus's Caddy guard matches the Stygies source IP, so other Cerberus
services also return HTTP 403 to `apetrovic` when accessed from Stygies.

### Hermes on noosphere Forgejo

The noosphere bot is gated by `forges.noosphere.botEnabled` in
`machines/ryza/_coder-projects.nix` (now `true`). While it is off no deploy declares or
prompts for `hermes-forgejo-noosphere-token`, Stygies gets no noosphere Git
credentials or `fj` login, and a project with `forge = "noosphere"` fails
evaluation. Follow the steps below in order; set the flag to `true` in the same
commit as the generated PAT var (step 2).

**Check the runners before handing Hermes credentials.** In noosphere
**Site Administration → Actions → Runners**, expect only `eph-*` rows: the
dispatchers register every runner scoped to `manjo` (pool `noosphere-user`)
or to the `monolith-softworks` org (pool `noosphere-org`), and HOM-32 PR 14
retired the persistent ones. Delete any other row via its trash action. Do
not proceed with any instance-wide row, even offline. Check a normal `manjo`
Actions run still schedules.

1. Run `clan vars generate terra --generator tofunix-hermes-noosphere-password`
   and commit the SOPS-encrypted var. Review the OpenTofu plan and apply the
   non-admin `hermes` account on noosphere (unrestricted, as on
   [Cerberus](#hermes-on-cerberus-forgejo)). If the intended account
   already exists, import it as `gitea_user.hermes_noosphere` instead. Keep
   the var tracked after applying; removing it schedules the managed account
   for deletion. The operator password is also stored in OpenTofu state.
2. As noosphere `hermes`, generate a PAT under **Settings → Applications**:
   **All (public, private, and limited)** with repository and issue **Read
   and Write** only. Run
   `clan vars generate stygies --generator hermes-forgejo-noosphere-token`,
   paste it at the hidden prompt, and in the same commit set
   `forges.noosphere.botEnabled = true` in `machines/ryza/_coder-projects.nix`
   and commit the encrypted var. Do not deploy the operator password or reuse
   the Cerberus PAT. To rotate, use
   the same generator with `--regenerate`, deploy it, restart
   `hermes-fj-login.service`, and revoke the old PAT after checking the new one.
3. Deploy Cerberus first (Caddy guard), then Stygies (host pin and credentials),
   then Ryza (coder prompt). As `hermes` on Stygies, check that
   `getent ahostsv4 forge.noosphere.uk` returns Cerberus, that
   `curl -fsS https://forge.noosphere.uk/api/v1/version` succeeds with TLS
   verification, and that the same request forced to the Traefik VIP with
   `--resolve forge.noosphere.uk:443:192.168.1.251 --connect-timeout 5` cannot
   connect. An unrelated vhost via Cerberus must still return 403. Check
   `fj auth list` for both hosts, plus an existing Cerberus Git and `fj` read.
   Verify an existing project on Ryza is still routed in Matrix and available
   in the app.

No noosphere project is enrolled by default. To add one, review branch
protection and Actions on `<owner>/<repo>`, add the repo to `hermesRepos` in
`modules/taghmata/_tofunix/scriptorium/forge-noosphere.nix`, and apply the
read-only grant. Sign in as `hermes` to create the actual fork; leave fork
Actions off and never attach a privileged runner to it. Invite the Matrix
bot and add the `{ forge = "noosphere"; room = "!…"; }` project record, with
`owner = "<org>"` for an organisation repo (its tofunix entry sets `org`, and
the read grant follows it).
Deploy Stygies and then Ryza. The remotes are
`https://forge.noosphere.uk/hermes/<repo>.git` (`origin`) and
`https://forge.noosphere.uk/<owner>/<repo>.git` (`upstream`); Git reads the PAT
from the deployed secret file for this HTTPS host only. As `hermes`, check
noninteractive `git ls-remote` on both, a fork-only dry-run push, and a repo
read with `fj -H forge.noosphere.uk`. The first task should open its PR from
the fork against the actual upstream default branch and confirm that its
PR CI waits for `manjo` approval; then click **Approve always** as on
Cerberus.

## Backups

HOM-24. Machine state goes with clan-core's `borgbackup` service to an
append-only borg server in a container on the Synology (manjaca), and from there
nightly to Koofr.

```
client (clan.core.state)  --borg over ssh-->  NAS container borg-nas (append-only)
   02:30 cerberus, 04:30 ryza,                     |  06:00 docker exec borg-nas koofr-sync
   00:10/12:10 terra, 00:20/12:20 luna,           v
   00:30/12:30 sol, 00:40/12:40 mars           koofr:borg/<machine>   (old files: koofr:borg-old/<date>, 30 days)
```

| Machine | State (`clan.core.state`) | Where it is declared |
|---|---|---|
| ryza | `hermes`: `/var/lib/hermes` (every profile, `.claude`, logins), SQLite databases through a staging copy | `machines/ryza/backup.nix` |
| cerberus | `hass`: `/var/lib/hass` through a staging copy (Home Assistant stopped for the seconds of a local copy); `audiobookshelf`: Audiobookshelf's own backup zips; `postgresql-dumps`: `/mnt/nas/postgres_backup/manjo` (`vaultwarden`, `forgejo`, `immich`, `hass`, `nopresh` and `pilot` dumps); `vaultwarden`: `/var/lib/vaultwarden` (attachments and Sends); `forgejo`: `/mnt/nas/git` (repositories, LFS, packages, attachments) plus staged refs | `machines/cerberus/home-assistant.nix`, `machines/cerberus/media.nix`, `machines/cerberus/backup.nix` |
| terra, mars, phobos | `etcd-snapshots`: `/var/lib/rancher/rke2/server/db/snapshots` (RKE2's rolling etcd snapshots, plus manual ones) | `modules/taghmata/rke2/etcd-snapshot-backup.nix` |
| terra | `garage-backup-metadata`: `/mnt/storage/garage-metadata-backup-staging` (garage-backup's newest metadata snapshot and node identity, HOM-251) | `modules/taghmata/rke2/garage-metadata-backup.nix` |
| terra | `longhorn-offsite`: `/mnt/storage/longhorn-offsite-backup-staging` (the chosen apps' Longhorn backups, "App volumes off-site") | `modules/taghmata/rke2/longhorn-offsite-backup.nix` |
| titan | `incus-host` (01:50): Incus DB dumps, server identity, VM metadata and EFI NVRAM; no VM disks | `machines/titan/backup.nix` |

The settings both sides read are `backup` in `modules/cartographa/_chart.nix`:
the NAS container's address, port (2223), user and pinned host key; the client
machines and their start times; and which machine reads the Koofr status
(`koofrStatus.reader`, cerberus for now).

| File | What |
|---|---|
| `modules/stc/borgbackup.nix` | The clan instance: one client per `backup.clients`, destination `nas` (unit `borgbackup-job-nas`) |
| `modules/rites/_borgbackup-client.nix` | What every client adds to clan-core's job: retention, `--append-only` init, lock wait, host key, metrics |
| `modules/rites/_sqlite-stage.nix` | `sqlite-stage USER SRC DEST`: consistent copies of a live service's SQLite databases |
| `modules/rites/_stopped-copy.nix` | `stopped-copy UNIT SRC DEST`: a copy taken with the service stopped, which is always started again |
| `modules/rites/borg-nas.nix` | The NAS image, its `authorized_keys`, and the status reader |
| `modules/rites/_koofr-sync.nix` | The Koofr sync inside the image |
| `modules/taghmata/nixidy/apps/augur/victoria-metrics/_custom-rules.nix` (`vm-backups`) | The alerts (VMRule) |
| `modules/rites/_borgbackup-test.nix` | VM test of the client side, the staging helpers, the forced command, the fabricator etcd snapshots and the Koofr sync (flake check `borgbackup`) |
| `modules/taghmata/rke2/etcd-snapshot-backup.nix` | The fabricators' etcd snapshot state, pre-check, metrics, I/O caps, retention override and enrolment assertion |
| `modules/taghmata/rke2/garage-metadata-backup.nix` | terra's garage-backup metadata state, staging preHook, metrics and I/O caps (HOM-251) |
| `modules/rites/_garage-meta-stage.nix` | `garage-meta-stage ROOT PV_INFIX DEST MAX_AGE`: the newest complete Garage metadata snapshot and node identity into a stable path (flake check `garage-meta-stage`) |
| `modules/taghmata/rke2/longhorn-offsite-backup.nix` | terra's app-volume state, the read-only mount of the Longhorn backup share, staging step and metrics |
| `modules/rites/_longhorn-offsite-stage.nix` | `longhorn-offsite-stage SRC DEST CONFIG`: the chosen volumes' backup directories, checked for missing blocks (flake check `longhorn-offsite-stage`) |
| `machines/cerberus/backup.nix` | Cerberus's PostgreSQL dumps, Vaultwarden files and Forgejo repository state, `pg_restore --list` pre-check and metrics (HOM-249) |

### How it works

- **What a client sends.** The union of its `clan.core.state.<name>.folders`,
  minus `services.borgbackup.jobs.nas.exclude`, which each machine sets next to
  the state it belongs to. Each state's `preBackupScript` runs first, as root,
  outside the job's sandbox. If any of them fails, the whole job fails. Post-backup
  scripts run even after a failure.
- **Bounded.** ssh gives up on a dead connection, and systemd stops the
  pre-backup commands after 30 minutes, borg after 3 hours and the post-backup
  commands after 15 minutes. A stalled NAS ends in a failed unit and
  `BorgBackupFailed`, not a job that runs on unseen.
- **Warnings don't fail the job.** borg exits 1 when a file changed while it
  read it (a heartbeat, a session log); the archive is complete apart from
  that file, so the run counts as a success. The journal says "ignoring
  warning return value".
- **SQLite.** A service that keeps running (Hermes) gets `sqlite-stage`: every
  file with a SQLite header under its home is copied with the online backup API,
  as the service's user, into `<name>-backup-staging`, mirroring absolute paths.
  Each copy must pass `quick_check`. The live `*.db`, `-wal`, `-shm` and
  `-journal` files are excluded. A restore puts both trees back.
- **Stopped copy.** A service whose files are only consistent at rest (Home
  Assistant's `.storage`) gets `stopped-copy`: stop it, copy its directory into
  `<name>-backup-staging` (root-only), start it again. The backup reads the copy,
  so the service is down for seconds, not for the upload. It is started again on
  a failed copy and on a timeout, and the post-backup script starts it once more.
- **Etcd snapshots (fabricators).** RKE2 writes a rolling set of scheduled
  snapshots (00:00 and 12:00 local time, keep 5) into the snapshots directory
  plus any manual ones, which never rotate; the whole directory is archived.
  etcd writes a snapshot to `*.part` and renames it, so `*.part` is excluded.
  Before borg reads it, the job's `preHook` picks the newest
  `etcd-snapshot-<host>-<epoch>` by the epoch in its name and requires it to be
  younger than 13 h, larger than 1 MiB, and readable by
  `etcdutl snapshot status`; a failure exits 1 and reaches `BorgBackupFailed`
  through the job's EXIT trap. On success a `postHook` writes
  `etcd-snapshot-backup.prom` (`etcd_snapshot_backup_newest_timestamp_seconds`,
  `etcd_snapshot_backup_newest_size_bytes`), kept as-is after a failed run. The
  check lives in `preHook` rather than a clan `preBackupScript` because a
  failed `ExecStartPre` would write no metrics, and there is no NixOS
  node_exporter on RKE2 nodes to see the failed unit. ioprio has no effect on
  the NVMe `none` scheduler, so the job caps the snapshot read and the borg
  cache write at 50 MB/s.
- **Garage metadata (terra, HOM-251).** garage-backup's metadata is SQLite on
  `local-path` PVs, and Garage writes a snapshot every 6 to 7.2 h into
  `<pv>/snapshots/<UTC time>/db.sqlite`, in place (`VACUUM INTO`), keeping
  the two newest. Before borg runs, the `preHook` runs `garage-meta-stage`:
  it finds the PV directory by name (`/mnt/storage/garage/pvc-*_garage-operator_metadata-garage-backup-*`,
  exactly one, never by uid), takes the newest snapshot whose `db.sqlite` has
  not changed for 120 s, which skips one still being written, and requires it
  to be younger than 15 h and larger than 1 MiB. The copy must match the
  source and pass `quick_check`. With `node_key`, `node_key.pub`,
  `cluster_layout`, `data_layout`, `peer_list` and a `SNAPSHOT` record, it
  replaces `/mnt/storage/garage-metadata-backup-staging/current`. It is
  **fail-soft**, unlike the etcd check (owner decision 2026-12-24): a failure
  leaves the last good `current` to be archived and only sets
  `garage_metadata_backup_ok` to 0, so a Garage problem can't stop terra's
  etcd snapshots leaving the node. Restore: "Garage-backup metadata restore
  (HOM-251)" under "Cluster applications". The job caps its reads and writes
  on `/mnt/storage` at 50 MB/s too.
- **Cerberus PostgreSQL dumps, Vaultwarden and Forgejo (HOM-249).** `manjaca`
  exports `postgres_backup` and `git` without root squashing
  (`root_squash = "root"` in `_tofunix/nas.nix` is Synology's "no mapping"), so
  `borgbackup-job-nas` (02:30, running as root) reads
  `/mnt/nas/postgres_backup/manjo` (`0750 postgres:postgres`) and `/mnt/nas/git`
  straight from NFS. Both shares and `borg-nas` sit on the **same NAS
  (`manjaca`)**, so archiving them into `borg-nas` adds encryption and
  append-only history, **not** physical redundancy against losing `manjaca` or
  the house: disaster protection comes solely from the 06:00 `koofr-sync` leg
  (`koofr:borg/cerberus`). Nothing is ever created inside
  `/mnt/nas/postgres_backup/manjo` (`ProtectSystem=strict` keeps it read-only to
  borg): the nightly `postgresqlBackup-*` units traverse it with `find` as
  `postgres` and fail on root-owned subdirectories.
  - *Included dumps (`backup.cerberusDatabases` in `_chart.nix`):* Borg
    `--patterns-from` includes only `vaultwarden`, `forgejo`, `immich`, `hass`,
    `nopresh` and `pilot` (`+ mnt/nas/postgres_backup/manjo/<db>-*.dump`, then
    `- mnt/nas/postgres_backup/manjo/*`), skipping `blocky` (14-day DNS query
    logs) and any leftover retired `davical`, `kaneo` and `memos` dumps.
    (Immich's photos are already backed up off-site separately; the `davical`
    local database is excluded from `postgresqlBackup-*` via
    `backup.excludeDatabases` without dropping the database. Leftover
    `{davical,kaneo,memos}-*.dump` files in `manjo/` can be deleted by hand on
    cerberus after checking `ls -lh`.) Before Borg runs, it checks that the
    newest scheduled dump for each database is under 26 hours old and passes
    `pg_restore --list`. A missing, stale or corrupt dump is logged but does
    not stop the archive.
  - *Vaultwarden files:* `/var/lib/vaultwarden` (attachments, Sends and
    `rsa_key*`), excluding `icon_cache` and `tmp`.
  - *Forgejo repositories (`/mnt/nas/git`, ~15 GB):* excludes rebuildable/live
    `data/{indexers,queues,sessions,tmp}`, `data/home/.cache`, `log`, and
    in-flight Git `tmp_*` and `*.lock` files. Git loose objects and packfiles
    are append-only, whereas refs can move if a push completes mid-archive:
    because borg walks `<repo>.git/objects` before `refs/`, a push landing in
    that window can advance a ref past the archived objects. To make every
    archive ref-consistent without stopping Forgejo, `preBackupScript` snapshots
    each `/mnt/nas/git/repositories/*/*.git/{HEAD,packed-refs,refs}` (< 1 MiB
    total, without entering `objects/`) into `/var/lib/forgejo-refs-staging`
    before borg starts, and also fails early if the `nofail` NFS automount did
    not mount.
- **Encryption.** `repokey`. The passphrase and the ssh key are the machine's
  `borgbackup` clan vars, so **the admin age key plus this repository (GitHub
  mirror) open every backup**. The age key is on phalanx and enginseer, in
  Vaultwarden on cerberus, and in one copy outside the house ("Before the
  rollout" under "Restore drill"). The key itself lives
  in the repository's `config`, so export it once after the first run (see "NAS
  setup", step 7).
- **Append-only.** Each client's ssh key can only run
  `borg serve --restrict-to-repository /backups/<machine> --append-only`
  (`modules/rites/_borg-nas-keys.nix`). The repositories are also created with
  `borg init --append-only`, so the flag is in their own config.
- **Retention** is 1 day of everything, then 14 daily, 8 weekly and 12 monthly,
  except the fabricators, which keep within 2 days, 14 daily and 4 weekly
  (owner decision 2026-12-12, `etcd-snapshot-backup.nix`): a months-old etcd
  state is useless next to the PVs and Git, and shorter retention means fewer
  superseded tokens to keep for the borg window. Under append-only, prune hides
  old archives from `borg list` but frees nothing. The job's `borg compact`
  succeeds and does nothing. Every transaction is logged in
  `/backups/<machine>/transactions` on the NAS.
- **Koofr.** `koofr-sync` runs inside the container as `borg`. For each
  repository it first runs `borg check --repository-only` (no key needed); a
  repository that fails it is **not** mirrored, so damage on the NAS can't
  overwrite the good copy, and the run fails. Then it holds the repository lock
  (`borg with-lock`) and runs `rclone sync` to `koofr:borg/<machine>`, leaving
  out the lock files. Files it replaces or deletes move to
  `koofr:borg-old/<date>/`, purged 30 days after that date (by the directory
  name: a moved file keeps its old modification time). A client job that starts
  during the sync waits up to 15 minutes for the lock. One run at a time
  (`flock`), 20 hours at most. Koofr only ever holds encrypted data.

### App volumes off-site

Longhorn backs up every volume nightly (02:00 UTC) to
`nfs://192.168.1.61:/volume1/longhorn_backup`, which is on the NAS only. The
volumes in `backup.longhornOffsite.include` (`modules/cartographa/_chart.nix`)
also leave the house, through terra's borg job (00:10 and 12:10) and the Koofr
sync (`koofr:borg/terra`): the cluster forge's repositories, Obsidian's CouchDB,
Karakeep, and the files of AdventureLog, Anchor, KitchenOwl and Memos. Their
PostgreSQL databases are not in here.

- **How.** terra mounts the share read-only and, before borg runs,
  `longhorn-offsite-stage` copies those volumes' directories to
  `/mnt/storage/longhorn-offsite-backup-staging`, in Longhorn's own layout. It
  checks that every block of the newest backup arrived. Each borg archive
  therefore holds Longhorn's last seven daily backups of each volume.
- **Age.** The copy on Koofr is from the last 02:00 UTC backup archived before
  06:00, so it can be up to about two days old just before the next sync.
- **Consistency.** A Longhorn backup is a snapshot of a mounted disk, as after a
  power cut. Git, CouchDB and SQLite recover from that.
- **Fail-soft.** A failed copy does not fail the borg job, which would also stop
  the etcd snapshots. borg archives the previous copy, and the volume's
  `longhorn_offsite_backup_timestamp_seconds` stops moving.
- **Alerts.** `LonghornOffsiteBackupStale`: the archived backup is over 48 hours
  old (34 h is normal just before a run). `LonghornOffsiteBackupMissing`: a
  listed volume has never been archived.
  `LonghornOffsiteVolumeUnclassified`: a volume with recent Longhorn backups is
  in neither list. Add it to `include` or `skip` (`<namespace>/*` skips a whole
  namespace) and deploy terra.

Look into a failure on terra with `journalctl -u borgbackup-job-nas | grep
longhorn` and `ls /mnt/longhorn-backup/backupstore`.

**Restore** (not rehearsed yet). If the NAS is alive, its own Longhorn backups
are newer: use "Longhorn bulk volume restore (HOM-255)" directly. Otherwise:
1. Get `koofr:borg/terra` and its passphrase as in "Restore drill", B, and
   extract `mnt/storage/longhorn-offsite-backup-staging/backupstore`.
2. Copy that `backupstore` directory into an NFS export the cluster nodes can
   write to, and point Longhorn's `BackupTarget/default` at the export.
3. Wait until the volumes show up in `kubectl --context default -n
   longhorn-system get backupvolumes.longhorn.io`, then restore them with
   `nix run .#longhorn-restore` ("Longhorn bulk volume restore (HOM-255)").

### Growth and compaction

Nothing is compacted yet, so every repository only grows:
- **Hermes:** about 5–20 MB a day.
- **Home Assistant:** under 1 MB a day.
- **Audiobookshelf:** about 89 MB a day. Its zips are compressed and barely
  deduplicate, so that is roughly 30 GB a year.
- **Cerberus PostgreSQL dumps and `/mnt/nas/git` (HOM-249):** `/mnt/nas/git`
  adds a ~15 GB initial seed whose immutable Git packfiles and LFS blobs
  deduplicate across runs (`stat`-only via borg's files cache); `pg_dump -Fc`
  writes one zlib-compressed dump per active database at 01:15 (7 days kept on
  NFS, unchanged prior-day files skipped by borg).
- **Fabricators:** about 1–2 GB each in the first year. Each twice-daily run
  adds one ~105 MiB snapshot; borg reads only the new snapshot thanks to its
  files cache.
- **terra's Garage metadata (HOM-251):** an estimate, to be checked with
  `borg info` after the first week. Each run archives one ~186 MB snapshot.
  `VACUUM INTO` rewrites the file in key order, so most of it should
  deduplicate against the last one under borg's content-defined chunking. At
  worst it adds about 370 MB a day before compression.
- **Total:** well under the 1 TB Koofr plan for the first year.
  `KoofrQuotaHigh` fires at 80%.

Compaction comes later, run on the NAS:
`borg config /backups/<m> append_only 0`, then `borg compact`, then set it back.
It needs no key. Compaction makes every earlier prune permanent, including a
malicious one. So first compare `borg list` (from a workstation, drill A) with
what retention should keep, and read the `transactions` log. To undo a bad
prune before compacting, follow borg's "append-only mode" notes: delete the
segment files newer than the last good transaction.

The `transactions` log records only a number and a time, and the clients prune
every night, so a deliberate `borg delete` plus a re-created archive of the
same name looks routine there. The rollback layer for that is the NAS's own
snapshots of the `borg` share (NAS setup, step 1). Compact only while a snapshot
from before the compaction is kept.

### NAS setup (one time, on the NAS)

1. In DSM, create the shared folder `borg`, with `repos`, `ssh`, `rclone` and
   `logs` inside it. Also create `backup-status` in the `postgres_backup` share.
   That share is the one cerberus already mounts (`backup.koofrStatus`).
   - `borg` is **admin-only and not exported** over SMB or NFS: whoever can
     write `ssh/authorized_keys` can add a key without the forced command and
     run anything as `borg`.
   - Snapshot Replication: daily snapshots of `borg`, keep 30. They are the
     rollback for a malicious prune (see "Growth and compaction").
2. `nix build .#borg-nas-image`, copy `result` (a `.tar.gz`) to the NAS, and
   import it in Container Manager (Image → Add → From file). Rebuild and
   re-import it to update borg. The image is x86_64.
3. Run `nix run .#borg-nas-authorized-keys > authorized_keys`. Clients whose
   `borgbackup` vars don't exist yet are left out, with a warning. Copy the file
   to `/volume1/borg/ssh/authorized_keys`. Repeat for every new client, then
   restart the container.
4. Create the Container Manager project:
   ```yaml
   services:
     borg-nas:
       image: borg-nas:latest
       container_name: borg-nas
       # Fixed: borg clears a stale lock itself only when the hostname matches,
       # and a re-created container would otherwise get a new one.
       hostname: borg-nas
       restart: unless-stopped
       ports: ["2223:22"]
       volumes:
         - /volume1/borg/repos:/backups
         - /volume1/borg/ssh:/etc/borg-ssh
         - /volume1/borg/rclone:/config/rclone:ro
         - /volume1/borg/logs:/var/log/borg-nas
         - /volume1/postgres_backup/backup-status:/status
   ```
   The first start creates the ssh host key in `/volume1/borg/ssh` and prints its
   public half in the container log. Put that public half in
   `backup.nas.hostKey` (`modules/cartographa/_chart.nix`) and deploy the
   clients. Until then they trust the key on first use.
5. Koofr: create an **app password** (Koofr → Preferences → Passwords), never
   the account password. Then write the rclone config as root on the NAS. The
   password stays out of shell history:
   ```sh
   read -rs KOOFR_PW
   docker exec -e RCLONE_CONFIG=/tmp/rclone.conf borg-nas \
     rclone config create koofr koofr user <koofr email> password "$KOOFR_PW" --obscure
   unset KOOFR_PW
   docker cp borg-nas:/tmp/rclone.conf /volume1/borg/rclone/rclone.conf
   docker exec borg-nas rm /tmp/rclone.conf
   chmod 600 /volume1/borg/rclone/rclone.conf
   docker exec borg-nas sh -c 'RCLONE_CONFIG=/config/rclone/rclone.conf rclone about koofr:'
   ```
   `--obscure`: the password is plain text, never guessed to be obscured
   already. It is visible in `ps` on the NAS while that one command runs.
   rclone stores it obscured, not encrypted, so the file stays on the NAS and
   out of this repository.
6. DSM → Task Scheduler → triggered task, user root, daily at 06:00:
   `docker exec borg-nas koofr-sync`. Run it once by hand after the first
   backups. The first upload takes as long as the repositories are large. Then
   check that the reader sees it: on cerberus, `systemctl start
   koofr-sync-status` and `grep koofr_sync_last_exit_status
   /var/lib/node-exporter-textfile/koofr-sync.prom`. The entrypoint makes
   `/status` mode 0755; if the read still fails, check the NFS export's squash
   setting for `postgres_backup`.
7. After each client's first backup, export its key on a workstation (drill A's
   environment): `borg key export ssh://borg@192.168.1.61:2223/backups/<m> -`.
   Store the output in Vaultwarden next to the age key, **and** in the copy
   outside the house ("Before the rollout" under "Restore drill").

### Enrolling a machine

1. Add it to `backup.clients` with a start time. Declare its
   `clan.core.state.<name>`, with excludes and, for live SQLite, `sqlite-stage`.
   Give it node_exporter (the `base` tag); on an ephemeral root, persist
   `/var/lib/node-exporter-textfile`.
   A fabricator enrols through `modules/taghmata/rke2/etcd-snapshot-backup.nix`
   instead: the role imports it, it declares `clan.core.state.etcd-snapshots`,
   the `*.part` exclude and the pre-check, and it asserts the machine is in
   `backup.clients` (so a new fabricator can't go unbacked).
2. Run `clan vars generate <machine>` (the `borgbackup` generator, no prompts)
   and commit the vars. Redo step 3 of the NAS setup.
3. Deploy the machine **before** the alert rules reach the cluster. Otherwise
   `BorgBackupMissing` fires once its 26 hours pass. The rules land with the
   merge, so for the first rollout either deploy the clients from the branch
   and set up the NAS and Koofr before merging, or expect `BorgBackupMissing`,
   `KoofrSyncMissing` and `KoofrSyncRepositoryMissing` 26 hours after the merge
   until they are done.
4. Run `systemctl start --wait borgbackup-job-nas`; the job is `Type=simple`,
   so without `--wait` it returns at once. Then check
   `journalctl -u borgbackup-job-nas` and `borg-job-nas list`.

### Monitoring

- **Clients** write `borgbackup_last_{run,success}_timestamp_seconds`,
  `borgbackup_last_exit_status`, `borgbackup_last_duration_seconds` and
  `borgbackup_missing_paths` (state folders that did not exist) to
  `/var/lib/node-exporter-textfile/borgbackup-nas.prom` after every run.
- **Clients** also write per-repository stats (HOM-304) to
  `/var/lib/node-exporter-textfile/borgbackup-repo-nas.prom`, only after a run
  that succeeded *and* whose `borg info`/`borg list` collection succeeded:
  `borgbackup_repo_{original,compressed,deduplicated}_size_bytes`,
  `borgbackup_repo_unique_chunks`, `borgbackup_repo_archives` and
  `borgbackup_repo_last_archive_timestamp_seconds`, all `{borg_job="nas"}`. These
  are the sizes of the archives borg lists: the deduplicated size falls when prune
  removes archives, while the repository on the NAS does not shrink until it is
  compacted. The collection runs in the job's postHook, where the client holds the
  repokey (`BORG_PASSCOMMAND`) the keyless NAS never gets; it takes a shared lock,
  is bounded to 5 minutes together, and on any failure keeps the previous file and
  never changes the job's result. The **Borg backups** Grafana dashboard
  (`apps/augur/grafana/backups.nix`) shows these per machine.
- **Fabricators** also write `etcd_snapshot_backup_newest_timestamp_seconds`
  and `etcd_snapshot_backup_newest_size_bytes` to
  `/var/lib/node-exporter-textfile/etcd-snapshot-backup.prom`, only after a
  successful run, so a staleness alert measures from the last good archive.
  The cluster's node-exporter DaemonSet reads the host directory through
  `--collector.textfile.directory=/host/root/var/lib/node-exporter-textfile`
  (`prometheus-stack/default.nix`); every RKE2 node creates the directory
  (`modules/stc/_taghmata.nix` `common`, including lucius).
- **terra** also writes `garage_metadata_backup_ok` and, once something has
  been staged, `garage_metadata_backup_snapshot_timestamp_seconds` (the
  archived snapshot's start time, from its name) and
  `garage_metadata_backup_snapshot_size_bytes`, all `{cluster="garage-backup"}`,
  to `/var/lib/node-exporter-textfile/garage-metadata-backup.prom`, only after
  a successful run.
- **Cerberus** writes `/var/lib/node-exporter-textfile/postgresql-backup.prom`
  only after a successful Borg run. `postgresql_backup_dump_ok` is `1` for each
  database whose newest dump passed the check and `0` otherwise. Only passing
  dumps get `postgresql_backup_newest_timestamp_seconds` and
  `postgresql_backup_newest_size_bytes`. A failed Borg run leaves the previous
  metrics untouched.
- **The Koofr sync** writes `koofr_sync_*` to
  `/volume1/postgres_backup/backup-status/koofr-sync.prom`. On the reader,
  `koofr-sync-status.service` copies it into node_exporter every 10 minutes,
  keeping only `koofr_sync_*` lines.
- **Alerts** are the `vm-backups` VMRule: vmalert evaluates them on
  VictoriaMetrics and VMAlertmanager sends them to the phone through ntfy
  (`notify: phone`):
  - `BorgBackupFailed`: a non-zero exit, or the unit failed (a pre-backup step)
  - `BorgBackupStale` and `KoofrSyncStale`: nothing good for 30 hours
  - `BorgBackupMissing` and `KoofrSyncMissing`: never reported, after 26 hours
  - `BorgBackupPathMissing`: a state folder did not exist at the last run. borg
    only warns about that, and the job ignores warnings, so the run itself
    counts as a success
  - `BorgRepoGrowingFast` / `BorgRepoShrinking`: per client, the deduplicated size
    of the archives borg lists grew by more than 5 GiB in two days, or collapsed
    (more than half of it gone, and more than 1 GiB) in two days (`offset 2d`; a
    repository younger than two days does not page). The size falls as prune
    removes archives, so routine retention does not trip the collapse; the
    repository on the NAS does not shrink until compacted
  - `BorgRepoArchiveCountFalling`: per client, more than 5 fewer archives than
    two days ago, beyond normal retention churn
  - `BorgRepoStatsStale`: per client, the newest archive in the repository
    metrics is more than 2 days older than the last successful backup, so the
    stats stopped being collected although backups still succeed
  - `EtcdSnapshotOffNodeStale`: per fabricator, the newest etcd snapshot in its
    last successful archive is older than 26 hours (two missed 12-hour
    cycles). The metric is written only after a successful run, so a job that
    keeps failing pages here as well as in `BorgBackupFailed`
  - `EtcdSnapshotBackupMissing`: per fabricator, no
    `etcd_snapshot_backup_newest_timestamp_seconds` at all, after 2 hours
  - `GarageMetadataSnapshotOffNodeStale`: per `backup.garageMetadataHosts`
    machine, the garage-backup metadata snapshot in its last successful
    archive started more than 32 hours ago. 19.2 h is normal (7.2 h old at
    archive time plus 12 h to the next run), and one missed run does not page
  - `GarageMetadataSnapshotInvalid`: the last successful run's staging check
    failed, so the archive holds the previous copy, for 30 minutes
  - `GarageMetadataBackupMissing`: no snapshot timestamp at all, after 26 hours
  - `LonghornOffsiteBackupStale`, `LonghornOffsiteBackupMissing` and
    `LonghornOffsiteVolumeUnclassified`: see "App volumes off-site"
  - `PostgresqlBackupDumpInvalid`: a database's newest scheduled dump failed
    the check in the last successful Borg run, for 30 minutes
  - `PostgresqlBackupOffHostStale`: on cerberus, the newest verified `pg_dump`
    for an active database in the last successful archive is older than 30 hours
  - `PostgresqlBackupMissing`: on cerberus, no
    `postgresql_backup_newest_timestamp_seconds` for one of
    `backup.cerberusDatabases`, after 26 hours
  - `KoofrSyncFailed`: a repository failed its check or its copy
  - `KoofrSyncRepositoryMissing`: fewer repositories than `backup.clients`
  - `KoofrQuotaHigh`
- **koofr-sync-status** succeeds even when it can't read the file (before the
  first sync, NAS down): the stale and missing alerts cover that, and a failed
  unit would page a second time.

### Stale lock

A backup that fails with "Failed to create/acquire the lock" right after the
container was killed or re-created has met a lock left by a dead `borg serve`.
With no backup and no Koofr sync running:
`docker exec -u borg borg-nas borg break-lock /backups/<m>`.

### Koofr sync failed

Read `/volume1/borg/logs/koofr-sync-<date>.log` on the NAS. A network or
Koofr error: rerun `docker exec borg-nas koofr-sync` (DSM, as root).

`<m>: borg check FAILED; the Koofr copy is left as it was` means the
repository on the NAS is damaged (disk, a wrong `rm`, worse). The sync did not
copy it on purpose, so `koofr:borg/<m>` still holds the last good state. The
other repositories were copied as usual. **Never start with `borg check
--repair`:** it rewrites the repository and can drop what a copy would bring
back.
1. Stop the client's job from writing more (`systemctl stop
   borgbackup-job-nas.timer` on `<m>`) and keep the NAS's snapshots.
2. `docker exec -u borg borg-nas borg check --repository-only -v /backups/<m>`
   names the damaged or missing segments.
3. Put them back from the newest Synology snapshot of the `borg` share that
   still has them intact, or from `koofr:borg/<m>/data/...` (`rclone copy`, as
   in drill B). Koofr has nothing written after the last good sync; the
   snapshot may.
4. Check again until it passes, run the Koofr sync, start the timer again.
   Then run `borg check` (full, with the key, drill A's environment) from a
   workstation.
5. Only if no copy is intact: `--repair` on a copy of the repository first,
   never on the only one.

### Browsing with Vorta

Vorta (`pkgs.vorta`, the `workstation` role) is a Borg GUI for browsing archives
and restoring files. It is packaged only: no repository, SSH key or passphrase is
configured for it, and nothing here puts a backup passphrase on a desktop.

The recommended path stays the ephemeral one (drill A below): extract the
client's `borgbackup.ssh` key and `borgbackup.repokey` passphrase into a `0700`
scratch directory, use them for `borg list` / `borg extract` / `borg mount`, and
let the trap remove the directory on exit. The passphrase is then on the desktop
only for the seconds of the restore.

If you add a repository to Vorta anyway (Repository → Add, URL
`ssh://borg@<nas>:2223/backups/<m>`, the client's SSH key, then the repokey
passphrase), be aware: **Vorta keeps that passphrase in its own settings** (the
desktop keyring or its database) so it can reconnect unattended — it is then on
the desktop until you remove the repository. Reading is safe under append-only
(`borg serve --append-only` allows `list`/`info`/`extract`/`mount`), but borg 1.4
has no read-only serve mode, so **keep Vorta's scheduler off and never prune or
compact from it**: a prune still hides archives (rollback: the NAS snapshots and
the transactions log, "Growth and compaction").

### Restore drill

**Before the rollout (mandatory): keys outside the house.** Vaultwarden runs on
cerberus and its dumps are on the NAS; phalanx and enginseer are in the same
house. A fire or a burglary takes every copy of the age key, and the Koofr copy
becomes unreadable ciphertext. Before the backups count, put one copy of the
following outside the house, on paper stored elsewhere or in a hosted password
manager:
- **the admin age key** (required). It is the one secret nothing else can
  replace: the encrypted `vars/`, including every repository's passphrase and
  ssh key, are in the public GitHub mirror of this repository, which needs no
  login.
- the Koofr login: account email and password, and the 2FA recovery codes (or
  the TOTP secret) if 2FA is on. They are what reaches the Koofr copy. An app
  password can be made again after login.
- each repository's exported borg key (NAS setup, step 7), again after every
  new client. A convenience: the key is also inside each repository's
  `config`, on Koofr too.

The copy must open the backups **by itself**, and with these it does. The
cold-start restore needs nothing from the house:
1. Clone the public GitHub mirror of this repository.
2. With the age key, `sops decrypt` the machine's `borgbackup.repokey` (and
   `borgbackup.ssh`, if the NAS is still there), as in "Getting the keys".
3. Log in to Koofr and restore from `koofr:borg/<m>` with borg (drill B).

Record it in the table below (drill "off-site keys"), and check the copy once a
year.

Run the drill after any change to the backups, and once a quarter. Record it
below.

**Getting the keys.** `clan vars get` evaluates the flake, and one of its inputs
is served by the forge on cerberus, from the NAS. With either gone, decrypt the
vars files directly with the admin age key (`nix shell nixpkgs#sops`). They are
sops JSON with the secret under `data`:
```sh
m=ryza
d=$(mktemp -d -p "$XDG_RUNTIME_DIR"); trap 'rm -rf "$d"' EXIT
v=vars/per-machine/$m/borgbackup
export SOPS_AGE_KEY_FILE=<file with the admin age key>
sops decrypt --input-type json --extract '["data"]' $v/borgbackup.ssh/secret > "$d/key"
sops decrypt --input-type json --extract '["data"]' $v/borgbackup.repokey/secret > "$d/pass"
```
Use this way in the first drill, so it is known to work.

**A. From a workstation, NAS alive** (the cold-start path: only this repository
and the age key):
```sh
m=ryza
d=$(mktemp -d -p "$XDG_RUNTIME_DIR"); trap 'rm -rf "$d"' EXIT
clan vars get $m borgbackup/borgbackup.ssh > "$d/key"         # or sops, above
clan vars get $m borgbackup/borgbackup.repokey > "$d/pass"    # or sops, above
chmod 600 "$d/key" "$d/pass"
export BORG_RSH="ssh -i $d/key -o IdentitiesOnly=yes"
export BORG_PASSCOMMAND="cat $d/pass"
export BORG_REPO="ssh://borg@192.168.1.61:2223/backups/$m"
borg list
mkdir -p ~/restore-$m && cd ~/restore-$m
borg extract --list ::<archive> var/lib/hermes-backup-staging var/lib/hermes/.hermes/memories
find var/lib/hermes-backup-staging -type f -print0 | while IFS= read -r -d '' db; do
  [ "$(head -c 15 "$db")" = "SQLite format 3" ] || continue
  printf '%s: %s\n' "$db" "$(sqlite3 "$db" 'PRAGMA integrity_check')"
done
```
Every database must say `ok`. Compare a table's row count and a memories file
with the live ones on the machine. The append-only key can read everything, and
nothing it does can delete data.

**B. NAS gone, Koofr only:** the passphrase the sops way, from a clone of the
public GitHub mirror (cerberus is gone too). Log in to Koofr, make an app
password, and configure rclone for it on the workstation. Then:
```sh
rclone copy koofr:borg/$m ./$m-repo
export BORG_REPO=$PWD/$m-repo BORG_RELOCATED_REPO_ACCESS_IS_OK=yes
borg list
```
and extract one file as in A. Without `BORG_RELOCATED_REPO_ACCESS_IS_OK`, borg
asks about the moved repository. The copy has no lock files; if it ever has
one, run `borg break-lock` on the local copy. Only read from the copy: further
backups go to a new repository, because the copy's nonce state can be behind
the original's. Files the last syncs replaced or deleted are in
`koofr:borg-old/<date>/<m>` for 30 days.

**C. Hermes back onto ryza:**
1. Stop `hermes-gateway`, `hermes-dashboard` and `user@<hermes uid>`.
2. `borg extract` into a scratch directory.
3. `rsync -a` its `var/lib/hermes/` over `/var/lib/hermes/`, then copy each
   staged database over its live path.
4. Delete the stale `-wal` and `-shm` files, `chown -R hermes:hermes
   /var/lib/hermes`, and start the services again.

An older Matrix `crypto.db` rolls the encryption sessions back, so messages from
the gap may need their keys requested again. The recovery key and the server's
key backup are the fallback.

**Home Assistant:** the archive holds the staging copy. Extract it as root on
cerberus, or the files lose their `hass` owner. Stop
`home-assistant.service`, then `rsync -a --delete --exclude=/deps
--exclude=/.cache --exclude=/tts --exclude='/*.log*'` the extracted
`var/lib/hass-backup-staging/var/lib/hass/` over `/var/lib/hass/`, and start it again.
`clan backups restore` would only put the staging copy back. The recorder is in
PostgreSQL, restored from the pg_dump. **Audiobookshelf** restores from one of
its own zips (Settings → Backups → upload).

**D. Vaultwarden dump from Koofr into a scratch PostgreSQL 17 database (HOM-249):**
proves the cold-start off-site path (`cerberus` and `manjaca` both gone; only a
clone of the public GitHub mirror, the admin age key, and Koofr access). Runs an
ephemeral, Unix-socket-only PostgreSQL 17 instance inside `/dev/shm` (`0700`) and
prints row counts only, never secret fields:
```sh
nix shell nixpkgs#postgresql_17 nixpkgs#borgbackup nixpkgs#rclone nixpkgs#sops --command bash -euo pipefail -c '
  d=$(mktemp -d -p /dev/shm); chmod 700 "$d"
  trap "pg_ctl -D \"$d/pgdata\" -m immediate stop >/dev/null 2>&1 || true; rm -rf \"$d\"" EXIT
  export SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt
  sops decrypt --input-type json --extract "[\"data\"]" vars/per-machine/cerberus/borgbackup/borgbackup.repokey/secret > "$d/pass"
  rclone copy koofr:borg/cerberus "$d/cerberus-repo"
  export BORG_REPO="$d/cerberus-repo" BORG_PASSCOMMAND="cat $d/pass" BORG_RELOCATED_REPO_ACCESS_IS_OK=yes
  arch=$(borg list --short | tail -1)
  (cd "$d" && borg extract "::$arch" mnt/nas/postgres_backup/manjo var/lib/vaultwarden)
  dump=$(ls -t "$d"/mnt/nas/postgres_backup/manjo/vaultwarden-*.dump | head -1)
  mkdir -p "$d/sock"
  initdb -D "$d/pgdata" --no-locale --encoding=UTF8 -U postgres >/dev/null
  pg_ctl -D "$d/pgdata" -l "$d/pg.log" -o "-F -c listen_addresses= -k $d/sock" start
  createuser -h "$d/sock" -U postgres vaultwarden
  createdb -h "$d/sock" -U postgres -O vaultwarden vaultwarden_scratch
  pg_restore -h "$d/sock" -U postgres -d vaultwarden_scratch \
    --role=vaultwarden --no-owner --no-acl --single-transaction --exit-on-error "$dump"
  psql -h "$d/sock" -U postgres -d vaultwarden_scratch -c \
    "SELECT (SELECT count(*) FROM users) AS users, (SELECT count(*) FROM ciphers) AS ciphers, (SELECT count(*) FROM folders) AS folders;"
'
```
On a real rebuild of `cerberus`, restore `var/lib/vaultwarden` (attachments and
Sends, `chown -R vaultwarden:vaultwarden /var/lib/vaultwarden`) alongside the
database dump before starting `vaultwarden.service`.

**E. Cerberus Forgejo repository from Koofr / Borg (`git fsck`, HOM-249):**
extracts one bare repository (and its pre-archive ref snapshot) from `cerberus`'s
archive and verifies object graph integrity:
```sh
nix shell nixpkgs#git nixpkgs#borgbackup nixpkgs#rclone nixpkgs#sops --command bash -euo pipefail -c '
  d=$(mktemp -d -p /dev/shm); chmod 700 "$d"; trap "rm -rf \"$d\"" EXIT
  repo=manjo/omnissiah.git
  export SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt
  sops decrypt --input-type json --extract "[\"data\"]" vars/per-machine/cerberus/borgbackup/borgbackup.repokey/secret > "$d/pass"
  rclone copy koofr:borg/cerberus "$d/cerberus-repo"
  export BORG_REPO="$d/cerberus-repo" BORG_PASSCOMMAND="cat $d/pass" BORG_RELOCATED_REPO_ACCESS_IS_OK=yes
  arch=$(borg list --short | tail -1)
  (cd "$d" && borg extract "::$arch" "mnt/nas/git/repositories/$repo" "var/lib/forgejo-refs-staging/$repo")
  if ! git -C "$d/mnt/nas/git/repositories/$repo" fsck --full; then
    # A push landed between objects/ and refs/ during the borg run: roll refs
    # back to the pre-backup snapshot captured before objects/ were read.
    cp -a "$d/var/lib/forgejo-refs-staging/$repo"/. "$d/mnt/nas/git/repositories/$repo"/
    git -C "$d/mnt/nas/git/repositories/$repo" fsck --full
  fi
  git -C "$d/mnt/nas/git/repositories/$repo" log -1 --oneline
'
```

| Date | Machine | Archive | Drill | Result |
|---|---|---|---|---|

### Etcd restore path and break-glass (HOM-162)

A fabricator's etcd snapshot plus `taghmata-node-token` is enough to read the
cluster back as a single node; nothing else is needed for a cold restore.
What a disaster needs, all of it already off-house or in this repository's
public GitHub mirror:

- the **admin age key** (off-house; "Before the rollout" above);
- **`taghmata-node-token`** (owner decision 2026-12-12: no rotation, so the
  current one is the one);
- per fabricator, the **`borgbackup.ssh`** and **`borgbackup.repokey`** clan
  vars, plus the exported borg key (NAS setup step 7; also in each repo's
  `config`);
- **NAS** or **Koofr** access.

**API break glass (the cluster is still up):** If OIDC or ingress is down,
SSH as root to `terra`, `mars`, or `phobos`; use a known management IP if DNS
is down. Approve only your own SSH signing prompt, or connect from an
owner-controlled device if the signing socket is shared with agents.

```sh
ssh -o ForwardAgent=no -o ControlPath=none root@terra \
  'kubectl --context default --kubeconfig /etc/rancher/rke2/rke2.yaml auth whoami'
```

Expect `system:admin` in `system:masters`. Use the same flags for recovery.
This `default` comes from the explicit host kubeconfig, not Pocket ID. Try
another fabricator if the node or local API is unreachable; if SSH is down,
run the same kubectl command from a root console. If no local API is healthy,
fix the control plane; do not reset etcd for an OIDC outage.

RKE2's admin client certificate lasts 365 days. In RKE2 1.37, a server start
renews expired leaves or those within 120 days of expiry and rewrites its
kubeconfig. Copies do not update. The phone alerts
`RKE2AdminKubeconfigExpiring` (30 days) and `RKE2AdminKubeconfigCheckUnavailable`
cover the on-host file. On alert, inspect `journalctl -u rke2-breakglass-check`
and `rke2 certificate check --output table` on the named host. For a leaf near
expiry, restart `rke2-server` one fabricator at a time per
[HOM-177](#kubectl-login-through-pocket-id-hom-177), including the 1.37
HelmChart stopgap. Confirm etcd 3/3, local `auth whoami`, and fresh expiry
metrics before touching a peer. If renewal fails, investigate first. Rehearse
SSH and console login periodically without exporting the kubeconfig.

**When the nodes are gone** (also the drill's path), on the restore host decrypt
into a 0700 scratch dir:

```sh
m=terra
d=/dev/shm/etcd-restore
mkdir -p "$d" && chmod 700 "$d" && cd "$d"
clan vars get $m borgbackup/borgbackup.ssh > key       # or sops, "Getting the keys"
clan vars get $m borgbackup/borgbackup.repokey > pass
clan vars get $m taghmata-node-token/node-token > token
chmod 600 key pass token
# the pinned host key is backup.nas.hostKey in modules/cartographa/_chart.nix
printf '[192.168.1.61]:2223 ssh-ed25519 AAAA… borg-nas\n' > known_hosts
export BORG_RSH="ssh -i $d/key -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$d/known_hosts -p 2223"
export BORG_PASSCOMMAND="cat $d/pass"
export BORG_REPO="ssh://borg@192.168.1.61:2223/backups/$m"
borg list
borg extract ::<archive> var/lib/rancher/rke2/server/db/snapshots/etcd-snapshot-$m-<epoch>
```

Then, on the matching RKE2 version:

```sh
rke2 server --cluster-reset \
  --cluster-reset-restore-path="$d/var/lib/rancher/rke2/server/db/snapshots/etcd-snapshot-$m-<epoch>" \
  --token-file="$d/token"
# it exits with "Managed etcd cluster membership has been reset, restart
# without --cluster-reset flag now.", then:
systemctl start rke2-server
```

**If the NAS is down:** `rclone copy koofr:borg/$m ./$m-repo`, then
`export BORG_REPO=$PWD/$m-repo BORG_RELOCATED_REPO_ACCESS_IS_OK=yes` and extract
as above (drill B). Only read from the copy.

**On a rebuilt fabricator with the same clan vars:** `borg-job-nas list` /
`borg-job-nas extract`, no manual keys needed.

### Etcd restore drill (HOM-163)

The single-node, airgapped proof that snapshot + token reads the cluster back.
Only on **phalanx**, never a CI slot host or a k8s node. Everything lives in
`/dev/shm/etcd-drill` (0700) and is removed on exit (no `shred` on btrfs).

The VM (`packages.etcd-restore-drill-vm`, x86_64): 4 vCPU / 8 GiB,
`GOMEMLIMIT=1800MiB`, the cluster's RKE2 (`modules/taghmata/rke2/_version.nix`) with the core images tarball, hostname
`etcd-drill`, **no NIC** (`virtualisation.qemu.networkingOptions =
["-nic none"]`, so QEMU does not fall back to its default slirp NIC; nixpkgs no
longer has the `vlans` option), `dummy0` at `172.31.254.10/24` with a default
route through it, and an airgap check (`etcd-drill-airgap-check`) that refuses
unless only `lo` and `dummy0` exist. It runs both as
`etcd-drill-airgap-guard.service` (ordered `Before=rke2-server`, and
`rke2-server.service.requires/` it) and at the start of `etcd-drill-restore`
before the token-only cluster-reset, which runs outside systemd.
`checks.etcd-restore-drill-vm-airgap` asserts the `-nic none` config and the
guard ordering; it is eval-only, so it is not listed in `vmChecks`.

Run it:

1. Get the encryption-config reference from a live fabricator (hash only, never
   the file):
   `ssh terra 'sha256sum /var/lib/rancher/rke2/server/cred/encryption-config.json' | awk '{print $1}'`
2. `nix run .#etcd-restore-drill -- --encryption-sha256 <that sha>` fetches the
   keys and token (never echoed), takes the live counts with read-only
   `kubectl --context default`, fetches the newest terra snapshot from borg into
   `/dev/shm/etcd-drill`, and boots the VM over the serial console.
3. In the VM:
   `etcd-drill-restore /drill/var/lib/rancher/rke2/server/db/snapshots/etcd-snapshot-terra-<epoch>`,
   which runs the token-only cluster-reset (`encryption-config.json` withheld),
   starts rke2-server and runs the pass checks. `poweroff` when done; the driver
   removes `/dev/shm/etcd-drill` on exit.

Pass criteria (all compared with the **live** counts taken right before the
drill, never hard-coded numbers):

```sh
# live, read-only, before the drill:
kubectl --context default get ns --no-headers | wc -l
kubectl --context default get applications.argoproj.io -A --no-headers | wc -l
kubectl --context default get pv --no-headers | wc -l
kubectl --context default get pvc -A --no-headers | wc -l
kubectl --context default get clusters.postgresql.cnpg.io -A --no-headers | wc -l
```

- `rke2 secrets-encrypt status` shows `Encryption Status: Enabled` (ignore
  peer-hash warnings on a fresh single-member etcd);
- the regenerated `encryption-config.json` sha256 matches the live reference;
- the namespace, Argo `Application`, PV, PVC and CNPG `Cluster` counts match the
  live counts above;
- the `sops/sops-age-key-file` Secret holds a valid age identity:
  `kubectl -n sops get secret sops-age-key-file -o jsonpath='{.data.key}' | base64 -d | age-keygen -y >/dev/null`.

**HOM-162 note:** this proves snapshot plus token gives one readable node. A
multi-node quorum-loss rejoin and Longhorn/CNPG behaviour after a rollback stay
unrehearsed, which is fine while HOM-3 is still to-do.

### Empty-cluster Argo CD bootstrap (HOM-255)

**Not rehearsed** (pending the HOM-3 microVM rehearsal cluster). Only the
rendered root manifest (`bootstrap.yaml`) and its server dry-run against the
live Argo CD CRD are verified.

Use this when rebuilding `taghmata` from scratch with no etcd snapshot. On an
empty cluster, do not apply the root `apps` `Application` first: child apps have
`selfHeal: false` (`modules/taghmata/nixidy/taghmata.nix`) and most have no
sync-wave or retry policy, so syncing everything at once fails on missing CRDs,
PriorityClasses, and namespaces — and lets stateful apps create empty Longhorn
PVCs and empty CNPG databases before restores run.

Before Pocket ID and OpenTofu (`Secret/argo-oidc` in `argocd`,
`modules/taghmata/_tofunix/pharos/clients.nix`) are back, run `kubectl` on
`terra` with the break-glass kubeconfig
(`K="kubectl --kubeconfig /etc/rancher/rke2/rke2.yaml --context default"`,
[HOM-162](#etcd-restore-path-and-break-glass-hom-162)), or with `--context
default` from a workstation once Pocket ID is up. Commands below assume you are
at the checkout root (`apps=modules/noosphere/taghmata/nixidy/manifests/prod/apps`).

1. **RKE2 built-ins, CNI, cluster age key, and Argo CD** (deployed by NixOS /
   RKE2 on boot; `modules/stc/_taghmata.nix`, `modules/taghmata/rke2/`):
   - All nodes `Ready` (`$K get nodes`).
   - Clear the RKE2 1.37.3 bundled-chart `forceConflicts` stopgap on `terra` if
     the 5-minute timer has not fired yet
     (`modules/taghmata/rke2/helmchart-force-conflicts.nix`):
     `systemctl start rke2-helmchart-force-conflicts`.
   - CNI (`--cni=multus,calico`) and built-ins up: `$K -n calico-system get pods`
     (`calico-node` on every node, `calico-typha`, `calico-kube-controllers`)
     and `$K -n kube-system get pods` (`rke2-multus`, `rke2-coredns`,
     `rke2-traefik`, `rke2-snapshot-controller`).
   - Cluster age key Secret published (only `terra` enables
     `noosphere.taghmata.sopsAgeKey`, `machines/terra/configuration.nix`):
     `$K -n sops get secret sops-age-key-file`. If the oneshot raced
     `kube-apiserver` at boot, run `systemctl start publish-sops-age-key-file.service`
     on `terra`.
   - Argo CD (`autoDeployCharts.argo-cd`, chart `10.9.6`) Ready and CRD
     Established: `$K -n argocd get pods` and
     `$K get crd applications.argoproj.io`.

2. **Wave 1 — RKE2 chart configs, PriorityClasses, RBAC, and `sops-secrets`**
   (needs CNI, Argo CD, and `sops/sops-age-key-file`):
   ```sh
   $K apply -f "$apps/Application-calico-config.yaml" \
     -f "$apps/Application-coredns-config.yaml" \
     -f "$apps/Application-multus-config.yaml" \
     -f "$apps/Application-snapshot-controller-config.yaml" \
     -f "$apps/Application-argocd-config.yaml" \
     -f "$apps/Application-priority-classes.yaml" \
     -f "$apps/Application-sops-secrets.yaml" \
     -f "$apps/Application-kube-access.yaml"
   ```
   Wait until `$K -n argocd get applications.argoproj.io` shows all 8
   `Synced`/`Healthy`, `rke2-multus-rke2-whereabouts` is Ready in `kube-system`
   (Longhorn's `longhorn-storage-network` depends on whereabouts IPAM),
   `sops-secrets-operator` is Running in `sops` with CRD
   `sopssecrets.isindir.github.com` Established, and `priorityclasses` includes
   `platform` and `platform-critical`.

3. **Wave 2 — `descheduler`, networking, TLS, storage provisioners, CRDs, and
   `observability` namespace** (needs Wave 1):
   - Apply `descheduler` first (`platform` PriorityClass from Wave 1; it owns
     `best-effort-apps`, which `garage-operator`, `prometheus-grafana`, and
     user apps require):
     ```sh
     $K apply -f "$apps/Application-descheduler.yaml"
     $K get priorityclass best-effort-apps
     ```
   - Label the bare-metal Longhorn storage nodes before syncing Longhorn
     (`createDefaultDiskLabeledNodes = true` in
     `modules/taghmata/nixidy/apps/datavault/longhorn/default.nix`; NixOS sets
     `false` on `lucius` in `machines/lucius/configuration.nix` but does not set
     `true` on `terra`/`luna`/`sol`):
     ```sh
     $K label node terra luna sol node.longhorn.io/create-default-disk=true
     ```
   - Apply the remaining Wave 2 apps:
     ```sh
     $K apply -f "$apps/Application-metallb.yaml" \
       -f "$apps/Application-ingress-traefik-load-balancer-config.yaml" \
       -f "$apps/Application-cert-manager.yaml" \
       -f "$apps/Application-local-path-provisioner.yaml" \
       -f "$apps/Application-csi-driver-nfs.yaml" \
       -f "$apps/Application-longhorn.yaml" \
       -f "$apps/Application-victoria-metrics-crds.yaml" \
       -f "$apps/Application-prometheus-grafana.yaml"
     ```
     `cert-manager` and `longhorn` ship CRDs, webhooks, and CRs in the same
     `Application` with `selfHeal: false`; if either fails its first sync before
     its CRDs/webhook are Ready, re-sync it once the webhook pod is Ready:
     ```sh
     $K -n argocd patch application <name> --type merge -p '{"operation":{"sync":{}}}'
     ```
     `prometheus-grafana` creates `Namespace/observability` (needed by
     `victoria-metrics-operator`).
   - Verify: `svc/rke2-traefik` in `kube-system` has `EXTERNAL-IP`
     `192.168.1.251`; `ClusterIssuer/letsencrypt-cloudflare` is `Ready`;
     `local-path-provisioner` logs show `Applied config` with both
     `/mnt/storage/garage` and `/mnt/storage/cnpg`
     ([HOM-138](#cnpg-on-local-path-hom-138)); `csi-nfs` pods are Ready;
     `longhorn-manager` is 3/3 Ready, `nodes.longhorn.io` disk paths are checked
     per [Large slots on Luna, Sol and Terra](#large-slots-on-luna-sol-and-terra-hom-32-pr-13-operator-only)
     (`$K -n longhorn-system get nodes.longhorn.io -o jsonpath='{range .items[*]}{.metadata.name}{": "}{range .spec.disks.*}{.path}{" "}{end}{"\n"}{end}'`),
     `BackupTarget/default` is `available: true`, and `backupvolumes.longhorn.io`
     lists backups from `nfs://192.168.1.61:/volume1/longhorn_backup`.

4. **Wave 3 — Operators and Garage** (needs Wave 2 storage, CRDs, and
   `observability` namespace):
   - Apply `cloudnativepg` first (`Namespace/cnpg-system` lives there, not in
     `barman-cloud`):
     ```sh
     $K apply -f "$apps/Application-cloudnativepg.yaml"
     $K get ns cnpg-system
     ```
   - Apply the remaining Wave 3 operators:
     ```sh
     $K apply -f "$apps/Application-barman-cloud.yaml" \
       -f "$apps/Application-garage-operator.yaml" \
       -f "$apps/Application-redis-operator.yaml" \
       -f "$apps/Application-reloader.yaml" \
       -f "$apps/Application-victoria-metrics-operator.yaml" \
       -f "$apps/Application-metrics-server.yaml"
     ```
     Re-sync `garage-operator` once `deploy/garage-operator` is Ready if its
     first pass fails on its own CRDs/webhook. If bare-metal `/mnt/storage`
     disks were wiped, follow
     [Garage-backup metadata restore (HOM-251)](#garage-backup-metadata-restore-hom-251)
     and [Garage keys](#garage-keys).
   - Verify: all operator Deployments Ready and both Garage clusters healthy.

5. **Restore stateful storage before the root app-of-apps:**
   - Run [Longhorn bulk volume restore (HOM-255)](#longhorn-bulk-volume-restore-hom-255)
     so restored PVCs exist and are `Bound` before workloads sync.
   - Stage CNPG `bootstrap.recovery` revisions in Git (`docs/runbooks/bootstrap.md`
     Step 8) before syncing PostgreSQL apps.

6. **Root app-of-apps (`Application/apps`):**
   - From the committed render (works on a cold host without evaluating this
     flake; `nixidy.bootstrapManifest.enable = true` in
     `modules/taghmata/nixidy/taghmata.nix`):
     ```sh
     $K apply -f modules/noosphere/taghmata/nixidy/manifests/prod/bootstrap.yaml
     ```
   - Equivalent from a warm flake (`https://github.com/arnarg/nixidy`):
     ```sh
     nix run .#nixidy -- bootstrap .#prod | $K apply -f -
     ```
   - `Application/apps` (`prune: true`, `selfHeal: true`) adopts the foundation
     apps from Waves 1–3 and creates the remaining workload apps. Re-sync any
     child app that hit a transient dependency error (`selfHeal: false`), then
     confirm all applications are `Synced` and `Healthy`:
     ```sh
     $K -n argocd get applications.argoproj.io
     ```

### Longhorn bulk volume restore (HOM-255)

**Not rehearsed** against a real restore (pending HOM-3). Unit-tested with a
mocked `kubectl` in `rituals/longhorn-restore/main_test.go`.

Restores wiped Longhorn volumes (`v1.13.1`, `longhorn.io/v1beta2`) from
`BackupTarget/default` (`nfs://192.168.1.61:/volume1/longhorn_backup`) and
creates matching static `PersistentVolume` and `PersistentVolumeClaim` objects
(`https://longhorn.io/docs/` — Backup and Restore / Restore a Backup via Custom
Resources).

Tool: `rituals/longhorn-restore/main.go` (Go standard library only; also
packaged as `packages.longhorn-restore` / `apps.longhorn-restore` in
`modules/rites/longhorn-restore.nix`).

- **Dry-run by default:** without `-apply`, it runs only read-only `kubectl get`
  calls and prints the restore/skip table.
- **Non-destructive:** skips any item whose Longhorn `Volume`,
  `PersistentVolume`, or `PersistentVolumeClaim` already exists, and uses
  `kubectl create -f -` under `-apply`.
- **Manifest-aware:** reads `modules/noosphere/taghmata/nixidy/manifests/prod`
  to preserve `ReadWriteMany` (`accessMode: rwx` + `csi.volumeAttributes.share:
  "true"`) for the six RWX `yarr/*-pvc` volumes and `storageClassName`
  (`longhorn` vs `longhorn-rec-1`), refuses `-apply` without loaded manifests,
  and skips backups whose PVC is not in the manifests unless both `-all-backups`
  and `-unmatched-access-mode` (`ReadWriteOnce` or `ReadWriteMany`) are passed.
  Manifest PVCs with no usable backup are reported as `MISSING` (and `-apply`
  exits non-zero if any remain). Excludes `longhorn-cnpg-strict-local` by
  default (CNPG recovers via Barman PITR).
- **Volume sizing:** each restored `Volume`, `PV`, and `PVC` uses the backup's
  size; if the manifest now requests more, Argo CD expands it on sync.
- **Duplicate backups and target availability:** refuses `-apply` when
  `BackupTarget/default` is not `available`. If two `BackupVolume`s target the
  same `namespace/pvc`, selects the strictly newest completed backup and skips
  the older one; if timestamps tie or are missing, skips both as ambiguous.

Prerequisites: Longhorn is Ready (Wave 2 above), `terra`/`luna`/`sol` have
`node.longhorn.io/create-default-disk=true` and `/mnt/storage` disks configured,
`BackupTarget/default` is `available: true`, and `backupvolumes.longhorn.io` has
finished syncing from the NFS share. (`taghmata-ro` cannot read `longhorn.io`
CRs, so run with `--context default` or break-glass `-kubeconfig
/etc/rancher/rke2/rke2.yaml` on `terra`.)

Run from the repository root:

```sh
# Dry-run on a rebuilt workstation without evaluating this flake:
nix shell nixpkgs#go -c go run ./rituals/longhorn-restore/main.go -context default

# Or when the flake is warm:
nix run .#longhorn-restore -- -context default

# Inspect generated Volume/PV/PVC YAML before applying:
nix shell nixpkgs#go -c go run ./rituals/longhorn-restore/main.go -context default -print-manifests

# Apply (pass -kubeconfig /etc/rancher/rke2/rke2.yaml on terra if Pocket ID is down):
nix shell nixpkgs#go -c go run ./rituals/longhorn-restore/main.go -context default -apply
```

Filter to specific targets with `-namespace <ns1,ns2>` or
`-pvc <ns/name,...>`.

Verify:

```sh
kubectl --context default -n longhorn-system get volumes.longhorn.io
kubectl --context default get pvc -A | grep -E 'longhorn|Bound'
```

Every restored `Volume` should show `detached` with `restoreRequired: false`,
and every restored PVC should be `Bound` to its static PV before workloads start.

### VictoriaMetrics restore (vmrestore, HOM-255)

**Not rehearsed** against the live metrics volume (pending HOM-3). The Job
manifest is server dry-run validated against the cluster, and the `flock.lock`
guard is unit-tested in `tests/test_vmrestore_job.py`.

Restores `VMSingle` (`observability/victoria-metrics`, `v1.157.0`) from
`s3://victoria-metrics-backup/latest` on `garage-backup`
(`http://garage-backup.garage-operator.svc.cluster.local:3900`) into the static
local PV `victoria-metrics-data` (`/mnt/victoria-metrics/data` on `lucius`,
bound to PVC `observability/vmsingle-victoria-metrics`). Uses
`rituals/vmrestore-job.yaml`, kept outside
`modules/noosphere/taghmata/nixidy/manifests/prod` so Argo CD never runs it.
Upstream docs: `https://docs.victoriametrics.com/victoriametrics/vmrestore/` and
`https://docs.victoriametrics.com/operator/resources/vmsingle/`.

**Never run `vmrestore` while `vmsingle` is running.** Stopping `VMSingle` first
is required; as defense in depth, `rituals/vmrestore-job.yaml` runs an
`assert-vmsingle-stopped` initContainer that checks every `flock.lock` under
`/victoria-metrics-data` with a non-blocking exclusive `flock(2)` (shared kernel
and ext4 mount on `lucius`) and halts (`backoffLimit: 0`) if any lock is held.
(`NetworkPolicy/vmsingle-victoria-metrics` blocks HTTP probes from unlisted
pods, so a filesystem lock check is used rather than `/health`.)

Prerequisites: `lucius` is `Ready` with `/mnt/victoria-metrics/data` mounted
(`machines/lucius/data-disks.nix`), `garage-backup` is healthy, and
`observability/victoria-metrics-backup-s3-secret-key` exists
(`GarageKey/victoria-metrics-backup` already grants `read: true`).

1. **Suspend backups and stop `vmsingle`** (`Application/victoria-metrics` has
   `selfHeal: false`, so the pause holds until the next sync; do not sync
   `victoria-metrics` mid-restore):
   ```sh
   kubectl --context default -n observability patch cronjob victoria-metrics-backup \
     --type merge -p '{"spec":{"suspend":true}}'
   kubectl --context default -n observability patch vmsingle victoria-metrics \
     --type merge -p '{"spec":{"paused":true}}'
   kubectl --context default -n observability scale deploy/vmsingle-victoria-metrics --replicas=0
   kubectl --context default -n observability wait --for=delete pod \
     -l app.kubernetes.io/name=vmsingle,app.kubernetes.io/instance=victoria-metrics --timeout=120s
   kubectl --context taghmata-ro -n observability get pods \
     -l app.kubernetes.io/name=vmsingle,app.kubernetes.io/instance=victoria-metrics
   ```
   Expect `No resources found in observability namespace.` (If restoring from
   `weekly/current` or `weekly/previous`, also suspend
   `cronjob/victoria-metrics-backup-weekly`.)

2. **Run the restore Job and watch it** (replace `/latest` with
   `/weekly/current` or `/weekly/previous` if `latest` is corrupt; do not use
   `kubectl wait --for=condition=complete`, which hangs until its timeout if
   the Job fails):
   ```sh
   kubectl --context default apply -f rituals/vmrestore-job.yaml
   kubectl --context default -n observability get job victoria-metrics-restore -w
   ```
   Press Ctrl-C once `STATUS` shows `Complete` or `Failed`, then inspect pods
   and logs:
   ```sh
   kubectl --context default -n observability get pods -l job-name=victoria-metrics-restore
   kubectl --context default -n observability logs job/victoria-metrics-restore -c assert-vmsingle-stopped
   kubectl --context default -n observability logs job/victoria-metrics-restore -c vmrestore
   ```

   **If the Job fails:**
   - If `assert-vmsingle-stopped` exited non-zero, `vmsingle` still holds
     `flock.lock`; verify zero `vmsingle` pods remain before retrying.
   - If `vmrestore` fails or is interrupted mid-transfer, it leaves
     `/victoria-metrics-data/restore-in-progress` behind and VictoriaMetrics
     `v1.157.0` (`lib/storage/storage.go`) **refuses to start** on a
     half-restored directory (`FATAL: incomplete vmrestore run`). Keep
     `VMSingle` paused, delete `job/victoria-metrics-restore`, fix the error
     (or switch `-src` to `weekly/current` / `weekly/previous`), and re-apply
     `rituals/vmrestore-job.yaml`. `vmrestore` resumes from already-downloaded
     files and removes `restore-in-progress` on a clean finish
     (`https://docs.victoriametrics.com/victoriametrics/vmrestore/`).

3. **Clean up the Job and resume `vmsingle` and backups:**
   ```sh
   kubectl --context default -n observability delete job/victoria-metrics-restore
   kubectl --context default -n observability patch vmsingle victoria-metrics \
     --type merge -p '{"spec":{"paused":false}}'
   kubectl --context default -n observability rollout status deploy/vmsingle-victoria-metrics --timeout=180s
   kubectl --context default -n observability patch cronjob victoria-metrics-backup \
     --type merge -p '{"spec":{"suspend":false}}'
   ```

4. **Verify:** `deploy/vmsingle-victoria-metrics` is `1/1` Ready, `vmsingle`
   logs show clean startup with no `flock.lock` or corrupt-part errors, and
   Grafana / VictoriaMetrics UI returns historical series from before the loss.

## Addresses and secrets paths

No module writes an IP address or a `../../vars/...` path itself. Both come
from `modules/cartographa`:

| Where | Addresses | Vars files |
|---|---|---|
| NixOS and Home Manager modules | `self.lib.hosts.cerberus.ip`, `self.lib.lan.gateway`, `self.lib.vips.traefik` | `self.lib.vars.shared "<generator>" "<file>"` |
| nixidy apps | the `cartographa` module argument | the `vars` module argument |
| OpenTofu config | the `noosphere` module argument | the `reliquary` option, over the `vars` module argument |
| clan inventory | `import .../cartographa/_cartographa.nix` | the same import's `vars` |

A new host or device gets one line in `hosts` in
`modules/cartographa/_chart.nix`. A LAN host also gets its `mac` beside `ip`
(or its name in `pendingMac`, or a reason in `lan.dhcp.unreserved`) and a
role in `layout.roles`. A host outside its role's range goes in
`pendingRenumber`. `nix build .#checks.x86_64-linux.cartographa` checks the
chart against the rules in `modules/cartographa/_validate.nix`: nothing
reserved inside `lan.dhcp.pool`, no address or MAC used twice (except
`hostAliases`), and the layout's ranges. `dhcpLeases` (`self.lib.dhcpLeases`)
is the reservation list the router will be given.
