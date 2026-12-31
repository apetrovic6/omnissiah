# llama-swap -- OpenAI-compatible proxy that owns the llama-server processes and
# swaps models on demand. Supersedes ./llama-cpp.nix (left on disk, no longer
# imported): llama-swap spawns llama-server itself, so running both would only
# fight over port 8000 and VRAM.
#
# The `model` field in each request selects the model, so switching costs no
# restart or rebuild. Each model has an idle `ttl` after which it unloads and
# hands VRAM back to the desktop -- which is why this service, unlike
# ./vllm.nix, stays enabled at boot: the proxy costs nothing until called.
#
# VRAM is the binding constraint and the split is uneven, measured with
# `llama-server --list-devices`:
#   CUDA0 (0000:0b:00.0)  9873 MiB total  <- drives DP-2, desktop holds 2-5GB
#   CUDA1 (0000:0c:00.0)  9877 MiB total  <- idle
# Only one model is resident at a time; this does not hold two.
#
# The rule that decides whether a model is viable here: a DENSE model must fit
# entirely in VRAM, because every parameter is read per token and anything
# spilled to RAM streams over PCIe constantly. An MoE only touches its active
# experts and tolerates the spill. Devstral-24B (dense, 13.5GB) was measured at
# 3.7 tok/s decode against 67 for a 35B-A3B MoE of similar file size, and was
# dropped for it.
{
  self,
  config,
  lib,
  ...
}:
let
  # llama.cpp with CUDA for this host's cards (services.imperium.cuda.arch in
  # ./configuration.nix), built by cuda-packages' CI and substituted from ncps
  # (modules/rites/cuda.nix). Its test suite is off there: it cannot pass
  # without a GPU in the sandbox (the details are in cuda-packages' flake.nix).
  llamaCpp = config.services.imperium.cuda.packages.llama-cpp;
  llamaServer = lib.getExe' llamaCpp "llama-server";

  # Must match OPENAI_BASE_URL in
  # modules/taghmata/nixidy/apps/lexicanum/karakeep/default.nix.
  lanPort = 8002;

  # Models live in the user's home so they can be fetched without sudo,
  # persisted via the "models" entry in users.apetrovic.directories
  # (modules/users/apetrovic/_persistence.nix). The service cannot read that path
  # directly -- ProtectHome=true blanks /home inside the namespace, and
  # /home/apetrovic is 0700, which a DynamicUser service cannot traverse.
  # BindReadOnlyPaths below mounts it somewhere visible; systemd does that as
  # root before dropping privileges, so 0700 is moot. Spawned llama-server
  # children inherit the namespace.
  hostModelsDir = "/home/apetrovic/models";
  sandboxModelsDir = "/models";

  # Flags every model shares. ''${PORT} is llama-swap's placeholder for the
  # upstream port it allocates -- escaped so Nix does not interpolate it.
  #
  # DELIBERATELY ABSENT: --n-gpu-layers, --tensor-split, --split-mode and
  # --n-cpu-moe. llama.cpp measures free VRAM per device at startup and fits
  # the layer assignment to it, but ONLY for arguments the user has not set:
  #
  #   common_fit_params: ... n_gpu_layers already set by user to 999, abort
  #   common_fit_params: ... tensor_buft_overrides already set by user, abort
  #
  # Either one turns a marginal model from "fits" into "OOMs", and raising the
  # value cannot help because any value disables the fitting. --n-cpu-moe looks
  # like the obvious lever for an oversized MoE and is the worst offender.
  # Reach for them only if you are willing to place everything by hand.
  #
  # What works instead, in order of preference:
  #   (nothing)   let auto-fit spill experts to RAM -- 125GB of it, and a
  #               low-active-param MoE is the best case for that spill.
  #   ctxSize     KV cache scales with it; halving it is the bluntest fix.
  #   cache-type  already q8_0 below; q4_0 halves KV again at some quality cost.
  #   a smaller quant of the same weights.
  mkModel =
    {
      file,
      ctxSize ? 32768,
      parallel ? 1,
      ttl ? 900,
      extraFlags ? "",
      server ? llamaServer,
    }:
    {
      # Seconds idle before the model is unloaded and the VRAM released. Confirm
      # the key against upstream's config.example.yaml if a release renames it;
      # `settings` is freeform, so a typo would pass through to YAML silently.
      inherit ttl;

      cmd = ''
        ${server} --port ''${PORT}
          --model ${sandboxModelsDir}/${file}
          --ctx-size ${toString ctxSize}
          --parallel ${toString parallel}
          --cache-type-k q8_0
          --cache-type-v q8_0
          --flash-attn on
          --jinja
          --no-webui
          ${extraFlags}
      '';
    };
in
{
  imports = [ self.nixosModules.cuda ];

  services.llama-swap = {
    enable = true;
    listenAddress = "127.0.0.1";
    # 8001 (8000 was Strata's own server until 2026-11-27; Strata's models are
    # now entries here too, added by ./strata.nix). Clients already use 8001.
    port = 8001;

    settings = {
      # Cold start here is over four minutes for the larger entries. Too low a
      # value marks the model unhealthy and kills it mid-load, which looks
      # exactly like a crash.
      healthCheckTimeout = 600;

      models = {
        # Qwen4-35B-A3B (unsloth GGUF, added 2026-12-04): qwen4exp, the Qwen3.8-
        # Flash-Next architecture at 35B-A3B -- 256 experts, 8 routed + 1 shared,
        # 10 of 40 layers sparse attention (2 KV heads x 256), the rest Gated
        # DeltaNet, so KV is cheap (context table below). Needs llama.cpp
        # >= v1.1.1 (ggml-org/llama.cpp#33626).
        #
        # Two files: -00001 is the model (20.5GB at UD-IQ4_XS), -00002 only the
        # 11.5GB per-layer n-gram ("engram") table, which llama.cpp keeps in
        # system RAM like the token embeddings. --model points at the first
        # file and llama.cpp loads the second. A different table precision can
        # be swapped in with `--ple <file>` (the repo's engram/README.md).
        #
        # Sampling: the model card's thinking-mode values; clients can override.
        #
        # Measured 2026-12-04, llama.cpp 1.1.1, both GPUs (auto-fit: ~3.4GB on
        # GPU0 beside the desktop, ~8.8GB on GPU1, the rest of the experts in
        # RAM), a 32.6K-token prompt of this repo's .nix files.
        #
        # ctxSize (native max 1M). KV lives on the GPUs, so every step up pushes
        # experts off them, and decode falls off a cliff past 256K:
        #
        #   ctxSize    prefill (cold)   decode
        #   131072        524 tok/s     46.8 tok/s
        #   262144        416 tok/s     39.1 tok/s   <- used
        #   524288        268 tok/s     14.8 tok/s
        #   1048576       fails to create the context
        #
        # Speculation, at 131072:
        #
        #                       prefill (cold)   decode     decode, short prompt
        #   no speculation         524 tok/s     46.8 tok/s     49.4 tok/s
        #   MTP (draft-mtp, n 2)   441 tok/s     48.5 tok/s     46.3 tok/s
        #
        # Warm turns re-read 4 tokens (prefix cache works). MTP loads and runs
        # on 1.1.1 (it aborted for Qwen3.8 on 0.6.0) with ~60% of drafts
        # accepted, but buys nothing here: with experts in RAM the verify pass
        # costs what the accepted tokens save. Left off. If retrying, the flags
        # are `--spec-type draft-mtp --spec-draft-n-max 2` (the MTP layer is in
        # the quant, no -md); errors are in the per-model log
        # (`curl localhost:8001/logs/stream/qwen4-35b-q4`), not the journal.
        #
        # NEVER set --ubatch-size (learned on Qwen3.8-Flash-Next, same
        # architecture): the router's top-k argsort workspace is a CUDA pool
        # allocation sized by ubatch x n_experts during decode, so a too-large
        # value loads clean and aborts mid-reply.
        #
        # Keep in sync with contextWindow in magos modules/features/pi/default.nix.
        "qwen4-35b-q4" = mkModel {
          file = "Qwen4-35B-A3B/UD-IQ4_XS/Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf";
          ctxSize = 262144;
          extraFlags = "--temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0";
        };
      };
    };
  };

  # Karakeep's AI tagging (HOM-122) reaches llama-swap through this proxy.
  # llama-swap itself stays on loopback: its API has no key here and can also
  # unload models and show logs with other sessions' prompts. The proxy passes
  # chat completions only, and the firewall admits only the cluster's nodes
  # (pod traffic leaves with its node's address), so any pod can ask for a
  # completion but nothing else on the LAN can.
  services.caddy = {
    enable = true;
    enableReload = false; # Needs the admin API, which is off.
    globalConfig = ''
      admin off
      auto_https off
    '';
    virtualHosts."http://:${toString lanPort}".extraConfig = ''
      @chat {
        method POST
        path /v1/chat/completions
      }
      handle @chat {
        reverse_proxy 127.0.0.1:${toString config.services.llama-swap.port} {
          header_up Host 127.0.0.1
        }
      }
      handle {
        respond 404
      }
    '';
  };

  # nftables.enable is off on this host (./configuration.nix), so iptables.
  networking.firewall.extraCommands = lib.concatMapStringsSep "\n" (ip: ''
    iptables -w -A nixos-fw -p tcp --dport ${toString lanPort} -s ${ip}/32 -m comment --comment karakeep-llm -j nixos-fw-accept
  '') (lib.attrValues config.services.imperium.nodeExporter.scrapeSources);

  # llama-swap shells out to nvidia-smi to report VRAM use in its web UI. NixOS
  # systemd units get a minimal PATH, so without this it logs "GPU monitoring
  # not available" and omits that panel. nvidia-smi lives in the driver
  # package's `bin` output, not `out`.
  systemd.services.llama-swap.path = [ config.hardware.nvidia.package.bin ];

  systemd.services.llama-swap.serviceConfig = {
    # Without this every model fails with ENOENT on its --model path. See the
    # hostModelsDir comment above for why a plain path does not work.
    BindReadOnlyPaths = [ "${hostModelsDir}:${sandboxModelsDir}" ];

    # PrivateUsers=true puts the service in a user namespace. If the CUDA
    # backend reports no devices, relax this first, before suspecting the
    # driver -- PrivateDevices is already false upstream for GPU access.
    PrivateUsers = lib.mkDefault true;
  };
}
