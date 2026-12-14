let
  inherit (import ./_noosphere-values.nix) domain;
  inventory = (import ../../inventory/machines.nix { }).inventory.machines;
in
{
  machines = builtins.filter (name: (inventory.${name}.machineClass or "nixos") == "nixos") (
    builtins.attrNames inventory
  );
  namespace = "observability";
  host = "logs-ingest.${domain}";
  basePath = "/insert/journald";
  uploadPath = "/insert/journald/upload";
  generator = "victoria-logs-journal";
  clusterFile = "sops-secret";
  secretName = machine: "victoria-logs-journal-${machine}";
  relayPort = 9429;
}
