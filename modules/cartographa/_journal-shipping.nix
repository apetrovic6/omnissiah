let
  inherit (import ./_noosphere-values.nix) domain;
  inherit (import ./_chart.nix) pendingCutover;
  inventory =
    builtins.removeAttrs (import ../../inventory/machines.nix { }).inventory.machines
      pendingCutover;
  jsonlinePath = "/insert/jsonline";
in
{
  machines = builtins.filter (name: (inventory.${name}.machineClass or "nixos") == "nixos") (
    builtins.attrNames inventory
  );
  namespace = "observability";
  host = "logs-ingest.${domain}";
  inherit jsonlinePath;
  # Keep the old exact path available while hosts roll over to Fluent Bit.
  ingestPaths = [
    "/insert/journald/upload"
    jsonlinePath
  ];
  generator = "victoria-logs-journal";
  clusterFile = "sops-secret";
  secretName = machine: "victoria-logs-journal-${machine}";
  relayPort = 9429;
}
