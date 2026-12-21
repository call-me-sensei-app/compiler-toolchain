#!/usr/bin/env bash
# Build one or more compiler-toolchain components and generate SHA256SUMS.txt + release-manifest.json.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

VERSION="$(json_get version)"
COMPONENTS="llvm,shaders,cpython"
DIST_DIR="$TOOLCHAIN_ROOT/dist"
JOBS="$(cpu_count)"
EXTRA_ARGS=()

usage() {
    cat <<EOF
Usage: $0 [options]

Options:
  --version VER          Release version without leading 'v' (default: $VERSION)
  --components LIST      Comma-separated subset of: llvm,shaders,cpython (default: $COMPONENTS)
  --dist-dir DIR         Output artifact directory (default: $DIST_DIR)
  --jobs N               Parallel jobs (default: $JOBS)
  --ccache               Enable ccache for LLVM and shader builds
  --no-pgo               Disable 2-stage PGO for LLVM and shader builds
  --no-lto               Disable ThinLTO + Ext-TSP for LLVM and shader builds
  -h, --help             Show this help
EOF
    exit 1
}

USE_CCACHE="0"
ENABLE_PGO="1"
ENABLE_LTO="1"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) VERSION="$2"; shift 2 ;;
        --components) COMPONENTS="$2"; shift 2 ;;
        --dist-dir) DIST_DIR="$2"; shift 2 ;;
        --jobs) JOBS="$2"; shift 2 ;;
        --ccache) USE_CCACHE="1"; shift ;;
        --no-pgo) ENABLE_PGO="0"; shift ;;
        --no-lto) ENABLE_LTO="0"; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

mkdir -p "$DIST_DIR"
IFS=',' read -r -a COMP_LIST <<< "$COMPONENTS"

for comp in "${COMP_LIST[@]}"; do
    case "$comp" in
        llvm)
            ARGS=(--version "$VERSION" --dist-dir "$DIST_DIR" --jobs "$JOBS" --zstd on)
            [[ "$ENABLE_PGO" == "1" ]] && ARGS+=(--pgo)
            [[ "$ENABLE_LTO" == "1" ]] && ARGS+=(--lto)
            [[ "$USE_CCACHE" == "1" ]] && ARGS+=(--ccache)
            "$SCRIPT_DIR/build-llvm.sh" "${ARGS[@]}"
            ;;
        shaders)
            ARGS=(--version "$VERSION" --dist-dir "$DIST_DIR" --jobs "$JOBS")
            [[ "$ENABLE_PGO" == "1" ]] && ARGS+=(--pgo)
            [[ "$ENABLE_LTO" == "1" ]] && ARGS+=(--lto)
            [[ "$USE_CCACHE" == "1" ]] && ARGS+=(--ccache)
            "$SCRIPT_DIR/build-shaders.sh" "${ARGS[@]}"
            ;;
        cpython)
            "$SCRIPT_DIR/build-cpython.sh" --version "$VERSION" --dist-dir "$DIST_DIR" --jobs "$JOBS"
            ;;
        *)
            echo "ERROR: Unknown component '$comp' (expected llvm, shaders, or cpython)" >&2
            exit 1
            ;;
    esac
done

update_sha256sums "$DIST_DIR"

"$PYTHON3_BIN" - "$TOOLCHAIN_JSON" "$DIST_DIR" "$VERSION" <<'PY'
import datetime, hashlib, json, os, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    pins = json.load(f)
dist_dir, version = sys.argv[2], sys.argv[3]
artifacts = []
for name in sorted(os.listdir(dist_dir)):
    if not name.endswith(".tar.gz"):
        continue
    path = os.path.join(dist_dir, name)
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    artifacts.append({
        "name": name,
        "size_bytes": os.path.getsize(path),
        "sha256": h.hexdigest(),
    })
manifest = {
    "version": version,
    "generated_at_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "components": pins["components"],
    "artifacts": artifacts,
}
with open(os.path.join(dist_dir, "release-manifest.json"), "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2)
    f.write("\n")
print(f"Wrote {os.path.join(dist_dir, 'release-manifest.json')} ({len(artifacts)} artifact(s))")
PY
