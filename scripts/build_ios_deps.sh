#!/bin/bash
# Rebuild the iOS static deps — the libraries the phase-3/4 iOS pipeline
# linked (see tmp/ios/): libgc.a (bdwgc 8.2.2 + bundled libatomic_ops)
# and libpcre2-8.a (pcre2 10.42, 8-bit + unicode, no grep/tools), for
# BOTH targets:
#
#   etc/aarch64-apple-ios          — simulator (arm64-apple-ios*-simulator)
#   etc/aarch64-apple-ios-device   — device    (arm64-apple-ios, real phones)
#
# Sources are cached in tmp/ios/dl (delete a tarball to re-fetch).
# CMake config replicates the proven build-ios-sim caches:
#   -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_BUILD_TYPE=Release
#   -DCMAKE_OSX_SYSROOT=iphonesimulator|iphoneos
#   -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 -DBUILD_SHARED_LIBS=OFF
# Needs: Xcode (xcrun), cmake, a C compiler.
#
#   scripts/build_ios_deps.sh            # both targets (skips finished)
#   scripts/build_ios_deps.sh device     # only the device libs
#   scripts/build_ios_deps.sh sim        # only the simulator libs
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DL="$ROOT/tmp/ios/dl"
ONLY="${1:-all}"

# cmake discovery: PATH → brew prefixes → the cmake bundle the
# Android deps script downloads (tmp/android/dl)
CMAKE="$(command -v cmake 2>/dev/null ||
  { [ -x /opt/homebrew/bin/cmake ] && echo /opt/homebrew/bin/cmake; } ||
  echo "$ROOT/tmp/android/dl/cmake-3.30.5-macos-universal/CMake.app/Contents/bin/cmake")"
[ -x "$CMAKE" ] || { echo "ERROR: no cmake (brew install cmake)"; exit 1; }

STAGE_SIM="$ROOT/etc/aarch64-apple-ios"
STAGE_DEV="$ROOT/etc/aarch64-apple-ios-device"
SDK_SIM="$(xcrun --sdk iphonesimulator --show-sdk-path)"
SDK_DEV="$(xcrun --sdk iphoneos --show-sdk-path)"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || nproc)"

want() { [ "$ONLY" = "all" ] || [ "$ONLY" = "$1" ]; }

cm_flags() { # cm_flags <sysroot> <stage>
  echo "-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=$1 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF -DCMAKE_INSTALL_PREFIX=$2"
}

fetch() { # fetch <url> <file>
  local url="$1" f="$DL/$2"
  [ -s "$f" ] && return 0
  echo "fetching $2"
  curl -fsSL --retry 3 -o "$f" "$url"
}

mkdir -p "$DL"

# --- sources: the framework's tmp/ios checkouts when present, else a
# fresh clone/download (bdwgc's libatomic_ops is a submodule — the
# github auto-archive omits it, hence --recurse-submodules) ---
ensure_gc_src() {
  if [ -d "$ROOT/tmp/ios/bdwgc/libatomic_ops" ]; then
    echo "$ROOT/tmp/ios/bdwgc"
    return
  fi
  [ -d "$DL/bdwgc-8.2.2/libatomic_ops" ] && { echo "$DL/bdwgc-8.2.2"; return; }
  rm -rf "$DL/bdwgc-8.2.2"
  git clone --depth 1 --branch v8.2.2 --recurse-submodules \
    https://github.com/ivmai/bdwgc "$DL/bdwgc-8.2.2" > /dev/null 2>&1
  echo "$DL/bdwgc-8.2.2"
}

ensure_pcre2_src() {
  if [ -d "$ROOT/tmp/ios/pcre2" ]; then
    echo "$ROOT/tmp/ios/pcre2"
    return
  fi
  [ -d "$DL/pcre2-10.42" ] && { echo "$DL/pcre2-10.42"; return; }
  fetch https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.42/pcre2-10.42.tar.gz pcre2-10.42.tar.gz
  tar xzf "$DL/pcre2-10.42.tar.gz" -C "$DL"
  echo "$DL/pcre2-10.42"
}

# --- 1) bdwgc 8.2.2 (libatomic_ops bundled) ---
build_gc() { # build_gc <sysroot> <stage>
  local stage="$2"
  [ -f "$stage/libgc.a" ] && { echo "libgc.a present in $stage"; return 0; }
  local src; src="$(ensure_gc_src)"
  local b="$DL/b-gc-$(basename "$stage")"
  rm -rf "$b"
  "$CMAKE" -S "$src" -B "$b" $(cm_flags "$1" "$stage") \
    -Dbuild_tests=OFF > /dev/null
  "$CMAKE" --build "$b" --target gc --config Release -j"$JOBS" > /dev/null
  mkdir -p "$stage"
  cp "$b/libgc.a" "$stage/"
}

# --- 2) pcre2 10.42 (8-bit + unicode, no grep, no tests; NO JIT on
# iOS — the pinned sljit's Apple W^X allocator doesn't compile for the
# iphoneos SDK, and the proven simulator lib in tmp/ios was built
# non-JIT anyway: nm shows no sljit symbols) ---
build_pcre2() { # build_pcre2 <sysroot> <stage>
  local stage="$2"
  [ -f "$stage/libpcre2-8.a" ] && { echo "libpcre2-8.a present in $stage"; return 0; }
  local src; src="$(ensure_pcre2_src)"
  # out-of-tree build against a possibly dirty source checkout
  local b="$DL/b-pcre2-$(basename "$stage")"
  rm -rf "$b"
  "$CMAKE" -S "$src" -B "$b" $(cm_flags "$1" "$stage") \
    -DPCRE2_BUILD_PCRE2GREP=OFF -DPCRE2_BUILD_TESTS=OFF \
    -DPCRE2_SUPPORT_JIT=OFF -DPCRE2_BUILD_PCRE2_16=OFF -DPCRE2_BUILD_PCRE2_32=OFF \
    -DPCRE2_SUPPORT_UNICODE=ON > /dev/null
  "$CMAKE" --build "$b" --target pcre2-8-static --config Release -j"$JOBS" > /dev/null
  mkdir -p "$stage"
  find "$b" -name 'libpcre2-8.a' -exec cp {} "$stage/" \;
}

if want sim; then
  mkdir -p "$STAGE_SIM"
  build_gc "$SDK_SIM" "$STAGE_SIM"
  build_pcre2 "$SDK_SIM" "$STAGE_SIM"
fi

if want device; then
  mkdir -p "$STAGE_DEV"
  build_gc "$SDK_DEV" "$STAGE_DEV"
  build_pcre2 "$SDK_DEV" "$STAGE_DEV"
fi

echo "=== STAGE CONTENTS ==="
for stage in "$STAGE_SIM" "$STAGE_DEV"; do
  echo "--- $stage"; ls -la "$stage" 2>/dev/null; file "$stage"/*.a 2>/dev/null
done
