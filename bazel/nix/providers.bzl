"""Providers for native Nix <-> Bazel integration on Buildbarn RBE."""

NixStoreInfo = provider(
    doc = "Represents a realized Nix store path transported as a canonical .nar File artifact.",
    fields = {
        "store_path": "Full logical store path, e.g. /nix/store/<hash>-<name>.",
        "store_name": "Basename of the store path, e.g. <hash>-<name>.",
        "nar": "Regular File artifact containing the canonical nix-archive-1 stream (__nix_store__/<store_name>.nar).",
        "refs": "Regular File artifact containing JSON metadata and pruned runtime references.",
        "transitive_nars": "depset of all transitive __nix_store__/*.nar File artifacts required to hydrate this path.",
        "outputs": "dict mapping output name (e.g. out, dev) to NixStoreInfo (if multi-output).",
    },
)
