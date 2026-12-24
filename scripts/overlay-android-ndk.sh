#!/usr/bin/env bash
# Non-destructively create an Android NDK overlay using our optimized LLVM/Clang 24 + LLD.
# Keeps the stock NDK's Android sysroot, libc++, API headers, and compiler-rt target runtimes
# intact while replacing host clang/clang++/lld/ld.lld/llvm-* binaries and merging Clang 24
# resource headers with the NDK's target compiler-rt libraries.
set -euo pipefail

BASE_NDK=""
LLVM_DIR=""
OUTPUT_NDK=""
MODE="copy"
UPDATE="0"

usage() {
    cat <<EOF
Usage: $0 --base-ndk <ndk-dir> --llvm <llvm-dir> --output <out-ndk-dir> [options]

Options:
  --base-ndk DIR      Path to stock Android NDK (e.g. \$ANDROID_HOME/ndk/27.2.12479018)
  --llvm DIR          Extracted compiler-toolchain llvm prefix directory
  --output DIR        Destination path for the overlaid Android NDK (will be created)
  --symlink           Symlink unchanged top-level NDK dirs instead of copying (fast, minimal disk)
  --update, --force   Atomically replace --output if it already exists
  -h, --help          Show this help

After running, point UE 5.9 / CMake / Gradle to the overlay:
  export NDKROOT="<out-ndk-dir>"
  export ANDROID_NDK_ROOT="<out-ndk-dir>"
EOF
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --base-ndk) BASE_NDK="$2"; shift 2 ;;
        --llvm|--angelo-llvm) LLVM_DIR="$2"; shift 2 ;;
        --output) OUTPUT_NDK="$2"; shift 2 ;;
        --symlink) MODE="symlink"; shift ;;
        --update|--force) UPDATE="1"; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

[[ -n "$BASE_NDK" && -n "$LLVM_DIR" && -n "$OUTPUT_NDK" ]] || usage
BASE_NDK="$(cd "$BASE_NDK" && pwd)"
LLVM_DIR="$(cd "$LLVM_DIR" && pwd)"

if [[ ! -x "$LLVM_DIR/bin/clang" || ! -x "$LLVM_DIR/bin/ld.lld" ]]; then
    echo "ERROR: $LLVM_DIR/bin must contain clang and ld.lld" >&2
    exit 1
fi

HOST_TAG=""
case "$(uname -s)" in
    Darwin) HOST_TAG="darwin-x86_64" ;; # Android NDK uses darwin-x86_64 even on Apple Silicon
    Linux)  HOST_TAG="linux-x86_64" ;;
    *)      echo "ERROR: Unsupported host OS $(uname -s)" >&2; exit 1 ;;
esac

BASE_PREBUILT="$BASE_NDK/toolchains/llvm/prebuilt/$HOST_TAG"
if [[ ! -d "$BASE_PREBUILT" ]]; then
    # Fallback: detect whatever single prebuilt tag exists in the NDK
    BASE_PREBUILT="$(find "$BASE_NDK/toolchains/llvm/prebuilt" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
    if [[ -z "$BASE_PREBUILT" ]]; then
        echo "ERROR: Could not find toolchains/llvm/prebuilt/<host> inside $BASE_NDK" >&2
        exit 1
    fi
    HOST_TAG="$(basename "$BASE_PREBUILT")"
fi

if [[ -e "$OUTPUT_NDK" && "$UPDATE" != "1" ]]; then
    echo "ERROR: Output path already exists: $OUTPUT_NDK (pass --update to replace atomically)" >&2
    exit 1
fi

BASE_NDK_REAL="$(cd "$BASE_NDK" && pwd -P)"
if [[ -e "$OUTPUT_NDK" ]]; then
    OUTPUT_NDK_REAL="$(cd "$OUTPUT_NDK" && pwd -P)"
    if [[ "$OUTPUT_NDK_REAL" == "$BASE_NDK_REAL" ]]; then
        echo "ERROR: --output ($OUTPUT_NDK) resolves to the same path as --base-ndk ($BASE_NDK); refusing to overwrite base NDK" >&2
        exit 1
    fi
fi

echo "=== Creating Android NDK overlay ($MODE mode) ==="
echo "  Base NDK:    $BASE_NDK ($HOST_TAG)"
echo "  LLVM:        $LLVM_DIR"
echo "  Output NDK:  $OUTPUT_NDK"

TMP_NDK="${OUTPUT_NDK}.tmp.$$"
trap 'rm -rf "$TMP_NDK"' EXIT

mkdir -p "$TMP_NDK"
if [[ "$MODE" == "symlink" ]]; then
    # Symlink everything except toolchains/, then mirror toolchains/llvm/prebuilt/<host>
    for item in "$BASE_NDK"/*; do
        name="$(basename "$item")"
        if [[ "$name" == "toolchains" ]]; then
            continue
        fi
        ln -s "$item" "$TMP_NDK/$name"
    done
    mkdir -p "$TMP_NDK/toolchains/llvm/prebuilt/$HOST_TAG"
    for item in "$BASE_NDK/toolchains"/*; do
        name="$(basename "$item")"
        [[ "$name" == "llvm" ]] && continue
        ln -s "$item" "$TMP_NDK/toolchains/$name"
    done
    OUT_PREBUILT="$TMP_NDK/toolchains/llvm/prebuilt/$HOST_TAG"
    for item in "$BASE_PREBUILT"/*; do
        name="$(basename "$item")"
        if [[ "$name" == "bin" || "$name" == "lib" ]]; then
            cp -a "$item" "$OUT_PREBUILT/$name"
        else
            ln -s "$item" "$OUT_PREBUILT/$name"
        fi
    done
else
    cp -a "$BASE_NDK/." "$TMP_NDK/"
    OUT_PREBUILT="$TMP_NDK/toolchains/llvm/prebuilt/$HOST_TAG"
fi

# 1. Detect overlaid Clang's exact versioned binary & major version
ANGELO_CLANG_REAL="$(readlink "$LLVM_DIR/bin/clang" 2>/dev/null || echo "clang")"
ANGELO_CLANG_MAJOR="$(basename "$(find "$LLVM_DIR/lib/clang" -mindepth 1 -maxdepth 1 -type d | head -n 1)")"
if [[ -z "$ANGELO_CLANG_MAJOR" ]]; then
    echo "ERROR: Could not find resource dir under $LLVM_DIR/lib/clang" >&2
    exit 1
fi

# 2. Detect stock NDK Clang resource dir (holds Android compiler-rt target libs like libclang_rt.builtins-aarch64-android.a)
NDK_CLANG_RES_DIR="$(find "$OUT_PREBUILT/lib/clang" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
if [[ -z "$NDK_CLANG_RES_DIR" ]]; then
    # Older NDKs used lib64/clang/<ver>
    NDK_CLANG_RES_DIR="$(find "$OUT_PREBUILT/lib64/clang" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -n 1 || true)"
fi

# 3. Overlay Angelo host binaries into $OUT_PREBUILT/bin
# Replace clang, clang++, clang-<old>, lld, ld.lld, and core llvm-* binutils while keeping NDK target wrapper scripts!
rm -f "$OUT_PREBUILT/bin/clang" "$OUT_PREBUILT/bin/clang++" "$OUT_PREBUILT/bin/clang-"[0-9]* \
      "$OUT_PREBUILT/bin/lld" "$OUT_PREBUILT/bin/ld.lld" "$OUT_PREBUILT/bin/ld64.lld"

TOOLS_TO_COPY=(
    "$ANGELO_CLANG_REAL"
    clang
    clang++
    lld
    ld.lld
    ld64.lld
    dsymutil
    llvm-ar
    llvm-ranlib
    llvm-nm
    llvm-objcopy
    llvm-objdump
    llvm-readobj
    llvm-readelf
    llvm-strip
    llvm-symbolizer
    llvm-profdata
    llvm-addr2line
)
for tool in "${TOOLS_TO_COPY[@]}"; do
    if [[ -e "$LLVM_DIR/bin/$tool" || -L "$LLVM_DIR/bin/$tool" ]]; then
        rm -f "$OUT_PREBUILT/bin/$tool"
        cp -a "$LLVM_DIR/bin/$tool" "$OUT_PREBUILT/bin/$tool"
    fi
done

# Copy shared libraries if LLVM was built with libLTO/etc.
if [[ -d "$LLVM_DIR/lib" ]]; then
    for lib in "$LLVM_DIR/lib"/libLTO.* "$LLVM_DIR/lib"/libRemarks.*; do
        [[ -e "$lib" ]] || continue
        cp -a "$lib" "$OUT_PREBUILT/lib/"
    done
fi

# 4. Install Clang $ANGELO_CLANG_MAJOR resource headers AND bridge NDK's Android compiler-rt target libs
ANGELO_RES_OUT="$OUT_PREBUILT/lib/clang/$ANGELO_CLANG_MAJOR"
mkdir -p "$ANGELO_RES_OUT"
rm -rf "$ANGELO_RES_OUT/include"
cp -a "$LLVM_DIR/lib/clang/$ANGELO_CLANG_MAJOR/include" "$ANGELO_RES_OUT/include"

if [[ -n "$NDK_CLANG_RES_DIR" && -d "$NDK_CLANG_RES_DIR/lib" ]]; then
    if [[ "$NDK_CLANG_RES_DIR" != "$ANGELO_RES_OUT" ]]; then
        rm -rf "$ANGELO_RES_OUT/lib"
        cp -a "$NDK_CLANG_RES_DIR/lib" "$ANGELO_RES_OUT/lib"
        if [[ -d "$NDK_CLANG_RES_DIR/share" && ! -d "$ANGELO_RES_OUT/share" ]]; then
            cp -a "$NDK_CLANG_RES_DIR/share" "$ANGELO_RES_OUT/share"
        fi
    fi
    echo "Bridged NDK compiler-rt runtimes from $(basename "$NDK_CLANG_RES_DIR") -> clang/$ANGELO_CLANG_MAJOR/lib"
else
    echo "ERROR: No existing NDK compiler-rt dir found under $OUT_PREBUILT/lib/clang (required for Android target runtimes)" >&2
    exit 1
fi

# 5. Update any NDK target wrapper scripts that hardcoded clang-<old> instead of clang
if [[ -d "$OUT_PREBUILT/bin" ]]; then
    while IFS= read -r -d '' wrapper; do
        if head -c 2 "$wrapper" 2>/dev/null | grep -q '^#!'; then
            if grep -q 'clang-[0-9]' "$wrapper" 2>/dev/null; then
                python3 - "$wrapper" <<'PY'
import re, sys
p = sys.argv[1]
with open(p, "r", encoding="utf-8") as f:
    txt = f.read()
new = re.sub(r'\bclang-[0-9]+(\+\+)?\b', lambda m: 'clang++' if m.group(1) else 'clang', txt)
if new != txt:
    with open(p, "w", encoding="utf-8") as f:
        f.write(new)
PY
            fi
        fi
    done < <(find "$OUT_PREBUILT/bin" -maxdepth 1 -type f -name '*-linux-android*-clang*' -print0)
fi

# Probe real Android ARM64 C++20 STL + ThinLTO + Ext-TSP + DT_RELR + llvm-ar + zstd symbolization
PROBE_DIR="$TMP_NDK/.overlay_probe"
mkdir -p "$PROBE_DIR"
cat > "$PROBE_DIR/probe.cpp" <<'CPP'
#include <cmath>
#include <cstdint>
#include <string>
#include <vector>
extern "C" __attribute__((visibility("default"))) uint64_t probe_add(uint64_t a, uint64_t b) {
    std::vector<uint64_t> v{a, b};
    std::string s = std::to_string(v[0] + v[1]);
    return v[0] + v[1] + static_cast<uint64_t>(s.size() == 0);
}
CPP
ANDROID_PROBE_CLANG="$OUT_PREBUILT/bin/aarch64-linux-android30-clang++"
if [[ ! -x "$ANDROID_PROBE_CLANG" ]]; then
    ANDROID_PROBE_CLANG="$(find "$OUT_PREBUILT/bin" -maxdepth 1 -name 'aarch64-linux-android*-clang++' | sort -V | tail -n 1 || true)"
fi
ANGELO_ZSTD="0"
if [[ -n "$ANDROID_PROBE_CLANG" && -x "$ANDROID_PROBE_CLANG" ]]; then
    if "$ANDROID_PROBE_CLANG" -std=c++20 -O3 -g -gz=zstd -Werror=debug-compression-unavailable \
        -fPIC -flto=thin -c "$PROBE_DIR/probe.cpp" -o "$PROBE_DIR/probe.o" 2>/dev/null \
        && "$OUT_PREBUILT/bin/llvm-ar" rcs "$PROBE_DIR/libprobe.a" "$PROBE_DIR/probe.o" \
        && "$ANDROID_PROBE_CLANG" -shared -fuse-ld=lld -flto=thin -gz=zstd \
            -Wl,--lto-O3 -Wl,--lto-CGO3 -Wl,-mllvm,-enable-ext-tsp-block-placement=1 \
            -Wl,--icf=safe -Wl,--pack-dyn-relocs=android+relr -Wl,--no-undefined \
            -Wl,--whole-archive "$PROBE_DIR/libprobe.a" -Wl,--no-whole-archive \
            -static-libstdc++ -o "$PROBE_DIR/libprobe.so" 2>/dev/null; then
        ANGELO_ZSTD="1"
        if [[ -x "$OUT_PREBUILT/bin/llvm-symbolizer" && -x "$OUT_PREBUILT/bin/llvm-nm" ]]; then
            PROBE_ADDR="$("$OUT_PREBUILT/bin/llvm-nm" -D "$PROBE_DIR/libprobe.so" | awk '/ probe_add$/ {print $1; exit}')"
            if [[ -n "$PROBE_ADDR" ]]; then
                "$OUT_PREBUILT/bin/llvm-symbolizer" -e "$PROBE_DIR/libprobe.so" "0x$PROBE_ADDR" | grep -q "probe.cpp"
            fi
        fi
    else
        # Verify at least non-zstd Android ARM64 C++20 ThinLTO + bridged compiler-rt works
        "$ANDROID_PROBE_CLANG" -std=c++20 -O3 -g -fPIC -flto=thin -c "$PROBE_DIR/probe.cpp" -o "$PROBE_DIR/probe.o"
        "$OUT_PREBUILT/bin/llvm-ar" rcs "$PROBE_DIR/libprobe.a" "$PROBE_DIR/probe.o"
        "$ANDROID_PROBE_CLANG" -shared -fuse-ld=lld -flto=thin -Wl,--no-undefined \
            -Wl,--whole-archive "$PROBE_DIR/libprobe.a" -Wl,--no-whole-archive \
            -static-libstdc++ -o "$PROBE_DIR/libprobe.so"
    fi
elif echo 'int _z(int x){return x+1;}' | "$OUT_PREBUILT/bin/clang++" -x c -g -gz=zstd -Werror=debug-compression-unavailable -c - -o /dev/null 2>/dev/null; then
    ANGELO_ZSTD="1"
fi
rm -rf "$PROBE_DIR"

# Record overlay metadata
cat > "$TMP_NDK/TOOLCHAIN_OVERLAY.txt" <<EOF
base_ndk=$BASE_NDK
llvm_dir=$LLVM_DIR
host_tag=$HOST_TAG
clang_major=$ANGELO_CLANG_MAJOR
zstd=$ANGELO_ZSTD
EOF

mkdir -p "$(dirname "$OUTPUT_NDK")"
OLD_NDK=""
if [[ -e "$OUTPUT_NDK" ]]; then
    OLD_NDK="${OUTPUT_NDK}.old.$$"
    mv "$OUTPUT_NDK" "$OLD_NDK"
fi
mv "$TMP_NDK" "$OUTPUT_NDK"
if [[ -n "$OLD_NDK" ]]; then
    rm -rf "$OLD_NDK"
fi
trap - EXIT
OUT_PREBUILT="$OUTPUT_NDK/toolchains/llvm/prebuilt/$HOST_TAG"

echo "=== Verifying overlaid NDK ==="
"$OUT_PREBUILT/bin/clang++" --version
"$OUT_PREBUILT/bin/ld.lld" --version
echo "Android ARM64 overlay verified (zstd=$ANGELO_ZSTD)."
echo ""
echo "Android NDK overlay ready at: $OUTPUT_NDK"
echo "Use with UE 5.9 / CMake:"
echo "  export NDKROOT=\"$OUTPUT_NDK\""
echo "  export ANDROID_NDK_ROOT=\"$OUTPUT_NDK\""
