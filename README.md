# nix-bazel-rbe

A working prototype of **native, bidirectional Nix ↔ Bazel integration** executing on **real Buildbarn RBE** (`bb_storage`, `bb_scheduler`, `bb_worker`, and a patched `bb_runner`), designed for **vanilla GKE** (unprivileged pods, no user/mount namespaces, no bind mounts) using real packages from `https://cache.nixos.org`.

- **Bazel** (`9.4.0`) is the top-level entrypoint and single action-graph orchestrator.
- **Nix** (real upstream C++ `nix-instantiate` from `nix-static-2.35.6+1`, plus `cache.nixos.org` binary cache substitution) supplies derivations, toolchains, and package closures.
- **Buildbarn** is the single RBE + CAS backend for both Nix and Bazel actions.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the concise design summary.

---

## End-to-End Architecture

```text
                        ┌────────────────────────────────────┐
                        │          Bazel 9.4.0 Client        │
                        │  (zero Bazel fork / zero patches)  │
                        └─────────────────┬──────────────────┘
                                          │ REAPI v2 (gRPC)
                                          ▼
  cache.nixos.org ──(NixSubstitute)──► bb_storage CAS (__nix_store__/*.nar)
                                          │
  Bazel targets ──(bazel_to_nix_store)────┤
                ──(bazel_java_binary_to_nix)
                                          ▼
  Nix .drv / .nix ──(NixBuild / NixExprBuild)──► bb_scheduler ──► bb_worker
                                                                      │
                                                                      ▼
                                                     patched bb_runner
                                                     (NixStoreResolvingRunner)
                                                       ├── 1. Hydrates __nix_store__/*.nar -> /nix/store
                                                       │      (shared emptyDir, once/pod, singleflight mutex,
                                                       │       atomic .tmp rename, 0555/0444 freeze)
                                                       ├── 2. Optional unprivileged Landlock LSM isolation
                                                       │      (GKE COS 133+, seccomp RuntimeDefault)
                                                       ├── 3. Executes builder (e.g. Nix bash, gcc, or real
                                                       │      nix-instantiate -> ATerm .drv -> drv.Builder)
                                                       └── 4. Captures $out -> __nix_store__/<hash>-<name>.nar
                                                              + .refs.json (runtime reference scan)
                                                                      │
  Bazel rules_cc / rules_java / sh_test ◄──(nix_cc_library / nix_binary / nix_expr outs / toolchains)──┘
```

### Data Flow Directionality

1. **`cache.nixos.org` → Buildbarn CAS → Bazel**: `nix_substitute` runs as an RBE action, downloads `.nar.xz` or `.nar.zst`, verifies the Ed25519 `.narinfo` signature, compressed `FileHash`, and uncompressed `NarHash`, and stores the canonical `.nar` plus `.refs.json` directly in Buildbarn CAS.
2. **Bazel → Nix**: `bazel_to_nix_store` and `bazel_java_binary_to_nix` invoke `cmd/nix_packer` to pack Bazel outputs (and optional cross-store symlinks) into canonical `__nix_store__/<hash>-<name>.nar` artifacts consumable by `nix_derivation` and `nix_expr`.
3. **Nix → Nix (real upstream evaluation)**: `nix_expr` invokes `cmd/nix_expr_runner`, which runs real upstream C++ `nix-instantiate` (`nix-static-x86_64-unknown-linux-musl-2.35.6+1`) against an ephemeral `local?root=<tmp>` store, parses the emitted ATerm `.drv` via `pkg/nixdrv`, and executes `drv.Builder` with `drv.Args` and `drv.Env`.
4. **Nix → Bazel**:
   - `nix_cc_library` exposes Nix C/C++ derivations (including split `dev` outputs and cross-derivation `symlinkJoin` trees) as native `CcInfo` providers.
   - `nix_binary` exposes any executable inside a Nix store path to generic Bazel rules/tests without language-specific providers.
   - `nix_expr(outs = [...])` invokes `cmd/nix_extractor` to pull declared files back out of `$out`'s `.nar` as regular Bazel `File` artifacts (e.g. for `java_library(resources = [...])`).
   - `nix_substitute`, `nix_alias`, `nix_derivation`, `bazel_to_nix_store`, `bazel_java_binary_to_nix`, and `nix_expr` all propagate transitive `.nar` `runfiles` in `DefaultInfo` and emit `platform_common.TemplateVariableInfo` (`NIX_STORE_PATH_<TARGET_NAME>`).

---

## Key Technical Problems Solved

### 1. Dangling Cross-Derivation Symlinks in Bazel 9 & 10

Nix packages are full of cross-derivation symlinks (e.g., `zlib-1.3.1-dev/lib/libz.so -> /nix/store/...-zlib-1.3.1/lib/libz.so.1.3.1`, `gcc-wrapper/bin/ld -> /nix/store/...-binutils-wrapper/bin/ld`, and `symlinkJoin` environments that are 100% symlinks).

In both **Bazel 9 and Bazel 10 dev** (`TreeArtifactValue.java` lines 497–566, `RemoteExecutionService.java` lines 1538–1551, `MerkleTreeComputer.java` lines 669–713), Bazel runs `TreeArtifactValue.visitTree()` **on the client** (`statIfFound(Symlinks.FOLLOW)`) and aborts even under `--remote_download_minimal` if a `TreeArtifact` contains symlinks into `/nix/store`.

Transporting every Nix output as a regular `File` artifact under `__nix_store__/<hash>-<name>.nar`:
- Completely bypasses `TreeArtifact` symlink validation (zero Bazel fork or patch required).
- Preserves arbitrary cross-derivation symlinks, executable bits, and canonical determinism byte-for-byte.
- Shrinks action `input_root` Merkle trees from **~25,000 `FileNode`s** (for `gcc-14.2.0` + `glibc-dev` + `linux-headers`) down to **~28–30 `FileNode`s**.

### 2. Running on Vanilla GKE Without User/Mount Namespaces or Bind Mounts

Vanilla GKE's containerd AppArmor profile blocks `mount`/`pivot_root` inside unprivileged user namespaces, and masked `/proc` subtrees trigger `MNT_LOCKED`. Because `/nix/store/<32-char-nix-base32>-<name>` paths are globally immutable:

- Concurrent actions on the same `bb-runner` pod share a plain Kubernetes `emptyDir` mounted at `/nix/store` (`privileged: false`, `capabilities.drop: ["ALL"]`).
- `NixStoreResolvingRunner` (`patches/bb_remote_execution/nix_store_runner.diff`) hydrates each `.nar` **once per pod** under a per-store-name singleflight lock using atomic `.tmp-*` rename + `0555`/`0444` freeze.
- After running an action with `BAZEL_NIX_DRV_OUTPUTS`, `bb_runner` freezes the newly created `/nix/store/<hash>-<name>` output and captures it back to `__nix_store__/<hash>-<name>.nar` + `.refs.json`.
- On **GKE COS Milestone 133+** (`CONFIG_SECURITY_LANDLOCK=y`), `containerd`'s `seccompProfile: { type: RuntimeDefault }` already permits unprivileged **Landlock LSM** (`landlock_create_ruleset`, `landlock_add_rule`, `landlock_restrict_self`). When enabled, each action can only access its declared `/nix/store/<hash>-*` inputs and outputs (returning `EACCES` for any sibling cached store path). On older kernels returning `ENOSYS`/`EOPNOTSUPP`, it falls back gracefully.

### 3. Deterministic Store-Path Hashing & Substitutions (Zero Hardcoded Hashes)

Hardcoding fake hashes (`9999...`, `8888...`) or upstream `/nix/store/<hash>-...` strings inside `BUILD.bazel` or test scripts breaks whenever an upstream lockfile ticks. This repo provides two built-in mechanisms in [bazel/nix/hash.bzl](bazel/nix/hash.bzl):

- **Pure-Starlark Nix-base32 store-path hashing (`compute_nix_store_path`)**: Implements FIPS 180-4 SHA-256 + Nix's 20-byte XOR fold (`compressHash(digest, 20)`) + reverse-order Nix base32 (`0123456789abcdfghijklmnpqrsvwxyz`, matching `pkg/nixnar/nar.go`). When `store_path` is omitted on `nix_derivation`, `bazel_to_nix_store`, `bazel_java_binary_to_nix`, or `nix_expr`, the rule computes `/nix/store/<32-char-hash>-<name>` deterministically from the target label, `store_name`, builder/args/env/srcs, and sorted dependency `NixStoreInfo.store_path`s.
- **Built-in substitutions**:
  - `$(nix_store_path <label>)` inside `nix_derivation` (`builder`, `builder_args`, `env`) and `bazel_to_nix_store` (`symlinks`), resolving relative (`:build_stamp_nix`), absolute (`//pkg:target`), and apparent/canonical Bzlmod repo labels (`@nix_nixpkgs//:zlib_dev_drv`).
  - `platform_common.TemplateVariableInfo` (`$(NIX_STORE_PATH_<TARGET_NAME>)`) emitted by all Nix rules and `nix_alias` targets so standard Bazel rules (`sh_test`, `java_test`, `genrule`) can consume dynamic store paths via `toolchains = [...]`.

**Proven in practice:** Switching `openjdk-headless-27.0.1.1+4` in `scripts/fetch_lock.py` + `nix/nix.lock.json` from an `aarch64-linux` store path (`s6fgx9l9...`) to the `x86_64-linux` store path (`8qsf69rh...`) required **zero edits** to `bazel/nix/*.bzl`, `demo/BUILD.bazel`, `demo/java/BUILD.bazel`, `JavaNixInteropTest.java`, or `run_final_binary_test.sh`.

### 4. Real Upstream Nix Evaluation (No Custom Evaluator)

There is **no custom Nix language evaluator** in this repo. `nix_expr` delegates evaluation directly to upstream C++ `nix-instantiate` from `nix-static-x86_64-unknown-linux-musl-2.35.6+1` (fetched and verified from `cache.nixos.org`). `cmd/nix_expr_runner` passes every declared `drvs` dependency via `--argstr`, evaluates the `.nix` file into an ephemeral `local?root=<tmp>` store (never mutating host `/nix`), parses the resulting ATerm `.drv`, and executes `drv.Builder`.

### 5. Verified `cache.nixos.org` Substitution

`cmd/nix_substituter` supports both `.nar.xz` and `.nar.zst` (`github.com/klauspost/compress/zstd`) streams and verifies:
1. Ed25519 signature against `cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=`.
2. Compressed `FileHash` (`sha256:<nix-base32>`).
3. Uncompressed `NarHash` (`sha256:<nix-base32>`).

### 6. Coexisting Nixpkgs Closures & Native Bazel Toolchains

[nix/nix.lock.json](nix/nix.lock.json) pins **44 packages** from `cache.nixos.org` whose closures coexist cleanly inside `/nix/store`:
- **`gcc-wrapper-14.2.0` + `zlib-1.3.1-dev`** (`glibc-2.40-66`)
- **`openjdk-headless-27.0.1.1+4` (`x86_64-linux`)** (`glibc-2.44-94`)
- **`nix-static-x86_64-unknown-linux-musl-2.35.6+1`** (static musl)

Integration details:
- **Bootstrap cycle avoidance**: All Go CLI tools build with `pure = "on"`, and `@nix_nixpkgs//:cc_toolchain` is constrained to `@nix_bazel_rbe//bazel/nix:glibc_2_40_nix` (with `--platforms=//bazel/nix:linux_x86_64_nix --extra_execution_platforms=@platforms//host:host,//bazel/nix:linux_x86_64_nix`).
- **`rules_cc`**: `nix_cc_library` passes absolute `/nix/store/<hash>-<name>/include` directly via `system_includes` (matching `cxx_builtin_include_directories = ["/nix/store"]`) so GCC `.d` depfile inclusion checks pass without symlink indirection, while carrying transitive `.nar`s in `headers`, `additional_inputs`, and `runfiles`.
- **`rules_java` (JDK 27)**: `rules_java` forbids `srcs` when `java_runtime.java_home` is absolute. `@nix_nixpkgs//:nix_jdk27_runtime` creates workspace-relative `jdk27_home/bin/{java,javac,jar}` wrappers plus `nix_unresolved_symlink` nodes for `release`, `lib`, and `conf`, sets `java = "jdk27_home/bin/java"`, uses `VANILLA_TOOLCHAIN_CONFIGURATION | PREBUILT_TOOLCHAIN_CONFIGURATION` with `misc = ["-g", "-parameters"]` and `forcibly_disable_header_compilation = True`, and extracts a JDK 27 bootclasspath jar via `nix_bootclasspath`.

---

## Repository Layout

| Path | Description |
| --- | --- |
| `bazel/nix/` | Starlark core: `providers.bzl` (`NixStoreInfo`), `hash.bzl` (SHA-256 + Nix base32 + `$(nix_store_path ...)`), `rules.bzl` (`nix_substitute`, `nix_alias`, `nix_derivation`, `bazel_to_nix_store`, `nix_expr`, `nix_binary`, `nix_cc_library`, `nix_unresolved_symlink`), `java.bzl` (`nix_bootclasspath`, `bazel_java_binary_to_nix`), `extensions.bzl` (Bzlmod `@nix_nixpkgs` generator), `BUILD.bazel` (`glibc_2_40_nix`, `linux_x86_64_nix`). |
| `pkg/nixnar/` | Canonical `nix-archive-1` reader/writer preserving arbitrary symlinks, `FreezeTree`, `ScanReferences`, `EncodeNixBase32`. |
| `pkg/nixcache/` | `.narinfo` parser and Ed25519 signature verifier. |
| `pkg/nixdrv/` | Nix ATerm `.drv` parser and lockfile schema. |
| `cmd/nix_substituter/` | RBE action fetching & verifying `.nar.xz` / `.nar.zst` from `cache.nixos.org` into Buildbarn CAS. |
| `cmd/nix_packer/` | Packs Bazel artifacts + cross-store symlinks into `.nar` + `.refs.json`. |
| `cmd/nix_expr_runner/` | Runs real upstream `nix-instantiate` on an ephemeral store, parses the ATerm `.drv`, and executes `drv.Builder`. |
| `cmd/nix_extractor/` | Extracts declared `outs` files from a `.nar` back to regular Bazel `File` artifacts. |
| `cmd/nix_drv_exporter/` | Helper CLI for resolving `cache.nixos.org` closures. |
| `patches/bb_remote_execution/` | `nix_store_runner.diff` applied via `git_override` in `MODULE.bazel`: adds `NixStoreConfiguration`, `NixStoreResolvingRunner`, singleflight NAR hydration, `BAZEL_NIX_DRV_OUTPUTS` capture, and unprivileged Landlock LSM sandboxing to `bb_runner`. |
| `patches/nix/` | Reference upstream Nix C++ patch (`0001-derivation-export-bazel.patch`) for `nix derivation export-bazel`. |
| `nix/nix.lock.json` | Verified 44-package `cache.nixos.org` closure lockfile. |
| `demo/` | C++ & CLI E2E demo (`build_stamp_nix` → `libnixgreeting_drv` → pure symlinkJoin `nixgreeting_env_drv` → `nix_binary_interop_test` & `rbe_nix_app_test`). |
| `demo/java/` | Java 27 + real `.nix` E2E demo (`stamp_plugin` → `codegen_tool` → `codegen_tool_nix` → `run_codegen.nix` → `packaged_result_lib` → `print_packaged_result` → `java_nix_interop_test` & `run_final_binary_test`). |
| `configs/buildbarn/` | 4-daemon local Buildbarn cluster configs (`storage`, `scheduler`, `worker`, `runner`). |
| `gke/` | Vanilla GKE unprivileged deployment manifest (`bb-worker-deployment.yaml`, `seccomp-landlock.json`). |
| `scripts/` | `fetch_lock.py`, `gen_bb_patch.py`, and `run_e2e_buildbarn_test.sh`. |

---

## Verified Live Buildbarn RBE End-to-End Results

All unit tests and all **4/4 E2E tests** execute and pass remotely on the 4-daemon Buildbarn RBE cluster:

### Unit Tests
```text
//pkg/nixcache:nixcache_test                                    PASSED
//pkg/nixdrv:nixdrv_test                                        PASSED
//pkg/nixnar:nixnar_test                                        PASSED
@com_github_buildbarn_bb_remote_execution//pkg/runner:runner_test PASSED
```

### C++ & Cross-Derivation Symlink E2E (`//demo/...`)
- **`//demo:nix_binary_interop_test`** (`PASSED` remotely on Buildbarn RBE):
  ```text
  nix_uname -s => Linux
  libz.so -> /nix/store/b6mjyiadysqlh7nps52faznnqmp32604-zlib-1.3.1/lib/libz.so
  PASS: generic nix_binary and symlinkJoin cross-derivation symlinks verified!
  ```
- **`//demo:rbe_nix_app_test`** (`PASSED` remotely on Buildbarn RBE):
  ```text
  stamp=bazel->nix->bb-rbe-ok
  zlibVersion=1.3.1
  maps: ld=1 libc=1 libz=1 libnixgreeting=1 host_leak=0
  PASS: entire runtime closure resolved from /nix/store on Buildbarn RBE!
  ```
  Verifies via `/proc/self/maps` that `ld-linux`, `libc.so.6`, `libz.so.1`, and `libnixgreeting.so` all load strictly from `/nix/store/...` with zero host library leakage.

### Java 27 + Real Nix Expression E2E (`//demo/java/...`)

Pipeline: `java_plugin` (`stamp_plugin`) → `java_binary` (`codegen_tool`) → `bazel_java_binary_to_nix` (`codegen_tool_nix`) → real `.nix` expression (`run_codegen.nix` evaluated via upstream `nix-instantiate`) → `java_library` (`packaged_result_lib` with classpath `resources`) → `java_binary` (`print_packaged_result` printing to `stdout`).

- **`//demo/java:java_nix_interop_test`** & **`//demo/java:run_final_binary_test`** (`PASSED` remotely on Buildbarn RBE):
  ```text
  === Packaged Nix Resource Output ===
  stamp.value=bazel-java-plugin->nix-expr->bazel-resources->stdout
  processor.jdk.feature=27
  processor.jdk.version=27.0.1.1+4
  processor.latest.source=RELEASE_27
  codegen.runtime.feature=27
  codegen.runtime.version=27.0.1.1+4
  codegen.java.home=/nix/store/8qsf69rhrlc7vdywdmrdyhlbiar44zap-openjdk-headless-27.0.1.1+4/lib/openjdk
  codegen.greeting=hello-from-nix-derivation
  nix.derivation.out=/nix/store/j78rlqa2s5y6i45xnsqfkwky5dhf125x-java-nix-realized-resource
  nix.jdk.store_path=/nix/store/8qsf69rhrlc7vdywdmrdyhlbiar44zap-openjdk-headless-27.0.1.1+4
  final.runtime.feature=27
  final.runtime.version=27.0.1.1+4
  final.java.home=/nix/store/8qsf69rhrlc7vdywdmrdyhlbiar44zap-openjdk-headless-27.0.1.1+4/lib/openjdk
  PASS: java_plugin -> java_binary -> nix_expr -> java_library(resources) -> java_binary(stdout) verified on JDK 27!
  ```

---

## Running Locally (Linux / WSL2)

Prerequisites: Linux x86_64 (or WSL2 Ubuntu), internet access to `https://cache.nixos.org`, and a Bazel-capable environment (`.bazelversion` pins `9.4.0`). The harness never mutates host `/nix` — it runs Buildbarn in an unprivileged `unshare -Urm` rootfs with a simulated `emptyDir` at `/nix/store`.

```bash
# 1. Run Go library & patched bb_runner unit tests
bazel test //pkg/... @com_github_buildbarn_bb_remote_execution//pkg/runner:runner_test --test_output=all

# 2. Boot the 4-daemon Buildbarn cluster and run all 4 C++ & Java 27 E2E tests remotely
bash scripts/run_e2e_buildbarn_test.sh
```

> **Note:** `scripts/run_e2e_buildbarn_test.sh` stages Buildbarn's ephemeral state under `/var/tmp` (real disk) rather than `/tmp` (often a small `tmpfs` on WSL2) because `openjdk-headless-27.0.1.1+4` unpacks to ~702 MiB.

### Regenerating the Nix Lockfile

```bash
python3 scripts/fetch_lock.py
```

---

## Vanilla GKE Deployment Notes

See [gke/bb-worker-deployment.yaml](gke/bb-worker-deployment.yaml) and [gke/seccomp-landlock.json](gke/seccomp-landlock.json):

- `securityContext`: `privileged: false`, `allowPrivilegeEscalation: false`, `capabilities.drop: ["ALL"]`, `seccompProfile: { type: RuntimeDefault }`.
- Shared `emptyDir` volume mounted at `/nix/store` across `bb-runner` worker threads.
- Landlock LSM isolation requires GKE **COS Milestone 133+** (`CONFIG_SECURITY_LANDLOCK=y`); older kernels gracefully skip Landlock while keeping atomic singleflight hydration.

---

## Prototype Boundaries & Next Steps for Production

- **Automatic derivation graph import**: Wire the reference Nix patch in [patches/nix/0001-derivation-export-bazel.patch](patches/nix/0001-derivation-export-bazel.patch) (`nix derivation export-bazel` / `builtins.bazelTarget`) into a Bazel repository rule to replace the manually curated `ROOTS` list in `scripts/fetch_lock.py`.
- **Store-path hash parity with Nix CA derivations**: `bazel/nix/hash.bzl` uses a deterministic `nix-bazel-v1` fingerprint (valid 32-char Nix base32). Aligning it with Nix's content-addressed / input-addressed `.drv` hash scheme enables transparent binary-cache sharing between standalone Nix and Bazel builds.
- **Substitution resilience**: Add HTTP/1.1 fallback + retry/backoff and single-flight deduplication in `cmd/nix_substituter` for very large `.nar.zst` downloads (e.g., OpenJDK ~484 MB compressed).
- **Multi-output derivations**: Extend `NixStoreInfo.outputs` and `BAZEL_NIX_DRV_OUTPUTS` to support arbitrary named outputs (`out`, `dev`, `lib`, `doc`) from a single `nix_derivation` or `nix_expr`.
- **Persistent RBE substitution queue**: Tag `requires-network` actions onto a dedicated Buildbarn worker pool with egress access so general build workers can run fully air-gapped.

---

## Addendum: Overriding Upstream Derivations & Transitive Rebuilds

Yes — this architecture cleanly supports patching a root upstream package inside the framework so that every transitive consumer picks up the patch and automatically cache-misses on `cache.nixos.org`.

### What Works Today vs. Where the Prototype Stops

- **Downstream Bazel & custom Nix targets (`nix_derivation`, `nix_expr`, `cc_*`, `java_*`):** Already pick up overrides automatically. Because `$(nix_store_path ...)` and [bazel/nix/hash.bzl](bazel/nix/hash.bzl) hash every dependency's `NixStoreInfo.store_path`, replacing a target immediately propagates new store paths through everything built by Bazel or `nix_derivation` / `nix_expr`.
- **Pre-built upstream `cache.nixos.org` packages (`nix_substitute`):** Do **not** rebuild automatically yet. Today [nix/nix.lock.json](nix/nix.lock.json) locks only pre-built binary outputs (`.narinfo`), not the underlying `.drv` build recipes. A pre-built `gcc-14.2.0` binary from `cache.nixos.org` already has the upstream `/nix/store/<old-hash>-zlib-1.3.1` baked into its ELF `RPATH`, so swapping `zlib` in Bazel alone will not recompile `gcc`.

### How Full Transitive Overrides Work in This Framework

Because `bb_runner` already realizes arbitrary derivations on Buildbarn RBE and transports outputs as `__nix_store__/*.nar`, **zero changes are needed to Buildbarn's core design or Bazel**. Closing the loop only requires feeding Nix's `.drv` graph into [bazel/nix/extensions.bzl](bazel/nix/extensions.bzl):

1. **Declare the patch as a Nix overlay (or pass a Bazel target in):**
   - For a Nix-side patch: use a standard `nixpkgs` overlay (`final: prev: { zlib = prev.zlib.overrideAttrs (old: { patches = old.patches ++ [ ./fix.patch ]; }); }`).
   - For a Bazel-built replacement: pack it with `bazel_to_nix_store` and pass its computed `/nix/store/<hash>-...` path into the overlay (or via `builtins.bazelTarget` in [patches/nix/0001-derivation-export-bazel.patch](patches/nix/0001-derivation-export-bazel.patch)).
2. **Export the evaluated `.drv` DAG (not just `.narinfo`s):**
   - Real `nix-instantiate` (or `nix derivation export-bazel`) evaluates the overlay and produces the full transitive `.drv` graph.
   - Packages **outside** the reverse-dependency cone of the patched root keep their exact upstream store path → **cache-hit** on `cache.nixos.org`.
   - Packages **inside** the reverse-dependency cone get new input-addressed store path hashes → **cache-miss** on `cache.nixos.org`.
3. **Emit `nix_substitute` vs. `nix_derivation` per `.drv` node in `@nix_nixpkgs`:**
   - During lock/export (or inside a unified `nix_realize` rule), check `https://cache.nixos.org/<hash>.narinfo`:
     - **Hit:** emit `nix_substitute` (downloads verified `.nar` directly into Buildbarn CAS).
     - **Miss:** emit `nix_derivation` using the exact `builder`, `args`, `env`, `inputDrvs`, and `inputSrcs` from the ATerm `.drv` (already parsed by [pkg/nixdrv/drv.go](pkg/nixdrv/drv.go)).
   - Buildbarn RBE compiles the entire affected transitive cone in parallel, caches every intermediate `.nar` in `bb_storage` CAS, and feeds the patched outputs transparently into Bazel targets.

### Practical Caveats

- **Blast radius:** Overriding a mid-graph package (e.g. `zlib`, `openssl`, `libpng`) only rebuilds its reverse-dependency cone on RBE. Overriding a deep `stdenv` root (e.g. `glibc` or `bash`) triggers a mass rebuild of hundreds of derivations — Buildbarn RBE parallelizes this well, and for ABI-compatible hotfixes Nix's `pkgs.replaceDependency` (grafting) works as a single `nix_derivation` escape hatch.
- **Fixed-output derivations (FODs):** Upstream source tarballs (`fetchurl` / `fetchFromGitHub`) require `requires-network` (like `nix_substitute`) or a mirrored source cache, since they are content-addressed by output hash rather than inputs.
- **Multi-output `.drv`s:** Real `nixpkgs` `.drv`s frequently produce multiple outputs (`out`, `dev`, `lib`, `man`). Supporting full `nixpkgs` rebuilds from `.drv`s requires extending `BAZEL_NIX_DRV_OUTPUTS` and `NixStoreInfo.outputs` from a single `out` to N named outputs per action (a small extension to [patches/bb_remote_execution/nix_store_runner.diff](patches/bb_remote_execution/nix_store_runner.diff) and [bazel/nix/rules.bzl](bazel/nix/rules.bzl)).
