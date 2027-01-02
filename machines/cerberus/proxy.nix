# Caddy hosts for things that are not services of this machine: the NAS,
# Proxmox, and the wildcard forwards to the cluster and to keksic.
args@{
  self,
  lib,
  config,
  pkgs,
  ...
}:
let
  inherit (self.lib) mkRevProxyVHost mkDomain sccacheCiKey;
  # The slot inventory (modules/rites/_ci-slots.nix); fixtures pass their own.
  fleet = args.ciDispatcher or self.lib.ciDispatcher;
  slotHosts = builtins.attrValues (args.ciSlots or self.lib.ciSlots);
  sources =
    kind:
    map (host: self.lib.lan.${host.egress.${kind}}) (
      builtins.filter (host: (host.egress.${kind} or null) != null) slotHosts
    );
  untrustedSources = sources "untrusted";
  trustedSources = sources "trusted";
  guard = args.ciGuard or self.lib.ciGuard;
  s3Host = "${sccacheCiKey.endpointPrefix}.${config.noosphere.domain}";
  journalIngestHost = (import ../../modules/cartographa/_journal-shipping.nix).host;
  roKeyIdPath = self.lib.vars.shared sccacheCiKey.roGeneratorName "access-key-id";
  roKeyId =
    args.ciSccacheRoKeyId
      or (if builtins.pathExists roKeyIdPath then lib.trim (builtins.readFile roKeyIdPath) else null);
  roRequested = (fleet.sccacheCiRo or false) && (fleet.sccacheCi or false);
  roEnabled = roRequested && roKeyId != null && trustedSources != [ ];
  # Trusted runs only (docs/manual.md "Trusted slot egress"): the untrusted names
  # plus Garage S3 (path style), zot (product image pushes, HOM-121) and ntfy.
  # Empty without trusted sources, so the snippet stays byte-identical.
  trustedMatcher = lib.optionalString (trustedSources != [ ]) (
    lib.concatMapStrings (line: "\n" + line) [
      ""
      "  @blockedEphemeralTrusted {"
      "    remote_ip ${lib.concatStringsSep " " trustedSources}"
      "    not host ${mkDomain "forge"} ncps.${config.noosphere.domain} forge.${config.noosphere.domain} ${s3Host} zot.${config.noosphere.domain} ${mkDomain "ntfy"}"
      "  }"
      "  respond @blockedEphemeralTrusted 403"
    ]
  );
in
{
  # TODO: Setup services so that they listen on localhost

  networking.firewall.allowedTCPPorts = [
    80
    443
    2222
    53
    22
  ];
  networking.firewall.allowedUDPPorts = [
    80
    443
    53
    222
  ];
  # Or disable the firewall altogether.
  networking.firewall.enable = true;

  imports = [
    {
      # Extend the vhost type so services adding a host inherit the same guard.
      options.services.caddy.virtualHosts = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule {
            config.extraConfig = lib.mkBefore "invoke stygies-access";
          }
        );
      };
    }
  ];

  # Slot guests reach only this host on the LAN (guard in _ci-slots.nix).
  assertions = [
    {
      assertion = guard == config.networking.hostName;
      message = "The nix-eph egress guard (_ci-slots.nix guard = \"${guard}\") must carry this Caddy guard; move it with the setting.";
    }
    {
      assertion = !roRequested || (roKeyId != null && builtins.match "GK[0-9a-f]{24}" roKeyId != null);
      message = "cerberus proxy: dispatcher.sccacheCiRo requires vars/shared/${sccacheCiKey.roGeneratorName}/access-key-id/value matching GK<24 hex>.";
    }
  ];

  services.imperium.caddy = {
    enable = true;
    openFirewall = true;
    package = pkgs.caddy.withPlugins {
      plugins = [ "github.com/caddy-dns/cloudflare@v0.2.3" ];
      hash = "sha256-OIQoJ+Q7rfJkoy/H01L2lEDysOlYzl63s6pOrSj9LlQ=";
    };
  };

  services.caddy = {
    # Check the socket peer before any site handler can proxy or respond.
    #
    # write_idle: how long a write to a client may stall before Caddy aborts
    # the response (default 1 minute, HTTP/1.1 and HTTP/2 alike). Nix pauses a
    # NAR transfer while its store writer drains the download buffer, and a
    # slot guest's writer can stall longer than a minute (write-capped volume,
    # host CPU at ~99 %); ncps has no Range support, so a cut NAR fails the job
    # (docs/manual.md "Lessons from the luna canary", slow readers). 30 minutes
    # outlasts any stall a job survives anyway, and still frees connections
    # whose client is gone. Server-wide: Caddy has one server (:443) for every
    # vhost, so a per-listener `servers :443` would cover the same set. The
    # per-route `timeouts` directive could limit it to ncps, but it is marked
    # experimental, and forge and S3 serve the same slow guests.
    # Traefik, ncps and Garage held a 330 s paused reader. Read timeouts are
    # unchanged. checks.cerberus-caddy-write-idle reads the value from this
    # line and asserts it on every server of the adapted config; the pause
    # test is rituals/ncps-pause-test.py.
    #
    # admin: reloads need it, but it has no password, and on its default
    # localhost:2019 every local user could load another config. Caddy makes the
    # socket 0200, so only the caddy user and root can open it.
    globalConfig = ''
      admin unix//run/caddy/admin.sock
      order invoke first
      servers {
        timeouts {
          write_idle 30m
        }
      }
    '';
    # @blockedEphemeral matches every nix-eph slot host's untrusted source
    # address (modules/rites/_ci-slots.nix), @blockedEphemeralTrusted the
    # trusted ones, if any.
    extraConfig = ''
      &(stygies-access) {
        @blocked {
          remote_ip ${self.lib.hosts.stygies.ip}
          not host ${mkDomain "forge"} ncps.${config.noosphere.domain} forge.${config.noosphere.domain} kaneo.${config.noosphere.domain}
        }
        respond @blocked 403

        # Protect the slot source even if Ryza is on a different generation.
        @blockedEphemeral {
          remote_ip ${lib.concatStringsSep " " untrustedSources}
          not host ${mkDomain "forge"} ncps.${config.noosphere.domain} forge.${config.noosphere.domain}${lib.optionalString roEnabled " ${s3Host}"}
        }
        respond @blockedEphemeral 403${trustedMatcher}
      }
    '';
  };

  # Compatibility URL on the LAN/VPN; Kaneo itself runs on taghmata.
  services.caddy.virtualHosts."${mkDomain "kaneo"}".extraConfig =
    self.lib.mkRedirectVHost "https://kaneo.${config.noosphere.domain}";

  services.caddy.virtualHosts = {
    "${mkDomain "syn"}" = {
      extraConfig = mkRevProxyVHost {
        port = 5000;
        host = self.lib.hosts.manjaca.ip;
      };
    };
  };

  services.caddy.virtualHosts = {
    "${mkDomain "proxmox"}" = {
      extraConfig = ''
        reverse_proxy "https://${self.lib.hosts.proxmox.ip}:8006" {
          transport http {
            tls_insecure_skip_verify
          }
        }
        tls {
          dns cloudflare {$CLOUDFLARE_API_TOKEN}
          # Same reason as mkRevProxyVHost in modules/litanies/default.nix:
          # the local Blocky answers this zone split-horizon and never has
          # the _acme-challenge TXT.
          resolvers 1.1.1.1 1.0.0.1
        }
      '';
    };
  };

  # Pangolin/Newt routes all *.noosphere.uk traffic to this machine because it
  # shares a site VPN IP with ugala-bugala. Caddy catches it here and forwards
  # to the k8s MetalLB VIP (Traefik), preserving the original SNI so Traefik
  # can select the right certificate and Ingress route.
  services.caddy.virtualHosts = {
    "*.noosphere.uk" = {
      extraConfig = ''
        # Keep journal ingest off the public Pangolin wildcard. LAN uses the
        # Traefik VIP directly; off-site hosts use the WireGuard journal relay.
        @journalIngest host ${journalIngestHost}
        handle @journalIngest {
          respond 404
        }
        handle {
          reverse_proxy https://${self.lib.vips.traefik} {
            header_up Host {http.request.host}
            transport http {
              tls_server_name {http.request.host}
            }
          }
        }
        tls {
          dns cloudflare {$CLOUDFLARE_API_TOKEN}
          # noosphere.uk is answered split-horizon by Blocky here too — see
          # modules/litanies/default.nix.
          resolvers 1.1.1.1 1.0.0.1
        }
      '';
    };
  };

  # Garage S3 for nix-eph runs (docs/manual.md "Trusted slot egress" / HOM-65 step 3).
  # Four labels, so `*.noosphere.uk` (one label) never matched it; LAN clients
  # resolve it straight to the VIP. Trusted slot sources get full path-style S3;
  # with sccacheCiRo enabled, untrusted slot sources get ONLY GET/HEAD on
  # /sccache-ci/* (raw URI validated, no listing/traversal/query) signed with
  # the exact RO access key ID so an RW key on an untrusted source still gets
  # 403 on GET and never downgrades sccache to ReadOnly. Everyone else reaching
  # Caddy here (LAN, Pangolin/VPN, Stygies) gets 403.
  services.caddy.virtualHosts.${s3Host} = lib.mkIf (trustedSources != [ ]) {
    extraConfig =
      if !roEnabled then
        ''
          @notTrustedCI not remote_ip ${lib.concatStringsSep " " trustedSources}
          respond @notTrustedCI 403
          reverse_proxy https://${self.lib.vips.traefik} {
            header_up Host {http.request.host}
            transport http {
              tls_server_name {http.request.host}
            }
          }
          tls {
            dns cloudflare {$CLOUDFLARE_API_TOKEN}
            # As for *.noosphere.uk above.
            resolvers 1.1.1.1 1.0.0.1
          }
        ''
      else
        ''
          @trustedCI remote_ip ${lib.concatStringsSep " " trustedSources}
          @untrustedCIRo {
            remote_ip ${lib.concatStringsSep " " untrustedSources}
            method GET HEAD
            expression {http.request.orig_uri}.matches('^/${sccacheCiKey.bucket}/(\\.sccache_check|[A-Za-z0-9_-]+(/[A-Za-z0-9_-][A-Za-z0-9._-]*)*)$') && !{http.request.orig_uri}.contains('..') && {http.request.header.Authorization}.matches('^AWS4-HMAC-SHA256 Credential=${roKeyId}/[0-9]{8}/${sccacheCiKey.region}/s3/aws4_request, SignedHeaders=[a-z0-9;-]+, Signature=[0-9a-f]{64}$')
          }
          handle @trustedCI {
            reverse_proxy https://${self.lib.vips.traefik} {
              header_up Host {http.request.host}
              transport http {
                tls_server_name {http.request.host}
              }
            }
          }
          handle @untrustedCIRo {
            reverse_proxy https://${self.lib.vips.traefik} {
              header_up Host {http.request.host}
              transport http {
                tls_server_name {http.request.host}
              }
            }
          }
          handle {
            respond 403
          }
          tls {
            dns cloudflare {$CLOUDFLARE_API_TOKEN}
            # As for *.noosphere.uk above.
            resolvers 1.1.1.1 1.0.0.1
          }
        '';
  };

  # keksic.xyz is on a separate Cloudflare account — needs its own token.
  clan.core.vars.generators."caddy-keksic" = {
    files."keksic.env" = {
      secret = true;
      owner = config.services.caddy.user;
      group = config.services.caddy.group;
      mode = "0400";
    };
    prompts.token = {
      description = "Cloudflare API token for keksic.xyz DNS-01 challenge";
      type = "hidden";
      persist = true;
    };
    runtimeInputs = [ pkgs.coreutils ];
    script = ''
            token="$(cat "$prompts/token")"
            cat > "$out/keksic.env" <<EOF
      CLOUDFLARE_API_TOKEN_KEKSIC=$token
      EOF
    '';
  };

  # Inject the keksic token alongside the existing caddy.env.
  systemd.services.caddy.serviceConfig.RuntimeDirectory = "caddy"; # The admin socket.
  systemd.services.caddy.serviceConfig.EnvironmentFile = lib.mkForce [
    config.services.caddy.environmentFile
    config.clan.core.vars.generators."caddy-keksic".files."keksic.env".path
  ];

  # Pangolin non-deterministically routes the shared VPN IP to either the
  # cerberus or keksic site peer depending on the client. Cerberus Caddy
  # proxies keksic.xyz on to the keksic VM for clients that land here.
  services.caddy.virtualHosts = {
    "*.keksic.xyz" = {
      extraConfig = ''
        reverse_proxy https://${self.lib.hosts.keksic.ip} {
          header_up Host {http.request.host}
          transport http {
            tls_server_name {http.request.host}
          }
        }
        tls {
          dns cloudflare {$CLOUDFLARE_API_TOKEN_KEKSIC}
          # keksic.xyz is answered split-horizon by Blocky here too — see
          # modules/litanies/default.nix.
          resolvers 1.1.1.1 1.0.0.1
        }
      '';
    };
  };
}
