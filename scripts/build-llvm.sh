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

DIST_COMPONENTS="clang;clang-resource-headers;lld;LTO;opt;llc;llvm-ar;llvm-ranlib;llvm-nm;llvm-objcopy;llvm-objdump;llvm-readobj;llvm-strip;llvm-symbolizer;llvm-config;dsymutil"

CMAKE_ARGS=(
    -G Ninja
    -S "$SRC_DIR/llvm"
    -B "$BUILD_DIR"
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_INSTALL_PREFIX="$PREFIX"
    -DLLVM_ENABLE_PROJECTS="clang;lld"
    -DLLVM_TARGETS_TO_BUILD="$TARGETS"
    -DLLVM_DISTRIBUTION_COMPONENTS="$DIST_COMPONENTS"
    -DLLVM_ENABLE_ASSERTIONS=OFF
    -DLLVM_INCLUDE_EXAMPLES=OFF
    -DLLVM_INCLUDE_BENCHMARKS=OFF
    -DLLVM_INCLUDE_TESTS=OFF
    -DLLVM_BUILD_DOCS=OFF
    -DLLVM_ENABLE_ZSTD=OFF
    -DCLANG_ENABLE_CIR=OFF
    -DCLANG_ENABLE_OBJC_REWRITER=OFF
    -DCLANG_ENABLE_STATIC_ANALYZER=OFF
    -DCLANG_VENDOR="Compiler Toolchain ${VERSION}"
)

if [[ "$HOST_OS" == "macos" ]]; then
    CMAKE_ARGS+=(-DCMAKE_OSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}")
fi

if [[ "$USE_CCACHE" == "1" ]] && command -v ccache >/dev/null 2>&1; then
    CMAKE_ARGS+=(
        -DCMAKE_C_COMPILER_LAUNCHER=ccache
        -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
    )
fi

echo "=== Configuring LLVM/Clang/LLD ($PKG_NAME, targets=$TARGETS) ==="
cmake "${CMAKE_ARGS[@]}"

echo "=== Building & installing stripped distribution (jobs=$JOBS) ==="
rm -rf "$PREFIX"
ninja -C "$BUILD_DIR" -j "$JOBS" install-distribution-stripped

echo "=== Running LLVM/Clang/LLD smoke verification ==="
"$PREFIX/bin/clang++" --version
"$PREFIX/bin/ld64.lld" --version
"$PREFIX/bin/ld.lld" --version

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
"$PREFIX/bin/clang++" "${SMOKE_FLAGS[@]}" "$SMOKE_DIR/smoke.cpp" -o "$SMOKE_DIR/smoke"
"$SMOKE_DIR/smoke"
rm -rf "$SMOKE_DIR"

EXTRA_JSON="$("$PYTHON3_BIN" -c "import json; print(json.dumps({'targets': '$TARGETS', 'components': '$DIST_COMPONENTS'.split(';')}))")"
write_toolchain_info "$PREFIX" "llvm" "$VERSION" "$HOST_OS" "$HOST_ARCH" "$EXTRA_JSON"

if [[ "$SKIP_PACKAGE" == "0" ]]; then
    package_tarball "$(dirname "$PREFIX")" "$(basename "$PREFIX")" "$DIST_DIR/${PKG_NAME}.tar.gz"
    update_sha256sums "$DIST_DIR"
fi
