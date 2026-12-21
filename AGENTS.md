# Agent notes for omnissiah

A clan NixOS flake for one person's homelab: the NixOS machines
(`machines/`, roles in `modules/stc/`, tags in `inventory/machines.nix`), the
`taghmata` RKE2 cluster, whose apps are nixidy modules rendered to YAML that
ArgoCD applies, and the OpenTofu side (`nix run .#tofunix`). README.md has the
layout.

Must-know rules:

- **kubectl: name the context, every call.** The current kubeconfig context
  is a work cluster, not this one.
  - **Reads: `--context taghmata-ro`.** The read-only ServiceAccount
    (`/etc/kube/omnissiah.yaml`): no Secrets, no writes, no exec.
  - **Writes and server dry-runs: `--context default`,** which is the owner's
    Pocket ID login (cluster-admin). Use it only for a change the owner asked
    for. A server dry-run needs the real create permission, so it can't run
    read-only. If no login is cached, kubelogin opens the owner's browser:
    ask before that.
  - Break glass, when Pocket ID is down: `ssh root@<fabricator>` with
    `kubectl --kubeconfig /etc/rancher/rke2/rke2.yaml`, only when the owner
    says so. docs/manual.md "kubectl login through Pocket ID (HOM-177)".
- **Stage explicit paths.** Never `git add -A`, `git add .` or `git commit -a`;
  checkouts are shared.
- **Format before any PR:** `nix fmt -- --fail-on-change <changed files>`.
- **nixidy changes** (`modules/taghmata/nixidy`): run `nix run .#render-prod`
  and commit the render with the change, then
  `nix build --no-link .#nixidyChecks.x86_64-linux.prod`. The check skips
  schemas, so also run
  `kubectl --context default apply --dry-run=server --validate=strict -f <files>`
  on new or changed manifests.
- **Pull requests via AGit:**
  `git push origin HEAD:refs/for/master -o topic=<topic>`. Push again with the
  same topic to update it.
- **The repository is public.** Never commit or print a secret. Secrets are
  clan vars encrypted with sops (`vars/`, `sops/`; `clan vars generate`);
  `nix run .#secret-scan` checks.
- **Never `nixpkgs#helm`:** it is a synthesizer and opens GUI windows. Use
  `nixpkgs#kubernetes-helm`, or read the committed renders under
  `modules/noosphere/taghmata/nixidy/manifests/prod`.

Everything else is in docs/manual.md (runbooks, gotchas, per-host notes).
Code comments cite it as `docs/manual.md "<section>"`. Read the relevant
section, not the whole file (it is ~400 KB): `grep -n '^#' docs/manual.md`.
