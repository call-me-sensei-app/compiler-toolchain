#!/usr/bin/env bash
# Build & package call-me-sensei-app/llvm-project (Clang 24 + LLD + core binutils).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

VERSION="$(json_get version)"
HOST_OS="$(detect_os)"
HOST_ARCH="$(detect_arch)"
JOBS="$(cpu_count)"
TARGETS="AArch64;X86;ARM"
WORK_DIR="$TOOLCHAIN_ROOT/.work/llvm-${HOST_OS}-${HOST_ARCH}"
DIST_DIR="$TOOLCHAIN_ROOT/dist"
SRC_OVERRIDE="${TOOLCHAIN_LOCAL_LLVM_DIR:-${ANGELO_LOCAL_LLVM_DIR:-}}"
USE_CCACHE="0"
ENABLE_PGO="0"
ENABLE_LTO="0"
ENABLE_ZSTD="auto"
PGO_BENCH_DIR=""
PGO_LLD_BENCH_DIR=""
SKIP_PACKAGE="0"
PREFIX=""

usage() {
    cat <<EOF
Usage: $0 [options]

Build and package call-me-sensei-app/llvm-project (Clang 24 + LLD + core LLVM tools).

Options:
  --version VER       Release version tag without leading 'v' (default: $VERSION)
  --targets LIST      Semicolon-separated LLVM targets (default: "$TARGETS")
  --jobs N            Parallel build jobs (default: $JOBS)
  --work-dir DIR      Scratch checkout & build directory (default: $WORK_DIR)
  --dist-dir DIR      Output directory for tarball + SHA256SUMS.txt (default: $DIST_DIR)
  --prefix DIR        Install prefix (default: <work-dir>/stage/llvm-<ver>-<os>-<arch>)
  --src-dir DIR       Use an existing local llvm-project checkout instead of cloning
  --pgo               Enable 2-stage PGO bootstrap (+15-30% faster clang++ & lld)
  --pgo-bench-dir DIR Optional C++20 benchmark dir (unity/template/engine workloads) for PGO training
  --pgo-lld-bench-dir DIR Optional lld benchmark dir (objs_macho.rsp / objs_elf.rsp) for LLD PGO training
  --lto               Enable ThinLTO + Ext-TSP on the final Stage-2/release build
  --zstd MODE         Zstd debug-section compression support: auto|on|off (default: $ENABLE_ZSTD)
  --ccache            Enable ccache launcher if ccache is installed
  --skip-package      Install into --prefix without creating a .tar.gz tarball
  -h, --help          Show this help
EOF
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) VERSION="$2"; shift 2 ;;
        --targets) TARGETS="$2"; shift 2 ;;
        --jobs) JOBS="$2"; shift 2 ;;
        --work-dir) WORK_DIR="$2"; shift 2 ;;
        --dist-dir) DIST_DIR="$2"; shift 2 ;;
        --prefix) PREFIX="$2"; shift 2 ;;
        --src-dir) SRC_OVERRIDE="$2"; shift 2 ;;
        --pgo) ENABLE_PGO="1"; shift ;;
        --pgo-bench-dir) PGO_BENCH_DIR="$2"; shift 2 ;;
        --pgo-lld-bench-dir) PGO_LLD_BENCH_DIR="$2"; shift 2 ;;
        --lto) ENABLE_LTO="1"; shift ;;
        --zstd) ENABLE_ZSTD="$2"; shift 2 ;;
        --ccache) USE_CCACHE="1"; shift ;;
        --skip-package) SKIP_PACKAGE="1"; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

PKG_NAME="llvm-${VERSION}-${HOST_OS}-${HOST_ARCH}"
STAGE_PARENT="$WORK_DIR/stage"
PREFIX="${PREFIX:-$STAGE_PARENT/$PKG_NAME}"
BUILD_DIR="$WORK_DIR/build"

mkdir -p "$WORK_DIR" "$DIST_DIR"
SRC_DIR="$(fetch_pinned_repo llvm "$WORK_DIR/src/llvm-project" "$SRC_OVERRIDE")"

DIST_COMPONENTS="clang;clang-resource-headers;lld;LTO;opt;llc;llvm-ar;llvm-ranlib;llvm-nm;llvm-objcopy;llvm-objdump;llvm-readobj;llvm-readelf;llvm-strip;llvm-symbolizer;llvm-profdata;llvm-addr2line;llvm-config;dsymutil"

ZSTD_CMAKE_FLAGS=(-DLLVM_ENABLE_ZSTD=OFF)
ZSTD_STATIC_LIB=""
ZSTD_INC_DIR=""
if [[ "$ENABLE_ZSTD" != "off" ]]; then
    for cand in \
        /opt/homebrew/opt/zstd/lib/libzstd.a \
        /usr/local/opt/zstd/lib/libzstd.a \
        /usr/lib/x86_64-linux-gnu/libzstd.a \
        /usr/lib/aarch64-linux-gnu/libzstd.a \
        /usr/lib64/libzstd.a \
        /usr/lib/libzstd.a; do
        if [[ -f "$cand" ]]; then
            ZSTD_STATIC_LIB="$cand"
            break
        fi
    done
    if [[ -n "$ZSTD_STATIC_LIB" ]]; then
        for inc_cand in \
            "$(dirname "$(dirname "$ZSTD_STATIC_LIB")")/include" \
            /opt/homebrew/opt/zstd/include \
            /usr/local/opt/zstd/include \
            /usr/include \
            /usr/local/include; do
            if [[ -f "$inc_cand/zstd.h" ]]; then
                ZSTD_INC_DIR="$inc_cand"
                break
            fi
        done
    fi
    if [[ -n "$ZSTD_STATIC_LIB" && -n "$ZSTD_INC_DIR" ]]; then
        ZSTD_CMAKE_FLAGS=(
            -DLLVM_ENABLE_ZSTD=FORCE_ON
            -DLLVM_USE_STATIC_ZSTD=ON
            -Dzstd_LIBRARY="$ZSTD_STATIC_LIB"
            -Dzstd_STATIC_LIBRARY="$ZSTD_STATIC_LIB"
            -Dzstd_INCLUDE_DIR="$ZSTD_INC_DIR"
        )
        echo "Enabled static zstd debug compression support: $ZSTD_STATIC_LIB (headers: $ZSTD_INC_DIR)"
    elif [[ "$ENABLE_ZSTD" == "on" ]]; then
        echo "ERROR: --zstd on requested, but static libzstd.a and zstd.h were not found." >&2
        exit 1
    fi
fi

BASE_CMAKE_ARGS=(
    -G Ninja
    -S "$SRC_DIR/llvm"
    -DCMAKE_BUILD_TYPE=Release
    -DLLVM_ENABLE_PROJECTS="clang;lld"
    -DLLVM_TARGETS_TO_BUILD="$TARGETS"
    -DLLVM_ENABLE_ASSERTIONS=OFF
    -DLLVM_INCLUDE_EXAMPLES=OFF
    -DLLVM_INCLUDE_BENCHMARKS=OFF
    -DLLVM_INCLUDE_TESTS=OFF
    -DLLVM_BUILD_DOCS=OFF
    "${ZSTD_CMAKE_FLAGS[@]}"
    -DCLANG_ENABLE_CIR=OFF
    -DCLANG_ENABLE_OBJC_REWRITER=OFF
    -DCLANG_ENABLE_STATIC_ANALYZER=OFF
    -DCLANG_VENDOR="Compiler Toolchain ${VERSION}"
)

if [[ "$HOST_OS" == "macos" ]]; then
    BASE_CMAKE_ARGS+=(-DCMAKE_OSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}")
elif [[ "$HOST_OS" == "linux" && ("$ENABLE_PGO" == "1" || "$ENABLE_LTO" == "1") ]]; then
    HOST_CC="${CC:-$(command -v clang || true)}"
    HOST_CXX="${CXX:-$(command -v clang++ || true)}"
    if [[ -z "$HOST_CC" || -z "$HOST_CXX" ]]; then
        echo "ERROR: --pgo / --lto on Linux requires host clang and clang++ in PATH (or CC/CXX)." >&2
        exit 1
    fi
    if ! command -v ld.lld >/dev/null 2>&1 && ! command -v lld >/dev/null 2>&1; then
        echo "ERROR: --pgo / --lto on Linux requires host lld (ld.lld) in PATH." >&2
        exit 1
    fi
    BASE_CMAKE_ARGS+=(
        -DCMAKE_C_COMPILER="$HOST_CC"
        -DCMAKE_CXX_COMPILER="$HOST_CXX"
        -DLLVM_USE_LINKER=lld
    )
    if command -v llvm-ar >/dev/null 2>&1; then
        BASE_CMAKE_ARGS+=(-DCMAKE_AR="$(command -v llvm-ar)")
    fi
    if command -v llvm-ranlib >/dev/null 2>&1; then
        BASE_CMAKE_ARGS+=(-DCMAKE_RANLIB="$(command -v llvm-ranlib)")
    fi
fi

if [[ "$USE_CCACHE" == "1" ]] && command -v ccache >/dev/null 2>&1; then
    BASE_CMAKE_ARGS+=(
        -DCMAKE_C_COMPILER_LAUNCHER=ccache
        -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
    )
fi

PROFDATA_FILE=""
if [[ "$ENABLE_PGO" == "1" ]]; then
    STAGE1_DIR="$WORK_DIR/build-pgo-gen"
    PROF_DIR="$WORK_DIR/pgo-llvm"
    rm -rf "$PROF_DIR"
    mkdir -p "$PROF_DIR"

    # Match llvm-profdata to the HOST compiler building Stage 1 & Stage 2 so the indexed
    # profile format version matches what the host compiler's -fprofile-instr-use expects.
    HOST_PROFDATA=""
    if [[ -n "${CC:-}" ]]; then
        CC_DIR="$(dirname "$(command -v "$CC" 2>/dev/null || echo "$CC")")"
        if [[ -x "$CC_DIR/llvm-profdata" ]]; then
            HOST_PROFDATA="$CC_DIR/llvm-profdata"
        fi
    fi
    if [[ -z "$HOST_PROFDATA" && "$HOST_OS" == "macos" ]]; then
        HOST_PROFDATA="$(xcrun --find llvm-profdata 2>/dev/null || true)"
    fi
    if [[ -z "$HOST_PROFDATA" ]] && command -v llvm-profdata >/dev/null 2>&1; then
        HOST_PROFDATA="$(command -v llvm-profdata)"
    fi

    echo "=== PGO Stage 1: Building instrumented Clang 24 + LLD (jobs=$JOBS) ==="
    cmake "${BASE_CMAKE_ARGS[@]}" \
        -B "$STAGE1_DIR" \
        -DLLVM_BUILD_INSTRUMENTED=IR \
        -DLLVM_VP_COUNTERS_PER_SITE=6
    if [[ -n "$HOST_PROFDATA" ]]; then
        ninja -C "$STAGE1_DIR" -j "$JOBS" clang lld
    else
        ninja -C "$STAGE1_DIR" -j "$JOBS" clang lld llvm-profdata
        HOST_PROFDATA="$STAGE1_DIR/bin/llvm-profdata"
    fi

    echo "=== PGO Stage 1: Training on C++20 templates, SIMD, virtual devirt, ThinLTO, and LLD linking ==="
    cat > "$PROF_DIR/train.cpp" <<'TRAINCPP'
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <string>
#include <unordered_map>
#include <vector>

namespace {
struct Component {
    virtual ~Component() = default;
    virtual float tick(float dt, float x) const = 0;
};
struct PhysicsComp final : Component {
    float k;
    explicit PhysicsComp(float k_) : k(k_) {}
    float tick(float dt, float x) const override { return std::fma(x, k, dt); }
};
struct AnimComp final : Component {
    float s;
    explicit AnimComp(float s_) : s(s_) {}
    float tick(float dt, float x) const override { return std::fma(dt, s, x * 0.5f); }
};
} // namespace

template <int N>
struct VecBatch {
    std::array<float, N * 6> data{};
    void transform(float scale, const Component& c) {
        for (int i = 0; i < N; ++i) {
            float s = c.tick(0.016f, scale + float(i & 7));
            int b = i * 6;
            data[b + 0] = std::fma(data[b + 0], scale, s);
            data[b + 1] = std::fma(data[b + 1], scale, s);
            data[b + 2] = std::fma(data[b + 2], scale, s);
            data[b + 3] *= 0.5f;
            data[b + 4] *= 0.5f;
            data[b + 5] *= 0.5f;
        }
    }
};

int main() {
    PhysicsComp p(2.5f);
    AnimComp a(1.25f);
    VecBatch<64> vb;
    vb.transform(1.1f, p);
    vb.transform(0.9f, a);
    std::unordered_map<std::string, uint64_t> tbl;
    for (int i = 0; i < 64; ++i) tbl["key_" + std::to_string(i)] = uint64_t(i) * 2654435761ull;
    std::vector<float> vals(vb.data.begin(), vb.data.end());
    std::sort(vals.begin(), vals.end());
    return vals.empty() ? 1 : 0;
}
TRAINCPP

    TRAIN_FLAGS=(-std=c++20)
    HOST_SDK_ROOT=""
    HOST_SDK_VER=""
    if [[ "$HOST_OS" == "macos" ]]; then
        HOST_SDK_ROOT="$(xcrun --show-sdk-path)"
        HOST_SDK_VER="$(xcrun --show-sdk-version)"
        TRAIN_FLAGS+=(-isysroot "$HOST_SDK_ROOT")
    fi
    for opt in -O0 -O2 -O3 -Os; do
        LLVM_PROFILE_FILE="$PROF_DIR/clang_smoke_${opt}_%p.profraw" \
            "$STAGE1_DIR/bin/clang++" "${TRAIN_FLAGS[@]}" "$opt" -c "$PROF_DIR/train.cpp" -o "$PROF_DIR/train_${opt}.o"
    done
    LLVM_PROFILE_FILE="$PROF_DIR/clang_thinlto_%p.profraw" \
        "$STAGE1_DIR/bin/clang++" "${TRAIN_FLAGS[@]}" -O3 -flto=thin -fwhole-program-vtables -fvisibility=hidden \
        -c "$PROF_DIR/train.cpp" -o "$PROF_DIR/train_lto.o"
    # LLD exits via _exit(0) by default (exitEarly), which skips atexit() profile flushing.
    # Setting LLD_IN_TEST=1 forces a clean return from lld_main() so libclang_rt.profile writes
    # full non-empty .profraw counters for both ld.lld (ELF) and ld64.lld (Mach-O).
    # Keep clang++ driver smoke links under clang_link_* so clang driver profiles are not
    # up-weighted 40x with pure lld_* profiles; also run a direct ld.lld/ld64.lld relocatable
    # link so lld_* always has clean LLD-only counters even without --pgo-lld-bench-dir.
    LLD_IN_TEST=1 LLVM_PROFILE_FILE="$PROF_DIR/clang_link_smoke_%p.profraw" \
        "$STAGE1_DIR/bin/clang++" "${TRAIN_FLAGS[@]}" -O3 -fuse-ld=lld "$PROF_DIR/train_-O3.o" -o "$PROF_DIR/train_bin"
    LLD_IN_TEST=1 LLVM_PROFILE_FILE="$PROF_DIR/clang_link_thinlto_%p.profraw" \
        "$STAGE1_DIR/bin/clang++" "${TRAIN_FLAGS[@]}" -O3 -flto=thin -fuse-ld=lld \
        -Wl,--lto-O3 -Wl,--lto-CGO3 "$PROF_DIR/train_lto.o" -o "$PROF_DIR/train_lto_bin" 2>/dev/null || \
    LLD_IN_TEST=1 LLVM_PROFILE_FILE="$PROF_DIR/clang_link_thinlto_%p.profraw" \
        "$STAGE1_DIR/bin/clang++" "${TRAIN_FLAGS[@]}" -O3 -flto=thin -fuse-ld=lld \
        "$PROF_DIR/train_lto.o" -o "$PROF_DIR/train_lto_bin"
    if [[ "$HOST_OS" == "macos" ]]; then
        LLD_IN_TEST=1 LLVM_PROFILE_FILE="$PROF_DIR/lld_smoke_%p.profraw" \
            "$STAGE1_DIR/bin/ld64.lld" -r -arch "$HOST_ARCH" "$PROF_DIR/train_-O3.o" -o "$PROF_DIR/train_r.o" || true
    else
        LLD_IN_TEST=1 LLVM_PROFILE_FILE="$PROF_DIR/lld_smoke_%p.profraw" \
            "$STAGE1_DIR/bin/ld.lld" -r "$PROF_DIR/train_-O3.o" -o "$PROF_DIR/train_r.o" || true
    fi

    # Train on optional real-world C++20 game-engine unity/template/SIMD benchmark sources
    if [[ -n "$PGO_BENCH_DIR" && -d "$PGO_BENCH_DIR" ]]; then
        echo "--- Training Clang 24 on C++20 corpus: $PGO_BENCH_DIR ---"
        for cpp in "$PGO_BENCH_DIR"/compile_*.cpp "$PGO_BENCH_DIR"/bench_*.cpp; do
            [[ -f "$cpp" ]] || continue
            bname="$(basename "$cpp" .cpp)"
            for opt in -O0 -O2 -O3 -Os; do
                LLVM_PROFILE_FILE="$PROF_DIR/clang_${bname}_${opt}_%p.profraw" \
                    "$STAGE1_DIR/bin/clang++" "${TRAIN_FLAGS[@]}" "$opt" -c "$cpp" -o "$PROF_DIR/${bname}_${opt}.o" || true
            done
            LLVM_PROFILE_FILE="$PROF_DIR/clang_${bname}_lto_%p.profraw" \
                "$STAGE1_DIR/bin/clang++" "${TRAIN_FLAGS[@]}" -O3 -flto=thin -fvisibility=hidden -fwhole-program-vtables \
                -c "$cpp" -o "$PROF_DIR/${bname}_lto.o" || true
            # Also train x86_64 codegen paths (Linux/desktop cross-compile)
            if [[ "$TARGETS" == *"X86"* ]]; then
                X86_TRIPLE="x86_64-unknown-linux-gnu"
                [[ "$HOST_OS" == "macos" ]] && X86_TRIPLE="x86_64-apple-darwin"
                LLVM_PROFILE_FILE="$PROF_DIR/clang_${bname}_x86_%p.profraw" \
                    "$STAGE1_DIR/bin/clang++" -target "$X86_TRIPLE" "${TRAIN_FLAGS[@]}" -O3 \
                    -c "$cpp" -o "$PROF_DIR/${bname}_x86.o" || true
            fi
        done
    fi

    # Train on optional real-world 182-TU Mach-O & Android ELF linker workloads
    # Always pass LLD_IN_TEST=1 so lld returns cleanly instead of _exit(0), flushing full PGO data.
    if [[ -n "$PGO_LLD_BENCH_DIR" && -d "$PGO_LLD_BENCH_DIR" ]]; then
        echo "--- Training LLD (Mach-O & ELF) on linker corpus: $PGO_LLD_BENCH_DIR ---"
        for iter in 1 2 3; do
            if [[ -f "$PGO_LLD_BENCH_DIR/objs_elf.rsp" ]]; then
                LLD_IN_TEST=1 LLVM_PROFILE_FILE="$PROF_DIR/lld_elf_std_${iter}_%p.profraw" \
                    "$STAGE1_DIR/bin/ld.lld" -shared -o "$PROF_DIR/pgo_elf_std.so" "@$PGO_LLD_BENCH_DIR/objs_elf.rsp" || true
                LLD_IN_TEST=1 LLVM_PROFILE_FILE="$PROF_DIR/lld_elf_opt_${iter}_%p.profraw" \
                    "$STAGE1_DIR/bin/ld.lld" -shared --gc-sections --icf=safe -O2 -o "$PROF_DIR/pgo_elf_opt.so" "@$PGO_LLD_BENCH_DIR/objs_elf.rsp" || true
            fi
            if [[ "$HOST_OS" == "macos" && -f "$PGO_LLD_BENCH_DIR/objs_macho.rsp" && -n "$HOST_SDK_ROOT" ]]; then
                LLD_IN_TEST=1 LLVM_PROFILE_FILE="$PROF_DIR/lld_macho_std_${iter}_%p.profraw" \
                    "$STAGE1_DIR/bin/ld64.lld" -arch arm64 -platform_version macos 14.0 "$HOST_SDK_VER" \
                    -syslibroot "$HOST_SDK_ROOT" -lSystem -lc++ \
                    -o "$PROF_DIR/pgo_macho_std" "@$PGO_LLD_BENCH_DIR/objs_macho.rsp" || true
                LLD_IN_TEST=1 LLVM_PROFILE_FILE="$PROF_DIR/lld_macho_opt_${iter}_%p.profraw" \
                    "$STAGE1_DIR/bin/ld64.lld" -arch arm64 -platform_version macos 14.0 "$HOST_SDK_VER" \
                    -syslibroot "$HOST_SDK_ROOT" -lSystem -lc++ \
                    -dead_strip --icf=safe --deduplicate-strings -O2 \
                    -o "$PROF_DIR/pgo_macho_opt" "@$PGO_LLD_BENCH_DIR/objs_macho.rsp" || true
            fi
        done
    fi

    echo "--- Merging PGO profiles with $HOST_PROFDATA ---"
    # Balance Clang and LLD profile counts so LLD's 99th-percentile hot threshold matches Clang's
    # (prevents high-count C++ compilations from drowning out linker hot loops in the shared summary).
    CLANG_PROFRAWS=("$PROF_DIR"/clang_*.profraw)
    LLD_PROFRAWS=()
    for f in "$PROF_DIR"/lld_*.profraw; do
        [[ -s "$f" ]] && LLD_PROFRAWS+=("$f")
    done
    if [[ ${#LLD_PROFRAWS[@]} -gt 0 && -e "${CLANG_PROFRAWS[0]}" ]]; then
        "$HOST_PROFDATA" merge -output="$PROF_DIR/clang_only.profdata" "${CLANG_PROFRAWS[@]}"
        "$HOST_PROFDATA" merge -output="$PROF_DIR/lld_only.profdata" "${LLD_PROFRAWS[@]}"
        "$HOST_PROFDATA" merge -output="$PROF_DIR/llvm.profdata" \
            --weighted-input=1,"$PROF_DIR/clang_only.profdata" \
            --weighted-input=40,"$PROF_DIR/lld_only.profdata"
    else
        "$HOST_PROFDATA" merge -output="$PROF_DIR/llvm.profdata" "$PROF_DIR"/*.profraw
    fi
    ls -lh "$PROF_DIR/llvm.profdata"
    PROFDATA_FILE="$PROF_DIR/llvm.profdata"
    # Fresh PGO profiles change module ProfileSummary metadata; clear any stale
    # Stage-2 objects and ThinLTO cache to prevent ProfileSummary link conflicts.
    rm -rf "$BUILD_DIR" "$WORK_DIR/thinlto-cache"
fi

STAGE_INSTALL_DIR="${PREFIX}.staging.$$"
trap 'rm -rf "$STAGE_INSTALL_DIR"' EXIT

CMAKE_ARGS=(
    "${BASE_CMAKE_ARGS[@]}"
    -B "$BUILD_DIR"
    -DCMAKE_INSTALL_PREFIX="$STAGE_INSTALL_DIR"
    -DLLVM_DISTRIBUTION_COMPONENTS="$DIST_COMPONENTS"
    -DLLVM_PROFDATA_FILE="$PROFDATA_FILE"
)

if [[ "$ENABLE_LTO" == "1" ]]; then
    LTO_CACHE_DIR="$WORK_DIR/thinlto-cache"
    mkdir -p "$LTO_CACHE_DIR"
    if [[ "$HOST_OS" == "macos" ]]; then
        LTO_LDFLAGS="-Wl,-cache_path_lto,$LTO_CACHE_DIR -Wl,-mllvm,-enable-ext-tsp-block-placement=1"
    else
        # Pass -fuse-ld=lld explicitly in CMAKE_*_LINKER_FLAGS as well as LLVM_USE_LINKER=lld:
        # CMake's early compiler-check (project(LLVM)) runs before LLVM_USE_LINKER is applied,
        # so GNU /usr/bin/ld would otherwise fail on -Wl,-mllvm,... ("unrecognised emulation mode: llvm").
        LTO_LDFLAGS="-fuse-ld=lld -Wl,--thinlto-cache-dir=$LTO_CACHE_DIR -Wl,-mllvm,-enable-ext-tsp-block-placement=1"
    fi
    CMAKE_ARGS+=(
        -DLLVM_ENABLE_LTO=Thin
        -DCMAKE_EXE_LINKER_FLAGS="$LTO_LDFLAGS"
        -DCMAKE_SHARED_LINKER_FLAGS="$LTO_LDFLAGS"
    )
else
    CMAKE_ARGS+=(
        -DLLVM_ENABLE_LTO=OFF
        -DCMAKE_EXE_LINKER_FLAGS=""
        -DCMAKE_SHARED_LINKER_FLAGS=""
    )
fi

echo "=== Configuring LLVM/Clang/LLD ($PKG_NAME, targets=$TARGETS) ==="
cmake "${CMAKE_ARGS[@]}"

echo "=== Building & installing stripped distribution into staging dir (jobs=$JOBS) ==="
rm -rf "$STAGE_INSTALL_DIR"
ninja -C "$BUILD_DIR" -j "$JOBS" install-distribution-stripped

echo "=== Building minimal compiler-rt (builtins + profile) into Clang resource dir ==="
CRT_BUILD_DIR="$WORK_DIR/compiler-rt-build"
rm -rf "$CRT_BUILD_DIR"
CLANG_RES_DIR="$("$STAGE_INSTALL_DIR/bin/clang" -print-resource-dir)"
CLANG_TRIPLE="$("$STAGE_INSTALL_DIR/bin/clang" -dumpmachine)"
CRT_CMAKE_ARGS=(
    -G Ninja
    -S "$SRC_DIR/compiler-rt"
    -B "$CRT_BUILD_DIR"
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_C_COMPILER="$STAGE_INSTALL_DIR/bin/clang"
    -DCMAKE_CXX_COMPILER="$STAGE_INSTALL_DIR/bin/clang++"
    -DCMAKE_C_COMPILER_TARGET="$CLANG_TRIPLE"
    -DCMAKE_CXX_COMPILER_TARGET="$CLANG_TRIPLE"
    -DCMAKE_AR="$STAGE_INSTALL_DIR/bin/llvm-ar"
    -DCMAKE_RANLIB="$STAGE_INSTALL_DIR/bin/llvm-ranlib"
    -DCMAKE_INSTALL_PREFIX="$CLANG_RES_DIR"
    -DCOMPILER_RT_DEFAULT_TARGET_ONLY=ON
    -DCOMPILER_RT_BUILD_BUILTINS=ON
    -DCOMPILER_RT_BUILD_PROFILE=ON
    -DCOMPILER_RT_BUILD_SANITIZERS=OFF
    -DCOMPILER_RT_BUILD_XRAY=OFF
    -DCOMPILER_RT_BUILD_LIBFUZZER=OFF
    -DCOMPILER_RT_BUILD_CTX_PROFILE=OFF
    -DCOMPILER_RT_BUILD_MEMPROF=OFF
    -DCOMPILER_RT_BUILD_COPYPROF=OFF
    -DCOMPILER_RT_BUILD_ORC=OFF
    -DCOMPILER_RT_BUILD_GWP_ASAN=OFF
    -DCOMPILER_RT_INCLUDE_TESTS=OFF
)
if [[ "$HOST_OS" == "macos" ]]; then
    CRT_SDKROOT="$(xcrun --show-sdk-path)"
    CRT_ARCH="$(uname -m)"
    CRT_CMAKE_ARGS+=(
        -DCMAKE_C_FLAGS="-isysroot $CRT_SDKROOT"
        -DCMAKE_CXX_FLAGS="-isysroot $CRT_SDKROOT"
        -DCMAKE_OSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
        -DCMAKE_OSX_ARCHITECTURES="$CRT_ARCH"
        -DCOMPILER_RT_ENABLE_IOS=OFF
        -DCOMPILER_RT_ENABLE_TVOS=OFF
        -DCOMPILER_RT_ENABLE_WATCHOS=OFF
        -DCOMPILER_RT_ENABLE_XROS=OFF
        -DDARWIN_osx_ARCHS="$CRT_ARCH"
        -DDARWIN_osx_BUILTIN_ARCHS="$CRT_ARCH"
    )
fi
cmake "${CRT_CMAKE_ARGS[@]}"
ninja -C "$CRT_BUILD_DIR" -j "$JOBS" builtins profile
ninja -C "$CRT_BUILD_DIR" install-builtins install-profile
rm -rf "$CRT_BUILD_DIR"

echo "=== Running LLVM/Clang/LLD smoke verification ==="
"$STAGE_INSTALL_DIR/bin/clang++" --version
"$STAGE_INSTALL_DIR/bin/ld64.lld" --version
"$STAGE_INSTALL_DIR/bin/ld.lld" --version

SMOKE_DIR="$WORK_DIR/smoke"
rm -rf "$SMOKE_DIR"
mkdir -p "$SMOKE_DIR"
cat > "$SMOKE_DIR/smoke.cpp" <<'CPP'
#include <cmath>
#include <cstdio>
#include <cstdint>

namespace {
struct Base {
    virtual ~Base() = default;
    virtual float eval(float x) const = 0;
};
struct Derived final : Base {
    float eval(float x) const override { return std::fma(x, 2.5f, 1.0f); }
};
} // namespace

struct Vert {
    float px, py, pz, nx, ny, nz;
};

__attribute__((noinline))
static void transform_verts(Vert* out, const Vert* in, int n, const Base& fn) {
    for (int i = 0; i < n; ++i) {
        float s = fn.eval(static_cast<float>(i & 7));
        out[i] = {in[i].px + s, in[i].py + s, in[i].pz + s,
                  in[i].nx * 0.5f, in[i].ny * 0.5f, in[i].nz * 0.5f};
    }
}

int main() {
    Derived d;
    Vert in[4] = {{1,2,3,4,5,6}, {2,3,4,5,6,7}, {3,4,5,6,7,8}, {4,5,6,7,8,9}};
    Vert out[4] = {};
    transform_verts(out, in, 4, d);
    double sum = 0.0;
    for (int i = 0; i < 4; ++i) {
        sum += out[i].px + out[i].py + out[i].pz + out[i].nx + out[i].ny + out[i].nz;
    }
    std::printf("smoke_sum=%.3f\n", sum);
    return (std::fabs(sum - 138.0) < 1e-3) ? 0 : 1;
}
CPP

SMOKE_FLAGS=(-std=c++20 -O3 -fuse-ld=lld)
if [[ "$HOST_OS" == "macos" ]]; then
    SDKROOT="$(xcrun --show-sdk-path)"
    SMOKE_FLAGS+=(-isysroot "$SDKROOT")
fi
"$STAGE_INSTALL_DIR/bin/clang++" "${SMOKE_FLAGS[@]}" "$SMOKE_DIR/smoke.cpp" -o "$SMOKE_DIR/smoke"
"$SMOKE_DIR/smoke"
if [[ "$HOST_OS" == "macos" ]]; then
    # Regression test 1: Apple Clang ThinLTO bitcode (probe-stack=__chkstk_darwin)
    # linked with Angelo ld64.lld and with default /usr/bin/ld + Angelo libLTO.dylib.
    if [[ -x /usr/bin/clang++ ]]; then
        /usr/bin/clang++ -std=c++20 -O3 -flto=thin -mmacosx-version-min="${MACOSX_DEPLOYMENT_TARGET:-13.0}" \
            -c "$SMOKE_DIR/smoke.cpp" -o "$SMOKE_DIR/apple_thinlto.o"
        "$STAGE_INSTALL_DIR/bin/clang++" -isysroot "$SDKROOT" -mmacosx-version-min="${MACOSX_DEPLOYMENT_TARGET:-13.0}" \
            -fuse-ld=lld "$SMOKE_DIR/apple_thinlto.o" -o "$SMOKE_DIR/smoke_apple_lld"
        "$SMOKE_DIR/smoke_apple_lld"
        "$STAGE_INSTALL_DIR/bin/clang++" -isysroot "$SDKROOT" -mmacosx-version-min="${MACOSX_DEPLOYMENT_TARGET:-13.0}" \
            "$SMOKE_DIR/apple_thinlto.o" -o "$SMOKE_DIR/smoke_apple_liblto"
        "$SMOKE_DIR/smoke_apple_liblto"
    fi
    # Regression test 2: End-to-end -fprofile-instr-generate -> llvm-profdata -> PGO + ThinLTO link using --ld-path=.../ld64.lld without -fuse-ld=lld.
    "$STAGE_INSTALL_DIR/bin/clang++" -std=c++20 -O2 -fprofile-instr-generate -isysroot "$SDKROOT" \
        -mmacosx-version-min="${MACOSX_DEPLOYMENT_TARGET:-13.0}" \
        "--ld-path=$STAGE_INSTALL_DIR/bin/ld64.lld" "$SMOKE_DIR/smoke.cpp" -o "$SMOKE_DIR/smoke_pgo_gen"
    LLVM_PROFILE_FILE="$SMOKE_DIR/smoke.profraw" "$SMOKE_DIR/smoke_pgo_gen"
    "$STAGE_INSTALL_DIR/bin/llvm-profdata" merge -output="$SMOKE_DIR/smoke.profdata" "$SMOKE_DIR/smoke.profraw"
    "$STAGE_INSTALL_DIR/bin/clang++" -std=c++20 -O3 -fprofile-instr-use="$SMOKE_DIR/smoke.profdata" \
        -flto=thin -isysroot "$SDKROOT" \
        -mmacosx-version-min="${MACOSX_DEPLOYMENT_TARGET:-13.0}" \
        "--ld-path=$STAGE_INSTALL_DIR/bin/ld64.lld" "$SMOKE_DIR/smoke.cpp" -o "$SMOKE_DIR/smoke_pgo_ldpath"
    "$SMOKE_DIR/smoke_pgo_ldpath"
    # Regression test 3: Single-function ThinLTO C++ exception unwinding + Angelo dsymutil on ld64.lld output.
    cat > "$SMOKE_DIR/thinlto_eh.cpp" <<'EHCPP'
#include <stdexcept>
int main() {
    try { throw std::runtime_error("thinlto-eh"); }
    catch (const std::exception&) { return 0; }
    return 1;
}
EHCPP
    "$STAGE_INSTALL_DIR/bin/clang++" -std=c++20 -O3 -flto=thin -isysroot "$SDKROOT" \
        -mmacosx-version-min="${MACOSX_DEPLOYMENT_TARGET:-13.0}" \
        "--ld-path=$STAGE_INSTALL_DIR/bin/ld64.lld" "$SMOKE_DIR/thinlto_eh.cpp" -o "$SMOKE_DIR/thinlto_eh"
    "$SMOKE_DIR/thinlto_eh"
    "$STAGE_INSTALL_DIR/bin/clang++" -std=c++20 -O2 -g -fuse-ld=lld -isysroot "$SDKROOT" \
        -mmacosx-version-min="${MACOSX_DEPLOYMENT_TARGET:-13.0}" "$SMOKE_DIR/smoke.cpp" -o "$SMOKE_DIR/smoke_dbg"
    "$STAGE_INSTALL_DIR/bin/dsymutil" "$SMOKE_DIR/smoke_dbg" -o "$SMOKE_DIR/smoke_dbg.dSYM"
else
    # Linux regression test: End-to-end -fprofile-instr-generate -> llvm-profdata -> PGO + ThinLTO link using --ld-path=.../ld.lld.
    "$STAGE_INSTALL_DIR/bin/clang++" -std=c++20 -O2 -fprofile-instr-generate \
        "--ld-path=$STAGE_INSTALL_DIR/bin/ld.lld" "$SMOKE_DIR/smoke.cpp" -o "$SMOKE_DIR/smoke_pgo_gen"
    LLVM_PROFILE_FILE="$SMOKE_DIR/smoke.profraw" "$SMOKE_DIR/smoke_pgo_gen"
    "$STAGE_INSTALL_DIR/bin/llvm-profdata" merge -output="$SMOKE_DIR/smoke.profdata" "$SMOKE_DIR/smoke.profraw"
    "$STAGE_INSTALL_DIR/bin/clang++" -std=c++20 -O3 -fprofile-instr-use="$SMOKE_DIR/smoke.profdata" \
        -flto=thin "--ld-path=$STAGE_INSTALL_DIR/bin/ld.lld" "$SMOKE_DIR/smoke.cpp" -o "$SMOKE_DIR/smoke_pgo_ldpath"
    "$SMOKE_DIR/smoke_pgo_ldpath"
fi
rm -rf "$SMOKE_DIR"

EXTRA_JSON="$("$PYTHON3_BIN" - "$TARGETS" "$DIST_COMPONENTS" "$ENABLE_PGO" "$ENABLE_LTO" "$ZSTD_STATIC_LIB" <<'PY'
import json, sys
print(json.dumps({
    "targets": sys.argv[1],
    "components": sys.argv[2].split(";"),
    "pgo": int(sys.argv[3]),
    "lto": int(sys.argv[4]),
    "zstd": bool(sys.argv[5]),
}))
PY
)"
write_toolchain_info "$STAGE_INSTALL_DIR" "llvm" "$VERSION" "$HOST_OS" "$HOST_ARCH" "$EXTRA_JSON"

mkdir -p "$(dirname "$PREFIX")"
OLD_PREFIX=""
if [[ -e "$PREFIX" ]]; then
    OLD_PREFIX="${PREFIX}.old.$$"
    mv "$PREFIX" "$OLD_PREFIX"
fi
mv "$STAGE_INSTALL_DIR" "$PREFIX"
if [[ -n "$OLD_PREFIX" ]]; then
    rm -rf "$OLD_PREFIX"
fi
trap - EXIT

if [[ "$SKIP_PACKAGE" == "0" ]]; then
    package_tarball "$(dirname "$PREFIX")" "$(basename "$PREFIX")" "$DIST_DIR/${PKG_NAME}.tar.gz"
    update_sha256sums "$DIST_DIR"
fi
