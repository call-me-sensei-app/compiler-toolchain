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

COMMON_CMAKE=(
    -G Ninja
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_INSTALL_PREFIX="$PREFIX"
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON
)
if [[ "$HOST_OS" == "macos" ]]; then
    COMMON_CMAKE+=(-DCMAKE_OSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}")
fi
if [[ "$USE_CCACHE" == "1" ]] && command -v ccache >/dev/null 2>&1; then
    COMMON_CMAKE+=(
        -DCMAKE_C_COMPILER_LAUNCHER=ccache
        -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
    )
fi

rm -rf "$PREFIX"

echo "=== 1. Building & installing SPIRV-Headers ==="
cmake "${COMMON_CMAKE[@]}" -S "$SH_SRC" -B "$WORK_DIR/build-spirv-headers"
cmake --install "$WORK_DIR/build-spirv-headers"

echo "=== 2. Building & installing SPIRV-Tools (CLIs + static libs + headers) ==="
cmake "${COMMON_CMAKE[@]}" \
    -S "$ST_SRC" \
    -B "$WORK_DIR/build-spirv-tools" \
    -DSPIRV-Headers_SOURCE_DIR="$SH_SRC" \
    -DSPIRV_SKIP_TESTS=ON \
    -DSPIRV_SKIP_EXECUTABLES=OFF \
    -DSPIRV_WERROR=OFF \
    -DBUILD_SHARED_LIBS=OFF \
    -DSPIRV_TOOLS_BUILD_STATIC=ON
ninja -C "$WORK_DIR/build-spirv-tools" -j "$JOBS"
cmake --install "$WORK_DIR/build-spirv-tools" --strip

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

"$PREFIX/bin/spirv-as" --target-env vulkan1.1 "$SMOKE_DIR/test.spvasm" -o "$SMOKE_DIR/in.spv"
"$PREFIX/bin/spirv-opt" -O "$SMOKE_DIR/in.spv" -o "$SMOKE_DIR/out.spv"
"$PREFIX/bin/spirv-val" --target-env vulkan1.1 "$SMOKE_DIR/out.spv"
"$PREFIX/bin/spirv-cross" --msl --msl-version 20400 --msl-ios "$SMOKE_DIR/out.spv" --output "$SMOKE_DIR/out.metal"
grep -q "fragment main0_out main0" "$SMOKE_DIR/out.metal"
echo "Shader smoke check PASSED (spirv-as -> spirv-opt -O -> spirv-val -> spirv-cross MSL)."
rm -rf "$SMOKE_DIR"

write_toolchain_info "$PREFIX" "shaders" "$VERSION" "$HOST_OS" "$HOST_ARCH" \
    '{"cli": ["spirv-opt", "spirv-val", "spirv-as", "spirv-dis", "spirv-cross"], "sdk_libs": true}'

if [[ "$SKIP_PACKAGE" == "0" ]]; then
    package_tarball "$(dirname "$PREFIX")" "$(basename "$PREFIX")" "$DIST_DIR/${PKG_NAME}.tar.gz"
    update_sha256sums "$DIST_DIR"
fi
