#!/usr/bin/env bash
# Consumer installer for call-me-sensei-app/compiler-toolchain (for Angelo, UE 5.9, and CI).
# Downloads pinned GitHub Release artifacts (or installs from a local --from-dir),
# verifies SHA-256 checksums, extracts cleanly, and writes <prefix>/env.sh.
set -euo pipefail

SCRIPT_SRC="${BASH_SOURCE[0]:-}"
if [[ -n "$SCRIPT_SRC" && -f "$SCRIPT_SRC" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_SRC")" && pwd)"
    TOOLCHAIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
    TOOLCHAIN_JSON="$TOOLCHAIN_ROOT/toolchain.json"
else
    TOOLCHAIN_JSON=""
fi

REPO="call-me-sensei-app/compiler-toolchain"
VERSION=""
if [[ -f "$TOOLCHAIN_JSON" ]] && command -v python3 >/dev/null 2>&1; then
    VERSION="v$(python3 -c "import json; print(json.load(open('$TOOLCHAIN_JSON'))['version'])")"
fi

COMPONENTS="llvm,shaders,cpython"
PREFIX="${HOME}/.compiler-toolchain"
FROM_DIR=""
OS_OVERRIDE=""
ARCH_OVERRIDE=""
VERIFY="1"

usage() {
    cat <<EOF
Usage: $0 [options]

Download (or copy from --from-dir), verify SHA-256 checksums, and install
pre-built compiler-toolchain artifacts into --prefix.

Options:
  --version TAG       GitHub release tag (e.g. v2026.12.1; default: ${VERSION:-latest})
  --components LIST   Comma-separated subset of: llvm,shaders,cpython (default: $COMPONENTS)
  --prefix DIR        Installation directory (default: $PREFIX)
  --from-dir DIR      Install from a local dist/ directory instead of GitHub Releases
  --repo OWNER/REPO   GitHub repo (default: $REPO)
  --os OS             Override OS (macos|linux)
  --arch ARCH         Override arch (arm64|x86_64)
  --no-verify         Skip SHA256SUMS.txt verification (not recommended)
  -h, --help          Show this help
EOF
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) VERSION="$2"; shift 2 ;;
        --components) COMPONENTS="$2"; shift 2 ;;
        --prefix) PREFIX="$2"; shift 2 ;;
        --from-dir) FROM_DIR="$2"; shift 2 ;;
        --repo) REPO="$2"; shift 2 ;;
        --os) OS_OVERRIDE="$2"; shift 2 ;;
        --arch) ARCH_OVERRIDE="$2"; shift 2 ;;
        --no-verify) VERIFY="0"; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

detect_os() {
    case "$(uname -s)" in
        Darwin) echo "macos" ;;
        Linux)  echo "linux" ;;
        *)      echo "Unsupported OS: $(uname -s)" >&2; exit 1 ;;
    esac
}

detect_arch() {
    case "$(uname -m)" in
        arm64|aarch64) echo "arm64" ;;
        x86_64|amd64)  echo "x86_64" ;;
        *)             echo "Unsupported arch: $(uname -m)" >&2; exit 1 ;;
    esac
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

HOST_OS="${OS_OVERRIDE:-$(detect_os)}"
HOST_ARCH="${ARCH_OVERRIDE:-$(detect_arch)}"

resolve_latest_version() {
    if [[ -n "$FROM_DIR" && -f "$FROM_DIR/SHA256SUMS.txt" ]]; then
        local from_ver
        from_ver="$(awk '{print $2}' "$FROM_DIR/SHA256SUMS.txt" | sed -nE 's/^(llvm|shaders|cpython)-([0-9]+\.[0-9]+\.[0-9]+)-.*/v\2/p' | head -n 1)"
        if [[ -n "$from_ver" ]]; then
            echo "$from_ver"
            return 0
        fi
    fi

    # 1. Try GitHub latest release redirect (https://github.com/<repo>/releases/latest -> .../tag/<TAG>)
    local loc tag
    loc="$(curl -fsSI "https://github.com/${REPO}/releases/latest" 2>/dev/null | tr -d '\r' | awk 'tolower($1)=="location:"{print $2}' | tail -n 1 || true)"
    tag="${loc##*/}"
    if [[ -n "$tag" && "$tag" != "releases" && "$tag" != "latest" ]]; then
        echo "$tag"
        return 0
    fi

    # 2. Fallback: read pinned version from main's toolchain.json
    local json_ver
    json_ver="$(curl -fsSL "https://raw.githubusercontent.com/${REPO}/main/toolchain.json" 2>/dev/null | sed -nE 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1 || true)"
    if [[ -n "$json_ver" ]]; then
        echo "v${json_ver#v}"
        return 0
    fi
    return 1
}

if [[ -z "$VERSION" || "$VERSION" == "latest" ]]; then
    VERSION="$(resolve_latest_version || true)"
fi

if [[ -z "$VERSION" ]]; then
    echo "ERROR: Could not resolve latest release tag; pass --version TAG explicitly" >&2
    exit 1
fi
VER_STRIPPED="${VERSION#v}"

mkdir -p "$PREFIX"
PREFIX="$(cd "$PREFIX" && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

BASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"

fetch_file() {
    local filename="$1"
    local dest="$2"
    if [[ -n "$FROM_DIR" ]]; then
        if [[ ! -f "$FROM_DIR/$filename" ]]; then
            echo "ERROR: Missing file in $FROM_DIR: $filename" >&2
            exit 1
        fi
        cp "$FROM_DIR/$filename" "$dest"
    else
        echo "Downloading ${BASE_URL}/${filename} ..."
        curl -fL --retry 3 --retry-delay 2 "${BASE_URL}/${filename}" -o "$dest"
    fi
}

SUMS_FILE="$TMP_DIR/SHA256SUMS.txt"
if [[ "$VERIFY" == "1" ]]; then
    fetch_file "SHA256SUMS.txt" "$SUMS_FILE"
fi

IFS=',' read -r -a COMP_LIST <<< "$COMPONENTS"
INSTALLED_PATHS=()

for comp in "${COMP_LIST[@]}"; do
    case "$comp" in
        llvm|shaders|cpython) ;;
        *) echo "ERROR: Unknown component '$comp'" >&2; exit 1 ;;
    esac

    PKG_NAME="${comp}-${VER_STRIPPED}-${HOST_OS}-${HOST_ARCH}"
    TARBALL="${PKG_NAME}.tar.gz"
    LOCAL_TAR="$TMP_DIR/$TARBALL"

    fetch_file "$TARBALL" "$LOCAL_TAR"

    if [[ "$VERIFY" == "1" ]]; then
        EXPECTED="$(awk -v f="$TARBALL" '$2 == f {print $1}' "$SUMS_FILE")"
        if [[ -z "$EXPECTED" ]]; then
            echo "ERROR: No checksum found for $TARBALL in SHA256SUMS.txt" >&2
            exit 1
        fi
        ACTUAL="$(sha256_of "$LOCAL_TAR")"
        if [[ "$ACTUAL" != "$EXPECTED" ]]; then
            echo "ERROR: SHA-256 mismatch for $TARBALL!" >&2
            echo "  expected: $EXPECTED" >&2
            echo "  actual:   $ACTUAL" >&2
            exit 1
        fi
        echo "Verified SHA-256 for $TARBALL"
    fi

    rm -rf "$PREFIX/$comp" "$PREFIX/$PKG_NAME"
    tar -C "$PREFIX" -xzf "$LOCAL_TAR"
    mv "$PREFIX/$PKG_NAME" "$PREFIX/$comp"
    INSTALLED_PATHS+=("$comp")
    echo "Installed $comp -> $PREFIX/$comp"
done

# Generate convenience environment file
ENV_FILE="$PREFIX/env.sh"
cat > "$ENV_FILE" <<EOF
# Generated by compiler-toolchain install.sh (${VERSION}, ${HOST_OS}-${HOST_ARCH})
export COMPILER_TOOLCHAIN_DIR="$PREFIX"
EOF

if [[ -d "$PREFIX/llvm/bin" ]]; then
    cat >> "$ENV_FILE" <<'EOF'
export COMPILER_TOOLCHAIN_LLVM_DIR="$COMPILER_TOOLCHAIN_DIR/llvm"
export PATH="$COMPILER_TOOLCHAIN_LLVM_DIR/bin:$PATH"
EOF
fi

if [[ -d "$PREFIX/shaders/bin" ]]; then
    cat >> "$ENV_FILE" <<'EOF'
export COMPILER_TOOLCHAIN_SHADERS_DIR="$COMPILER_TOOLCHAIN_DIR/shaders"
export PATH="$COMPILER_TOOLCHAIN_SHADERS_DIR/bin:$PATH"
export CMAKE_PREFIX_PATH="$COMPILER_TOOLCHAIN_SHADERS_DIR:${CMAKE_PREFIX_PATH:-}"
EOF
fi

if [[ -d "$PREFIX/cpython/bin" ]]; then
    cat >> "$ENV_FILE" <<'EOF'
export COMPILER_TOOLCHAIN_CPYTHON_DIR="$COMPILER_TOOLCHAIN_DIR/cpython"
export PATH="$COMPILER_TOOLCHAIN_CPYTHON_DIR/bin:$PATH"
EOF
fi

echo ""
echo "Compiler Toolchain ${VERSION} installed to: $PREFIX"
echo "Activate in your shell / CI with:"
echo "  source \"$ENV_FILE\""
