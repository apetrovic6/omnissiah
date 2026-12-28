{ ... }: {
  _class = "clan.service";
  manifest.name = "workstation";
  manifest.readme = "The desktop and tooling of a workstation (tag `workstation`).";

  roles.default.description = "Base packages and services";

  roles.default.perInstance.nixosModule =
    {
      self,
      config,
      pkgs,
      lib,
      ...
    }:
    {
      imports = [
        self.nixosModules.flatpak
        self.nixosModules.sccache
        self.nixosModules.github-token
        # /etc/kube/omnissiah.yaml: the Pocket ID login (`default`) and the
        # agents' read-only context (`taghmata-ro`), HOM-177.
        self.nixosModules.kube-access
        {
          services.imperium.kubeAccess = {
            enable = true;
            readOnly.enable = true;
          };
        }
        # `fj` (forgejo-cli), logged in to both forges from the fj-tokens var.
        self.nixosModules.fj-login
        self.nixosModules.awscli
        # The sabnzbd-tui-api-key var (modules/users/apetrovic/_home-configuration.nix).
        self.nixosModules.sabnzbd-tui
        self.inputs.magos.nixosModules.desktop
        self.inputs.magos.nixosModules.pi
        self.inputs.magos.nixosModules.omp
        self.inputs.magos.nixosModules.agy
        self.inputs.magos.nixosModules.claude-accounts
        self.inputs.magos.nixosModules.strata-files
        self.nixosModules.bluetooth
        self.nixosModules.virtualisation
        self.inputs.nix-index-database.nixosModules.default
        {
          options.services.imperium.greeter = lib.mkOption {
            type = lib.types.enum [
              "tuigreet"
              "regreet"
            ];
            default = "tuigreet";
            description = ''
              The greetd greeter: tuigreet (text, in the console) or regreet
              (GTK, in the cage kiosk compositor, themed by stylix). Set it
              per machine to try one; both start niri.
            '';
          };
        }
      ];

      # Strata file manager (magos strata-files): the package, and niri's
      # Super+Shift+E "File Manager" bind. Settings live in the home module
      # (modules/users/apetrovic/_home-configuration.nix); Strata's own preferences UI
      # can't save over the Nix-managed settings.toml.
      magos.strata-files.enable = true;

      # AWS CLI profiles, one clan vars secret each (modules/rites/awscli.nix).
      # Add `<name> = "sso";` (or "keys"), then: clan vars generate --generator aws-profile-<name>
      services.imperium.awscli = {
        enable = true;
        profiles.natl = "sso";
        profiles.natl-ro = "sso";
        profiles.natl-dev = "sso";
      };

      # ── Pi / OMP: declarative API key injection via sops ──────────
      # The pi-api-keys clan vars generator (in modules/cartographa) creates and
      # sops-encrypts the key. Enable the agents here once the secret is
      # generated:
      #   clan vars generate --generator pi-api-keys <machine>
      #
      magos.agents.pi = {
        enable = true;
        apiKeys.qwen = config.clan.core.vars.generators.pi-api-keys.files."qwen-api-key".path;
        apiKeys.deepseek = config.clan.core.vars.generators.pi-api-keys.files."deepseek-api-key".path;
        extraEnabledModels = [ "openai-codex/*" ]; # ChatGPT Plus via /login
        # apiKeys.anthropic = config.clan.core.vars.generators.pi-api-keys.files."anthropic-api-key".path;
        # apiKeys.openai    = config.clan.core.vars.generators.pi-api-keys.files."openai-api-key".path;

        # Hide Bedrock/Vertex from pi's /model picker. pi treats them as
        # authenticated purely from ambient env vars (AWS_PROFILE alone is
        # enough), and `enabledModels` cannot suppress that — it only scopes
        # startup selection and Ctrl+P cycling.
        #
        # CAVEAT: this unsets AWS_PROFILE / AWS_ACCESS_KEY_ID / etc. for pi's
        # whole process tree, so pi's bash tool — and terraform / aws / kubectl
        # run through it — loses those credentials. Drop "amazon-bedrock" from
        # this list if you drive AWS from inside pi.
        blockAmbientCredentials = [ "amazon-bedrock" ];

        # Default model: the host's own Qwen4 Strata entry when it serves one
        # (phalanx's 512K id, enginseer's 256K id), else magos' default.
        # omp follows this setting.
        defaultModel =
          let
            strata = config.services.imperium.strata or null;
          in
          lib.mkIf (
            strata != null && strata.enable && strata.qwen4.enable
          ) "strata/${strata.qwen4.modelName}";
      };
      magos.agents.omp.enable = true; # piggybacks on pi's apiKeys
      magos.agents.omp.extraEnabledModels = [ "openai-codex/*" ]; # ChatGPT Plus via /login

      # Antigravity CLI (agy), also a herdr agent kind. Login state lives in
      # ~/.gemini/antigravity-cli. Its terminal sandbox can't run on NixOS (it
      # re-execs itself in a namespace without /nix, where its /nix/store
      # dynamic linker doesn't exist), so herdr starts it with
      # `--mode accept-edits`. The magos wrapper merges its command allow and
      # deny lists into its settings on every launch (magos modules/features/agy).
      # allowAll (owner, 2026-12-15): no permission prompts, like pi and omp; the
      # default deny list still blocks secret reads, git push, deploys and
      # tofunix apply (best effort: leading-word matching only).
      magos.agents.agy = {
        enable = true;
        allowAll = true;
      };

      # Per-session Claude subscription: `claude-as <id>` (or the launcher
      # entries / herdr prefix+alt+c picker). Signing in stays a runtime step:
      # `claude-as add <Name>`. On nixarchy this is the agents widget's registry;
      # elsewhere ~/.local/state/claude-accounts (persisted in modules/users/apetrovic/_persistence.nix).
      # Keep in step with machines/genetor/configuration.nix.
      magos.claudeAccounts = {
        enable = true;
        accounts = {
          main.label = "Personal";
          devzero.label = "DevZero";
          codilas.label = "Codilas";
        };
      };

      nixpkgs.overlays = [
        # self.overlays.pangolin-cli
        self.overlays.helix
        self.overlays.herdr
      ];

      programs.nix-index-database.comma.enable = true;

      services.udev.packages = [ pkgs.probe-rs-tools ];

      networking.nameservers = self.lib.lan.resolvers;
      # Prevent NetworkManager from pushing DHCP-provided DNS to systemd-resolved,
      # which would override the LAN resolvers and cause intermittent split-horizon failures.
      networking.networkmanager.dns = lib.mkForce "none";
      # Remove compiled-in fallback DNS servers so only the LAN resolvers are used.
      services.resolved.settings.Resolve.FallbackDNS = [ ];

      services.gnome.gnome-keyring.enable = true;
      security.pam.services.login.enableGnomeKeyring = true;
      services.passSecretService.enable = true;

      services.xserver = {
        xkb = {
          layout = "us";
          variant = "";
        };
      };

      systemd.user.services.niri.serviceConfig.CPUWeight = 100;

      services.imperium.flatpak.enable = true;

      # ── sccache: shared compile cache on garage-main ────────────────────
      # The NixOS side is just the plumbing: the clan var generator (which is
      # what deploys the credentials file to this machine), the file's owner
      # override -- root on the runner hosts, the user here, whose sccache
      # server opens it directly -- and the wrapper (modules/rites/sccache.nix)
      # as `sccache` on the system path, so `sccache --show-stats` works in
      # any shell, including root's, and cannot start a credential-less
      # server.
      # The user-facing environment (RUSTC_WRAPPER and friends) belongs to
      # home-manager: it is per-user session state, and putting it in
      # environment.sessionVariables would leak it to every service and root
      # shell on the box, which cannot read the user-owned credentials anyway.
      # See modules/users/apetrovic/_home-configuration.nix.
      services.imperium.sccache.enable = true;
      clan.core.vars.generators.sccache-garage-key.files.credentials.owner = "apetrovic";

      services.imperium.virtualisation.podman = {
        enable = true;
        enableDockerSocket = true;
        enableDockerCompat = true;
      };

      hardware.keyboard.qmk.enable = true;

      system.autoUpgrade = {
        enable = true;
        dates = "weekly";
      };

      programs.appimage.enable = true;
      programs.appimage.binfmt = true;

      # magos.core.hyprland = {
      #   enable = true;
      #   xwayland = true;
      #   nvidia = {
      #     enable = true;
      #     modesetting = true;
      #     powerManagement = true;
      #   };
      # };

      # ── Printing and scanning against servitor ───────────────────
      # servitor (192.168.1.13) shares an HP LaserJet MFP M28-M31 over CUPS and
      # its flatbed over saned. The two are found in different ways: the printer
      # really is discovered over DNS-SD, the scanner has to be pinned. See
      # netConf below for why.
      services.printing = {
        enable = true;

        # On servitor this is deliberately off; here it is the whole point.
        # cups-browsed imports *remote* DNS-SD-advertised queues and turns them
        # into local ones, which is the direction a client wants. Without it,
        # only applications that do their own avahi browsing (the GTK print
        # dialog) see the printer, and `lp`/`lpr` from a shell do not.
        browsed.enable = true;
      };

      hardware.sane = {
        enable = true;

        # saned has to be named explicitly: it never shows up over mDNS.
        #
        # The binary does link avahi and can register _sane-port._tcp, but the
        # NixOS module runs it from a socket unit with Accept=yes, i.e. one
        # short-lived process per connection, and a per-connection process
        # never registers a service. Confirmed on servitor: `avahi-browse -rtp
        # _sane-port._tcp` returns nothing while _ipp._tcp lists the printer.
        netConf = self.lib.hosts.servitor.ip;
      };

      services.avahi = {
        enable = true;

        # cups-browsed browses _ipp._tcp through avahi to find servitor's queue.
        # Scanning does not depend on this -- see netConf above.
        nssmdns4 = true;

        # Lets servitor.local resolve, which is also what the printer's DNS-SD
        # record points its adminurl at.
        openFirewall = true; # 5353/udp
      };

      networking.firewall =
        let
          common = [
            53317 # LocalSend
          ];

        in
        {
          allowedTCPPorts = [ ] ++ common;

          allowedUDPPorts = [ ] ++ common;
        };

      services.imperium.bluetooth.enable = true;

      # Default browser. Without this, links fall through to whichever handler
      # xdg finds first. Apps in their own FHS sandbox (JetBrains Toolbox's
      # bwrap) don't see /etc/xdg, so they read only ~/.config/mimeapps.list
      # and the desktop files' caches; with Waterfox (a Flatpak) gone, LibreWolf
      # is the only browser left for them to find.
      xdg.mime.defaultApplications = lib.genAttrs [
        "text/html"
        "application/xhtml+xml"
        "x-scheme-handler/http"
        "x-scheme-handler/https"
        "x-scheme-handler/about"
        "x-scheme-handler/unknown"
      ] (_: "librewolf.desktop");
      environment.sessionVariables.BROWSER = "librewolf";

      magos.stylix = {
        enable = true;
        image = ../../relics/wallpapers/everforest/1.png;
        base16Scheme = "everforest-dark-soft";
        # base16Scheme = "nord";
      };

      boot.plymouth = {
        enable = true;
      };

      # The animated (spinning) logo needs stylix >= 7c065d1 (2026-10-01), which
      # moved the logo ahead of `-border 42%` in modules/plymouth/nixos.nix.
      # Before that commit IM7 refused the theme -- "no images found for
      # operation `-border`" -- because an image operator preceded any input, and
      # the border is emitted only when logoAnimated is on. logoAnimated defaults
      # to true, so nothing is set here; do not pin stylix back past that rev.

      services.greetd = {
        enable = true;
        # regreet brings its own default_session (cage running regreet, as
        # the greeter user); setting a command here would replace it.
        settings = lib.mkIf (config.services.imperium.greeter == "tuigreet") {
          default_session = {
            user = "apetrovic";
            command = "${pkgs.tuigreet}/bin/tuigreet --time --cmd niri-session";
          };
        };
      };

      services.displayManager.regreet = {
        enable = config.services.imperium.greeter == "regreet";

        settings = {
          background.path = config.stylix.image;
          timezone = "Europe/Zagreb";
        };

        # font = lib.mkForce {
        #   package = config.stylix.fonts.monospace.package;
        #   name = config.stylix.fonts.monospace.name;
        #   size = config.stylix.fonts.sizes.desktop;
        # };
      };

      environment.systemPackages =
        with pkgs;
        let
          inherit (self.inputs.nix-jetbrains-plugins.lib) buildIdeWithPlugins;

          # Agent harnesses from numtide's llm-agents.nix (the input magos
          # follows), like pi, omp and agy in the magos modules: it tracks
          # upstream releases within days and its cache (cache.numtide.com,
          # proxied by ncps) has them prebuilt; nixpkgs lags behind.
          llm = self.inputs.magos.inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system};

          commonPlugins = [
            "IdeaVIM"
          ];

          intellijPlugins = [
            "com.jetbrains.kmm"
          ];
        in
        [
          # The sccache wrapper (modules/rites/sccache.nix) under the name
          # `sccache`, NOT the bare binary: a plain `sccache --show-stats` in a
          # fresh shell autostarts the daemon on 127.0.0.1:4226, and a bare
          # binary would start it WITHOUT the Garage credentials (or worse,
          # with the ambient AWS_* of the omnissiah .envrc, which reqsign's env
          # provider prefers) -- and that server then serves every later client,
          # cargo included, until its idle timeout. The wrapper defaults
          # AWS_SHARED_CREDENTIALS_FILE to the deployed var file, so every
          # invocation is credentialed.
          config.services.imperium.sccache.wrapper

          thunar
          zathura
          file-roller
          obsidian

          bluetuith
          brave
          librewolf
          libreoffice

          vlc

          vesktop

          freerdp

          plex-desktop
          plex-htpc
          plexamp
          bitwarden-desktop

          # Borg GUI (HOM-304) for browsing/restoring the NAS backups read-only.
          # Package only: no repository, key or passphrase is configured here. See
          # docs/manual.md "Backups" > "Browsing with Vorta" before adding a repo.
          vorta

          wiremix

          virt-manager
          qemu

          k9s
          kubectl
          kubectx
          kubectl-cnpg

          signal-desktop

          llm.claude-code
          # Not in llm-agents.
          claude-monitor
          # The Omarchy agents widget reads ChatGPT plan limits through
          # `codex app-server` (signed in once with `codex login`); those limits
          # also cover omp's openai-codex usage.
          llm.codex

          exercism

          obs-studio
          xwayland

          herdr
          herdr-desktop
          (self.inputs.magos.packages.${pkgs.stdenv.hostPlatform.system}.opencode)
          (self.inputs.magos.packages.${pkgs.stdenv.hostPlatform.system}.nautili)
          llm.hermes-desktop
          # Not re-exported by magos (it only wraps the CLI), so straight from
          # the nautili input magos follows (flake.nix), which keeps the two on
          # the same rev.
          (self.inputs.nautili.packages.${pkgs.stdenv.hostPlatform.system}.nautili-desktop)
          python3Packages.huggingface-hub

          # neomutt
          proton-vpn-cli
          pangolin-cli
          element-desktop

          helix

          google-chrome
          chromium
          slack

          openscad

          quickemu
          evtest
          librepods
          alacritty
          nfs-utils
          # Packages, not names: a name resolves to pkgs.jetbrains.<name>, which
          # nixpkgs renamed (intellij-idea, rust-rover, ...) and now warns about.
          (buildIdeWithPlugins pkgs pkgs.intellij-idea commonPlugins)
          (buildIdeWithPlugins pkgs pkgs.rust-rover commonPlugins)
          (buildIdeWithPlugins pkgs pkgs.goland commonPlugins)
          (buildIdeWithPlugins pkgs pkgs.datagrip commonPlugins)
          jetbrains-toolbox

          (pkgs.writeShellApplication {
            name = "ns";
            runtimeInputs = with pkgs; [
              fzf
              nix-search-tv
            ];
            text = builtins.readFile "${pkgs.nix-search-tv.src}/nixpkgs.sh";
          })
        ];

      services.spice-vdagentd.enable = true;

      services.protonmail-bridge = {
        enable = true;
        path = with pkgs; [
          pass
          gnome-keyring
        ];
      };

      programs.localsend = {
        enable = true;
      };

      services.tailscale = {
        enable = true;
        openFirewall = true;
      };

      security.rtkit.enable = true;
      services.pipewire = {
        enable = true;
        alsa.enable = true;
        alsa.support32Bit = true;
        pulse.enable = true;
        wireplumber.enable = true;
        # If you want to use JACK applications, uncomment this
        #jack.enable = true;

        # use the example session manager (no others are packaged yet so this is enabled by default,
        # no need to redefine it in your config for now)
        #media-session.enable = true;
      };
    };
}
