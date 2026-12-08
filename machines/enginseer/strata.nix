# Inkling 2 Mini on Strata's own engine (strata-inkling) and Qwen4-35B-A3B,
# served through llama-swap (./llama-swap.nix) beside the Qwen3.6 llama.cpp
# entry. Qwen3.8 on Strata stays off here: its Coder pack was never prepared.
#
# SQ-10 because Strata sizes it for "4-8 GiB hybrid cards", and this laptop's
# RTX 4070 is 8 GB. SQ-15 is the 12-16 GiB pack.
#
# SPEED ON THIS LAPTOP IS NOT MEASURED YET. For scale only, phalanx runs SQ-15
# on a 10 GB 3080: prefill 657-730 tok/s, decode 16-17 tok/s (see
# ../phalanx/strata.nix). Do not read those as predictions for this machine.
{ self, ... }: {
  imports = [ self.nixosModules.strata ];

  # dataDir is the service's view of ~/models (BindReadOnlyPaths in
  # ./llama-swap.nix).
  services.imperium.strata = {
    enable = true;
    dataDir = "/models/strata-data";
    gpu = 0;
    qwen.enable = false;
    inkling = {
      enable = true;
      pack = "SQ-10";
      maxContext = 262144;
      drafting = "off";
    };

    # QWEN4-35B-A3B (Unsloth UD-IQ4_XS), measured here 2026-12-05 with the same
    # 32.6K-token prompt as phalanx, 256K, int8 KV, tok/s:
    #
    #                 prefill   decode   VRAM expert slots
    #   UD-IQ3_XXS     2,162    71-76        1,652
    #   UD-IQ4_XS      2,113    74-81        1,411
    #
    # On 8 GB the cache holds ~15% of the experts either way, so the smaller
    # quant buys no speed and IQ4_XS keeps the better quality. RAM is the real
    # limit with 32 GB: 4.4 GB left available while it ran (desktop up), zram
    # under 1 GB, no disk swap. The card sat at 7.3 of 8 GB.
    qwen4 = {
      enable = true;
      quant = "UD-IQ4_XS";
      unslothDir = "/models/Qwen4-35B-A3B";
      maxContext = 262144;
      # Coding harness after a 32.6K-token context, 2026-12-08 (0.1.77): 102
      # vs 84 tok/s (+21%); the drafter's smaller footprint lifts the expert
      # cache from 1,405 to 1,630 slots on this 8 GB card. 18/20 vs 17/20 passed.
      drafter = "dflash2";
    };
  };
}
