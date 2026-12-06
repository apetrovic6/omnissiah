"""HOM-64 review loop, coder side (bundled into our Hermes package by modules/rites/hermes.nix).

Everything is in ``gateway/nixos_review_runtime.py``; this registers its tools and the ``go`` hook in the
profile the review-loop config names, and nowhere else."""


def register(ctx) -> None:
    from gateway import nixos_review_runtime

    nixos_review_runtime.register_plugin(ctx)
