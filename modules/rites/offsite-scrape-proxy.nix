{ ... }:
{
  flake.nixosModules.offsite-scrape-proxy =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      inherit (lib) mkIf mkOption types;
      cfg = config.services.imperium.offsiteScrapeProxy;
      firewall = config.networking.firewall;
      useNftables = firewall.backend == "nftables";
      firewallUnit = if useNftables then "nftables.service" else "firewall.service";
      name = "offsite-scrape-proxy";
      port = toString cfg.port;

      ipv4 = types.addCheck types.str (
        address:
        builtins.match "(0|[1-9][0-9]{0,2})([.](0|[1-9][0-9]{0,2})){3}" address != null
        && address != "0.0.0.0"
        && lib.all (octet: lib.toInt octet <= 255) (lib.splitString "." address)
      );
      ulaTarget = types.addCheck types.str (
        target:
        let
          match = builtins.match "[[]([fF][cCdD][0-9A-Fa-f]{2}:[0-9A-Fa-f:]*)[]]:9100" target;
          parts = lib.splitString "::" (builtins.head match);
          hextets = lib.concatMap (part: lib.optionals (part != "") (lib.splitString ":" part)) parts;
          count = builtins.length hextets;
        in
        match != null
        && lib.all (part: builtins.match "[0-9A-Fa-f]{1,4}" part != null) hextets
        && (if builtins.length parts == 1 then count == 8 else builtins.length parts == 2 && count < 8)
      );
      sources = map (address: "${address}/32") (builtins.attrValues cfg.scrapeSources);
      destinations = map (target: "${lib.removeSuffix "]:9100" (lib.removePrefix "[" target)}/128") (
        builtins.attrValues cfg.targets
      );
      nftSources = lib.concatStringsSep ", " sources;
      iptablesListener = "-d ${cfg.listenAddress}/32 -p tcp --dport ${port}";

      squidConfig = pkgs.writeText "${name}.conf" ''
        http_port ${cfg.listenAddress}:${port}
        visible_hostname ${name}
        pid_filename none
        cache_log /dev/null
        access_log none

        # Only the parsed HTTP authority can select the upstream. -n makes dst
        # match numeric addresses without doing a DNS lookup. Test the path as
        # parsed but still encoded: urlpath_regex would percent-decode it.
        configuration_includes_quoted_values on
        acl scrape_path_capture annotate_transaction scrape-path="%'>rp"
        configuration_includes_quoted_values off
        acl scrape_path note scrape-path /metrics
        acl scrape_nodes src ${lib.concatStringsSep " " sources}
        acl scrape_targets dst -n ${lib.concatStringsSep " " destinations}
        acl scrape_get method GET
        acl scrape_http proto HTTP
        acl scrape_port port 9100
        acl scrape_userinfo urllogin .
        acl scrape_transfer_encoding req_header Transfer-Encoding .
        acl scrape_content_length req_header Content-Length .
        acl scrape_busy maxconn 16

        http_access deny manager
        http_access deny !scrape_nodes
        http_access deny scrape_busy
        http_access deny scrape_userinfo
        http_access deny scrape_transfer_encoding
        http_access deny scrape_content_length
        http_access allow scrape_get scrape_http scrape_port scrape_targets scrape_path_capture scrape_path
        http_access deny all

        acl scrape_redirect http_status 300-399
        http_reply_access deny scrape_redirect
        http_reply_access allow all
        always_direct allow all
        cache deny all
        cache_mem 0 MB
        forwarded_for delete
        relaxed_header_parser off
        uri_whitespace deny

        request_header_max_size 8 KB
        reply_body_max_size 6 MB
        request_start_timeout 3 seconds
        request_timeout 5 seconds
        connect_timeout 3 seconds
        forward_timeout 8 seconds
        forward_max_tries 1
        read_timeout 8 seconds
        write_timeout 8 seconds
        client_lifetime 15 seconds
        client_persistent_connections off
        server_persistent_connections off
        shutdown_lifetime 2 seconds
      '';
    in
    {
      options.services.imperium.offsiteScrapeProxy = {
        enable = lib.mkEnableOption "the off-site node metrics-only HTTP scrape proxy";
        listenAddress = mkOption {
          type = ipv4;
          description = "Gateway LAN IPv4 address to bind the proxy to.";
        };
        port = mkOption {
          type = types.ints.between 1024 65535;
          description = "Unprivileged TCP port for the LAN proxy listener.";
        };
        scrapeSources = mkOption {
          type = types.attrsOf ipv4;
          description = "Cluster node name to exact IPv4 scrape source address.";
        };
        targets = mkOption {
          type = types.attrsOf ulaTarget;
          description = "Controller name to literal bracketed WireGuard ULA with exporter port 9100.";
        };
      };

      config = mkIf cfg.enable {
        assertions = [
          {
            assertion =
              firewall.enable
              && builtins.elem firewall.backend [
                "iptables"
                "nftables"
              ];
            message = "The off-site scrape proxy requires the NixOS iptables or nftables firewall.";
          }
          {
            assertion = cfg.scrapeSources != { } && cfg.targets != { };
            message = "The off-site scrape proxy needs at least one source address and one controller target.";
          }
        ];

        # Scope both verdicts to the bound address and port. Drop unlisted
        # sources even when another firewall rule trusts their interface.
        networking.firewall.extraCommands = mkIf (firewall.backend == "iptables") ''
          iptables -w -I nixos-fw 1 ${iptablesListener} -j nixos-fw-refuse
          ${lib.concatMapStringsSep "\n" (source: ''
            iptables -w -I nixos-fw 1 ${iptablesListener} -s ${source} -j nixos-fw-accept
          '') sources}
        '';
        networking.firewall.extraInputRules = mkIf useNftables ''
          ip daddr ${cfg.listenAddress} ip saddr { ${nftSources} } tcp dport ${port} accept comment "${name}"
        '';
        networking.nftables.tables.${name} = mkIf useNftables {
          family = "ip";
          content = ''
            chain input {
              type filter hook input priority filter - 10; policy accept;
              ip daddr ${cfg.listenAddress} tcp dport ${port} ip saddr != { ${nftSources} } drop
            }
          '';
        };

        systemd.services.${name} = {
          description = "Off-site node exporter scrape proxy";
          wantedBy = [ "multi-user.target" ];
          wants = [ "network-online.target" ];
          requires = [ firewallUnit ];
          after = [
            "network-online.target"
            firewallUnit
          ];
          serviceConfig = {
            ExecStart = "${pkgs.squid}/bin/squid -N -d1 -f ${squidConfig}";
            Restart = "on-failure";
            RestartSec = "3s";
            DynamicUser = true;
            NoNewPrivileges = true;
            CapabilityBoundingSet = "";
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            PrivateDevices = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            ProtectProc = "invisible";
            RestrictNamespaces = true;
            SystemCallFilter = [ "@system-service" ];
            SystemCallErrorNumber = "EPERM";
            MemoryMax = "256M";
            RestrictAddressFamilies = [
              "AF_UNIX"
              "AF_INET"
              "AF_INET6"
            ];
            IPAddressAllow = sources ++ destinations;
            IPAddressDeny = "any";
            LimitNOFILE = 512;
          };
        };
      };
    };
}
