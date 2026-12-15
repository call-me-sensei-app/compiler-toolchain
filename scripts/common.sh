#!/usr/bin/env bash
# Shared utilities for call-me-sensei-app/angelo-toolchain scripts.
set -euo pipefail

TOOLCHAIN_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOLCHAIN_JSON="${TOOLCHAIN_JSON:-$TOOLCHAIN_ROOT/toolchain.json}"

find_python3() {
    if command -v python3 >/dev/null 2>&1; then
        command -v python3
    elif [[ -x /opt/homebrew/bin/python3 ]]; then
        echo "/opt/homebrew/bin/python3"
    else
        echo "ERROR: python3 is required" >&2
        exit 1
    fi
}

PYTHON3_BIN="$(find_python3)"

json_get() {
    local expr="$1"
    "$PYTHON3_BIN" - "$TOOLCHAIN_JSON" "$expr" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
cur = data
for part in sys.argv[2].split("."):
    cur = cur[part]
print(cur)
PY
}

detect_os() {
    case "$(uname -s)" in
        Darwin) echo "macos" ;;
        Linux)  echo "linux" ;;
        *)      echo "Unsupported host OS: $(uname -s)" >&2; exit 1 ;;
    esac
}

detect_arch() {
    case "$(uname -m)" in
        arm64|aarch64) echo "arm64" ;;
        x86_64|amd64)  echo "x86_64" ;;
        *)             echo "Unsupported host arch: $(uname -m)" >&2; exit 1 ;;
    esac
}

cpu_count() {
    if command -v nproc >/dev/null 2>&1; then
        nproc
    elif command -v sysctl >/dev/null 2>&1; then
        sysctl -n hw.ncpu
    else
        echo 8
    fi
}

sha256_of() {
    local file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    else
        shasum -a 256 "$file" | awk '{print $1}'
    fi
}

# Fetch a pinned commit into $dest using shallow single-commit fetch.
# Usage: fetch_pinned_repo <component_key> <dest_dir> [override_src_dir]
fetch_pinned_repo() {
    local key="$1"
    local dest="$2"
    local override="${3:-}"

    if [[ -n "$override" ]]; then
        if [[ ! -d "$override" ]]; then
            echo "ERROR: override source directory does not exist: $override" >&2
            exit 1
        fi
        echo "Using local source directory for $key: $override" >&2
        echo "$override"
        return 0
    fi

    local repo commit
    repo="$(json_get "components.${key}.repo")"
    commit="$(json_get "components.${key}.commit")"

    if [[ -d "$dest/.git" ]]; then
        local current
        current="$(git -C "$dest" rev-parse HEAD 2>/dev/null || true)"
        if [[ "$current" == "$commit" ]]; then
            echo "Reusing cached checkout for $key at ${commit:0:12}" >&2
            echo "$dest"
            return 0
        fi
        echo "Updating cached checkout for $key -> ${commit:0:12} ..." >&2
        git -C "$dest" fetch --depth 1 origin "$commit" >&2
        git -C "$dest" checkout --detach --force FETCH_HEAD >&2
    else
        mkdir -p "$dest"
        echo "Fetching $key from $repo @ ${commit:0:12} ..." >&2
        git -C "$dest" init -q >&2
        git -C "$dest" remote add origin "$repo" >&2
        git -C "$dest" fetch --depth 1 origin "$commit" >&2
        git -C "$dest" checkout --detach --force FETCH_HEAD >&2
    fi

    echo "$dest"
}

write_toolchain_info() {
    local prefix="$1"
    local component="$2"
    local version="$3"
    local host_os="$4"
    local host_arch="$5"
    local extra_json="{}"
    if [[ $# -ge 6 && -n "$6" ]]; then
        extra_json="$6"
    fi

    "$PYTHON3_BIN" - "$TOOLCHAIN_JSON" "$prefix/TOOLCHAIN_INFO.json" "$component" "$version" "$host_os" "$host_arch" "$extra_json" <<'PY'
import datetime, json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    pins = json.load(f)
out_path, comp, ver, os_name, arch, extra_raw = sys.argv[2:8]
info = {
    "toolchain": "angelo-toolchain",
    "component": comp,
    "version": ver,
    "host_os": os_name,
    "host_arch": arch,
    "built_at_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "pins": pins["components"],
}
extra = json.loads(extra_raw)
if extra:
    info["build_options"] = extra
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(info, f, indent=2)
    f.write("\n")
PY
}

package_tarball() {
    local stage_parent="$1"
    local root_name="$2"
    local out_tarball="$3"

    mkdir -p "$(dirname "$out_tarball")"
    local tmp="${out_tarball}.tmp"
    rm -f "$tmp"

    # Use deterministic-friendly gzip packaging; avoid macOS AppleDouble ._ files.
    COPYFILE_DISABLE=1 tar -C "$stage_parent" -czf "$tmp" "$root_name"
    mv "$tmp" "$out_tarball"

    local sum size_mb
    sum="$(sha256_of "$out_tarball")"
    size_mb="$("$PYTHON3_BIN" -c "import os; print(f'{os.path.getsize(\"$out_tarball\")/1048576:.2f} MiB')")"
    echo "Packaged: $out_tarball ($size_mb, sha256=$sum)"
}

update_sha256sums() {
    local dist_dir="$1"
    (
        cd "$dist_dir"
        rm -f SHA256SUMS.txt
        local files=()
        shopt -s nullglob
        for f in angelo-*.tar.gz; do
            files+=("$f")
        done
        if [[ ${#files[@]} -gt 0 ]]; then
            for f in "${files[@]}"; do
                printf "%s  %s\n" "$(sha256_of "$f")" "$f" >> SHA256SUMS.txt
            done
        fi
    )
}
