# Omnissiah

Omnissiah is the configuration of one person's homelab, kept in a single
[clan](https://clan.lol) Nix flake. It describes:

- the NixOS machines: workstations, a home server, two VPSes, the titan Incus
  hypervisor and its guests, Proxmox VMs and a single-board computer;
- the `taghmata` Kubernetes cluster (RKE2), whose applications are written in
  Nix with [nixidy](https://github.com/arnarg/nixidy) and applied by ArgoCD;
- the things that live outside both, such as forge repositories, Harbor
  projects and Pocket ID clients, managed with OpenTofu through
  [tofunix](https://gitlab.com/TECHNOFAB/tofunix).

Names come from Warhammer 40,000's Adeptus Mechanicus. The
[Lexicon in docs/manual.md](docs/manual.md#lexicon) maps every name to what it does.

> **Operational runbooks and gotchas live in [docs/manual.md](docs/manual.md).** It is
> the operator and agent manual: rollout and rollback procedures, per-host
> notes, incidents and the reasons behind odd-looking settings. Code comments
> point into it as `docs/manual.md "<section>"`. This README is the overview.
> Coding agents start with [AGENTS.md](AGENTS.md), the short list of rules every change must follow.

The repository is public. Nothing secret is committed in plain text (see
[Secrets](#secrets)).

## Machines

Each machine has a directory under `machines/` and an entry in
`inventory/machines.nix`, where its tags pick the roles it gets.

| Machine | Role |
|---|---|
| `phalanx` | Desktop workstation; also runs local LLM inference |
| `enginseer` | Laptop workstation |
| `genetor` | macOS machine (nix-darwin) |
| `cerberus` | Home server: DNS, reverse proxy, Forgejo, PostgreSQL, media, Home Assistant, the CI dispatchers |
| `cypramundi` | VPS: the Pangolin reverse proxy and VPN edge, Matrix |
| `alfrost` | Second VPS |
| `servitor` | Banana Pi single-board computer: DNS (Blocky) and the gateway for off-site monitoring |
| `terra`, `luna`, `sol` | Bare-metal `taghmata` nodes: control plane and workloads; terra founded the cluster |
| `titan` | NixOS Incus hypervisor with ZFS pool `tank`; replaced pve2 |
| `mars` | Incus VM on titan: `taghmata` control-plane node that takes no workloads |
| `lucius` | Incus VM on titan: opt-in `taghmata` worker, no Longhorn storage or CI slot |
| `ryza` | Incus VM on titan: CI slots for both forges, Renovate and the always-on Hermes agent; ephemeral root |
| `stygies` | Persistent Incus dev VM on titan for the operator and the agents |

The cluster roles come from tags: `fabricator` is the control plane (etcd,
ArgoCD, the cluster's secret generators) and `skitarii` takes workloads
(`modules/stc/_taghmata.nix`). Addresses are not written in modules; every
one comes from `modules/cartographa/_chart.nix`, and a new host or device gets
an entry in its `hosts` there (`hosts.<name>.ip`).

## Repository layout

| Path | What it holds |
|---|---|
| `flake.nix`, `flake.lock` | Inputs and the flake-parts entry point |
| `clan.nix` | The clan's name and the inventory import; every service instance registers itself from `modules/stc/` or `modules/users/` |
| `inventory/` | Which machines exist, their tags and deploy targets; the off-site monitoring switches |
| `machines/<name>/` | One directory per host: its configuration, disk layout and hardware report |
| `modules/` | Flake-parts modules, loaded automatically (below) |
| `overlays/` | Nixpkgs overlays, exported as `overlays.<name>` |
| `services/` | Software packaged from source here (DAViCal) |
| `relics/` | Vendored binary assets: wallpapers, a patched game DLL |
| `rituals/` | Operational scripts, run by hand or by CI |
| `tests/` | Python tests for helper scripts |
| `vars/`, `sops/` | Clan-managed secrets and generated values; never edited by hand |
| `.forgejo/workflows/` | CI: the Machines workflow and the secret scan |

Everything under `modules/` and `overlays/` is loaded by `import-tree`. Files
and directories whose names start with `_` are skipped and must be imported
explicitly.

| Module directory | Meaning |
|---|---|
| `modules/stc/` | Standard Template Constructs: clan services used as roles (`base`, `workstation`, `dev`, `gaming`, `laptop`, `taghmata`, log shipping, off-site monitoring). Each `<role>.nix` registers `@imperium/<role>` and its instance, attached by tag; the service is in `_<role>.nix`. Also the instances of clan-core's services (`sshd`, `root-user`, `borgbackup`, `tor`) |
| `modules/rites/` | Reusable NixOS modules, each exported as `nixosModules.<name>` |
| `modules/users/` | One directory per user: the clan user instances and their Home Manager features, exported as `homeModules.<name>` |
| `modules/litanies/` | Helper functions under `self.lib` |
| `modules/noosphere/` | Self-hosted services on NixOS hosts, grouped by domain: `pharos` (edge and access), `librarium` (media), `munitorum` (acquisition), `lexicanum` (search), `scriptorium` (code hosting), `vox` (messaging) |
| `modules/taghmata/` | The Kubernetes cluster: RKE2 node modules (`rke2/`, `node.nix`), cluster secret generators (`reliquary/`), nixidy applications (`nixidy/`), OpenTofu configuration (`_tofunix/`) |
| `modules/noosphere/taghmata/` | The rendered cluster manifests that ArgoCD reads |
| `modules/manufactorum/` | What the flake builds for itself: checks, packages, the dev shell, the formatter |
| `modules/cartographa/` | The chart of the estate: addresses, flake-wide values (domain, SSO provider), paths into the vars store, shared clan vars |

Cluster applications under `modules/taghmata/nixidy/apps/` are grouped the
same way as the noosphere domains, plus groups that exist only in the
cluster: `enginarium` (what the cluster runs on), `datavault` (storage),
`augur` (observability), `cogitator` (everyday tools) and `fabricata`
(products built from a Rust app template).

Own NixOS options live under `services.imperium.<name>`; flake-wide values
under `noosphere.*`. Importing a module declares its options and enables
nothing.

## How it is built and deployed

**NixOS machines** are deployed with clan from a workstation:

```sh
clan machines update <machine>
```

Every NixOS machine is also a flake check (`checks.x86_64-linux.<machine>`),
so CI picks up a new machine without a separate list. Kubernetes nodes are
deployed one at a time, waiting for the cluster to recover before the next.

**The cluster** is GitOps. The nixidy sources are rendered into committed
YAML, and ArgoCD applies that committed copy:

```sh
nix run .#render-prod                               # render into modules/noosphere/taghmata/nixidy/manifests/prod
nix build --no-link .#nixidyChecks.x86_64-linux.prod  # fails if the committed render is stale
```

Merging the rendered manifests is the deploy. After each scheduled input
update, CI re-renders and opens a "render manifests" pull request
(`rituals/render-manifests-pr.sh`).

**Everything outside NixOS and the cluster** (repositories and mirrors on
both forges, Harbor projects and robots, Pocket ID groups and OIDC clients)
is OpenTofu configuration under `modules/taghmata/_tofunix`, with its state
in a Garage bucket. The MikroTik router has its own configuration and state
(`_tofunix/network`, `nix run .#tofunix.network`), so estate plans never wait
on it. Titan's VMs are declared in `machines/titan/instances.nix`; the old
pve2 OpenTofu entries are pending retirement.

```sh
nix run .#tofunix -- plan
nix build .#tofunix.tfjson    # the generated configuration, to compare refactors
nix run .#tofunix.network -- plan   # the router (docs/manual.md "MikroTik routers")
nix run .#tofunix.hallway -- plan   # its repeater (docs/manual.md "Hallway repeater (HOM-95)")
```

**CI** runs on the Forgejo forge on cerberus. Every job runs in a throwaway
one-job microVM slot (`modules/rites/forgejo-runner-ephemeral.nix`, slot
inventory in `modules/rites/_ci-slots.nix`) on ryza or one of the bare-metal
nodes; dispatchers on cerberus boot a slot per queued job and remove its
runner afterwards. The Machines workflow (`.forgejo/workflows/machines.yml`)
updates the flake inputs every third day through a pull request, builds the
machines and re-renders the manifests; pushes to `master` build whatever is
not cached yet. The Secret scan workflow checks every pull request.

**The binary cache** is [ncps](https://github.com/kalbasit/ncps), running on
the cluster. Trusted CI runs sign their builds and upload them, and every
machine substitutes from it before `cache.nixos.org`, so a deploy after a
merge mostly downloads.

**Dependency updates** beyond the flake inputs come from Renovate, which runs
on ryza and opens pull requests from its own fork.

## Secrets

Secrets are [clan vars](https://docs.clan.lol/): generators declared next to
the module that uses them, with values encrypted with sops (age) under
`vars/` and keys under `sops/`. Create missing ones with:

```sh
clan vars generate <machine>
```

Secrets the cluster consumes are generated the same way and shipped as
encrypted `SopsSecret` documents (`self.lib.mkSopsGenerators`,
`modules/taghmata/reliquary/`). OpenTofu reads its credentials from the same
vars. Nothing secret is written into a module, a manifest or a comment.

`nix run .#secret-scan` runs gitleaks with this repository's rules
(`.gitleaks.toml`) plus structural checks (an unencrypted var, a plaintext
`SopsSecret`, an unreviewed rendered Secret). The dev shell installs it as a
pre-push hook, and CI runs it on every pull request.

## Getting started

You need Nix with flakes enabled. The flake uses the `pipe-operators`
experimental feature, so enable it too (`extra-experimental-features =
pipe-operators`).

```sh
nix develop          # or `direnv allow`: .envrc uses the flake
```

The dev shell has `clan`, `nixidy`, `sops`, `argocd`, `tofunix`, `nixd`,
`ast-grep` and `secret-scan`. Common commands:

```sh
nix build .#checks.x86_64-linux.<machine>   # build one machine
clan machines update <machine>              # deploy it
clan vars generate <machine>                # create its missing secrets
nix run .#render-prod                       # re-render the cluster manifests
nix run .#tofunix -- plan                   # plan the OpenTofu side
nix fmt                                     # format (nixfmt via treefmt)
```

For editor support, nixd evaluates the flake and completes NixOS, Home
Manager and flake-parts options, including this repository's own
(`modules/manufactorum/_nixd.nix`; helix is set up in `.helix/`). See
docs/manual.md "Editor: nixd" for details.

Deploying needs SSH access as root to the target and the sops keys for its
vars; reading, evaluating and building do not.

## Conventions

- **Pull requests, not pushes.** `master` is protected. Changes go through
  pull requests on the Cerberus forge, opened with an AGit push:
  `git push origin HEAD:refs/for/master -o topic=<topic>`. Update one by
  pushing again with the same topic.
- **Format before review.** Run `nix fmt -- --fail-on-change` on the changed
  files; CI does not reformat for you.
- **Render before a cluster PR.** A change under `modules/taghmata/nixidy`
  is committed together with its render (`nix run .#render-prod`), and
  `nix build .#nixidyChecks.x86_64-linux.prod` must pass. The check does not
  validate schemas, so try a new kind of resource with
  `kubectl apply --dry-run=server` first.
- **Stage explicit paths.** Several agents may share a checkout, so never
  `git add -A`.
- **No hardcoded addresses or vars paths.** Use `self.lib.hosts`,
  `self.lib.lan`, `self.lib.vips` and `self.lib.vars` (or the matching
  nixidy and OpenTofu module arguments); docs/manual.md "Addresses and secrets
  paths" has the table.
- **Record the reasons.** Procedures, rollbacks and lessons go into
  [docs/manual.md](docs/manual.md) under a section that code comments can cite.
