#!/usr/bin/env bash
# Build & package call-me-sensei-app/cpython (100% cp313 ABI-compatible CPython 3.13.13).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

VERSION="$(json_get version)"
HOST_OS="$(detect_os)"
HOST_ARCH="$(detect_arch)"
JOBS="$(cpu_count)"
WORK_DIR="$TOOLCHAIN_ROOT/.work/cpython-${HOST_OS}-${HOST_ARCH}"
DIST_DIR="$TOOLCHAIN_ROOT/dist"
SRC_OVERRIDE="${TOOLCHAIN_LOCAL_CPYTHON_DIR:-${ANGELO_LOCAL_CPYTHON_DIR:-}}"
SEAL_BYTECODE="1"
ENABLE_PGO="1"
ENABLE_LTO="1"
SKIP_PACKAGE="0"
PREFIX=""

usage() {
    cat <<EOF
Usage: $0 [options]

Build and package call-me-sensei-app/cpython (CPython 3.13.13 with tail-call interp,
NEON/SSE2 SIMD _sre/fastsearch/_json/UTF-8, Eisel-Lemire/Schubfach, libdeflate 1.27,
zlib-ng, OpenSSL 3.5.6, Angelo Clang 24 PGO, ThinLTO + Ext-TSP).

Options:
  --version VER       Release version without leading 'v' (default: $VERSION)
  --jobs N            Parallel build jobs (default: $JOBS)
  --work-dir DIR      Scratch checkout & build directory (default: $WORK_DIR)
  --dist-dir DIR      Output directory for tarball + SHA256SUMS.txt (default: $DIST_DIR)
  --prefix DIR        Install prefix (default: <work-dir>/stage/cpython-<ver>-<os>-<arch>)
  --src-dir DIR       Use local cpython checkout
  --no-pgo            Skip PGO (faster dev test builds)
  --no-lto            Disable LTO
  --no-seal-bytecode  Skip precompiling checked-hash sealed stdlib .pyc
  --skip-package      Install into --prefix without creating a .tar.gz tarball
  -h, --help          Show this help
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
        --src-dir) SRC_OVERRIDE="$2"; shift 2 ;;
        --no-pgo) ENABLE_PGO="0"; shift ;;
        --no-lto) ENABLE_LTO="0"; shift ;;
        --no-seal-bytecode) SEAL_BYTECODE="0"; shift ;;
        --skip-package) SKIP_PACKAGE="1"; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

PKG_NAME="cpython-${VERSION}-${HOST_OS}-${HOST_ARCH}"
STAGE_PARENT="$WORK_DIR/stage"
PREFIX="${PREFIX:-$STAGE_PARENT/$PKG_NAME}"

mkdir -p "$WORK_DIR" "$DIST_DIR"
SRC_DIR="$(fetch_pinned_repo cpython "$WORK_DIR/src/cpython" "$SRC_OVERRIDE")"

BUILD_ARGS=(
    --prefix "$PREFIX"
    --work-dir "$WORK_DIR/build"
    --jobs "$JOBS"
)
[[ "$SEAL_BYTECODE" == "1" ]] && BUILD_ARGS+=(--seal-bytecode)
[[ "$ENABLE_PGO" == "0" ]] && BUILD_ARGS+=(--no-pgo)
[[ "$ENABLE_LTO" == "0" ]] && BUILD_ARGS+=(--no-lto)

rm -rf "$PREFIX"
echo "=== Building CPython 3.13 ($PKG_NAME) ==="
if [[ "$HOST_OS" == "macos" ]]; then
    "$SRC_DIR/Tools/angelo/build_macos.sh" "${BUILD_ARGS[@]}"
else
    "$SRC_DIR/Tools/angelo/build_linux.sh" "${BUILD_ARGS[@]}"
fi

echo "=== Running CPython smoke verification ==="
PY="$PREFIX/bin/python3.13"
"$PY" -c "import json, ssl, sys, sysconfig, zlib; print(sys.version); print('tail_call=', sysconfig.get_config_var('Py_TAIL_CALL_INTERP'), 'libdeflate=', getattr(zlib, '_LIBDEFLATE_VERSION', None), 'zlib=', zlib.ZLIB_RUNTIME_VERSION, 'ssl=', ssl.OPENSSL_VERSION); assert json.loads(json.dumps({'ok': 'hello' * 64}))['ok'] == 'hello' * 64"

write_toolchain_info "$PREFIX" "cpython" "$VERSION" "$HOST_OS" "$HOST_ARCH" \
    "{\"pgo\": $ENABLE_PGO, \"lto\": $ENABLE_LTO, \"seal_bytecode\": $SEAL_BYTECODE}"

if [[ "$SKIP_PACKAGE" == "0" ]]; then
    package_tarball "$(dirname "$PREFIX")" "$(basename "$PREFIX")" "$DIST_DIR/${PKG_NAME}.tar.gz"
    update_sha256sums "$DIST_DIR"
fi
