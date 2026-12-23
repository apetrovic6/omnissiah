{ ... }:
let
  inherit (import ../modules/cartographa/_chart.nix) hosts pendingCutover;
in
{
  inventory.machines = {
    phalanx = {
      tags = [
        "base"
        "workstation"
        "dev"
        "gaming"
      ];
      deploy.targetHost = "root@${hosts.phalanx.ip}";
      deploy.buildHost = "localhost";
    };

    enginseer = {
      tags = [
        "base"
        "laptop"
        "workstation"
        "dev"
        "gaming"
      ];
      deploy.targetHost = "root@${hosts.enginseer.ip}";
      deploy.buildHost = "localhost";
    };

    genetor = {
      machineClass = "darwin";
      deploy.targetHost = "root@${hosts.genetor.ip}";
    };

    cerberus = {
      tags = [ "base" ];
      deploy.targetHost = "root@${hosts.cerberus.ip}";
      deploy.buildHost = "localhost";
    };

    alfrost = {
      tags = [ "offsite" ];

      deploy.targetHost = "root@${hosts.alfrost.ip}";
      deploy.buildHost = "localhost";
    };

    servitor = {
      tags = [ "base" ];
      deploy.targetHost = "root@${hosts.servitor.ip}";
      deploy.buildHost = "localhost";
    };

    # General-purpose Incus VM next to mars on titan: CI and the always-on agent.
    ryza = {
      tags = [ "base" ];
      deploy.targetHost = "root@${hosts.ryza.ip}";
      deploy.buildHost = "localhost";
    };

    stygies = {
      tags = [ "base" ];
      deploy.targetHost = "root@${hosts.stygies.ip}";
      deploy.buildHost = "localhost";
    };

    titan = {
      tags = [ "base" ];
      deploy.targetHost = if builtins.elem "titan" pendingCutover then null else "root@${hosts.titan.ip}";
      # Never build on ryza: it runs inside this machine.
      deploy.buildHost = "localhost";
    };

    cypramundi = {
      tags = [ "offsite" ];
      deploy.targetHost = "root@${hosts.cypramundi.ip}";
      deploy.buildHost = "localhost";
    };

    # The cluster. `taghmata` is every node, for `clan machines update --tags
    # taghmata`. `fabricator` and `skitarii` assign the roles of the same name
    # (modules/stc/taghmata.nix): control plane and workloads.
    terra = {
      tags = [
        "base"
        "taghmata"
        "fabricator"
        "skitarii"
      ];
      deploy.targetHost = "root@${hosts.terra.ip}";
      deploy.buildHost = "localhost";
    };

    luna = {
      tags = [
        "base"
        "taghmata"
        "skitarii"
      ];
      deploy.targetHost = "root@${hosts.luna.ip}";
      deploy.buildHost = "localhost";
    };

    sol = {
      tags = [
        "base"
        "taghmata"
        "skitarii"
      ];
      deploy.targetHost = "root@${hosts.sol.ip}";
      deploy.buildHost = "localhost";
    };

    mars = {
      tags = [
        "base"
        "taghmata"
        "fabricator"
      ];
      deploy.targetHost = "root@${hosts.mars.ip}";
      deploy.buildHost = "localhost";
    };

    # RKE2 server VM on pve, cerberus's Proxmox host (HOM-214): fabricator
    # only, so tainted to the control plane.
    phobos = {
      tags = [
        "base"
        "taghmata"
        "fabricator"
      ];
      deploy.targetHost = "root@${hosts.phobos.ip}";
      deploy.buildHost = "localhost";
    };

    lucius = {
      tags = [
        "base"
        "taghmata"
        "skitarii"
      ];
      deploy.targetHost = "root@${hosts.lucius.ip}";
      deploy.buildHost = "localhost";
    };
  };
}
