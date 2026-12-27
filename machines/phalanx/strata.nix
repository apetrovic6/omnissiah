# Strata -- local inference engines on GPU1, served through llama-swap
# (./llama-swap.nix): Qwen4-35B-A3B, Inkling 2 Mini, Hy4-Flash,
# NemoChonk-Nano and Ling-3.2-Air.
#
# Qwen3.8-Flash-Next was the first model here (2026-10-15, replacing
# llama.cpp: 2x decode, ~10x prefill) and was removed on 2026-12-08 after
# Qwen4 beat it on both coding benchmarks with 2.6-7x fewer tokens. Its
# measurements (route tail skip, v0.2.11 -> v0.2.17) are in git history.
# The GPU-count and huge-page notes below were measured on it and still
# hold for the engine.
#
{ self, ... }: {
  imports = [ self.nixosModules.strata ];

  # Served through llama-swap (./llama-swap.nix) since 2026-11-27: one entry per
  # Strata model, so llama-swap decides what holds GPU1 and asking for one
  # model unloads the other. The paths below are the service's view of
  # ~/models (its BindReadOnlyPaths).
  services.imperium.strata = {
    enable = true;
    dataDir = "/models/strata-data";
    gpu = 1;

    # Qwen3.8-Flash-Next, removed 2026-12-08 (see the top of this file).
    qwen.enable = false;

    # ONLY ONE GPU, AND THAT IS MEASURED, NOT AN OVERSIGHT. The engine config
    # carries "gpu": 1 -- physical card 1, the idle one; card 0 drives DP-2 and is
    # left to niri. The obvious objection is that ~4.8 GB of VRAM on card 0 sits
    # unused, so it was tried properly. Same 31k prompt, cold cache, 2026-10-15:
    #
    #                               prefill      decode    primary cache hit
    #   single GPU (this config)    1340 tok/s   39.5      60.1%
    #   --peer-device, PEER_HOT .45 1582 (+18%)  30.5      53.2%
    #   --peer-device, PEER_HOT .12 1583 (+18%)  28.7      53.3%
    #
    # The second card buys 18% prefill and costs ~25% DECODE. Decode is what an
    # interactive session spends its time on, and prefill is already cheap here
    # because the prefix cache turns a repeat 31k prompt into 5 tokens.
    #
    # The cause is the interconnect, not a tuning mistake. These 3080s have no
    # NVLink and sit on PCIe 4.0 x8 under one bridge, so the engine reports
    # "no P2P: through mapped host memory in FP16" and every peer-resident expert
    # costs a host round trip per token -- worse than the CPU path it replaces.
    # --peer-device also turns off adaptive overlap ("adaptive overlap: off: not
    # with --peer-device").
    #
    # STRATA_PEER_HOT was tested as the fix and is NOT one: dropping it from 0.45
    # to 0.12 moved 1044 hot pairs to the peer instead of 3915, and changed the hit
    # rate by 0.1 points and decode not at all. The cost is the mechanism itself.
    #
    # Also settled: --expert-cache-device1 cannot be used here. Giving the server a
    # GPU LIST makes it infer a layer split and append --layer-split auto, and the
    # engine then refuses ("--expert-cache-remote with a layer split needs a GPU
    # that runs no stage"). Only --peer-device suppresses that split, and the two
    # flags are mutually exclusive.
    #
    # LAYER SPLIT, re-tested 2026-11-21 on v0.2.17 ("gpu": [0, 1],
    # "layer_split": "auto"; not the --peer-device path above). Each card runs
    # a contiguous range of layers with its own expert cache, handing the token
    # over through pinned RAM, so the missing P2P does not matter here. Same 35K
    # benchmark, tail skip 7 on both, two reps:
    #
    #                    prefill (cold)   decode cold / warm
    #   single GPU 1     1120-1130        65.8-68.5 / 69.3-71.0
    #   layer split 0+1    744-807        64.0-84.1 / 73.8-79.8
    #
    # Decode maybe +10% (the two reps alone span 64-84), prefill -30% even with
    # 0.2.16's two-card CPU prefill share on by default, and card 0 -- the
    # display card -- went to 9.2 of 10 GB, leaving the desktop and browsers
    # almost nothing. Not worth it; stays single-GPU.
    #
    # Re-open only with new hardware (a P2P-capable pair) or a prefill-bound
    # workload that does not reuse its prompts.

    # HUGE PAGES: TRIED, REVERTED. The engine logs a 39 GiB expert arena running
    # on 4 KiB pages ("MAP_HUGETLB unavailable ... vm.nr_hugepages=0"), which
    # looks like free performance. It is not, measured 2026-10-15:
    #
    #                          prefill   decode   load+bench wall
    #   baseline               1340      39.5     ~80 s
    #   STRATA_ARENA_THP=1     1334      38.2     351 s
    #
    # The flag works (the log flips to "transparent huge pages requested
    # (MADV_HUGEPAGE)" and AnonHugePages went 15.8 -> 21.1 GiB) but throughput is
    # unchanged within noise, and the engine's own warning is accurate --
    # "compaction would stall the load" turned a ~50 s cold load into ~5 minutes.
    # With idle-unload that penalty is paid every time the model comes back.
    #
    # vm.nr_hugepages is the WRONG fix for the same idea: it would reserve ~40 GiB
    # permanently, which cannot be reclaimed while the model is unloaded and so
    # defeats --idle-unload entirely.

    # INKLING 2 MINI on Strata's own engine (strata-inkling, 0.2.19+), SQ-15
    # pack, replacing the llama.cpp route in ./llama-swap.nix. Measured
    # 2026-11-27, GPU1, 128K ctx, the same 20.6K-token prompt, tok/s:
    #
    #                                         prefill (cold)   decode
    #   llama.cpp, layers 8-17 on GPU, ub256      139.7        26.5-27.3
    #   strata-inkling SQ-15, drafting off        657-730      16.1-16.7
    #   strata-inkling SQ-15, DSpark on           725          11.9-12.0
    #
    # Strata reads 5x faster and writes 1.6x slower. Agent turns are mostly
    # reading, so it wins there: yesterday's 45.5K-read / 3.4K-written pi
    # session is ~4.5 min here against ~7.5 on llama.cpp. The engine keeps
    # 1,555 of 3,072 experts in VRAM and computes the rest on the CPU (its
    # launch probe: CPU 20 ms/token, copying to the card 43 ms).
    #
    # Left off, measured: DSpark (35% of drafts accepted, decode 12 tok/s --
    # Strata's own default is off), 32K context (decode unchanged: the expert
    # pool, not the KV, fills the card) and STRATA_INK_DEC_PCIE_SHARE (no
    # effect; STRATA_INK_EXACT picks the lane).
    # 256K like Qwen (2026-11-28; was 128K). The global KV beyond the first
    # 4K tokens lives in host RAM anyway (~4GB per 128K), so the cost is RAM,
    # and a cold re-read of a full 256K conversation (~6 min at ~700 tok/s).
    inkling = {
      enable = true;
      pack = "SQ-15";
      maxContext = 262144;
      drafting = "off";
    };

    # TENCENT HY4-FLASH (220B, 12B active), SQ-64 pack + 67.6GB Engram, on
    # strata-hy4. Measured 2026-11-28, GPU1, 128K, a 17K-token prompt:
    #
    #   prefill 146-160 tok/s, decode 14.4-18.4 tok/s, ready after 24-71 s
    #   GPU1 9.35GB (5.5GB trunk + 2.6GB hot experts), RAM ~56GB of experts
    #   computed by 16 CPU threads, Engram read from disk via a 664MB cache
    #
    # 7x slower to read and 4x slower to write than Qwen; worth it only if
    # the bigger model's answers are clearly better. DFly2 drafting is left to
    # the engine: it accepts ~0.85 drafts per step but backs off to plain
    # decode most of the time (verify 96-100 ms/step vs 71-73 plain).
    # The conversation cache is what makes it usable for agents: without it,
    # turn 2 re-read 17,007 of 17,007 tokens; with it, 23 (module default).
    # 256K like Qwen and Inkling (2026-11-28). The feared VRAM growth of the KV
    # did not show: a 73K-token pi session sat at 9,389MB on GPU1 against
    # 9,350MB right after load. The cost is a cold read: a full 256K is ~28 min
    # at ~155 tok/s, paid only on a cache miss (first turn, restart).
    hy4 = {
      enable = true;
      pack = "SQ-64";
      maxContext = 262144;
    };

    # MISTRAL 5 NEMOCHONK-NANO-95B-A7B, Ultra pack, on strata-nemochonk.
    # Upstream's planner on GPU1: 3.1 of 42.2 GiB of experts on the card
    # (1,170 hot slots), the rest pinned in RAM, pictures read on the CPU,
    # DMTP5 drafting off. Re-test round on Strata 0.2.44 (engine 0.1.96),
    # 2026-12-27, ~/.herdr/notes/strata-0244-retest, one pass of the coding
    # benchmark (30K-token context) and the Rust set, against the others on
    # the same engine and graders:
    #
    #                      coding        Rust          decode
    #   NemoChonk Ultra    10/10 100%    9/10  90%     56-66 tok/s
    #   Hy4-Flash SQ-64     9/10  96%   10/10 100%     17-22
    #   Inkling SQ-15      19/20  96%   13/20  67%     ~17 (long context)
    #   Qwen4 UD-IQ4_XS    16/20  87%   13/20  67%     ~180
    #
    # Ready after 40 s; the cold 30K-token prompt took ~18 s, later turns
    # re-read ~1.5K tokens. Both sets in 17 min, against 70 for Hy4.
    # The files are in ~/models/nemochonk-nano, not dataDir.
    nemochonk = {
      enable = true;
      dir = "/models/nemochonk-nano";
    };

    # INCLUSIONAI LING-3.2-AIR, SQ-96 pack, on strata-ling32. Upstream's
    # planner on GPU1: tier B, 4.6 GiB of hot experts + the trunk on the
    # card, 76.8 GiB of experts pinned in RAM (ready after ~66 s, ~59 s of it
    # filling the store), pictures read on the CPU, MTP off (a card of 12 GB
    # or less). It pins most of the RAM, so it only fits alone, which
    # llama-swap's one-model-at-a-time swap gives.
    #
    # Thinking on, not upstream's default. Strata 0.2.44 re-test round,
    # 2026-12-27, one pass, same harness as the table above:
    #
    #                    coding        Rust          decode     tokens written
    #   thinking off      7/10  87%    3/10  46%     ~18 tok/s     8.6K
    #   thinking on      10/10 100%   10/10 100%     15-18        86K
    #
    # Off, it answered at once and five Rust answers did not compile. On, it
    # ties Hy4-Flash at about the same speed, and both sets took 91 min.
    # The files are in ~/models/Ling-3.2-Air, not dataDir.
    ling32 = {
      enable = true;
      dir = "/models/Ling-3.2-Air";
      thinking = true;
    };

    # QWEN4-35B-A3B (Unsloth UD-IQ4_XS) on the Qwen4 build of the engine,
    # Strata 0.2.26/0.2.27 (same engine code). Measured 2026-12-04/05, GPU1
    # alone, int8 KV, a 32.6K-token prompt from this repo's .nix files, tok/s:
    #
    #                                   prefill   decode    VRAM expert slots
    #   llama.cpp 1.1.1 (both GPUs)        416       39            -
    #   UD-IQ3_XXS                       3,860   141-155         3,130
    #   UD-IQ4_XS (this)                 3,827   112-124         2,613
    #   UD-Q4_K_XL                       3,542    89-101         1,978
    #   .strata Balanced / Compact         147 / 140   14 / 13  (strata-q4-lite)
    #
    # IQ4_XS is the middle: IQ3_XXS is ~25% faster to write but loses more
    # against the original model (KL 0.034 vs 0.021); XL is closest (0.015) and
    # ~20% slower. --prefill auto, not upstream's 4096 (2,916 tok/s); --spec 3
    # beat 2.
    #
    # 512K, not 256K: the model is natively 1M, and a 462K-token prompt (one
    # needle in this repo's files) was read in 183 s (2,514 tok/s), the needle
    # found, decode 37 tok/s at that depth. The KV past 32K is in pinned RAM
    # (5.2 GiB at 512K); the cost on the card is fewer expert slots (2,370 vs
    # 2,613 at 256K, 1,885 at 1M), so 1M was left out.
    #
    # Against Qwen3.8, on the coding benchmark in
    # ~/.herdr/notes/strata-qwen4-pr7790: 19/20 Python and 16/20 Rust tasks
    # solved against 17 and 14, with 2.6-7x fewer tokens. It replaced Qwen3.8
    # here on 2026-12-08.
    qwen4 = {
      enable = true;
      quant = "UD-IQ4_XS";
      # Shared with llama.cpp's qwen4-35b-q4 entry (./llama-swap.nix).
      unslothDir = "/models/Qwen4-35B-A3B";
      maxContext = 524288;
      # Its own id, apart from enginseer's 256K entry: pi and omp (magos) tie a
      # model id to one contextWindow, like inkling-2-mini-sq-15 vs -sq-10.
      modelName = "qwen4-35b-a3b-ud-iq4_xs-512k";
      # Coding harness, 2026-12-08 (0.1.77): 164 vs 145 tok/s (+13%) on short
      # prompts, 152 vs 139 (+9%) after a 32.6K-token context; tests passed
      # the same (28/30 both; 18/20 vs 17/20).
      drafter = "dflash2";
    };
  };
}
