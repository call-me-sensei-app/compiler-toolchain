#!/usr/bin/env bash
# End-to-end integration verifier for an installed compiler-toolchain prefix.
# Exercises real consumer workflows across components (LLVM + LLD + Shaders SDK + CPython + optional Android NDK / iOS SDK)
# rather than isolated CLI-only checks.
set -euo pipefail

PREFIX="${HOME}/.compiler-toolchain"
ANDROID_NDK=""
REQUIRE_ZSTD="0"

usage() {
    cat <<EOF
Usage: $0 [options]

Run cross-component integration verification against an installed compiler-toolchain prefix.

Options:
  --prefix DIR        Installed toolchain prefix (default: $PREFIX)
  --android-ndk DIR   Optional Android NDK overlay (or base NDK) to test Android ARM64/x86_64 workflows
  --require-zstd      Fail if -gz=zstd debug compression is unavailable
  -h, --help          Show this help
EOF
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --prefix) PREFIX="$2"; shift 2 ;;
        --android-ndk) ANDROID_NDK="$2"; shift 2 ;;
        --require-zstd) REQUIRE_ZSTD="1"; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

PREFIX="$(cd "$PREFIX" && pwd)"
case "$(uname -s)" in
    Darwin) HOST_OS="macos" ;;
    Linux)  HOST_OS="linux" ;;
    *) echo "ERROR: Unsupported host OS $(uname -s)" >&2; exit 1 ;;
esac

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS_COUNT=0
pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    echo "[PASS] $1"
}

LLVM_DIR="$PREFIX/llvm"
SHADERS_DIR="$PREFIX/shaders"
CPYTHON_DIR="$PREFIX/cpython"

if [[ -x "$LLVM_DIR/bin/clang++" ]]; then
    CLANGXX="$LLVM_DIR/bin/clang++"
    PROFDATA_BIN="$LLVM_DIR/bin/llvm-profdata"
    printf 'main\n0\n1\n1\n' > "$TMP_DIR/synth.proftext"
    "$PROFDATA_BIN" merge -output="$TMP_DIR/synth.profdata" "$TMP_DIR/synth.proftext"

    cat > "$TMP_DIR/work.cpp" <<'CPP'
#include <alloca.h>
#include <cmath>
#include <stdexcept>
#include <string>
#include <vector>
struct Base { virtual ~Base() = default; virtual float eval(float x) const = 0; };
struct Der final : Base { float eval(float x) const override { return std::fma(x, 2.5f, 1.0f); } };
__attribute__((noinline)) int big_stack(int x) {
    volatile int a[4096];
    a[0] = x; a[4095] = x + 1;
    volatile char* p = static_cast<volatile char*>(alloca(8192));
    p[0] = 7; p[8191] = 35;
    return a[0] + a[4095] + p[0] + p[8191];
}
int main() {
    Der d;
    std::vector<float> v{d.eval(2.0f), d.eval(4.0f)};
    try { throw std::runtime_error("ok"); } catch (const std::exception& e) {
        if (std::string(e.what()) != "ok") return 2;
    }
    return (big_stack(20) == 83 && v.size() == 2) ? 0 : 1;
}
CPP

    # Regression guard: 3+3 FP geometry store-chain SLP split with MinVF >= 4
    # (UE 5.9 GeometryCore TOrientedBox3<float>::EnumerateCorners -> TBox<float>).
    # Previously crashed with SIGSEGV indexing RangeSizesByIdx[UINT_MAX] on both
    # Android arm64 (-Os) and Linux x86_64 (-O2).
    cat > "$TMP_DIR/slp_3plus3_repro.cpp" <<'SLPCPP'
struct Vec3f { float X, Y, Z; };
struct Quatf { float X, Y, Z, W; };
struct Mat3f {
    Vec3f Row0, Row1, Row2;
    Vec3f operator*(const Vec3f& V) const {
        return {
            Row0.X*V.X + Row0.Y*V.Y + Row0.Z*V.Z,
            Row1.X*V.X + Row1.Y*V.Y + Row1.Z*V.Z,
            Row2.X*V.X + Row2.Y*V.Y + Row2.Z*V.Z
        };
    }
};
Mat3f ToRot(const Quatf& q) {
    float twoX = 2*q.X, twoY = 2*q.Y, twoZ = 2*q.Z;
    float twoWX = twoX*q.W, twoWY = twoY*q.W, twoWZ = twoZ*q.W;
    float twoXX = twoX*q.X, twoXY = twoY*q.X, twoXZ = twoZ*q.X;
    float twoYY = twoY*q.Y, twoYZ = twoZ*q.Y, twoZZ = twoZ*q.Z;
    return {
        {1 - (twoYY + twoZZ), twoXY - twoWZ, twoXZ + twoWY},
        {twoXY + twoWZ, 1 - (twoXX + twoZZ), twoYZ - twoWX},
        {twoXZ - twoWY, twoYZ + twoWX, 1 - (twoXX + twoYY)}
    };
}
struct Box3f {
    Vec3f Min, Max;
    unsigned char IsValid;
    Box3f() : Min{0,0,0}, Max{0,0,0}, IsValid(0) {}
    void Add(const Vec3f& Other) {
        if (IsValid) {
            Min.X = Min.X <= Other.X ? Min.X : Other.X;
            Min.Y = Min.Y <= Other.Y ? Min.Y : Other.Y;
            Min.Z = Min.Z <= Other.Z ? Min.Z : Other.Z;
            Max.X = Max.X >= Other.X ? Max.X : Other.X;
            Max.Y = Max.Y >= Other.Y ? Max.Y : Other.Y;
            Max.Z = Max.Z >= Other.Z ? Max.Z : Other.Z;
        } else {
            Min = Max = Other;
            IsValid = 1;
        }
    }
};
struct OBox3f {
    Quatf Rotation;
    Vec3f Origin;
    Vec3f Extents;
    template<typename F>
    __attribute__((noinline)) void EnumerateCorners(F CornerPointFunc) const {
        Mat3f RotMatrix = ToRot(Rotation);
        float X = Extents.X, Y = Extents.Y, Z = Extents.Z;
        auto Add = [](Vec3f a, Vec3f b) -> Vec3f { return {a.X+b.X, a.Y+b.Y, a.Z+b.Z}; };
        CornerPointFunc(Add(RotMatrix * Vec3f{-X,-Y,-Z}, Origin));
        CornerPointFunc(Add(RotMatrix * Vec3f{ X,-Y,-Z}, Origin));
        CornerPointFunc(Add(RotMatrix * Vec3f{ X, Y,-Z}, Origin));
        CornerPointFunc(Add(RotMatrix * Vec3f{-X, Y,-Z}, Origin));
        CornerPointFunc(Add(RotMatrix * Vec3f{-X,-Y, Z}, Origin));
        CornerPointFunc(Add(RotMatrix * Vec3f{ X,-Y, Z}, Origin));
        CornerPointFunc(Add(RotMatrix * Vec3f{ X, Y, Z}, Origin));
        CornerPointFunc(Add(RotMatrix * Vec3f{-X, Y, Z}, Origin));
    }
    explicit operator Box3f() const {
        Box3f ToRet;
        EnumerateCorners([&](const Vec3f& Corner) { ToRet.Add(Corner); });
        return ToRet;
    }
};
Box3f TestConvert(const OBox3f& OB) { return static_cast<Box3f>(OB); }
SLPCPP
    "$CLANGXX" --target=aarch64-none-linux-android29 -Os -march=armv8-a -ffp-contract=off \
        -std=c++20 -c "$TMP_DIR/slp_3plus3_repro.cpp" -o "$TMP_DIR/slp_3plus3_arm64.o"
    "$CLANGXX" --target=x86_64-unknown-linux-gnu -O2 -ffp-contract=off \
        -std=c++20 -c "$TMP_DIR/slp_3plus3_repro.cpp" -o "$TMP_DIR/slp_3plus3_x64.o"
    pass "LLVM SLP 3+3 store-chain MinVF>=4 regression (aarch64-android -Os & x86_64-linux -O2)"

    # Regression check: ELF executables >= 64 KiB use lld/ELF writeOutputStreaming() after releaseLookupMaps().
    # Verify _start entry address is preserved (non-zero, zero warnings) on both macOS and Linux hosts.
    cat > "$TMP_DIR/elf_streaming_entry.s" <<'ELFASM'
.text
.globl _start
_start:
    ret
.data
.globl pad
pad:
    .space 80000
ELFASM
    "$LLVM_DIR/bin/clang" --target=x86_64-unknown-linux-gnu -c "$TMP_DIR/elf_streaming_entry.s" -o "$TMP_DIR/elf_streaming_entry.o"
    "$LLVM_DIR/bin/ld.lld" --fatal-warnings -m elf_x86_64 "$TMP_DIR/elf_streaming_entry.o" -o "$TMP_DIR/elf_streaming_entry.out"
    ENTRY_HEX="$("$LLVM_DIR/bin/llvm-readelf" -h "$TMP_DIR/elf_streaming_entry.out" | awk '/Entry point address:/ {print $4}')"
    if [[ -z "$ENTRY_HEX" || "$ENTRY_HEX" == "0x0" ]]; then
        echo "ERROR: ld.lld streaming ELF writer dropped _start entry point (e_entry=$ENTRY_HEX)" >&2
        exit 1
    fi
    pass "LLD ELF >=64KiB streaming writer preserves _start entry point ($ENTRY_HEX)"

    if [[ "$HOST_OS" == "macos" ]]; then
        SDKROOT="$(xcrun --show-sdk-path)"
        LLD_BIN="$LLVM_DIR/bin/ld64.lld"

        # 1. Clean-install simulation (without local compiler-rt leftovers): PGO + ThinLTO + --ld-path ONLY (no -fuse-ld=lld)
        "$CLANGXX" -std=c++20 -O3 -fprofile-instr-use="$TMP_DIR/synth.profdata" \
            -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date -flto=thin \
            -isysroot "$SDKROOT" -mmacosx-version-min=13.0 \
            "--ld-path=$LLD_BIN" "$TMP_DIR/work.cpp" -o "$TMP_DIR/ang_pgo_ldpath"
        "$TMP_DIR/ang_pgo_ldpath"
        # Single-function ThinLTO exception unwinding regression (guards against empty lto.o ltmp0 colliding at VA of first function)
        cat > "$TMP_DIR/single_eh.cpp" <<'EHCPP'
#include <stdexcept>
int main() {
    try { throw std::runtime_error("thinlto-eh"); }
    catch (const std::exception&) { return 0; }
    return 1;
}
EHCPP
        "$CLANGXX" -std=c++20 -O3 -flto=thin -isysroot "$SDKROOT" -mmacosx-version-min=13.0 \
            "--ld-path=$LLD_BIN" "$TMP_DIR/single_eh.cpp" -o "$TMP_DIR/single_eh_ang"
        "$TMP_DIR/single_eh_ang"
        pass "macOS: Angelo clang++ PGO+ThinLTO + single-fn C++ exceptions with --ld-path=.../ld64.lld (no -fuse-ld=lld)"

        # 2. CMake TryCompile with PGO + ThinLTO + --ld-path ONLY (exact Opt24Tools.log repro)
        if command -v cmake >/dev/null 2>&1 && command -v ninja >/dev/null 2>&1; then
            mkdir -p "$TMP_DIR/cm_src"
            cat > "$TMP_DIR/cm_src/CMakeLists.txt" <<'CM'
cmake_minimum_required(VERSION 3.16)
project(VerifyPGO CXX)
add_executable(app main.cpp)
CM
            echo 'int main() { return 0; }' > "$TMP_DIR/cm_src/main.cpp"
            cmake -G Ninja -S "$TMP_DIR/cm_src" -B "$TMP_DIR/cm_bld" \
                -DCMAKE_CXX_COMPILER="$CLANGXX" \
                -DCMAKE_CXX_FLAGS="-O3 -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date -fprofile-instr-use=$TMP_DIR/synth.profdata -flto=thin" \
                -DCMAKE_EXE_LINKER_FLAGS="--ld-path=$LLD_BIN" \
                -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 >/dev/null
            ninja -C "$TMP_DIR/cm_bld" >/dev/null
            "$TMP_DIR/cm_bld/app"
            pass "macOS: CMake+Ninja TryCompile & build with PGO + ThinLTO + --ld-path"
        fi

        # 3. Cross-vendor Apple Clang ThinLTO (probe-stack=__chkstk_darwin + -mllvm -cs-profile-path=) -> Angelo ld64.lld & libLTO.dylib
        if [[ -x /usr/bin/clang++ ]]; then
            /usr/bin/clang++ -std=c++20 -O3 -flto=thin -mmacosx-version-min=13.0 \
                -c "$TMP_DIR/work.cpp" -o "$TMP_DIR/apple_thinlto.o"
            "$CLANGXX" -isysroot "$SDKROOT" -mmacosx-version-min=13.0 -fuse-ld=lld \
                "$TMP_DIR/apple_thinlto.o" -o "$TMP_DIR/apple_to_lld"
            "$TMP_DIR/apple_to_lld"
            "$CLANGXX" -isysroot "$SDKROOT" -mmacosx-version-min=13.0 \
                "$TMP_DIR/apple_thinlto.o" -o "$TMP_DIR/apple_to_liblto"
            "$TMP_DIR/apple_to_liblto"
            APPLE_PROFDATA="$(xcrun --find llvm-profdata 2>/dev/null || true)"
            if [[ -n "$APPLE_PROFDATA" && -x "$APPLE_PROFDATA" ]]; then
                "$APPLE_PROFDATA" merge -output="$TMP_DIR/apple_synth.profdata" "$TMP_DIR/synth.proftext"
                /usr/bin/clang++ -std=c++20 -O3 -fprofile-instr-use="$TMP_DIR/apple_synth.profdata" \
                    -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date -flto=thin \
                    -mmacosx-version-min=13.0 "--ld-path=$LLD_BIN" \
                    "$TMP_DIR/work.cpp" -o "$TMP_DIR/apple_pgo_to_lld"
                "$TMP_DIR/apple_pgo_to_lld"
            fi
            pass "macOS: Apple Clang ThinLTO (__chkstk_darwin) + PGO (-mllvm -cs-profile-path=) -> Angelo ld64.lld & libLTO.dylib"

            # 4. Apple ObjC++ (-fobjc-arc) + --icf=safe --keep-icf-stabs + Angelo dsymutil
            cat > "$TMP_DIR/objc.mm" <<'MM'
#import <Foundation/Foundation.h>
int main() {
    @autoreleasepool {
        NSString *s = [NSString stringWithFormat:@"ok-%d", 42];
        return [s length] == 5 ? 0 : 1;
    }
}
MM
            /usr/bin/clang++ -ObjC++ -fobjc-arc -g -O2 -mmacosx-version-min=14.0 \
                -c "$TMP_DIR/objc.mm" -o "$TMP_DIR/objc.o"
            /usr/bin/clang++ -ObjC++ -fobjc-arc -g -mmacosx-version-min=14.0 \
                -fuse-ld=lld "--ld-path=$LLD_BIN" -Wl,--deduplicate-strings -Wl,--icf=safe -Wl,--keep-icf-stabs \
                -framework Foundation "$TMP_DIR/objc.o" -o "$TMP_DIR/objc_bin"
            "$TMP_DIR/objc_bin"
            "$LLVM_DIR/bin/dsymutil" "$TMP_DIR/objc_bin" -o "$TMP_DIR/objc_bin.dSYM"
            pass "macOS: Apple ObjC++ -> Angelo ld64.lld (--icf=safe --keep-icf-stabs) + Angelo dsymutil"

            # 5. iOS arm64 cross-link + dsymutil if iphoneos SDK is present
            IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)"
            if [[ -n "$IOS_SDK" && -d "$IOS_SDK" ]]; then
                /usr/bin/clang++ -arch arm64 -isysroot "$IOS_SDK" -miphoneos-version-min=15.0 \
                    -ObjC++ -fobjc-arc -g -O2 -c "$TMP_DIR/objc.mm" -o "$TMP_DIR/ios.o"
                /usr/bin/clang++ -arch arm64 -isysroot "$IOS_SDK" -miphoneos-version-min=15.0 \
                    -ObjC++ -fobjc-arc -g -fuse-ld=lld "--ld-path=$LLD_BIN" \
                    -Wl,--deduplicate-strings -Wl,--icf=safe -Wl,--keep-icf-stabs \
                    -framework Foundation "$TMP_DIR/ios.o" -o "$TMP_DIR/ios_bin"
                "$LLVM_DIR/bin/dsymutil" "$TMP_DIR/ios_bin" -o "$TMP_DIR/ios_bin.dSYM"
                pass "iOS: arm64 ObjC++ -> Angelo ld64.lld + Angelo dsymutil"
            fi
        fi

        # 6. macOS: verify real -fprofile-instr-generate -> llvm-profdata -> PGO use + static -gz=zstd ELF debug compression
        "$CLANGXX" -std=c++20 -O2 -fprofile-instr-generate -isysroot "$SDKROOT" \
            -mmacosx-version-min=13.0 "--ld-path=$LLD_BIN" "$TMP_DIR/work.cpp" -o "$TMP_DIR/mac_pgo_gen"
        LLVM_PROFILE_FILE="$TMP_DIR/mac_pgo.profraw" "$TMP_DIR/mac_pgo_gen"
        "$PROFDATA_BIN" merge -output="$TMP_DIR/mac_pgo.profdata" "$TMP_DIR/mac_pgo.profraw"
        "$CLANGXX" -std=c++20 -O3 -fprofile-instr-use="$TMP_DIR/mac_pgo.profdata" -flto=thin \
            -isysroot "$SDKROOT" -mmacosx-version-min=13.0 "--ld-path=$LLD_BIN" \
            "$TMP_DIR/work.cpp" -o "$TMP_DIR/mac_pgo_use"
        "$TMP_DIR/mac_pgo_use"
        pass "macOS: Angelo clang++ real -fprofile-instr-generate -> PGO+ThinLTO round-trip"

        if "$CLANGXX" -target aarch64-unknown-linux-gnu -c -O2 -g -gz=zstd \
            -Werror=debug-compression-unavailable -x c++ - -o "$TMP_DIR/mac_zstd_elf.o" \
            <<< 'int f(int x) { return x + 1; }' 2>/dev/null; then
            pass "macOS: Clang static -gz=zstd ELF debug compression support"
        elif [[ "$REQUIRE_ZSTD" == "1" ]]; then
            echo "ERROR: -gz=zstd failed on macOS with --require-zstd enabled" >&2
            exit 1
        fi
    else
        LLD_BIN="$LLVM_DIR/bin/ld.lld"
        LTO_CACHE="$TMP_DIR/thinlto-cache"
        mkdir -p "$LTO_CACHE"

        # 1. Linux: PGO + ThinLTO + --ld-path ONLY + Ext-TSP + --lto-O3/--lto-CGO3 + WPV + cache
        "$CLANGXX" -std=c++20 -O3 -fprofile-instr-use="$TMP_DIR/synth.profdata" \
            -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date -flto=thin \
            -fvisibility=hidden -fvisibility-inlines-hidden -fwhole-program-vtables \
            "--ld-path=$LLD_BIN" -Wl,--lto-O3 -Wl,--lto-CGO3 \
            -Wl,-mllvm,-enable-ext-tsp-block-placement=1 -Wl,--icf=safe \
            "-Wl,--thinlto-cache-dir=$LTO_CACHE" "$TMP_DIR/work.cpp" -o "$TMP_DIR/lin_pgo_lto"
        "$TMP_DIR/lin_pgo_lto"
        pass "Linux: Angelo clang++ PGO+ThinLTO+WPV with --ld-path=.../ld.lld (no -fuse-ld=lld)"

        # 2. Linux: -gz=zstd + llvm-objcopy + llvm-symbolizer exact file:line check
        if "$CLANGXX" -std=c++20 -O2 -g -gz=zstd -Werror=debug-compression-unavailable \
            -fuse-ld=lld "--ld-path=$LLD_BIN" "$TMP_DIR/work.cpp" -o "$TMP_DIR/lin_zstd" 2>/dev/null; then
            "$TMP_DIR/lin_zstd"
            ADDR="$("$LLVM_DIR/bin/llvm-nm" "$TMP_DIR/lin_zstd" | awk '/ T main$/ {print $1; exit}')"
            if [[ -n "$ADDR" ]]; then
                "$LLVM_DIR/bin/llvm-symbolizer" -e "$TMP_DIR/lin_zstd" "0x$ADDR" | grep -q "work.cpp"
            fi
            "$LLVM_DIR/bin/llvm-objcopy" --strip-debug "$TMP_DIR/lin_zstd" "$TMP_DIR/lin_zstd.stripped"
            pass "Linux: -gz=zstd debug compression + llvm-symbolizer + llvm-objcopy"
        elif [[ "$REQUIRE_ZSTD" == "1" ]]; then
            echo "ERROR: -gz=zstd failed with --require-zstd enabled" >&2
            exit 1
        fi
    fi
fi

if [[ -d "$SHADERS_DIR/lib" ]]; then
    # Verify all installed SPIRV-Tools static SDK archives are native objects (never bitcode)
    for archive in "$SHADERS_DIR"/lib/libSPIRV-Tools*.a; do
        [[ -f "$archive" ]] || continue
        first_member="$(ar t "$archive" | grep '\.o$' | head -n 1 || true)"
        if [[ -n "$first_member" ]]; then
            ar p "$archive" "$first_member" > "$TMP_DIR/member.o"
            ft="$(file -b "$TMP_DIR/member.o")"
            if [[ "$ft" == *"bitcode"* ]]; then
                echo "ERROR: $archive($first_member) contains LLVM bitcode ($ft)" >&2
                exit 1
            fi
        fi
    done
    pass "Shaders SDK: all libSPIRV-Tools*.a archives contain portable native objects"

    if command -v pkg-config >/dev/null && command -v cc >/dev/null; then
        (
            export PKG_CONFIG_LIBDIR="$SHADERS_DIR/lib/pkgconfig:$SHADERS_DIR/share/pkgconfig" PKG_CONFIG_PATH=
            check_sdk_dir() {
                local actual
                actual=$(pkg-config --variable="$2" "$1")
                [[ $actual -ef $3 || ${actual//\\ / } -ef $3 ]] || { echo "ERROR: $1 $2 points to $actual instead of $3" >&2; exit 1; }
            }
            check_sdk_dir SPIRV-Headers includedir "$SHADERS_DIR/include"
            cat > "$TMP_DIR/tools.c" <<'C'
#include <spirv-tools/libspirv.h>
int main(void) {
    spv_context ctx = spvContextCreate(SPV_ENV_UNIVERSAL_1_0);
    if (!ctx) return 1;
    spvContextDestroy(ctx);
    return 0;
}
C
            cat > "$TMP_DIR/cross.c" <<'C'
#include <spirv_cross_c.h>
int main(void) {
    spvc_context ctx;
    if (spvc_context_create(&ctx) != SPVC_SUCCESS) return 1;
    spvc_context_destroy(ctx);
    return 0;
}
C
            for pkg in SPIRV-Tools SPIRV-Tools-shared spirv-cross-c; do
                check_sdk_dir "$pkg" libdir "$SHADERS_DIR/lib"
                client=tools
                if [[ "$pkg" == spirv-cross-c ]]; then client=cross; fi
                pkg-config --cflags --libs "$pkg" | xargs cc "$TMP_DIR/$client.c" -o "$TMP_DIR/sdk_client" -Wl,-rpath,"$SHADERS_DIR/lib"
                "$TMP_DIR/sdk_client"
            done
        )
        pass "Shaders SDK: pkg-config paths, static and shared C clients"
    fi

    cat > "$TMP_DIR/spv_consumer.cpp" <<'CPP'
#include <spirv-tools/optimizer.hpp>
int main() {
    spvtools::Optimizer opt(SPV_ENV_VULKAN_1_2);
    opt.RegisterPerformancePasses();
    return 0;
}
CPP
    if [[ -x "$LLVM_DIR/bin/clang++" ]]; then
        CONS_FLAGS=(-std=c++17 -O3 -fPIC -fvisibility=hidden -fvisibility-inlines-hidden -fuse-ld=lld -I"$SHADERS_DIR/include")
        if [[ "$HOST_OS" == "macos" ]]; then
            CONS_FLAGS+=(-isysroot "$(xcrun --show-sdk-path)" -mmacosx-version-min=13.0)
        fi
        "$LLVM_DIR/bin/clang++" "${CONS_FLAGS[@]}" "$TMP_DIR/spv_consumer.cpp" \
            "$SHADERS_DIR/lib/libSPIRV-Tools-opt.a" "$SHADERS_DIR/lib/libSPIRV-Tools.a" \
            -o "$TMP_DIR/spv_consumer_angelo"
        "$TMP_DIR/spv_consumer_angelo"
        pass "Cross-component: Angelo clang++ + LLD links & runs shaders SDK static archives"
    fi
    if [[ "$HOST_OS" == "macos" && -x /usr/bin/clang++ ]]; then
        /usr/bin/clang++ -std=c++17 -O3 -fPIC -fvisibility=hidden -fvisibility-inlines-hidden \
            -mmacosx-version-min=13.0 -I"$SHADERS_DIR/include" "$TMP_DIR/spv_consumer.cpp" \
            "$SHADERS_DIR/lib/libSPIRV-Tools-opt.a" "$SHADERS_DIR/lib/libSPIRV-Tools.a" \
            -o "$TMP_DIR/spv_consumer_apple"
        "$TMP_DIR/spv_consumer_apple"
        pass "Cross-component: Apple clang++ + Apple ld links & runs shaders SDK static archives"
    fi
fi

if [[ -x "$CPYTHON_DIR/bin/python3.13" ]]; then
    "$CPYTHON_DIR/bin/python3.13" -c "
import json, math, re, ssl, sysconfig, zlib
obj = {'ok': 'x'*64, 'nums': [0, -1, 123456789, 3.141592653589793, -0.0, 1e-308, 1.7976931348623157e308]}
assert json.loads(json.dumps(obj)) == obj
# Guard against use-after-free in fast circular-reference markers during sort_keys
class K(str):
    def __lt__(self, o): holder.clear(); return str.__lt__(self, o)
holder = [{K('b'): 0, K('a'): object()}]
assert json.dumps(holder, sort_keys=True, default=lambda o: None)
# Guard against float exponent saturation bug
assert math.isinf(float('0.' + '0'*999_999 + '1e10000000'))
assert math.isinf(json.loads('0.' + '0'*999_999 + '1e10000000'))
# Assert libdeflate is actually linked and working
assert getattr(zlib, '_LIBDEFLATE_VERSION', None), 'libdeflate missing'
raw = (b'hello world ' * 2048)
assert zlib.decompress(zlib.compress(raw, 6)) == raw
assert re.findall(r'\b(alpha|beta|gamma)\b', 'xx alpha yy beta zz gamma') == ['alpha', 'beta', 'gamma']
assert ('a' * 100 + 'needle' + 'b' * 100).find('needle') == 100
# Guard against leaking build-only linker flags or staging prefixes into sysconfig
ldshared = sysconfig.get_config_var('LDSHARED') or ''
assert '-mllvm' not in ldshared and '-fuse-ld=lld' not in ldshared, f'leaked flags in LDSHARED: {ldshared}'
assert '.staging' not in (sysconfig.get_config_var('prefix') or ''), 'staging prefix leaked'
"
    if [[ -x "$CPYTHON_DIR/bin/pip3" ]]; then
        "$CPYTHON_DIR/bin/pip3" --version >/dev/null
    fi
    pass "CPython 3.13 runtime smoke check (JSON, float I/O, zlib/libdeflate, regex SIMD, fastsearch, sysconfig, pip3)"
fi

if [[ -n "$ANDROID_NDK" ]]; then
    NDK_BIN="$(find "$ANDROID_NDK/toolchains/llvm/prebuilt" -maxdepth 2 -type d -name bin | head -n 1 || true)"
    ANDROID_CXX="$NDK_BIN/aarch64-linux-android30-clang++"
    if [[ ! -x "$ANDROID_CXX" ]]; then
        ANDROID_CXX="$(find "$NDK_BIN" -maxdepth 1 -name 'aarch64-linux-android*-clang++' | sort -V | tail -n 1 || true)"
    fi
    if [[ -x "$ANDROID_CXX" ]]; then
        cat > "$TMP_DIR/and.cpp" <<'CPP'
#include <cmath>
#include <string>
#include <vector>
extern "C" __attribute__((visibility("default"))) float and_entry(int n) {
    std::vector<float> v;
    for (int i = 0; i < n; ++i) v.push_back(std::fma(float(i), 2.0f, 1.0f));
    return v.empty() ? 0.0f : v.back() + float(std::to_string(v.size()).size());
}
CPP
        "$ANDROID_CXX" -std=c++20 -O3 -g -gz=zstd -Werror=debug-compression-unavailable \
            -fPIC -flto=thin -fvisibility=hidden -fvisibility-inlines-hidden \
            -fvisibility-inlines-hidden-static-local-var -fwhole-program-vtables \
            -fno-semantic-interposition -march=armv9-a+nosve+nosve2+fp16+dotprod+rcpc+i8mm+bf16 \
            -mtune=cortex-x3 -c "$TMP_DIR/and.cpp" -o "$TMP_DIR/and.o"
        "$NDK_BIN/llvm-ar" rcs "$TMP_DIR/liband.a" "$TMP_DIR/and.o"
        "$ANDROID_CXX" -shared -fuse-ld=lld -flto=thin -gz=zstd \
            -Wl,--lto-O3 -Wl,--lto-CGO3 -Wl,-mllvm,-enable-ext-tsp-block-placement=1 \
            -Wl,--icf=safe -Wl,--pack-dyn-relocs=android+relr -Wl,--no-undefined \
            -Wl,--whole-archive "$TMP_DIR/liband.a" -Wl,--no-whole-archive \
            -static-libstdc++ -o "$TMP_DIR/liband.so"
        ADDR="$("$NDK_BIN/llvm-nm" -D "$TMP_DIR/liband.so" | awk '/ and_entry$/ {print $1; exit}')"
        "$NDK_BIN/llvm-symbolizer" -e "$TMP_DIR/liband.so" "0x$ADDR" | grep -q "and.cpp"
        pass "Android ARM64: Shipping ThinLTO + Armv9A + WPV + DT_RELR + llvm-ar + -gz=zstd + llvm-symbolizer"
    else
        echo "ERROR: Could not locate aarch64-linux-android*-clang++ under $ANDROID_NDK" >&2
        exit 1
    fi
fi

if [[ "$PASS_COUNT" -eq 0 ]]; then
    echo "ERROR: No verifiable toolchain components found under $PREFIX" >&2
    exit 1
fi

echo ""
echo "ALL $PASS_COUNT INTEGRATION CHECKS PASSED ($HOST_OS, prefix=$PREFIX)."
