# Strata models served through llama-swap (docs/LLAMA_SWAP.md upstream): each
# model is one llama-swap entry that starts `strata-server` for one run config,
# so llama-swap -- not one Strata process per model -- decides what holds the
# GPU, and asking for one model unloads the other.
#
# Model preparation remains imperative (packs, GGUFs, MTP heads and .strata
# files are downloaded by hand into dataDir); Nix owns the engines, the run
# configs and the llama-swap entries. Pair with a llama-swap host config that
# binds the model directory into the service (see machines/phalanx).
{ self, ... }: {
  flake.nixosModules.strata =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      inherit (lib)
        mkEnableOption
        mkIf
        mkOption
        types
        ;
      cfg = config.services.imperium.strata;
      # The engine is built by cuda-packages for this host's GPU
      # (services.imperium.cuda.arch, ../cuda.nix), from the same Strata
      # release as `src`.
      strata = pkgs.callPackage ./_package.nix {
        src = self.inputs.cuda-packages.lib.strataSrc;
        engine = config.services.imperium.cuda.packages.strata-engine;
      };

      # llama-swap runs as a DynamicUser with ProtectSystem=strict; its
      # StateDirectory is the only place it can write. The server writes its
      # settings beside --config, the engine its log, and the shape engines a
      # tokenizer (vocab.json) generated from the .strata file on first start.
      # All of it is regenerable, so nothing here needs persisting.
      stateDir = "/var/lib/llama-swap/strata";
      engineExe = name: "${strata.engine}/libexec/strata/${name}";

      # One llama-swap entry: link the store config into the writable state dir,
      # then exec the server on llama-swap's port. `exec` so llama-swap's SIGTERM
      # reaches the server, which stops its engine and frees the GPU.
      mkEntry =
        {
          name,
          runConfig,
          ttl,
        }:
        let
          configFile = pkgs.writeText "${name}.json" (builtins.toJSON runConfig);
          launcher = pkgs.writeShellScript "strata-${name}" ''
            set -eu
            mkdir -p ${stateDir}/${name}/tokenizer ${stateDir}/${name}/conv-cache
            # Neither HOME nor XDG_* exist for a DynamicUser; keep anything the
            # server writes under its own state.
            export HOME=${stateDir} XDG_CONFIG_HOME=${stateDir}/.config XDG_CACHE_HOME=${stateDir}/.cache
            ln -sfn ${configFile} ${stateDir}/${name}.json
            exec ${lib.getExe strata.server} --engine strata --config ${stateDir}/${name}.json --port "$1"
          '';
        in
        {
          inherit ttl;
          cmd = "${launcher} \${PORT}";
          # /health answers only once the model is loaded.
          checkEndpoint = "/health";
        };

      # ---- Qwen3.8-Flash-Next (ISTA-DASLab packs), the `strata` engine ----
      q = cfg.qwen;
      tag = lib.optionalString (q.family == "coder") "coder-" + q.quant;
      shard =
        i:
        "${cfg.dataDir}/models/${tag}/Qwen3.8-Flash-Next-GSQ-RCO-${q.quant}-0000${toString i}-of-00002.gguf";
      pack = "${cfg.dataDir}/packs/${lib.toLower tag}";
      qwenConfig = {
        exe = engineExe "strata";
        args = [
          "--pack"
          pack
          "--native"
          (shard 1)
          "--ple-gguf"
          (shard 2)
          "--expert-profile"
          "${strata.src}/terminal/data/expert-profile${lib.optionalString (q.family == "coder") "-coder"}.bin"
          "--expert-cache"
          "auto"
          "--prefill"
          q.prefill
          "--spec"
          (toString q.specTokens)
          "--spec-min-p"
          "0.5"
          "--mtp"
          "${cfg.dataDir}/mtp/rt"
          "--max-context"
          (toString q.maxContext)
          "--kv"
          q.kvType
          "--kv-resident"
          (toString q.kvResident)
        ]
        ++ q.extraArgs;
        # The server copies this into the engine's environment.
        env = q.engineEnv;
        cwd = "${stateDir}/${q.modelName}";
        tokenizer = "${pack}/tokenizer";
        model_name = q.modelName;
        log = "${stateDir}/${q.modelName}/engine.log";
        lib_dirs = [ ];
        inherit (cfg) gpu;
        gpus_asked = true;
      };

      # ---- Inkling 2 Mini (.strata pack), the `strata-inkling` shape engine ----
      ink = cfg.inkling;
      inkDir = "${cfg.dataDir}/models/inkling-2-mini";
      inklingConfig = {
        exe = engineExe "strata-inkling";
        # serve/inkling_kind.py routes by this.
        arch = "inkling2_loop";
        args = [
          "--native"
          "${inkDir}/Inkling-2-Mini-${ink.pack}.strata"
          "--max-context"
          (toString ink.maxContext)
        ]
        ++ lib.optionals ink.vision [
          "--vision"
          "${inkDir}/Inkling-2-Mini-Vision.strata"
        ]
        ++ lib.optionals (ink.drafting == "dspark") [
          "--dspark"
          "${inkDir}/mtp.safetensors"
        ];
        inherit (ink) drafting;
        cwd = "${stateDir}/${ink.modelName}";
        # Writable: the server generates vocab.json here from the pack's
        # manifest (serve/server.py _ensure_shape_tokenizer).
        tokenizer = "${stateDir}/${ink.modelName}/tokenizer";
        model_name = ink.modelName;
        log = "${stateDir}/${ink.modelName}/engine.log";
        lib_dirs = [ ];
        inherit (cfg) gpu;
        gpus_asked = true;
      };

      # ---- Qwen4-35B-A3B (Unsloth GGUF), the `strata` engine built for its shape ----
      # Strata compiles its kernels per model shape, so this is a second build of
      # `strata` (cuda-packages strata-engine-q4-lite, -DSTRATA_GEOMETRY=q4_lite).
      # The `.strata` packs (Compact/Balanced/Ultra) run on a different program,
      # strata-q4-lite, and are not used: on a 10 GB 3080 they decoded at
      # 12-14 tok/s against 112-124 for this route (2026-12-05).
      #
      # Prepared by hand, as terminal/setup.py does it (qwen4_gguf_prepare,
      # qwen4_gguf_mtp_rt), with T = the release's terminal/tools and the
      # Unsloth GGUF (pinned rev 85a51187) in unslothDir/<quant>/:
      #
      #   python T/qwen4_split_gguf.py --gguf <shard 1> --out qwen4/trunk40-<quant>.gguf
      #   python T/iq_pack.py --gguf qwen4/trunk40-<quant>.gguf --out qwen4/pack-<quant> --compat-bf16
      #   python T/mtp_fetch.py fetch --out W --repo https://huggingface.co/Qwen/Qwen4-35B-A3B/resolve/e45bb9529f2e6c3f4c2c91984926a3e1619f296d/
      #   python T/mtp_pack.py --src W --experts q8_0 --out W/mtp-q8_0.gguf
      #   python T/mtp_rt.py --gguf W/mtp-q8_0.gguf --out qwen4/mtp-rt-<q4MtpRev>
      #
      # The MTP runtime does not depend on the quant. Shard 2 (the per-layer
      # n-gram table, 11.5 GB) is read in place and is the same file in every
      # quant. The draft layer is named after the Qwen revision it came from
      # (q4MtpRev), so a new one ships with the engine that expects it and a
      # rollback brings both back: Qwen replaced it on 2026-12-07 (rev
      # e45bb952, from 849378c8; Strata v0.2.29). Unsloth re-uploaded shard 1
      # of every quant that day with only blk.40 (its MTP) changed, which the
      # trunk does not contain, so the trunks and packs stay as they are.
      #
      # quant = "GSQ-RCO-IQ3_XXS" is ISTA-DASLab's GSQ-RCO build (3.25 bpw,
      # ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF rev 57c1c9fe, shard 1 sha256
      # 6c9edd5e...; needs engine 0.1.76+), prepared with the same two
      # commands (iq_pack needs Python's regex module for the tokenizer). It
      # has no shard 2 of its own: upstream pairs it with Unsloth's Q8_0
      # table, but the IQ4_NL one (any UD quant's shard 2) measured the same,
      # so pleGguf points there. On enginseer (8 GB, 2026-12-08, DFlash2) it
      # decoded 18% faster than UD-IQ4_XS after a 32.6K-token context and
      # 14% on Rust, holding 56% more experts on the card, with the same
      # tests passing (32/40 vs 33/40 over both sets).
      #
      # drafter = "dflash2" swaps the MTP layer for the DFlash2 block drafter
      # (RadixArk/Qwen4-35B-A3B-Dflash2, rev e2d57346, Apache-2.0), as
      # terminal/strata_control/drafting_fetch.py ensure_qwen4 makes it
      # (W = the download of config.json + model.safetensors at that rev):
      #
      #   python T/dflash2_pack.py W/model.safetensors W/config.json W/q4.pack --q4_0
      #   python T/dflash2_pack.py --convert-selector W/q4.pack dflash2/qwen4-35b-a3b-dflash2.q4_0-selq4.pack
      #
      # (sha256 5998c272..., upstream's QWEN4_CONVERTED_SHA256). The flags are
      # upstream's measured Qwen4 GGUF ones (drafting.py: window 6, conf 0.35).
      # On the coding harness (~/.herdr/notes/strata-qwen4-0226/ab-df2*,
      # 2026-12-08) it decoded 13% faster than the MTP on phalanx with short
      # prompts, 9% after a 32.6K-token context, and 21% on enginseer's 8 GB
      # card (where the ~580 MiB it saves buys 16% more expert slots), with
      # the same answers passing. It serves one request at a time.
      q4 = cfg.qwen4;
      q4Data = "${cfg.dataDir}/qwen4";
      q4MtpRev = "e45bb952";
      q4Df2Pack = "${cfg.dataDir}/dflash2/qwen4-35b-a3b-dflash2.q4_0-selq4.pack";
      q4DrafterArgs =
        if q4.drafter == "dflash2" then
          [
            "--draft"
            "dflash2"
            "--draft-model"
            q4Df2Pack
            "--draft-fallback"
            "none"
            "--mtp-draft-vocab"
            "${strata.src}/terminal/data/draft_vocab.bin"
            "--spec"
            "6"
            "--draft-conf"
            "0.35"
            "--draft-tap"
            "block-input"
          ]
        else
          [
            "--mtp"
            "${q4Data}/mtp-rt-${q4MtpRev}"
            "--spec"
            (toString q4.specTokens)
            "--spec-min-p"
            "0.5"
          ];
      q4Trunk = "${q4Data}/trunk40-${q4.quant}.gguf";
      q4Pack = "${q4Data}/pack-${q4.quant}";
      # setup.py writes a uniform expert-cache profile (40 layers x 256 experts);
      # it is pure arithmetic, so build it here instead of by hand.
      q4Profile =
        pkgs.runCommand "qwen4-expert-profile-40x256.bin" { nativeBuildInputs = [ pkgs.python3 ]; }
          ''
            python3 -I -c 'import sys; sys.path[:0] = [sys.argv[2]]; from strata_control.qwen4_family import write_uniform_profile; write_uniform_profile(sys.argv[1])' \
              $out ${strata.src}/terminal
          '';
      qwen4Config = {
        exe = "${config.services.imperium.cuda.packages.strata-engine-q4-lite}/libexec/strata/strata";
        args = [
          "--pack"
          q4Pack
          "--native"
          q4Trunk
          "--native-dense-gguf"
          q4Trunk
          "--ple-gguf"
          q4.pleGguf
          "--expert-profile"
          "${q4Profile}"
          "--expert-cache"
          "auto"
          "--prefill"
          q4.prefill
          "--vram-reserve-mib"
          "512"
          "--kv"
          q4.kvType
        ]
        ++ q4DrafterArgs
        ++ [
          "--max-context"
          (toString q4.maxContext)
          "--kv-resident"
          (toString q4.kvResident)
        ]
        ++ q4.extraArgs;
        env = q4.engineEnv;
        cwd = "${stateDir}/${q4.modelName}";
        tokenizer = "${q4Pack}/tokenizer";
        model_name = q4.modelName;
        log = "${stateDir}/${q4.modelName}/engine.log";
        lib_dirs = [ ];
        inherit (cfg) gpu;
        gpus_asked = true;
      }
      # strata-server picks a drafter itself unless told to keep the arguments.
      // lib.optionalAttrs (q4.drafter == "dflash2") { drafting = "manual"; };

      # ---- Tencent Hy4-Flash (.strata pack + Engram), the `strata-hy4` engine ----
      hy = cfg.hy4;
      hyDir = "${cfg.dataDir}/models/hy4-flash";
      hy4Config = {
        exe = engineExe "strata-hy4";
        # serve/hy4_kind.py routes by this.
        arch = "hy4flash";
        args = [
          "--native"
          "${hyDir}/Hy4-Flash-${hy.pack}.strata"
          "--engram"
          "${hyDir}/Hy4-Flash-Engram-Q8.strata"
          "--max-context"
          (toString hy.maxContext)
          # Keep the KV of a prompt that extends the last one.
          "--session-reuse"
          "1"
        ]
        ++ lib.optionals hy.vision [
          "--vision"
          "${hyDir}/Hy4-Flash-Vision.strata"
        ]
        # Without it the engine cannot rewind: a harness that drops the old
        # turn's thinking makes the next prompt a non-extension, and every turn
        # re-reads the whole conversation (measured 2026-11-28: 17,007 of
        # 17,007 tokens re-read; with the cache, 23).
        ++ lib.optionals (hy.conversationCacheGiB > 0) [
          "--conversation-cache-dir"
          "${stateDir}/${hy.modelName}/conv-cache"
          "--conversation-cache-gib"
          (toString hy.conversationCacheGiB)
        ];
        cwd = "${stateDir}/${hy.modelName}";
        tokenizer = "${stateDir}/${hy.modelName}/tokenizer";
        model_name = hy.modelName;
        log = "${stateDir}/${hy.modelName}/engine.log";
        lib_dirs = [ ];
        inherit (cfg) gpu;
        gpus_asked = true;
      };

      # ---- Mistral 5 NemoChonk-Nano-95B-A7B (.strata pack), the `strata-nemochonk` engine ----
      # A separate program (cuda-packages strata-engine-nemochonk, CMake target
      # ncx) that speaks only `--serve`; serve/nemochonk_kind.py gives the API
      # and, at each start, sizes the expert pool from the card and free RAM
      # (it appends --ram-gib), so the arguments are only what setup.py
      # install_nemochonk writes. Downloaded by hand into `dir`: the pack, the
      # Vision shard and the tokenizer/ folder.
      nc = cfg.nemochonk;
      ncVision = "${nc.dir}/NemoChonk-Nano-95B-A7B-Vision.strata";
      nemochonkConfig = {
        exe = "${config.services.imperium.cuda.packages.strata-engine-nemochonk}/libexec/strata/strata-nemochonk";
        # serve/nemochonk_kind.py routes by this.
        arch = "nemochonk";
        family = "nemochonk-nano";
        args = [
          "--model"
          "${nc.dir}/NemoChonk-Nano-95B-A7B-${nc.pack}.strata"
          "--ctx"
          (toString nc.maxContext)
        ]
        ++ lib.optionals nc.vision [
          "--vision"
          ncVision
          "--vision-mode"
          "cpu"
        ];
        # DMTP5 drafting stays off: upstream drafts only on its BW_BIG / RDNA4
        # cards, and on a 10 GB 3080 its planner leaves it off.
        drafting = "off";
        # The model card's sampling, as setup.py writes it.
        sampling = {
          temperature = 1.0;
          top_p = 1.0;
          min_p = 5.0e-3;
        };
        cwd = "${stateDir}/${nc.modelName}";
        # Writable: the server converts tokenizer/ (next to the pack) into
        # vocab.json and friends here. Beside the pack (tokenizer-serve/,
        # upstream's default) is read-only for the service.
        tokenizer = "${stateDir}/${nc.modelName}/tokenizer";
        model_name = nc.modelName;
        log = "${stateDir}/${nc.modelName}/engine.log";
        lib_dirs = [ ];
        inherit (cfg) gpu;
        gpus_asked = true;
      }
      # The picture reader on the CPU, as upstream's planner puts it on a 10 GB
      # card; the server counts its RAM (the shard's size) against the experts'.
      // lib.optionalAttrs nc.vision {
        nemochonk_vision = ncVision;
        nemochonk_vision_device = "cpu";
        nemochonk_vision_ram_gib = 1.62;
      };

      # ---- inclusionAI Ling-3.2-Air (.strata pack), the `strata-ling32` engine ----
      # A separate program (cuda-packages strata-engine-ling32). The arguments
      # are what setup.py install_ling32_air writes for a 10 GB CUDA card with
      # 125 GB of RAM: ling32_fit.advise picks tier B (the trunk and a pool of
      # hot experts on the card, the other ~77 GiB of experts pinned in RAM),
      # chunk 256, the CUDA engine flags, and pictures read on the CPU with
      # upstream's pixel cap. Downloaded by hand into `dir`: the pack and the
      # Vision shard (the MTP sidecar is not used on a card of 12 GB or less).
      ling = cfg.ling32;
      lingConfig = {
        exe = "${config.services.imperium.cuda.packages.strata-engine-ling32}/libexec/strata/strata-ling32";
        # serve/ling32_kind.py routes by this.
        arch = "ling32";
        args = [
          "--model"
          "${ling.dir}/Ling-3.2-Air-${ling.pack}.strata"
          "--ctx"
          (toString ling.maxContext)
          "--chunk"
          "256"
          # ling32_family.ENGINE_FLAGS.cuda
          "--tc"
          "16"
          "--tc-moe"
          "128"
          "--graph"
          "--mla-kernel"
          "simt"
        ]
        ++ lib.optionals ling.vision [
          "--vision"
          "${ling.dir}/Ling-3.2-Air-Vision.strata"
          "--vision-max-pixels"
          "1000000"
        ];
        drafting = "off";
        # What a request that names no thinking level gets; upstream's
        # default is off.
        thinking = if ling.thinking then "on" else "off";
        # The planner's tier, for serve's `auto` decisions.
        ling32_plan_tier = "B";
        cwd = "${stateDir}/${ling.modelName}";
        # Writable: the server converts the pack's tokenizer manifest here.
        tokenizer = "${stateDir}/${ling.modelName}/tokenizer";
        model_name = ling.modelName;
        log = "${stateDir}/${ling.modelName}/engine.log";
        lib_dirs = [ ];
        inherit (cfg) gpu;
        gpus_asked = true;
      };
    in
    {
      imports = [ self.nixosModules.cuda ];

      options.services.imperium.strata = {
        enable = mkEnableOption "Strata models as llama-swap entries";
        dataDir = mkOption {
          type = types.str;
          description = ''
            Model data populated by hand (packs, models, mtp), as the llama-swap
            service sees it -- i.e. under its bind mount, not the host path.
          '';
        };
        gpu = mkOption {
          type = types.ints.unsigned;
          default = 0;
          description = "Physical NVIDIA GPU index. The engine's CUDA targets come from services.imperium.cuda.arch.";
        };

        qwen = {
          enable = mkEnableOption "Qwen3.8-Flash-Next on the strata engine" // {
            default = true;
          };
          family = mkOption {
            type = types.enum [
              "qwen"
              "coder"
            ];
            default = "qwen";
            description = "Original Flash-Next or its expert-pruned GSQ-RCO Coder variant.";
          };
          quant = mkOption {
            type = types.enum [
              "Q2_0"
              "IQ2_XS"
              "IQ3_XXS"
              "IQ3_S"
              "IQ1_M"
            ];
            default = if q.family == "coder" then "IQ1_M" else "IQ3_XXS";
            description = "Prepared ISTA-DASLab quantization; Coder requires IQ1_M.";
          };
          modelName = mkOption {
            type = types.str;
            default = "qwen3.8-flash-next-${lib.toLower tag}";
            description = "Model ID, both the llama-swap entry and the API's; clients must use this name.";
          };
          maxContext = mkOption {
            type = types.ints.positive;
            default = 32768;
            description = "Maximum token context allocated by the engine.";
          };
          kvResident = mkOption {
            type = types.ints.positive;
            default = lib.min q.maxContext 32768;
            description = "Token count of the GPU-resident KV window.";
          };
          kvType = mkOption {
            type = types.enum [
              "int8"
              "q4_0"
              "k8v4"
            ];
            default = "int8";
            description = "Engine KV cache precision.";
          };
          prefill = mkOption {
            type = types.str;
            default = "auto";
            description = "Engine prompt chunk size (auto or an explicit token count).";
          };
          specTokens = mkOption {
            type = types.ints.unsigned;
            default = 4;
            description = "Number of speculative MTP draft tokens; zero disables speculation.";
          };
          ttl = mkOption {
            type = types.ints.unsigned;
            default = 3600;
            description = "Idle seconds before llama-swap unloads the model.";
          };
          extraArgs = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Additional engine arguments for host-specific tuning.";
          };
          engineEnv = mkOption {
            type = types.attrsOf types.str;
            default = { };
            example = {
              STRATA_ROUTE_TAIL_SKIP = "7";
            };
            description = "Environment variables (STRATA_* switches) passed to the engine process.";
          };
        };

        inkling = {
          enable = mkEnableOption "Inkling 2 Mini on the strata-inkling engine";
          pack = mkOption {
            type = types.enum [
              "SQ-10"
              "SQ-15"
              "SQ-20"
            ];
            default = "SQ-15";
            description = "Strata's own .strata build, in dataDir/models/inkling-2-mini.";
          };
          modelName = mkOption {
            type = types.str;
            default = "inkling-2-mini-${lib.toLower ink.pack}";
            description = "Model ID, both the llama-swap entry and the API's.";
          };
          maxContext = mkOption {
            type = types.ints.positive;
            default = 131072;
            description = "Maximum token context; the engine offloads global KV to host RAM when VRAM is short.";
          };
          vision = mkOption {
            type = types.bool;
            default = true;
            description = "Load Inkling-2-Mini-Vision.strata for image input.";
          };
          drafting = mkOption {
            type = types.enum [
              "off"
              "dspark"
            ];
            default = "off";
            description = "DSpark speculative decoding (needs mtp.safetensors).";
          };
          ttl = mkOption {
            type = types.ints.unsigned;
            default = 900;
            description = "Idle seconds before llama-swap unloads the model.";
          };
        };

        qwen4 = {
          enable = mkEnableOption "Qwen4-35B-A3B (Unsloth GGUF) on the strata engine built for its shape";
          quant = mkOption {
            type = types.enum [
              "UD-IQ3_XXS"
              "UD-IQ4_XS"
              "UD-Q4_K_XL"
              "GSQ-RCO-IQ3_XXS"
            ];
            default = "UD-IQ4_XS";
            description = ''
              Quant, prepared as dataDir/qwen4/{trunk40-<quant>.gguf,pack-<quant>}.
              The UD-* ones are Unsloth's: measured on phalanx (3080) IQ3_XXS
              decodes fastest, Q4_K_XL slowest, and IQ4_XS is the middle.
              GSQ-RCO-IQ3_XXS is ISTA-DASLab's (see the comment above
              qwen4Config); it has no shard 2, so set pleGguf.
            '';
          };
          unslothDir = mkOption {
            type = types.str;
            default = "${cfg.dataDir}/models/Qwen4-35B-A3B";
            description = "Unsloth's repo layout: <quant>/Qwen4-35B-A3B-<quant>-0000{1,2}-of-00002.gguf. Only shard 2 is read.";
          };
          pleGguf = mkOption {
            type = types.str;
            default = "${q4.unslothDir}/${q4.quant}/Qwen4-35B-A3B-${q4.quant}-00002-of-00002.gguf";
            defaultText = lib.literalExpression ''"''${unslothDir}/''${quant}/Qwen4-35B-A3B-''${quant}-00002-of-00002.gguf"'';
            description = ''
              The per-layer n-gram (PLE) table, an Unsloth shard 2 read in place.
              The IQ4_NL table is the same file in every UD quant up to Q4_K_XL.
            '';
          };
          modelName = mkOption {
            type = types.str;
            default = "qwen4-35b-a3b-${lib.toLower q4.quant}";
            description = "Model ID, both the llama-swap entry and the API's.";
          };
          maxContext = mkOption {
            type = types.ints.positive;
            default = 262144;
            description = ''
              Maximum token context; the model is natively 1M. Beyond kvResident
              the KV lives in pinned host RAM (about 10.5 KB a token in int8), but
              a bigger maximum still leaves fewer expert-cache slots on the card.
            '';
          };
          kvResident = mkOption {
            type = types.ints.positive;
            default = lib.min q4.maxContext 32768;
            description = "Token count of the GPU-resident KV window.";
          };
          kvType = mkOption {
            type = types.enum [
              "int8"
              "fp16"
              "k8v4"
              "fp8"
              "q4_0"
            ];
            default = "int8";
            description = "Engine KV cache precision (upstream's default is int8).";
          };
          prefill = mkOption {
            type = types.str;
            default = "auto";
            description = ''
              Engine prompt chunk size. Upstream passes 4096; "auto" read prompts
              ~30% faster on phalanx (3,827 vs 2,916 tok/s).
            '';
          };
          specTokens = mkOption {
            type = types.ints.unsigned;
            default = 3;
            description = "Speculative MTP draft tokens; zero disables speculation. 3 beat 2 on phalanx. Unused with drafter = \"dflash2\" (window 6).";
          };
          drafter = mkOption {
            type = types.enum [
              "mtp"
              "dflash2"
            ];
            default = "mtp";
            description = ''
              Speculative drafter: Qwen's MTP layer (dataDir/qwen4/mtp-rt-<rev>)
              or the DFlash2 block drafter (dataDir/dflash2/qwen4-35b-a3b-dflash2.q4_0-selq4.pack,
              prepared by hand as the comment above qwen4Config says). DFlash2
              decoded 9-21% faster on the coding harness on both workstations.
            '';
          };
          ttl = mkOption {
            type = types.ints.unsigned;
            default = 3600;
            description = "Idle seconds before llama-swap unloads the model.";
          };
          extraArgs = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Additional engine arguments for host-specific tuning.";
          };
          engineEnv = mkOption {
            type = types.attrsOf types.str;
            default = { };
            description = "Environment variables (STRATA_* switches) passed to the engine process.";
          };
        };

        hy4 = {
          enable = mkEnableOption "Tencent Hy4-Flash on the strata-hy4 engine";
          pack = mkOption {
            type = types.enum [
              "SQ-64"
              "SQ-96"
              "SQ-128"
            ];
            default = "SQ-64";
            description = "Strata's own .strata build, in dataDir/models/hy4-flash beside the shared Engram file.";
          };
          modelName = mkOption {
            type = types.str;
            default = "hy4-flash-${lib.toLower hy.pack}";
            description = "Model ID, both the llama-swap entry and the API's.";
          };
          maxContext = mkOption {
            type = types.ints.positive;
            default = 131072;
            description = "Maximum token context (upstream's default is 128K).";
          };
          vision = mkOption {
            type = types.bool;
            default = true;
            description = "Load Hy4-Flash-Vision.strata for image input.";
          };
          conversationCacheGiB = mkOption {
            type = types.ints.unsigned;
            default = 16;
            description = ''
              Size of the on-disk conversation cache in the state dir; 0 turns it
              off. Needed for KV reuse whenever a client rewrites history.
            '';
          };
          ttl = mkOption {
            type = types.ints.unsigned;
            default = 900;
            description = "Idle seconds before llama-swap unloads the model.";
          };
        };

        nemochonk = {
          enable = mkEnableOption "Mistral 5 NemoChonk-Nano-95B-A7B on the strata-nemochonk engine";
          pack = mkOption {
            type = types.enum [
              "Ultra"
              "Compact"
            ];
            default = "Ultra";
            description = "Strata's own .strata build (NemoChonk-Nano-95B-A7B-<pack>.strata in dir).";
          };
          dir = mkOption {
            type = types.str;
            default = "${cfg.dataDir}/models/nemochonk-nano";
            defaultText = lib.literalExpression ''"''${dataDir}/models/nemochonk-nano"'';
            description = "Folder with the pack, the Vision shard and tokenizer/, as the llama-swap service sees it.";
          };
          modelName = mkOption {
            type = types.str;
            default = "nemochonk-nano-${lib.toLower nc.pack}";
            description = "Model ID, both the llama-swap entry and the API's.";
          };
          maxContext = mkOption {
            type = types.ints.positive;
            default = 131072;
            description = "Maximum token context (upstream's default is 128K, the model's limit 1M).";
          };
          vision = mkOption {
            type = types.bool;
            default = true;
            description = "Load NemoChonk-Nano-95B-A7B-Vision.strata for image input, read on the CPU.";
          };
          ttl = mkOption {
            type = types.ints.unsigned;
            default = 900;
            description = "Idle seconds before llama-swap unloads the model.";
          };
        };

        ling32 = {
          enable = mkEnableOption "inclusionAI Ling-3.2-Air on the strata-ling32 engine";
          pack = mkOption {
            type = types.enum [ "SQ-96" ];
            default = "SQ-96";
            description = "Strata's own .strata build (Ling-3.2-Air-<pack>.strata in dir).";
          };
          dir = mkOption {
            type = types.str;
            default = "${cfg.dataDir}/models/Ling-3.2-Air";
            defaultText = lib.literalExpression ''"''${dataDir}/models/Ling-3.2-Air"'';
            description = "Folder with the pack and the Vision shard, as the llama-swap service sees it.";
          };
          modelName = mkOption {
            type = types.str;
            default = "ling-3.2-air-${lib.toLower ling.pack}";
            description = "Model ID, both the llama-swap entry and the API's.";
          };
          maxContext = mkOption {
            type = types.ints.positive;
            default = 131072;
            description = "Maximum token context (upstream's default is 128K).";
          };
          vision = mkOption {
            type = types.bool;
            default = true;
            description = "Load Ling-3.2-Air-Vision.strata for image input, read on the CPU.";
          };
          thinking = mkOption {
            type = types.bool;
            default = false;
            description = ''
              Think unless a request says otherwise (enable_thinking,
              reasoning_effort). Upstream's default is off.
            '';
          };
          ttl = mkOption {
            type = types.ints.unsigned;
            default = 900;
            description = "Idle seconds before llama-swap unloads the model.";
          };
        };
      };

      config = mkIf cfg.enable {
        assertions = [
          {
            assertion = (q.family == "coder") == (q.quant == "IQ1_M");
            message = "Strata: IQ1_M is exclusive to the Coder family; Coder requires IQ1_M.";
          }
          {
            assertion = q.kvResident <= q.maxContext;
            message = "Strata: kvResident must not exceed maxContext.";
          }
          {
            assertion = q4.kvResident <= q4.maxContext && q4.maxContext <= 1048576;
            message = "Strata: qwen4.kvResident must not exceed qwen4.maxContext, which is at most 1M (the model's native context).";
          }
          {
            assertion = config.services.llama-swap.enable;
            message = "Strata: models are served through llama-swap; enable services.llama-swap.";
          }
        ];

        services.llama-swap.settings.models =
          lib.optionalAttrs q.enable {
            ${q.modelName} = mkEntry {
              name = q.modelName;
              runConfig = qwenConfig;
              inherit (q) ttl;
            };
          }
          // lib.optionalAttrs ink.enable {
            ${ink.modelName} = mkEntry {
              name = ink.modelName;
              runConfig = inklingConfig;
              inherit (ink) ttl;
            };
          }
          // lib.optionalAttrs q4.enable {
            ${q4.modelName} = mkEntry {
              name = q4.modelName;
              runConfig = qwen4Config;
              inherit (q4) ttl;
            };
          }
          // lib.optionalAttrs hy.enable {
            ${hy.modelName} = mkEntry {
              name = hy.modelName;
              runConfig = hy4Config;
              inherit (hy) ttl;
            };
          }
          // lib.optionalAttrs nc.enable {
            ${nc.modelName} = mkEntry {
              name = nc.modelName;
              runConfig = nemochonkConfig;
              inherit (nc) ttl;
            };
          }
          // lib.optionalAttrs ling.enable {
            ${ling.modelName} = mkEntry {
              name = ling.modelName;
              runConfig = lingConfig;
              inherit (ling) ttl;
            };
          };

        systemd.services.llama-swap.serviceConfig = {
          StateDirectory = "llama-swap";
        }
        # strata-hy4 mlocks its ~56GB RAM expert store ("mlock=yes" in its
        # log), strata-nemochonk pins its ~42GB ("pinned RAM 42.21 GiB") and
        # strata-ling32 its ~77GB; the service default of 8MB would refuse that.
        // lib.optionalAttrs (hy.enable || nc.enable || ling.enable) { LimitMEMLOCK = "infinity"; };
      };
    };
}
