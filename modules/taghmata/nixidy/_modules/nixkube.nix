# Running a pod's program from the Nix store through nixkube (HOM-229), shared by
# templates/rust-service.nix and apps/cogitator/figcraft: the parts that depend on
# how nixkube is installed, not on the app. docs/manual.md "nixkube (HOM-229)".
rec {
  # The nodes that run nixkube's node plugin (apps/enginarium/nixkube). A pod with a
  # nixkube volume must land on one of them.
  nodes = [
    "luna"
    "lucius"
  ];

  # Where a pod goes when it may run on only one: pilot and figcraft.
  node = "luna";

  # scratch 1.0.2, the digest the vendored nixkube render pins (apps/enginarium/nixkube).
  scratchImage = "ghcr.io/nixidae/nixkube/scratch@sha256:f75e07b74e2e1948063c68eff2799d7cc88912c8d667f5bf0b79a732868577bf";

  # The path only: a render must not build or fetch the package. nixkube's node fetches it
  # from ncps when the pod starts.
  storePath = drv: builtins.unsafeDiscardStringContext (toString drv);

  # The closure of a package, as a volume and its mount.
  volume = package: {
    name = "nix";
    csi = {
      driver = "nixkube";
      readOnly = true;
      volumeAttributes.x86_64-linux = storePath package;
    };
  };
  mount = {
    name = "nix";
    mountPath = "/nix";
    # The volume has the store in its `nix` directory (nixkube docs/guides/csi.md).
    subPath = "nix";
    readOnly = true;
  };
}
