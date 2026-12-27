#!/usr/bin/env bash
# Build & package call-me-sensei-app/SPIRV-Tools + call-me-sensei-app/SPIRV-Cross
# (CLI executables + static libraries + C/C++ headers + CMake configs for UE/ShaderConductor & Angelo).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

VERSION="$(json_get version)"
HOST_OS="$(detect_os)"
HOST_ARCH="$(detect_arch)"
JOBS="$(cpu_count)"
WORK_DIR="$TOOLCHAIN_ROOT/.work/shaders-${HOST_OS}-${HOST_ARCH}"
DIST_DIR="$TOOLCHAIN_ROOT/dist"
ST_OVERRIDE="${TOOLCHAIN_LOCAL_SPIRV_TOOLS_DIR:-${ANGELO_LOCAL_SPIRV_TOOLS_DIR:-}}"
SH_OVERRIDE="${TOOLCHAIN_LOCAL_SPIRV_HEADERS_DIR:-${ANGELO_LOCAL_SPIRV_HEADERS_DIR:-}}"
SC_OVERRIDE="${TOOLCHAIN_LOCAL_SPIRV_CROSS_DIR:-${ANGELO_LOCAL_SPIRV_CROSS_DIR:-}}"
USE_CCACHE="0"
ENABLE_PGO="0"
ENABLE_LTO="0"
PGO_CORPUS_DIR=""
SKIP_PACKAGE="0"
PREFIX=""

usage() {
    cat <<EOF
Usage: $0 [options]

Build and package our SPIRV-Tools (spirv-opt/val/as/dis + SDK libs/headers)
and SPIRV-Cross (spirv-cross CLI + SDK libs/headers).

Options:
  --version VER           Release version without leading 'v' (default: $VERSION)
  --jobs N                Parallel build jobs (default: $JOBS)
  --work-dir DIR          Scratch checkout & build directory (default: $WORK_DIR)
  --dist-dir DIR          Output directory for tarball + SHA256SUMS.txt (default: $DIST_DIR)
  --prefix DIR            Install prefix (default: <work-dir>/stage/shaders-<ver>-<os>-<arch>)
  --spirv-tools-dir DIR   Use local SPIRV-Tools checkout
  --spirv-headers-dir DIR Use local SPIRV-Headers checkout
  --spirv-cross-dir DIR   Use local SPIRV-Cross checkout
  --pgo                   Enable 2-stage PGO for SPIRV-Tools (+10% Mode 2 / +7.6% Mode 0)
  --pgo-corpus DIR        Optional directory of .spv shaders for PGO training (default: built-in corpus)
  --lto                   Enable ThinLTO + Ext-TSP for SPIRV-Tools (bit-exact output, smaller libs)
  --ccache                Enable ccache launcher if ccache is installed
  --skip-package          Install into --prefix without creating a .tar.gz tarball
  -h, --help              Show this help
EOF
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) VERSION="$2"; shift 2 ;;
        --jobs) JOBS="$2"; shift 2 ;;
        --work-dir) WORK_DIR="$2"; shift 2 ;;
        --dist-dir) DIST_DIR="$2"; shift 2 ;;
        --prefix) PREFIX="$2"; shift 2 ;;
        --spirv-tools-dir) ST_OVERRIDE="$2"; shift 2 ;;
        --spirv-headers-dir) SH_OVERRIDE="$2"; shift 2 ;;
        --spirv-cross-dir) SC_OVERRIDE="$2"; shift 2 ;;
        --pgo) ENABLE_PGO="1"; shift ;;
        --pgo-corpus) PGO_CORPUS_DIR="$2"; shift 2 ;;
        --lto) ENABLE_LTO="1"; shift ;;
        --ccache) USE_CCACHE="1"; shift ;;
        --skip-package) SKIP_PACKAGE="1"; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

PKG_NAME="shaders-${VERSION}-${HOST_OS}-${HOST_ARCH}"
STAGE_PARENT="$WORK_DIR/stage"
PREFIX="${PREFIX:-$STAGE_PARENT/$PKG_NAME}"

mkdir -p "$WORK_DIR" "$DIST_DIR"
SH_SRC="$(fetch_pinned_repo spirv_headers "$WORK_DIR/src/SPIRV-Headers" "$SH_OVERRIDE")"
ST_SRC="$(fetch_pinned_repo spirv_tools "$WORK_DIR/src/SPIRV-Tools" "$ST_OVERRIDE")"
SC_SRC="$(fetch_pinned_repo spirv_cross "$WORK_DIR/src/SPIRV-Cross" "$SC_OVERRIDE")"

STAGE_INSTALL_DIR="${PREFIX}.staging.$$"
trap 'rm -rf "$STAGE_INSTALL_DIR"' EXIT

COMMON_CMAKE=(
    -G Ninja
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_INSTALL_PREFIX="$STAGE_INSTALL_DIR"
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON
    -DCMAKE_C_VISIBILITY_PRESET=hidden
    -DCMAKE_CXX_VISIBILITY_PRESET=hidden
    -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON
)
if [[ "$HOST_OS" == "macos" ]]; then
    COMMON_CMAKE+=(-DCMAKE_OSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}")
    MAC_EFFECTIVE_CXX="${CXX:-$(command -v clang++ 2>/dev/null || true)}"
    if [[ -n "$MAC_EFFECTIVE_CXX" ]]; then
        MAC_CXX_DIR="$(dirname "$(command -v "$MAC_EFFECTIVE_CXX" 2>/dev/null || echo "$MAC_EFFECTIVE_CXX")")"
        if [[ -x "$MAC_CXX_DIR/llvm-ar" ]]; then
            COMMON_CMAKE+=(-DCMAKE_AR:FILEPATH="$MAC_CXX_DIR/llvm-ar")
        fi
        if [[ -x "$MAC_CXX_DIR/llvm-ranlib" ]]; then
            COMMON_CMAKE+=(-DCMAKE_RANLIB:FILEPATH="$MAC_CXX_DIR/llvm-ranlib")
        fi
    fi
elif [[ "$HOST_OS" == "linux" && ("$ENABLE_PGO" == "1" || "$ENABLE_LTO" == "1") ]]; then
    HOST_CC="${CC:-$(command -v clang || true)}"
    HOST_CXX="${CXX:-$(command -v clang++ || true)}"
    if [[ -z "$HOST_CC" || -z "$HOST_CXX" ]]; then
        echo "ERROR: --pgo / --lto on Linux requires host clang and clang++ in PATH (or CC/CXX)." >&2
        exit 1
    fi
    if [[ "$ENABLE_LTO" == "1" ]] && ! command -v ld.lld >/dev/null 2>&1 && ! command -v lld >/dev/null 2>&1; then
        echo "ERROR: --lto on Linux requires host lld (ld.lld) in PATH." >&2
        exit 1
    fi
    COMMON_CMAKE+=(
        -DCMAKE_C_COMPILER="$HOST_CC"
        -DCMAKE_CXX_COMPILER="$HOST_CXX"
    )
    if command -v llvm-ar >/dev/null 2>&1; then
        COMMON_CMAKE+=(-DCMAKE_AR="$(command -v llvm-ar)")
    fi
    if command -v llvm-ranlib >/dev/null 2>&1; then
        COMMON_CMAKE+=(-DCMAKE_RANLIB="$(command -v llvm-ranlib)")
    fi
fi
if [[ "$USE_CCACHE" == "1" ]] && command -v ccache >/dev/null 2>&1; then
    COMMON_CMAKE+=(
        -DCMAKE_C_COMPILER_LAUNCHER=ccache
        -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
    )
fi

rm -rf "$STAGE_INSTALL_DIR"

echo "=== 1. Building & installing SPIRV-Headers ==="
cmake "${COMMON_CMAKE[@]}" -S "$SH_SRC" -B "$WORK_DIR/build-spirv-headers"
cmake --install "$WORK_DIR/build-spirv-headers"

echo "=== 2. Building & installing SPIRV-Tools (CLIs + static libs + headers) ==="
ST_EXTRA_C_FLAGS="-O3"
ST_EXTRA_CXX_FLAGS="-O3"
ST_EXTRA_EXE_LDFLAGS=""

if [[ "$ENABLE_PGO" == "1" ]]; then
    echo "--- SPIRV-Tools PGO Stage 1: instrumented build & profile training ---"
    PGO_GEN_DIR="$WORK_DIR/build-spirv-tools-pgo-gen"
    PGO_PROF_DIR="$WORK_DIR/pgo-spirv-tools"
    rm -rf "$PGO_PROF_DIR"
    mkdir -p "$PGO_PROF_DIR"
    cmake "${COMMON_CMAKE[@]}" \
        -S "$ST_SRC" \
        -B "$PGO_GEN_DIR" \
        -DCMAKE_C_FLAGS="-O3 -fprofile-instr-generate" \
        -DCMAKE_CXX_FLAGS="-O3 -fprofile-instr-generate" \
        -DCMAKE_EXE_LINKER_FLAGS="-fprofile-instr-generate" \
        -DSPIRV-Headers_SOURCE_DIR="$SH_SRC" \
        -DSPIRV_SKIP_TESTS=ON \
        -DSPIRV_SKIP_EXECUTABLES=OFF \
        -DSPIRV_WERROR=OFF \
        -DBUILD_SHARED_LIBS=OFF \
        -DSPIRV_TOOLS_BUILD_STATIC=ON
    ninja -C "$PGO_GEN_DIR" -j "$JOBS" spirv-as spirv-opt spirv-val

    PGO_SPVS=()
    if [[ -n "$PGO_CORPUS_DIR" && -d "$PGO_CORPUS_DIR" ]]; then
        while IFS= read -r spv_file; do
            PGO_SPVS+=("$spv_file")
        done < <(find "$PGO_CORPUS_DIR" -maxdepth 2 -name "*.spv" | sort)
    fi
    if [[ ${#PGO_SPVS[@]} -eq 0 ]]; then
        # Built-in portable training shader covering ALU, vector ops, control flow, and image sampling
        cat > "$PGO_PROF_DIR/train.spvasm" <<'TRAINSPV'
               OpCapability Shader
               OpMemoryModel Logical GLSL450
               OpEntryPoint Fragment %main "main" %in_color %out_color
               OpExecutionMode %main OriginUpperLeft
               OpDecorate %in_color Location 0
               OpDecorate %out_color Location 0
       %void = OpTypeVoid
         %fn = OpTypeFunction %void
      %float = OpTypeFloat 32
    %v4float = OpTypeVector %float 4
   %ptr_in   = OpTypePointer Input %v4float
   %ptr_out  = OpTypePointer Output %v4float
   %in_color = OpVariable %ptr_in Input
  %out_color = OpVariable %ptr_out Output
     %f_half = OpConstant %float 0.5
     %f_one  = OpConstant %float 1.0
     %v_half = OpConstantComposite %v4float %f_half %f_half %f_half %f_half
       %main = OpFunction %void None %fn
      %entry = OpLabel
        %val = OpLoad %v4float %in_color
       %val2 = OpLoad %v4float %in_color
        %sum = OpFAdd %v4float %val %val2
        %res = OpFMul %v4float %sum %v_half
         %x0 = OpCompositeExtract %float %res 0
         %y0 = OpCompositeExtract %float %res 1
         %z0 = OpCompositeExtract %float %res 2
         %w0 = OpCompositeExtract %float %res 3
        %x1  = OpFMul %float %x0 %f_half
        %y1  = OpFAdd %float %y0 %f_one
       %outv = OpCompositeConstruct %v4float %x1 %y1 %z0 %w0
               OpStore %out_color %outv
               OpReturn
               OpFunctionEnd
TRAINSPV
        LLVM_PROFILE_FILE=/dev/null \
            "$PGO_GEN_DIR/tools/spirv-as" --target-env vulkan1.2 "$PGO_PROF_DIR/train.spvasm" -o "$PGO_PROF_DIR/train.spv"
        PGO_SPVS=("$PGO_PROF_DIR/train.spv")
    fi

    idx=0
    for spv in "${PGO_SPVS[@]}"; do
        idx=$((idx + 1))
        base="$(basename "$spv" .spv)"
        out_O="$PGO_PROF_DIR/${idx}_${base}_O.spv"
        out_m2="$PGO_PROF_DIR/${idx}_${base}_m2.spv"
        LLVM_PROFILE_FILE="$PGO_PROF_DIR/st_${idx}_${base}_O.profraw" \
            "$PGO_GEN_DIR/tools/spirv-opt" -O "$spv" -o "$out_O" || true
        if [[ -f "$out_O" ]]; then
            LLVM_PROFILE_FILE="$PGO_PROF_DIR/st_${idx}_${base}_m2.profraw" \
                "$PGO_GEN_DIR/tools/spirv-opt" \
                --strip-debug --strip-nonsemantic --local-image-redundancy-elimination --late-shader \
                --strength-reduction --combine-access-chains --eliminate-insert-extract --eliminate-dead-inserts \
                --vector-dce --register-pressure-scheduling --eliminate-dead-code-aggressive \
                --eliminate-dead-const --unify-const --remove-duplicates --cfg-cleanup --trim-capabilities --compact-ids \
                "$out_O" -o "$out_m2" || true
            if [[ -f "$out_m2" ]]; then
                LLVM_PROFILE_FILE="$PGO_PROF_DIR/st_${idx}_${base}_val.profraw" \
                    "$PGO_GEN_DIR/tools/spirv-val" --target-env vulkan1.2 --scalar-block-layout --relax-logical-pointer \
                    "$out_m2" || true
            fi
        fi
    done

    PROFDATA_BIN=""
    if [[ -n "${CC:-}" ]]; then
        CC_DIR="$(dirname "$(command -v "$CC" 2>/dev/null || echo "$CC")")"
        if [[ -x "$CC_DIR/llvm-profdata" ]]; then
            PROFDATA_BIN="$CC_DIR/llvm-profdata"
        fi
    fi
    if [[ -z "$PROFDATA_BIN" && "$HOST_OS" == "macos" ]]; then
        PROFDATA_BIN="$(xcrun --find llvm-profdata 2>/dev/null || true)"
    fi
    if [[ -z "$PROFDATA_BIN" ]]; then
        PROFDATA_BIN="$(command -v llvm-profdata)"
    fi
    "$PROFDATA_BIN" merge -output="$PGO_PROF_DIR/spirv-tools.profdata" "$PGO_PROF_DIR"/st_*.profraw
    ST_EXTRA_C_FLAGS="$ST_EXTRA_C_FLAGS -fprofile-instr-use=$PGO_PROF_DIR/spirv-tools.profdata -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date"
    ST_EXTRA_CXX_FLAGS="$ST_EXTRA_CXX_FLAGS -fprofile-instr-use=$PGO_PROF_DIR/spirv-tools.profdata -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date"
fi

# Build portable native-object static SDK archives (and default CLIs) first so
# installed libSPIRV-Tools*.a archives never embed compiler-specific ThinLTO
# bitcode that breaks cross-compiler linking (e.g., Apple Clang <-> Angelo Clang 24).
cmake "${COMMON_CMAKE[@]}" \
    -S "$ST_SRC" \
    -B "$WORK_DIR/build-spirv-tools" \
    -DCMAKE_C_FLAGS="$ST_EXTRA_C_FLAGS" \
    -DCMAKE_CXX_FLAGS="$ST_EXTRA_CXX_FLAGS" \
    -DCMAKE_EXE_LINKER_FLAGS="$ST_EXTRA_EXE_LDFLAGS" \
    -DSPIRV-Headers_SOURCE_DIR="$SH_SRC" \
    -DSPIRV_SKIP_TESTS=ON \
    -DSPIRV_SKIP_EXECUTABLES=OFF \
    -DSPIRV_WERROR=OFF \
    -DBUILD_SHARED_LIBS=OFF \
    -DSPIRV_TOOLS_BUILD_STATIC=ON
ninja -C "$WORK_DIR/build-spirv-tools" -j "$JOBS"
cmake --install "$WORK_DIR/build-spirv-tools" --strip

if [[ "$ENABLE_LTO" == "1" ]]; then
    echo "--- SPIRV-Tools ThinLTO + Ext-TSP CLI build (keeps installed SDK .a archives native/portable) ---"
    ST_LTO_C_FLAGS="$ST_EXTRA_C_FLAGS -flto=thin"
    ST_LTO_CXX_FLAGS="$ST_EXTRA_CXX_FLAGS -flto=thin"
    ST_LTO_EXE_LDFLAGS="$ST_EXTRA_EXE_LDFLAGS -flto=thin -Wl,-mllvm,-enable-ext-tsp-block-placement=1"
    if [[ "$HOST_OS" == "linux" ]]; then
        ST_LTO_EXE_LDFLAGS="-fuse-ld=lld $ST_LTO_EXE_LDFLAGS"
    else
        LTO_EFFECTIVE_CXX="${CXX:-$(command -v clang++ 2>/dev/null || true)}"
        if [[ -n "$LTO_EFFECTIVE_CXX" ]]; then
            CXX_DIR="$(dirname "$(command -v "$LTO_EFFECTIVE_CXX" 2>/dev/null || echo "$LTO_EFFECTIVE_CXX")")"
            if [[ -x "$CXX_DIR/ld64.lld" ]]; then
                ST_LTO_EXE_LDFLAGS="-fuse-ld=lld --ld-path=$CXX_DIR/ld64.lld $ST_LTO_EXE_LDFLAGS"
            fi
        fi
    fi
    LTO_DIR="$WORK_DIR/build-spirv-tools-lto"
    cmake "${COMMON_CMAKE[@]}" \
        -S "$ST_SRC" \
        -B "$LTO_DIR" \
        -DCMAKE_C_FLAGS="$ST_LTO_C_FLAGS" \
        -DCMAKE_CXX_FLAGS="$ST_LTO_CXX_FLAGS" \
        -DCMAKE_EXE_LINKER_FLAGS="$ST_LTO_EXE_LDFLAGS" \
        -DSPIRV-Headers_SOURCE_DIR="$SH_SRC" \
        -DSPIRV_SKIP_TESTS=ON \
        -DSPIRV_SKIP_EXECUTABLES=OFF \
        -DSPIRV_WERROR=OFF \
        -DBUILD_SHARED_LIBS=OFF \
        -DSPIRV_TOOLS_BUILD_STATIC=ON
    ninja -C "$LTO_DIR" -j "$JOBS" spirv-opt spirv-val spirv-as spirv-dis
    for cli_tool in spirv-opt spirv-val spirv-as spirv-dis; do
        if [[ -f "$LTO_DIR/tools/$cli_tool" ]]; then
            install -m 755 "$LTO_DIR/tools/$cli_tool" "$STAGE_INSTALL_DIR/bin/$cli_tool"
            if [[ "$HOST_OS" == "macos" ]]; then
                strip -x "$STAGE_INSTALL_DIR/bin/$cli_tool"
            elif command -v strip >/dev/null 2>&1; then
                strip "$STAGE_INSTALL_DIR/bin/$cli_tool"
            fi
        fi
    done
fi

echo "=== 3. Building & installing SPIRV-Cross (CLI + static libs + headers) ==="
cmake "${COMMON_CMAKE[@]}" \
    -S "$SC_SRC" \
    -B "$WORK_DIR/build-spirv-cross" \
    -DSPIRV_CROSS_CLI=ON \
    -DSPIRV_CROSS_ENABLE_TESTS=OFF \
    -DSPIRV_CROSS_STATIC=ON \
    -DSPIRV_CROSS_SHARED=OFF \
    -DSPIRV_CROSS_ENABLE_GLSL=ON \
    -DSPIRV_CROSS_ENABLE_HLSL=ON \
    -DSPIRV_CROSS_ENABLE_MSL=ON \
    -DSPIRV_CROSS_ENABLE_REFLECT=ON
ninja -C "$WORK_DIR/build-spirv-cross" -j "$JOBS"
cmake --install "$WORK_DIR/build-spirv-cross" --strip
"$PYTHON3_BIN" "$SCRIPT_DIR/fix-shader-pkgconfig.py" "$STAGE_INSTALL_DIR"

echo "=== 4. End-to-end SPIR-V -> spirv-opt -O -> spirv-val -> spirv-cross (MSL) smoke test ==="
SMOKE_DIR="$WORK_DIR/smoke"
rm -rf "$SMOKE_DIR"
mkdir -p "$SMOKE_DIR"
cat > "$SMOKE_DIR/test.spvasm" <<'SPV'
               OpCapability Shader
               OpMemoryModel Logical GLSL450
               OpEntryPoint Fragment %main "main" %in_color %out_color
               OpExecutionMode %main OriginUpperLeft
               OpDecorate %in_color Location 0
               OpDecorate %out_color Location 0
       %void = OpTypeVoid
         %fn = OpTypeFunction %void
      %float = OpTypeFloat 32
    %v4float = OpTypeVector %float 4
   %ptr_in   = OpTypePointer Input %v4float
   %ptr_out  = OpTypePointer Output %v4float
   %in_color = OpVariable %ptr_in Input
  %out_color = OpVariable %ptr_out Output
    %f_half  = OpConstant %float 0.5
    %v_half  = OpConstantComposite %v4float %f_half %f_half %f_half %f_half
       %main = OpFunction %void None %fn
      %entry = OpLabel
        %val = OpLoad %v4float %in_color
       %val2 = OpLoad %v4float %in_color
        %sum = OpFAdd %v4float %val %val2
        %res = OpFMul %v4float %sum %v_half
               OpStore %out_color %res
               OpReturn
               OpFunctionEnd
SPV

"$STAGE_INSTALL_DIR/bin/spirv-as" --target-env vulkan1.1 "$SMOKE_DIR/test.spvasm" -o "$SMOKE_DIR/in.spv"
"$STAGE_INSTALL_DIR/bin/spirv-opt" -O "$SMOKE_DIR/in.spv" -o "$SMOKE_DIR/out.spv"
"$STAGE_INSTALL_DIR/bin/spirv-val" --target-env vulkan1.1 "$SMOKE_DIR/out.spv"
"$STAGE_INSTALL_DIR/bin/spirv-cross" --msl --msl-version 20400 --msl-ios "$SMOKE_DIR/out.spv" --output "$SMOKE_DIR/out.metal"
grep -q "fragment main0_out main0" "$SMOKE_DIR/out.metal"

# Verify installed static SDK archives contain portable native objects (not LLVM bitcode)
# and link cleanly as a standalone C++ consumer.
for archive in "$STAGE_INSTALL_DIR"/lib/libSPIRV-Tools*.a; do
    [[ -f "$archive" ]] || continue
    first_member="$(ar t "$archive" | grep '\.o$' | head -n 1 || true)"
    if [[ -n "$first_member" ]]; then
        ar p "$archive" "$first_member" > "$SMOKE_DIR/member.o"
        member_type="$(file -b "$SMOKE_DIR/member.o")"
        if [[ "$member_type" == *"bitcode"* ]]; then
            echo "ERROR: $archive($first_member) contains LLVM bitcode ($member_type); SDK archives must be native objects." >&2
            exit 1
        fi
    fi
done
cat > "$SMOKE_DIR/sdk_smoke.cpp" <<'SDKCPP'
#include <spirv-tools/optimizer.hpp>
int main() {
    spvtools::Optimizer opt(SPV_ENV_VULKAN_1_1);
    opt.RegisterPerformancePasses();
    return 0;
}
SDKCPP
SDK_TEST_CXX="${CXX:-clang++}"
SDK_TEST_FLAGS=(-std=c++17 -O2 -I"$STAGE_INSTALL_DIR/include")
if [[ "$HOST_OS" == "macos" ]]; then
    SDK_TEST_FLAGS+=(-isysroot "$(xcrun --show-sdk-path)")
fi
"$SDK_TEST_CXX" "${SDK_TEST_FLAGS[@]}" "$SMOKE_DIR/sdk_smoke.cpp" \
    "$STAGE_INSTALL_DIR/lib/libSPIRV-Tools-opt.a" "$STAGE_INSTALL_DIR/lib/libSPIRV-Tools.a" \
    -o "$SMOKE_DIR/sdk_smoke"
"$SMOKE_DIR/sdk_smoke"
if [[ "$HOST_OS" == "macos" && -x /usr/bin/clang++ && "$(command -v "$SDK_TEST_CXX" 2>/dev/null || echo "$SDK_TEST_CXX")" != "/usr/bin/clang++" ]]; then
    /usr/bin/clang++ -std=c++17 -O2 -I"$STAGE_INSTALL_DIR/include" "$SMOKE_DIR/sdk_smoke.cpp" \
        "$STAGE_INSTALL_DIR/lib/libSPIRV-Tools-opt.a" "$STAGE_INSTALL_DIR/lib/libSPIRV-Tools.a" \
        -o "$SMOKE_DIR/sdk_smoke_apple"
    "$SMOKE_DIR/sdk_smoke_apple"
fi
echo "Shader smoke check PASSED (spirv-as -> spirv-opt -O -> spirv-val -> spirv-cross MSL + native SDK link)."
rm -rf "$SMOKE_DIR"

write_toolchain_info "$STAGE_INSTALL_DIR" "shaders" "$VERSION" "$HOST_OS" "$HOST_ARCH" \
    "{\"cli\": [\"spirv-opt\", \"spirv-val\", \"spirv-as\", \"spirv-dis\", \"spirv-cross\"], \"sdk_libs\": true, \"pgo\": $ENABLE_PGO, \"lto\": $ENABLE_LTO}"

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
