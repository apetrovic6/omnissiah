{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  pangolinSrc = pkgs.fetchFromGitHub {
    owner = "fosrl";
    repo = "pangolin";
    rev = "1.17.1";
    hash = "sha256-E0GfYznHj4CKsRWQm6zHTAJ8hJw9ieFoKIOT9tcumYQ=";
  };

  pangolinOverride = pkgs.fosrl-pangolin.overrideAttrs (old: {
    version = "1.17.1";
    src = pangolinSrc;

    npmDeps = pkgs.fetchNpmDeps {
      name = "pangolin-1.17.1-npm-deps";
      src = pangolinSrc;
      hash = "sha256-DyPfylne9Ku7sEUNN0LLlN0EOnCjcklsh+F6YP+rXv4=";
    };

    npmFlags = [ "--legacy-peer-deps" ];

    postPatch = ''
      substituteInPlace src/app/layout.tsx --replace-fail \
        '{ Inter } from "next/font/google"' \
        'localFont from "next/font/local"'

      substituteInPlace src/app/layout.tsx --replace-fail \
        'Inter({' \
        'localFont({'

      substituteInPlace src/app/layout.tsx --replace-fail \
        'subsets: ["latin"]' \
        "src: './Inter.ttf'"


      cp "${pkgs.inter}/share/fonts/truetype/InterVariable.ttf" src/app/Inter.ttf
    '';

    preBuild = ''
      npm run set:oss
      npm run set:pg
      npm run db:generate
    '';

    buildPhase = ''
      runHook preBuild
      npm run build
      npm run build:cli
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      mkdir -p $out/{bin,share/pangolin}

      cp -r node_modules $out/share/pangolin

      cp -r .next/standalone/.next $out/share/pangolin
      cp .next/standalone/package.json $out/share/pangolin

      cp -r .next/static $out/share/pangolin/.next/static
      cp -r public $out/share/pangolin/public

      cp -r dist $out/share/pangolin/dist
      cp -r server/migrations $out/share/pangolin/dist/init

      cp server/db/names.json $out/share/pangolin/dist/names.json
      cp server/db/ios_models.json $out/share/pangolin/dist/ios_models.json
      cp server/db/mac_models.json $out/share/pangolin/dist/mac_models.json

      runHook postInstall
    '';
  });

  domain = self.lib.lab.domain;
in
{
  imports = [
    self.nixosModules.postgresql
    self.nixosModules.pharos
    self.nixosModules.vox-matrix
    self.nixosModules.vox-matrix-bots
    # Not `base`, so the Glance tile entries below need it explicitly.
    self.nixosModules.dashboard
  ];

  # Hermes on ryza (machines/ryza/hermes.nix).
  services.imperium.matrixBots.bots = [ "hermes" ];

  # Tiles on the Glance Services page (modules/rites/dashboard.nix). Both
  # resolve publicly to this VPS (Blocky maps only cerberus's vhosts). Both are
  # probed at a JSON endpoint: Pangolin's API root, Synapse's client versions.
  imperium.dashboard = {
    pangolin = {
      category = "infra";
      description = "Tunnels and VPN (VPS)";
      url = "https://${domain}";
      checkUrl = "https://${domain}/api/v1/";
    };
    matrix = {
      category = "productivity";
      description = "Chat homeserver (VPS)";
      url = self.lib.lab.matrix.homeserver;
      checkUrl = "${self.lib.lab.matrix.homeserver}/_matrix/client/versions";
      icon = "di:matrix-synapse-light";
    };
  };

  disko.devices.disk.main.imageSize = "3500M"; # adjust as needed
  disko.imageBuilder.imageFormat = "qcow2"; # or "raw" (default)

  boot.growPartition = true;

  networking.nameservers = [ "1.1.1.1" ];

  services.traefik.staticConfigOptions.accesslog.filepath = { };

  services.imperium.postgresql = {
    enable = true;

    authentication = ''
      # TYPE  DATABASE  USER      ADDRESS         METHOD
      local   all       all                       peer
      host    pangolin  pangolin  127.0.0.1/32    scram-sha-256
    '';

    listenAddresses = "127.0.0.1";
    backup = {
      enable = true;
      location = "/var/pg_backup/";
      startAt = "*-*-* 01:15:00";
    };

    users.pangolin = {
      databases = [ "pangolin" ];
      ensureDBOwnership = true;
      passwordDependency = "pangolin";
    };

    users.matrix-synapse = {
      databases = [ "matrix-synapse" ];
      ensureDBOwnership = true;
      # Socket/peer auth only, so nothing ever types it (see pilot); it exists because every imperium user gets one.
      # rotate: clan vars generate --regenerate --generator postgresql-matrix-synapse cypramundi + deploy
      generatePassword = true;
    };
  };

  services.pangolin = {
    enable = true;

    # package = pangolinOverride;
    openFirewall = true;
    letsEncryptEmail = "cloudflare.fervor993@simplelogin.com";
    dashboardDomain = domain;
    baseDomain = domain;
    dnsProvider = "cloudflare";

    environmentFile = config.clan.core.vars.generators.pangolin.files."pangolin.env".path;

    settings = {
      flags = {
        disable_signup_without_invite = true;
        disable_user_create_org = true;
      };

      gerbil = {
        base_endpoint = self.lib.hosts.cypramundi.ip;
      };

      domains = {
        noosphere = {
          base_domain = "noosphere.uk";
          cert_resolver = "letsencrypt";
        };

        keksic = {
          base_domain = "keksic.xyz";
          cert_resolver = "letsencrypt";
        };
      };
    };
  };

  services.imperium.crowdsec.enable = true;

  services.traefik.environmentFiles = [
    config.clan.core.vars.generators.cloudflare-dns.files."cloudflare-dns.env".path
  ];

  services.traefik.dynamicConfigOptions = {
    http = {
      routers = {
        matrix = {
          rule = "Host(`${self.lib.lab.matrix.host}`)";
          entryPoints = [ "websecure" ];
          service = "matrix-synapse";
          tls.certResolver = "letsencrypt";
          middlewares = [
            "matrix-headers"
            "matrix-body-limit"
          ];
        };
        # .well-known on the base domain — route to synapse (serve_server_wellknown = true in matrix.nix)
        matrix-well-known = {
          rule = "Host(`${domain}`) && PathPrefix(`/.well-known/matrix`)";
          entryPoints = [ "websecure" ];
          service = "matrix-synapse";
          tls.certResolver = "letsencrypt";
          middlewares = [ "matrix-cors" ];
          priority = 100; # higher than Pangolin's catch-all
        };
      };

      services.matrix-synapse = {
        loadBalancer.servers = [ { url = "http://127.0.0.1:8008"; } ];
      };

      middlewares = {
        matrix-headers.headers = {
          # Traefik passes X-Forwarded-For/Proto/Host automatically;
          # this just ensures the real IP reaches synapse
          customRequestHeaders."X-Forwarded-For" = "";
        };
        matrix-body-limit.buffering = {
          maxRequestBodyBytes = 104857600; # 100M
        };
        matrix-cors.headers = {
          accessControlAllowOriginList = [ "*" ];
        };
      };
    };
  };

  services.dbus.enable = true;
  users.mutableUsers = false;

  networking.networkmanager.enable = false;
  networking.useDHCP = false;
  networking.interfaces.ens3 = {
    ipv4.addresses = [
      {
        address = self.lib.hosts.cypramundi.ip;
        prefixLength = 22;
      }
    ];
  };
  networking.defaultGateway = {
    address = "152.53.32.1";
    interface = "ens3";
  };

  networking.firewall = {
    enable = true;
    allowedTCPPorts = [
      22
      80
      443
    ];
    allowedUDPPorts = [
      80
      443
      21820
    ];
  };

  # The provider's firewall is stateless and matches only on destination port,
  # so systemd-timesyncd's replies — which come back to a random ephemeral port,
  # not 123 — were silently dropped. NTP never synced and the clock drifted
  # unchecked (31s by 2026-08-29, which broke Pangolin's TOTP login: TOTP uses
  # 30s windows, so a >30s offset rejects every code).
  #
  # Classic ntpd sends *from* port 123 as well as to it, so the provider's
  # "incoming UDP 123 ACCEPT" rule matches the replies. Deliberately NOT adding
  # 123 to allowedUDPPorts: the local firewall's conntrack already lets the
  # replies through as ESTABLISHED, and opening it would expose ntpd as an
  # amplification reflector.
  services.timesyncd.enable = false;
  services.ntp.enable = true;

  # clan-core disables systemd-networkd-wait-online, so network-online.target
  # is reached before ens3 has carrier. ntpd then starts while the IPv6
  # link-local address is still tentative, fails to bind it and segfaults
  # (signal 11 in update_interfaces), on the 2026-10-18 and 2026-12-03 boots
  # both. Upstream sets no Restart, so NTP stayed down until a deploy happened
  # to restart it, and the clock drifted as above. Retry instead: a few
  # seconds later the address is usable and ntpd starts cleanly.
  systemd.services.ntpd.serviceConfig = {
    Restart = "on-failure";
    RestartSec = "10s";
  };

  services.openssh = {
    enable = true;
    ports = [ 22 ];
    settings = {
      PasswordAuthentication = false;
    };
  };

  nixpkgs.overlays = [
    self.overlays.helix
    self.overlays.go125-shim
  ];

  nix = {
    gc = {
      automatic = true;
      dates = "daily";
      options = "--delete-older-than 10d";
    };
    settings = {
      trusted-users = [ "apetrovic" ];
      auto-optimise-store = true;
    };
  };

  # nixpkgs.config.allowUnfree = true;

  environment.systemPackages = with pkgs; [
    helix
    vim
    curl
    htop
  ];
}
