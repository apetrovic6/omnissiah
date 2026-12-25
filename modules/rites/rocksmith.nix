{ self, ... }: {
  # Rocksmith 2014 — real-time audio via PipeASIO over PipeWire.
  #
  # Depends on the nixos-rocksmith and steam-config-nix flake inputs.
  # The nixos-rocksmith NixOS module provides:
  #   - programs.steam.rocksmithPatch (PipeASIO, RS_ASIO, patch-rocksmith)
  #   - PAM rtprio/memlock limits for @audio
  #   - PipeWire + WirePlumber base enablement
  #
  # The nixos-rocksmith HM module (auto-imported when home-manager is
  # present) provides:
  #   - PipeASIO config.ini (~/.config/pipeasio/config.ini)
  #   - patch-rocksmith activation (copies DLLs into Proton prefix)
  #   - Steam launch options via steam-config-nix
  flake.nixosModules.rocksmith =
    {
      config,
      options,
      lib,
      pkgs,
      ...
    }:
    let
      inherit (lib) mkIf;
      cfg = config.programs.steam.rocksmithPatch;

      # Zen-Go Pro Audio channel map: ch0 = mic (input 1), ch1 = guitar
      # (input 2). The stock nixos-rocksmith config exposes only 1 ASIO
      # input and maps Rocksmith's guitar endpoint to channel 0 — the mic.
      guitarChannel = 1;
      micChannel = 0;

      rsAsioIni = ''
        [Config]
        EnableWasapiOutputs=0
        EnableWasapiInputs=0
        EnableAsio=1

        [Asio]
        BufferSizeMode=driver

        [Asio.Output]
        Driver=PipeASIO
        BaseChannel=0
        EnableSoftwareEndpointVolumeControl=1
        EnableSoftwareMasterVolumeControl=1
        SoftwareMasterVolumePercent=100

        [Asio.Input.0]
        Driver=PipeASIO
        Channel=${toString guitarChannel}
        EnableSoftwareEndpointVolumeControl=1
        EnableSoftwareMasterVolumeControl=1
        SoftwareMasterVolumePercent=100

        [Asio.Input.Mic]
        Driver=PipeASIO
        Channel=${toString micChannel}
        EnableSoftwareEndpointVolumeControl=1
        EnableSoftwareMasterVolumeControl=1
        SoftwareMasterVolumePercent=100
      '';

      # CDLC enabler: the classic 133 KB RSCDLCEnabler D3DX9_42.dll proxy
      # (vendored in relics/rocksmith/). The exe stays untouched so the CRC
      # remains 0xd1b38fcb — RS_ASIO refuses unknown CRCs. Do NOT use the
      # newer "TooManyCoresFix" builds: their SetProcessAffinityMask hack
      # crashes RS2014 at startup under Proton (only needed for >32 threads).
      cdlcDll = ../../relics/rocksmith/D3DX9_42.dll;

      # RS Extended Range (7/8-string guitar, 5/6-string bass) — a
      # dinput8.dll proxy. Upstream supports only the September 2022 build
      # (crc 0xd1b38fcb) on Windows; Proton is untested upstream. The
      # headstock models are built on first launch into rsxr/headstock in
      # the game dir (game-derived, not shipped). Charts: *_rsxr_p.psarc.
      # https://github.com/SomeeName/rs-extended-range
      rsxr = pkgs.fetchzip {
        url = "https://github.com/SomeeName/rs-extended-range/releases/download/v1.0.0-beta.6/rsxr-1.0.0-beta.6.zip";
        hash = "sha256-qoKuUeyyS3a6mNqot8lX5WII6smqx93eqc6ga4UDMK4=";
        stripRoot = false;
      };

      # The release dinput8.dll patches nothing under Proton's WoW64 mode
      # (PROTON_USE_WOW64=1, needed by PipeASIO): a thread held in a syscall
      # reports SegFs 0, the freeze refuses it as no-fs and the main batch is
      # never written. This is 1.0.0-beta.6 plus the fix (TEB from
      # ThreadBasicInformation), built with MSVC 14.52 under msvc-wine from
      # branch fix/wow64-teb-fallback (commit a457645). Drop it and use the
      # release DLL again once a release contains the fix.
      rsxrDll = ../../relics/rocksmith/rsxr-dinput8-wow64-fix.dll;

      # Copies the mod into the game dir. rsxr.ini is seeded only when
      # missing, so edits made in the game or by hand survive redeploys.
      installRsxr = gameDir: ''
        install -m644 ${rsxrDll} "${gameDir}/dinput8.dll"
        install -m644 -t "${gameDir}" ${rsxr}/bin/Release/rsxr_headstock*
        install -d -m755 "${gameDir}/chord-diagrams"
        install -m644 -t "${gameDir}/chord-diagrams" ${rsxr}/bin/Release/chord-diagrams/*
        [ -e "${gameDir}/rsxr.ini" ] || install -m644 ${rsxr}/bin/Release/rsxr.ini "${gameDir}/rsxr.ini"
      '';

      # Home Manager overrides on top of the nixos-rocksmith HM module:
      # PipeASIO with 2 input channels + Zen-Go RS_ASIO.ini channel map
      # + CDLC enabler DLL + repatch/sync helpers.
      rocksmithHmModule =
        {
          config,
          lib,
          osConfig,
          pkgs,
          ...
        }:
        let
          steamDir = "${config.home.homeDirectory}/.local/share/Steam";
          gameDir = "${steamDir}/steamapps/common/Rocksmith2014";
          gameIni = "${gameDir}/RS_ASIO.ini";
          pasio = osConfig.programs.steam.rocksmithPatch.pipeasio;
          iniFile = pkgs.writeText "RS_ASIO-zengo.ini" rsAsioIni;
        in
        {
          # Expose both Zen-Go input channels to PipeASIO (upstream hardcodes
          # inputs=1, which only captures the mic on channel 0).
          xdg.configFile."pipeasio/config.ini".text = lib.mkForce (
            lib.generators.toINI { } {
              pipeasio = {
                buffer_size = pasio.buffer;
                input_device = pasio.inputDevice;
                inputs = 2;
                output_device = pasio.outputDevice;
                sample_rate = pasio.rate;
              };
            }
          );

          # patch-rocksmith copies a stock RS_ASIO.ini (guitar → channel 0 =
          # mic) into the game dir on every activation. Rewrite it afterwards
          # with the Zen-Go channel map and drop in the CDLC enabler DLL.
          # Runs unconditionally so it also heals after Steam game updates
          # wipe the files.
          home.activation.rocksmithChannelMap = lib.hm.dag.entryAfter [ "patchRocksmith" ] ''
            if [ -d "${gameDir}" ]; then
              install -m644 ${iniFile} "${gameIni}"
              install -m644 ${cdlcDll} "${gameDir}/D3DX9_42.dll"
              ${installRsxr gameDir}
              echo "rocksmith: wrote Zen-Go channel map + CDLC enabler + RS Extended Range to ${gameDir}"
            fi
          '';

          # Wine prefers its builtin dinput8; load the mod's proxy instead.
          programs.steam.config.apps."221680".dllOverrides.dinput8 = "n,b";

          # Fresh-install helper: after installing RS2014 in Steam and
          # launching it ONCE (creates the Proton prefix), run `rocksmith-patch`
          # to apply everything. Needed because the upstream patchRocksmith
          # activation only fires when the HM generation changes — a fresh
          # install's first deploy happens before the prefix exists, and
          # re-deploying unchanged config would skip it.
          home.packages = [
            (pkgs.writeShellApplication {
              name = "rocksmith-patch";
              text = ''
                set -eu
                if [ ! -d "${gameDir}" ]; then
                  echo "Rocksmith 2014 not found at ${gameDir} — install it in Steam first."
                  exit 1
                fi
                if [ ! -d "${steamDir}/steamapps/compatdata/221680" ]; then
                  echo "No Proton prefix yet — launch the game once in Steam, quit, then re-run."
                  exit 1
                fi
                export STEAM_DIR="${steamDir}"
                export PIPEASIO_PREFIX="${pkgs.pipeasio}"
                /run/current-system/sw/bin/steam-run ${pkgs.patch-rocksmith}/bin/patch-rocksmith
                install -m644 ${iniFile} "${gameIni}"
                install -m644 ${cdlcDll} "${gameDir}/D3DX9_42.dll"
                ${installRsxr gameDir}
                echo "Done. Launch Rocksmith from Steam."
              '';
            })
          ];
        };
      patchRocksmithMetadataFix = _final: prev: {
        patch-rocksmith = prev.patch-rocksmith.overridePythonAttrs { dontCheckPythonMetadata = true; };
      };
    in
    {
      imports = [
        self.inputs.nixos-rocksmith.nixosModules.default
        self.inputs.steam-config-nix.nixosModules.default
      ];

      config = lib.mkMerge [
        # nixpkgs' new pythonMetadataCheckPhase (2026-12) fails patch-rocksmith:
        # its pname doesn't match the project name in the upstream metadata.
        # After the nixos-rocksmith overlay, which defines the package, on the
        # NixOS pkgs and, as upstream does, on Home Manager's own pkgs when it
        # doesn't use the global ones.
        { nixpkgs.overlays = lib.mkAfter [ patchRocksmithMetadataFix ]; }

        (lib.optionalAttrs (options ? home-manager) {
          home-manager.sharedModules = [
            rocksmithHmModule
            (
              { osConfig, ... }:
              {
                nixpkgs.overlays = lib.mkIf (!(osConfig.home-manager.useGlobalPkgs or false)) (
                  lib.mkAfter [ patchRocksmithMetadataFix ]
                );
              }
            )
          ];
        })

        {
          # PipeASIO (from nixos-rocksmith overlay) builds against Wine's MSVC
          # toolchain, which requires accepting the Microsoft Visual Studio license.
          nixpkgs.config.microsoftVisualStudioLicenseAccepted = true;
          nixpkgs.config.allowUnfree = true;

          # ── Rocksmith + PipeASIO ──────────────────────────────────────
          # PipeASIO bridges Rocksmith's ASIO calls directly to PipeWire —
          # no JACK daemon or libjack.so preloading needed.
          programs.steam.rocksmithPatch = {
            enable = true;
            pipeasio = {
              buffer = 128; # ~2.7 ms at 48 kHz
              rate = 48000; # Rocksmith strictly requires 48 kHz
              # Leave empty for auto-detection (PipeWire default source/sink).
              # Pin explicitly if the wrong device is picked:  pw-cli ls | grep alsa
              inputDevice = "";
              outputDevice = "";
            };
          };

          # ── Audio group (required for PAM rtprio limits) ──────────────
          users.users.apetrovic.extraGroups = [ "audio" ];

          # ── Low-latency PipeWire tuning ───────────────────────────────
          services.pipewire = {
            alsa.support32Bit = true;

            extraConfig.pipewire."92-low-latency" = {
              "context.properties" = {
                "default.clock.rate" = 48000;
                "default.clock.quantum" = 128; # ~2.7 ms at 48 kHz
                "default.clock.min-quantum" = 32;
                "default.clock.max-quantum" = 512;
              };
            };

            # Disable node suspension — prevents audio pops / xruns caused
            # by PipeWire putting the USB interface to sleep after 5 s idle.
            wireplumber.extraConfig."99-disable-suspend" = {
              "monitor.alsa.rules" = [
                {
                  matches = [
                    { "node.name" = "~alsa_input.*"; }
                    { "node.name" = "~alsa_output.*"; }
                  ];
                  actions = {
                    update-props = {
                      "session.suspend-timeout-seconds" = 0;
                    };
                  };
                }
              ];
            };
          };

          # ── Kernel & power tuning for low-latency audio ───────────────
          boot.kernelParams = [
            "preempt=full" # dynamic preemption (merged PREEMPT_RT)
            "usbcore.autosuspend=-1" # prevent USB audio interface sleep
          ];

          # Performance governor prevents CPU sleep-state latency spikes.
          # Skipped when power-profiles-daemon is active (laptops) to avoid
          # conflicting CPU frequency management.
          powerManagement.cpuFreqGovernor = mkIf (
            !config.services.power-profiles-daemon.enable
          ) "performance";

          # GameMode can boost scheduling priority for real-time audio apps.
          programs.gamemode.enable = true;

          # ── Useful debugging tools ────────────────────────────────────
          environment.systemPackages = mkIf cfg.enable (
            with pkgs;
            [
              pwvucontrol # PipeWire-native volume control
              qpwgraph # visual PipeWire/JACK patchbay
            ]
          );
        }
      ];
    };
}
