# nix-bazel-rbe Prototype

Working prototype of native Nix ↔ Bazel integration executing on **real Buildbarn RBE** (`bb_storage`, `bb_scheduler`, `bb_worker`, and patched `bb_runner`) using real `nixos-24.11` packages from `https://cache.nixos.org`.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the full design rationale.

## Layout

- `bazel/nix/` — Starlark providers, rules (`nix_substitute`, `nix_derivation`, `nix_expr`, `bazel_to_nix_store`, `nix_binary`, `nix_cc_library`, `nix_unresolved_symlink`), Java 27 helpers (`java.bzl`: `nix_bootclasspath`, `bazel_java_binary_to_nix`), and Bzlmod extension (`extensions.bzl`).
- `pkg/nixnar/`, `pkg/nixcache/`, `pkg/nixdrv/` — Go libraries for canonical NAR archive I/O, Ed25519 `.narinfo` verification, and `.drv` ATerm parsing.
- `cmd/nix_substituter/`, `cmd/nix_expr_runner/`, `cmd/nix_extractor/`, `cmd/nix_packer/`, `cmd/nix_drv_exporter/` — CLI tools invoked by Bazel rules (with `nix_expr_runner` executing real upstream `nix-instantiate` from `nix-static 2.35.6+1` fetched from `cache.nixos.org`).
- `patches/bb_remote_execution/nix_store_runner.diff` — Buildbarn `bb_runner` patch adding `NixStoreResolvingRunner` and unprivileged Landlock LSM sandboxing.
- `patches/nix/0001-derivation-export-bazel.patch` — Reference upstream Nix C++ patch for `nix derivation export-bazel` and `builtins.bazelTarget`.
- `nix/nix.lock.json` — Verified 44-package closure (`gcc-wrapper-14.2.0` + `zlib-1.3.1-dev` + `openjdk-headless-27.0.1.1+4` + `nix-static-2.35.6+1`, with `glibc-2.40-66` and `glibc-2.44-94` coexisting in `/nix/store`).
- `demo/` — End-to-end C++ and CLI tests proving:
  - `cache.nixos.org` substitution directly into Buildbarn CAS.
  - `Bazel -> Nix` (`//demo:build_stamp_nix`).
  - Source `.drv` compilation on Buildbarn RBE (`//demo:libnixgreeting_drv`).
  - Pure cross-derivation `symlinkJoin` tree (`//demo:nixgreeting_env_drv`).
  - Generic non-`CcInfo` CLI interop (`//demo:nix_binary_interop_test`).
  - `Nix -> Bazel` `cc_test` (`//demo:rbe_nix_app_test`) verifying via `/proc/self/maps` that `ld-linux`, `libc.so.6`, `libz.so.1`, and `libnixgreeting.so` all load from `/nix/store/...`.
- `demo/java/` — End-to-end Java 27 + Nix expression pipeline (`stamp_plugin` -> `codegen_tool` -> `run_codegen.nix` evaluated via real `nix-instantiate` -> `packaged_result_lib` resources -> `print_packaged_result` stdout + tests).
- `gke/bb-worker-deployment.yaml` — Vanilla GKE unprivileged deployment manifest (`RuntimeDefault` seccomp, shared `emptyDir` at `/nix/store`).
- `configs/buildbarn/` & `scripts/run_e2e_buildbarn_test.sh` — Local 4-daemon Buildbarn RBE cluster harness.

## Running Verification (WSL2 / Linux)

```bash
bazel test //pkg/... @com_github_buildbarn_bb_remote_execution//pkg/runner:runner_test --test_output=all
bash scripts/run_e2e_buildbarn_test.sh
```
