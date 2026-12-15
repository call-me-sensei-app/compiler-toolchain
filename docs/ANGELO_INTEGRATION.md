# Integrating Compiler Toolchain with Angelo

Angelo uses all three toolchain bundles: **CPython 3.13** (`angelo/3.13`), **LLVM / Clang 24 + LLD** (`angelo/main`), and **SPIRV-Tools + SPIRV-Cross** (`angelo/main`).

---

## 1. Install All Components

```bash
./scripts/install.sh --version v2026.12.1 --components llvm,shaders,cpython --prefix ~/.compiler-toolchain
source ~/.compiler-toolchain/env.sh
```

---

## 2. CPython 3.13 Drop-In Runtime (`angelo/3.13`)

`$COMPILER_TOOLCHAIN_CPYTHON_DIR/bin/python3.13` is **100% `cp313` ABI-compatible** (1,679 / 1,679 matching C-API symbols) — existing PyPI binary wheels (`numpy`, `zstandard`, etc.) work unmodified without rebuilding.

```bash
# Create an Angelo virtualenv using our optimized CPython 3.13
"$COMPILER_TOOLCHAIN_CPYTHON_DIR/bin/python3.13" -m venv .venv

# Optional: enable sealed checked-hash stdlib .pyc fast path (1.06x faster cold startup)
export PYTHONSEALEDBYTECODE=1
```

---

## 3. C++20 Builds with Clang 24 + LLD

Point CMake at our `clang++` and `lld`:

```bash
cmake -G Ninja -S . -B build \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER="$COMPILER_TOOLCHAIN_LLVM_DIR/bin/clang" \
  -DCMAKE_CXX_COMPILER="$COMPILER_TOOLCHAIN_LLVM_DIR/bin/clang++" \
  -DCMAKE_EXE_LINKER_FLAGS="-fuse-ld=lld" \
  -DCMAKE_SHARED_LINKER_FLAGS="-fuse-ld=lld"
```

- All runtime optimizations (`3+3` FP SLP vectorization, `TULocalDevirt`, post-inliner `IPSCCP`, exact `APFloat` FMA folding) are active automatically at `-O2` / `-O3` with strict IEEE-754 math (no `-ffast-math` needed).
- For Shipping builds, adding `-flto=thin` additionally enables cross-TU `WholeProgramDevirt` floating-point constant propagation.

---

## 4. Shader Cooking (`SPIRV-Tools` + `SPIRV-Cross`)

- **CLI pipeline:** `spirv-opt -O`, `spirv-val`, and `spirv-cross` are automatically on `PATH` after sourcing `env.sh`.
- **C++ library linkage:** `env.sh` adds `$COMPILER_TOOLCHAIN_SHADERS_DIR` to `CMAKE_PREFIX_PATH`, so `find_package(SPIRV-Tools-opt)` and `find_package(spirv_cross_msl)` pick up our static SDK libraries and headers directly.
