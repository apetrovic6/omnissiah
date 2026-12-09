{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.imperium.renovateOmnissiah;
  packages = import ./_renovate-artifacts-package.nix { inherit lib pkgs; };
  clientGroup = "renovate-artifacts";
  egressGroup = "renovate-artifact-egress";
  hardening = {
    DynamicUser = true;
    NoNewPrivileges = true;
    CapabilityBoundingSet = "";
    AmbientCapabilities = "";
    ProtectSystem = "strict";
    ProtectHome = true;
    ProtectProc = "invisible";
    PrivateTmp = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    RestrictNamespaces = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    LimitCORE = 0;
    InaccessiblePaths = [
      "-/nix/var/nix/daemon-socket"
      "-/persist"
      "-/run/credentials"
      "-/run/secrets"
      "-/run/user"
    ];
    UMask = "0077";
  };
  mkSocket = group: path: backlog: {
    wantedBy = [ "sockets.target" ];
    socketConfig = {
      ListenStream = path;
      SocketMode = "0660";
      SocketGroup = group;
      RemoveOnStop = true;
      Backlog = backlog;
    };
  };
in
{
  options.services.imperium.renovateOmnissiah.artifactClient = lib.mkOption {
    type = lib.types.package;
    default = packages.client;
    readOnly = true;
    internal = true;
    description = "The fixed credential-free Renovate artifact broker client.";
  };

  config = lib.mkIf cfg.enable {
    users.groups.${clientGroup} = { };
    users.groups.${egressGroup} = { };
    systemd.services.renovate.serviceConfig.SupplementaryGroups = [ clientGroup ];

    systemd.sockets.renovate-artifacts = mkSocket clientGroup packages.brokerSocket 2;
    systemd.sockets.renovate-artifacts-egress = mkSocket egressGroup packages.egressSocket 16;

    systemd.services.renovate-artifacts = {
      description = "Bounded, single-job Renovate artifact VM broker";
      requires = [ "renovate-artifacts-egress.socket" ];
      after = [ "renovate-artifacts-egress.socket" ];
      serviceConfig = hardening // {
        User = "renovate-artifact-broker";
        ExecStart = lib.getExe packages.broker;
        SupplementaryGroups = [
          egressGroup
          "kvm"
        ];
        # SLIRP has no host/LAN interfaces or external DNS even if a future
        # option accidentally makes the restricted guest net less strict.
        PrivateNetwork = true;
        # libslirp connects its guestfwd command over a loopback TCP pair.
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
        ];
        SystemCallFilter = [ "~@setuid" ];
        DevicePolicy = "closed";
        DeviceAllow = [ "/dev/kvm rw" ];
        StateDirectory = "renovate-artifact-worker";
        StateDirectoryMode = "0700";
        Environment = "TMPDIR=/var/lib/renovate-artifact-worker";
        MemoryMax = "7G";
        MemorySwapMax = "0";
        CPUQuota = "350%";
        TasksMax = 64;
        LimitNOFILE = 512;
        LimitFSIZE = "24G";
      };
    };

    systemd.services.renovate-artifacts-egress = {
      description = "Anonymous read-only public dependency egress for artifact VMs";
      serviceConfig = hardening // {
        User = "renovate-artifact-proxy";
        ExecStart = lib.getExe packages.egress;
        PrivateDevices = true;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
        ];
        MemoryMax = "256M";
        CPUQuota = "100%";
        TasksMax = 24;
        LimitNOFILE = 128;
      };
    };
  };
}
