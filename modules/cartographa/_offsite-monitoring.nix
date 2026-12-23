{
  lib,
  machines ? (import ../../inventory/machines.nix { }).inventory.machines,
  hosts ? (import ./_chart.nix).hosts,
  vars ? import ./_vars.nix,
  enableHosts ? import ../../inventory/offsite-hosts.nix,
}:
let
  inherit (builtins)
    attrNames
    attrValues
    pathExists
    readFile
    ;
  enrolled = lib.filterAttrs (_: machine: builtins.elem "offsite" (machine.tags or [ ])) machines;
  validIPv4 =
    address:
    builtins.match "(0|[1-9][0-9]{0,2})([.](0|[1-9][0-9]{0,2})){3}" address != null
    && lib.all (octet: lib.toInt octet <= 255) (lib.splitString "." address);
  endpoints = lib.mapAttrs (
    name: machine:
    let
      address = hosts.${name}.ip or "";
    in
    if
      (machine.machineClass or "nixos") == "nixos"
      && !builtins.elem "taghmata" (machine.tags or [ ])
      && validIPv4 address
    then
      address
    else
      throw "offsite monitoring: ${name} must be a non-RKE2 NixOS controller with a raw IPv4 address in cartographa"
  ) enrolled;
  networkVar = host: file: vars.machine host "wireguard-network-${interface}" file;
  prefixPaths = lib.genAttrs (attrNames controllers) (host: networkVar host "prefix");
  suffixPath = networkVar gateway "suffix";
  publicKeys = map (host: vars.machine host "wireguard-keys-${interface}" "publickey") (
    attrNames controllers ++ [ gateway ]
  );
  readAllocation =
    path: pattern:
    let
      value = if pathExists path then readFile path else "";
    in
    if builtins.match pattern value != null then
      value
    else
      throw "offsite monitoring: missing or malformed Clan allocation at ${toString path}";
  prefixes = lib.mapAttrs (
    _: path: readAllocation path "fd[0-9a-f]{2}(:[0-9a-f]{1,4}){3}"
  ) prefixPaths;
  checkedPrefixes =
    if lib.length (lib.unique (attrValues prefixes)) == lib.length (attrNames prefixes) then
      prefixes
    else
      throw "offsite monitoring: Clan allocated overlapping controller subnets";
  suffix = readAllocation suffixPath "[0-9a-f]{4}(:[0-9a-f]{4}){3}";
  inherit (topology)
    interface
    gateway
    exporterPort
    controllers
    ;
  topology = {
    inherit enableHosts;
    interface = "offsite-mon";
    gateway = "servitor";
    gatewayAddress = hosts.${gateway}.ip;
    gatewayPort = 51822;
    # Alternate source port the gateway watchdog rotates to when the home NAT
    # keeps a stale SNAT entry for gatewayPort. Must stay clear of Newt's 51820.
    gatewayAltPort = 51823;
    controllerPort = 51821;
    proxyPort = 9310;
    exporterPort = 9100;
    mtu = 1380;
    controllers =
      if lib.length (lib.unique (attrValues endpoints)) == lib.length (attrNames endpoints) then
        endpoints
      else
        throw "offsite monitoring: controller endpoints must be unique";
    # Readiness is an assertion for enabled hosts and scrapes, not enrollment.
    ready =
      controllers != { }
      && lib.all pathExists (attrValues prefixPaths ++ [ suffixPath ] ++ publicKeys)
      && builtins.deepSeq checkedPrefixes (suffix != "");
    controllerAddress = host: "${checkedPrefixes.${host}}::1";
    peerAddress = host: "${checkedPrefixes.${host}}:${suffix}";
    target = host: "[${topology.controllerAddress host}]:${toString exporterPort}";
    proxyUrl = "http://${topology.gatewayAddress}:${toString topology.proxyPort}";
    scrapeSources = lib.mapAttrs (_: host: host.ip) {
      inherit (hosts)
        luna
        terra
        sol
        mars
        lucius
        ;
    };
  };
in
topology
