# The easykubenix module that `packages.nixkube-manifest` renders nixkube with
# (HOM-229). Not a nixidy module: nixkube is an easykubenix module, and its
# render reads derivation outputs (its nix.conf goes through `checkConfig`), so
# it cannot run inside the nixidy evaluation without import-from-derivation.
# The render is committed as ./nixkube.yaml instead; `nix run .#nixkube-vendor`
# writes it. docs/manual.md "nixkube (HOM-229)".
#
# The spike's shape, and why each line is here:
#
#   - luna and lucius only (`nodes` in ../../../_modules/nixkube.nix): nix-node by
#     node affinity, plus a toleration for lucius's taint, the rest on luna by
#     nodeSelector (the module sets neither). The cluster-scoped objects (CSIDriver, CRD, ClusterRoles) do
#     nothing on a node without the plugin. ./default.nix asserts the pins.
#   - CSI only. NRI is forced off: with it on, the plugin scans every
#     container created on luna for store paths in its command, args AND env,
#     and mounts that closure over the container's /nix. Our dockerTools images
#     carry `SSL_CERT_FILE=/nix/store/...-cacert...` in their image env
#     (davical, pilot), so their binaries would vanish under cacert's closure.
#     The module hard-codes NRI_ENABLED=true; nixkube reads the variable.
#   - nixkube's own store at /var/lib/nixkube, not the host's /nix
#     (`hostStore` off): no write to luna's store, no second daemon on it, and
#     luna's nix.gc never sees nixkube's paths.
#   - No pynixd StatefulSet: the node substitutes from ncps, which already has
#     our uploads (cerberus's toplevel carries pilot) and proxies
#     cache.nixos.org.
#   - `node.storeServer = "pynixd-daemonless"`, because of where the node's own
#     environment comes from. The manifest names it as a store path
#     (APPSTARTER_WANTED), and appstarter-init fetches it, or else seeds the
#     copy the `nix` image carries (APPSTARTER_FALLBACK_NODE). The image
#     carries the daemonless build. With the default `nix-daemon` the manifest
#     names another one that no cache has (nixkube.cachix.org answers 404 for
#     it at this pin), so the node would run the image's copy and stay
#     NotReady as "behind". With daemonless the two are the same path, so the
#     node itself is Ready from the image alone.
#     That covers nix-node only. The nixkube-bundles Deployment's CSI volume
#     names its own closure (…-nixkube-bundles-env) and the node environment
#     (…-nodeEnv), and only nixkube.cachix.org has those (ncps and
#     cache.nixos.org answer 404). If cachix drops them, nixkube-bundles stays
#     in ContainerCreating and the app never goes Healthy. The manual's
#     owner step copies both closures into ncps once, and again after a bump.
#   - No loopback registry (it binds the host's 127.0.0.1:13337), no build
#     pods, no NixOS host rollout (a Job made from it chooses what a machine
#     runs, as root).
#   - The init Job is an ArgoCD Sync hook. Its template names the `nix` image,
#     so a nixkube bump changes an immutable field and the sync fails; a hook
#     is deleted and made again instead. Its script creates only what is
#     missing (the SSH and cache keys, made in the cluster, never rendered), so
#     each run is a no-op after the first.
{ ncpsPublicKey }:
{ lib, ... }:
let
  luna."kubernetes.io/hostname" = "luna";
  inherit (import ../../../_modules/nixkube.nix) nodes;
in
{
  nixkube = {
    systems = {
      x86_64-linux = true;
      aarch64-linux = false;
    };
    hostStore.enable = false;
    node.storeServer = "pynixd-daemonless";
    pynixd.enable = false;
    buildPods.enable = false;
    nixosHost.enable = false;
    nri.registry.enable = false;
    # lucius's taint (machines/lucius/configuration.nix).
    node.tolerations = (import ../../_pve2-pool.nix).tolerations;
    # Nothing scrapes them yet; a PodMonitor is the way when something should.
    metrics.annotations = false;

    # Merged with nixkube's own lists (cachix, cache.nixos.org): the node
    # trusts ncps's key as every NixOS host does (modules/stc/_base.nix).
    nixConfig.settings = {
      substituters = [ "https://ncps.noosphere.uk" ];
      trusted-public-keys = [ ncpsPublicKey ];
    };
  };

  kubernetes.resources.nixkube = {
    DaemonSet.nix-node.spec.template.spec = {
      affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms = [
        {
          matchExpressions = [
            {
              key = "kubernetes.io/hostname";
              operator = "In";
              values = nodes;
            }
          ];
        }
      ];
      containers = lib.mkNamedList {
        nix-node = {
          env = lib.mkNamedList {
            NRI_ENABLED.value = lib.mkForce "false";
          };
          # p99 299Mi over its first 3 days (HOM-141); nixkube asks 128Mi.
          resources.requests.memory = lib.mkForce "320Mi";
        };
      };
    };
    Deployment.nixkube-bundles.spec.template.spec = {
      nodeSelector = luna;
      # HOM-77 PR 3a: platform (Never). nix-node stays system-node-critical.
      priorityClassName = "platform";
    };
    Job.init = {
      metadata.annotations = {
        "argocd.argoproj.io/hook" = "Sync";
        "argocd.argoproj.io/hook-delete-policy" = "BeforeHookCreation";
      };
      spec.template.spec.nodeSelector = luna;
    };
  };
}
