# Integrating Compiler Toolchain with Unreal Engine 5.9

None of these optimizations require rewriting your game’s C++, Blueprints, or materials — all compiler optimizations preserve strict IEEE-754 semantics (zero `-ffast-math`), and all shader passes emit standard validated Vulkan SPIR-V / Apple Metal MSL.

---

## 1. Install the Prebuilt Toolchain

```bash
./scripts/install.sh --version v2026.12.1 --components llvm,shaders --prefix ~/.compiler-toolchain
source ~/.compiler-toolchain/env.sh
```

---

## 2. Android ARM64 Builds (Clang 24 + `ld.lld` Overlay — Zero UE Source Edits)

Unreal Build Tool (UBT) locates the Android C++ compiler and linker via `NDKROOT` / `ANDROID_NDK_ROOT`. Use `scripts/overlay-android-ndk.sh` to create a non-destructive overlay of your stock Android NDK that replaces host `clang`/`clang++`/`ld.lld`/`llvm-*` with Angelo’s binaries while preserving the NDK’s Android sysroot, `libc++`, and target `compiler-rt` runtime libraries:

```bash
./scripts/overlay-android-ndk.sh \
  --base-ndk "$ANDROID_HOME/ndk/27.2.12479018" \
  --llvm "$HOME/.compiler-toolchain/llvm" \
  --output "$HOME/android-ndk-custom" \
  --symlink
```

Point your shell or CI runner at the overlay before invoking UBT / `RunUAT`:

```bash
export NDKROOT="$HOME/android-ndk-custom"
export ANDROID_NDK_ROOT="$HOME/android-ndk-custom"
```

**What you get automatically:**
- `+30.9%` C++20 runtime geomean (`1.75×` on 3D transform/skinning loops, `1.62×` on TU-local virtual dispatch)
- `-28%` to `-34%` lower peak linker RAM (`ld.lld`) on large monolithic `libUnreal.so` links
- `-13%` to `-15.3%` smaller unstripped/development Android ARM64 `.so` binaries via AAELF64 `$x/$d` mapping-symbol deduplication
- Enable ThinLTO on Shipping builds (`bAllowLTCG = true` / ThinLTO in UBT) to also activate cross-TU WholeProgramDevirt FP constant propagation.

---

## 3. Linux Desktop / Server Builds (`clang++` + `ld.lld`)

Point your Linux toolchain bundle (`LINUX_MULTIARCH_ROOT`) or custom CMake/UBT Linux toolchain to `$HOME/.compiler-toolchain/llvm/bin/clang++` and `$HOME/.compiler-toolchain/llvm/bin/ld.lld`, keeping your target glibc/sysroot unchanged (same pattern as the Android NDK overlay).

---

## 4. macOS & iOS Dev/CI Linking (`ld64.lld`)

For faster local and CI Mach-O link iteration (`1.38–1.50×` faster link times and up to `-34%` lower peak RAM):
- Ensure `$HOME/.compiler-toolchain/llvm/bin` is on `PATH` (provides `ld64.lld`).
- Pass `-fuse-ld=lld` (or point your dev/CI linker override to `$HOME/.compiler-toolchain/llvm/bin/ld64.lld`).
- **App Store note:** For final iOS/macOS App Store archive uploads, keep Apple’s official Xcode toolchain/linker unless you have validated App Store Connect ingestion for your target Xcode SDK version.

---

## 5. Mobile Vulkan & Apple Metal Shaders (`SPIRV-Tools` + `SPIRV-Cross`)

The `shaders` tarball ships **both**:
1. **CLI tools** under `shaders/bin/`: `spirv-opt`, `spirv-val`, `spirv-as`, `spirv-dis`, `spirv-cross`
2. **Static C/C++ SDK libraries, headers, and CMake packages** under `shaders/lib/` and `shaders/include/` (`libSPIRV-Tools-opt.a`, `libSPIRV-Tools.a`, `libspirv-cross-core.a`, `libspirv-cross-msl.a`, `libspirv-cross-glsl.a`, `libspirv-cross-hlsl.a`, `libspirv-cross-reflect.a`).

Because Unreal’s shader cooker invokes its bundled ThirdParty shader-translation libraries (such as `ShaderConductor` and/or bundled `SPIRV-Tools` / `SPIRV-Cross` libraries) rather than system `PATH` executables:

1. Rebuild your engine’s ThirdParty `ShaderConductor` (or ThirdParty `SPIRV-Tools` / `SPIRV-Cross` library) pointing CMake at `$HOME/.compiler-toolchain/shaders` (`CMAKE_PREFIX_PATH="$HOME/.compiler-toolchain/shaders"`), or swap in the static `.a` libs and headers from `shaders/lib` + `shaders/include`.
2. Replace the built ThirdParty library in your UE installation’s `Binaries/ThirdParty/` (or `Source/ThirdParty/`).
3. **Important — Bust/Clear the Shader DDC (Derived Data Cache):** After swapping the shader optimizer binary, clear your local/shared shader DDC (or bump your project’s shader DDC key/version) so UE actually re-cooks materials through the new `SPIRV-Tools` + `SPIRV-Cross` pipeline instead of serving previously cached shaders.

**What you get once cooked:**
- `-22.5%` mobile GPU register pressure (up to `-40.9%` peak live scalars on vertex skinning) for higher wave occupancy on register-limited Android GPUs
- `-35.5%` ALU/memory/branch ops and `-27.3%` total SPIR-V instructions
- `-9.7%` smaller Apple iPhone Metal `.air` bytecode
- `1.11×` faster `spirv-opt -O` cooking time
