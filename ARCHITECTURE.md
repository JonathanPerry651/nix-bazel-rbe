# Native Nix ↔ Bazel Integration on Buildbarn RBE

## Architecture

This prototype treats **Nix** as a derivation/package frontend, **Bazel** as the unified top-level action-graph orchestrator, and **Buildbarn** as the single RBE + CAS execution backend on **vanilla GKE** (no privileged pods, no user/mount namespaces, no bind mounts).

```
cache.nixos.org ──(NixSubstitute RBE action)──► bb_storage CAS (__nix_store__/*.nar)
                                                       │
Bazel target ──(bazel_to_nix_store)────────────────────┤
                                                       ▼
Nix .drv ──(NixBuild RBE action)──► bb_worker ──► patched bb_runner
                                                    ├── hydrates __nix_store__/*.nar -> /nix/store (emptyDir, once/pod, singleflight + atomic rename)
                                                    ├── optional unprivileged Landlock LSM per-action isolation (GKE COS 133+, RuntimeDefault)
                                                    └── freezes & captures $out -> __nix_store__/<hash>-<name>.nar + .refs.json
                                                       │
Bazel cc_test / sh_test ◄──(nix_cc_library / nix_binary / nix_cc_toolchain)──┘
```

### Why `.nar` Regular Files Instead of `TreeArtifact`?

Even in Bazel 10 dev (`TreeArtifactValue.java` lines 497–566), `TreeArtifactVisitor` dereferences every symlink inside a `TreeArtifact` **on the Bazel client** (`statIfFound(Symlinks.FOLLOW)`), throwing `child ... is a dangling symbolic link` for cross-derivation Nix symlinks such as `zlib-1.3.1-dev/lib/libz.so -> /nix/store/...-zlib-1.3.1/lib/libz.so.1.3.1` and `gcc-wrapper/bin/ld -> /nix/store/...-binutils-wrapper/bin/ld`.

Transporting each Nix output as a regular `File` artifact (`__nix_store__/<hash>-<name>.nar`):
- Eliminates all dangling-symlink failures on both client and remote execution.
- Shrinks action `input_root` Merkle trees from ~25,000 `FileNode`s (for `gcc-14.2.0` + `glibc-dev` + `linux-headers`) down to 28–30 `FileNode`s.
- Preserves cross-derivation symlinks, executable bits, and determinism byte-for-byte.
- Requires zero Bazel fork/patch.

### Why Shared `emptyDir` + Landlock Instead of User/Mount Namespaces?

Vanilla GKE's containerd AppArmor profile blocks `mount`/`pivot_root` even inside unprivileged user namespaces, and masked `/proc` subtrees trigger `MNT_LOCKED`. Because `/nix/store/<32-char-nix-base32>-<name>` paths are globally immutable:
- Concurrent actions on the same `bb-runner` pod safely share a standard Kubernetes `emptyDir` mounted at `/nix/store` (`privileged: false`, `capabilities.drop: ["ALL"]`).
- `NixStoreResolvingRunner` hydrates each `.nar` **once per pod** under a per-store-name singleflight mutex via atomic `.tmp-*` rename + `0555`/`0444` freeze.
- On GKE **COS Milestone 133+** (`CONFIG_SECURITY_LANDLOCK=y`), `containerd`'s default `seccompProfile: { type: RuntimeDefault }` already permits `landlock_create_ruleset`, `landlock_add_rule`, and `landlock_restrict_self`. Enabling `enforceLandlock: true` restricts each action so it can only see its declared `/nix/store/<hash>-*` inputs and outputs (returning `EACCES` on any sibling cached store path). On older kernels returning `ENOSYS`/`EOPNOTSUPP`, it falls back gracefully.
