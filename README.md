# Compiler Toolchain (`call-me-sensei-app/compiler-toolchain`)

Unified build, packaging, versioning, and distribution repo for our four high-performance, upstream-tracked open-source runtime and compiler forks — built for **Angelo** and **UE 5.9**, and usable by any Python, C++, or mobile graphics developer.

Instead of rebuilding LLVM/Clang, LLD, SPIRV-Tools, SPIRV-Cross, and CPython on every developer laptop or CI runner, `compiler-toolchain` pins exact tested commits in [`toolchain.json`](toolchain.json), builds verified prebuilt tarballs via GitHub Actions, and installs them in seconds via [`scripts/install.sh`](scripts/install.sh).

---

## Included Forks (Pinned in `toolchain.json`)

| Component | Upstream-Tracked Fork | Default Branch | Key Verified Gains (Idle Apple M5 Max, 18-core) |
| :--- | :--- | :--- | :--- |
| **LLVM / Clang / LLD** | [call-me-sensei-app/llvm-project](https://github.com/call-me-sensei-app/llvm-project) | `angelo/main` | **+30.9%** C++20 runtime (`1.75×` ECS/skinning, `1.62×` virtual ticks, `+2.8%` BVH diamond-store folding, strict IEEE-754), **`1.42×`** faster C++20 compilation (balanced PGO + ThinLTO + Ext-TSP), **`1.50–1.65×`** faster Mach-O linking (**-38.4%** peak RAM), **`2.59×`** faster `-gz=zstd` debug compression (**-36.3%** DWARF size), **-15.3%** Android ARM64 `.so` size |
| **SPIRV-Tools** | [call-me-sensei-app/SPIRV-Tools](https://github.com/call-me-sensei-app/SPIRV-Tools) | `angelo/main` | **-22.5%** mobile GPU register pressure (skinning live scalars **-40.9%**), **-35.5%** ALU/mem/branch ops, **-9.7%** iPhone Metal `.air` bytecode, **`1.11×`** faster `spirv-opt` (PGO + ThinLTO) |
| **SPIRV-Cross** | [call-me-sensei-app/SPIRV-Cross](https://github.com/call-me-sensei-app/SPIRV-Cross) | `angelo/main` | **`1.68×`** faster Metal (MSL) emission with dense O(1) `ParsedIR`/containers and fast float/string formatting (100% bit-exact parity across MSL/GLSL/HLSL/Reflect) |
| **CPython 3.13** | [call-me-sensei-app/cpython](https://github.com/call-me-sensei-app/cpython) | `angelo/3.13` | 100% `cp313` ABI-compatible (`1,679/1,679` symbols): **`6.59×`** regex (`~11.5×` vs stock), **`5.91×`** `str.find/count`, **`4.46×`** `float.__repr__` (Schubfach), **`3.01×`** `json.dumps` (`~4.4–10.4×` vs stock), **`2.22×`** `float()` (Eisel-Lemire), **`1.57×`/`1.34×`** `zlib` (`libdeflate 1.27`), **`1.43×`** short-key `json.loads`, `PYTHONSEALEDBYTECODE=1` |

---

## Quick Install (Dev Machines & CI)

Install all components (or any subset) from a published GitHub Release with automatic SHA-256 verification:

```bash
# Install all components (e.g. for Angelo) into ~/.compiler-toolchain
./scripts/install.sh --version latest --components llvm,shaders,cpython --prefix ~/.compiler-toolchain
source ~/.compiler-toolchain/env.sh

# Or install only C++ + shaders (e.g. for UE 5.9 / mobile CI):
./scripts/install.sh --version latest --components llvm,shaders --prefix "$RUNNER_TEMP/compiler-toolchain"
```

Or run directly via `curl` in CI without cloning this repo:
```bash
curl -fsSL https://raw.githubusercontent.com/call-me-sensei-app/compiler-toolchain/main/scripts/install.sh \
  | bash -s -- --version latest --components llvm,shaders --prefix "$HOME/.compiler-toolchain"
```

---

## Integration Guides

- **UE 5.9 Integration (Android NDK overlay, Linux toolchain, macOS/iOS `ld64.lld`, Shader SDK / DDC):** see [`docs/UE5_INTEGRATION.md`](docs/UE5_INTEGRATION.md)
- **Angelo Integration (CPython 3.13 drop-in, C++20 Clang/LLD flags, SPIR-V shader cooking):** see [`docs/ANGELO_INTEGRATION.md`](docs/ANGELO_INTEGRATION.md)

### Android NDK Overlay One-Liner (Zero UE Source Changes)
Non-destructively creates an Android NDK copy/symlink overlay that swaps in Angelo’s Clang 24 + `ld.lld` while preserving the NDK’s Android sysroot, `libc++`, and target `compiler-rt` runtime libraries:

```bash
./scripts/overlay-android-ndk.sh \
  --base-ndk "$ANDROID_HOME/ndk/27.2.12479018" \
  --llvm "$HOME/.compiler-toolchain/llvm" \
  --output "$HOME/android-ndk-custom" \
  --symlink

export NDKROOT="$HOME/android-ndk-custom"
export ANDROID_NDK_ROOT="$HOME/android-ndk-custom"
```

---

## Building Locally from Pinned Sources

Each script reads its exact pinned commit from [`toolchain.json`](toolchain.json), runs end-to-end smoke checks, and emits verified `.tar.gz` tarballs + `SHA256SUMS.txt` into `dist/`:

```bash
# Build everything with PGO + ThinLTO + static Zstd enabled by default (macOS arm64 or Linux x86_64)
./scripts/build-all.sh --ccache

# Or build individual components:
./scripts/build-shaders.sh --pgo --lto --ccache          # spirv-opt/val/as/dis + spirv-cross + static SDK libs & headers
./scripts/build-cpython.sh                                # ~10 min: PGO + ThinLTO + zlib-ng + OpenSSL 3.5.6 + sealed bytecode
./scripts/build-llvm.sh --pgo --lto --zstd on --ccache    # Balanced-PGO + ThinLTO + static Zstd Clang 24 + LLD + binutils
```

Local checkouts can be passed directly (skipping fresh clones) via `--src-dir` / `--spirv-tools-dir` / `--spirv-cross-dir` or environment variables (`TOOLCHAIN_LOCAL_LLVM_DIR`, `TOOLCHAIN_LOCAL_SPIRV_TOOLS_DIR`, `TOOLCHAIN_LOCAL_SPIRV_CROSS_DIR`, `TOOLCHAIN_LOCAL_CPYTHON_DIR`).

---

## Releasing & Syncing Upstream Fixes

1. Rebase the individual fork(s) (`llvm-project`, `SPIRV-Tools`, `SPIRV-Cross`, or `cpython`) onto upstream `main` / `3.13` and run their test gates.
2. Update the pinned commit SHA(s) and `version` in [`toolchain.json`](toolchain.json).
3. Commit and push a release tag (e.g. `git tag v2026.12.5 && git push origin v2026.12.5`) — GitHub Actions builds macOS arm64 and Linux x86_64 tarballs, verifies smoke tests, generates `SHA256SUMS.txt` + `release-manifest.json`, and publishes the GitHub Release automatically so `--version latest` resolves to it.
4. **Always update both `call-me-sensei-app/unreal-engine` and `angelo` whenever a new release tag is cut** (rebuild/sync `libAngeloSpirvOpt`, refresh any pinned toolchain versions/CI caches, and verify downstream builds) — otherwise downstream users will not receive the new compiler/shader/CPython improvements.
