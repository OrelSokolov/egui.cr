#!/bin/bash
# Cross-build FFmpeg 7.1.5 static for aarch64-linux-android — the video
# example's decode stack on Android (desktop links the system FFmpeg,
# Android has none; the APK link pulls these archives into
# libegui_cr_android.so, see src/egui/cmd/android.cr).
#
# 7.1.x is pinned by ABI: examples/video/ffmpeg.cr hand-rolls struct
# offsets probed against libavformat 61 / libavcodec 61 / libavutil 59 —
# the same major versions the Windows SDK (rake download:ffmpeg) pins.
# 8.x/9.x shift them.
#
# Curated component set (--disable-everything + explicit enables): the
# demuxers/decoders the demo's open-dialog filters name (PCM decoders
# cover the big-endian iPhone .MOV audio), swscale for RGBA conversion,
# avfilter for the buffersrc/buffersink/scale graph, swresample
# (avfilter's dep), and MediaCodec hw decode (the *_mediacodec wrapper
# decoders + the MEDIACODEC hw device — NDK AMediaCodec, no JNI).
# LGPL build: no GPL components enabled.
#
#   scripts/build_android_ffmpeg.sh           # build (skips when done)
#   FORCE=1 scripts/build_android_ffmpeg.sh   # rebuild from scratch
#
# Output: etc/arm64-v8a/ffmpeg/{include,lib} — the AndroidBuilder's
# video link (-I…/include, -L…/lib). Source cached in tmp/android/dl
# (delete the tarball to re-fetch). Needs the NDK (25.2.9519653) in
# the SDK the rest of the pipeline uses.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DL="$ROOT/tmp/android/dl"
STAGE="$ROOT/etc/arm64-v8a/ffmpeg"
SDK="${ANDROID_SDK:-$HOME/Library/Android/sdk}"
NDK="${NDK:-$SDK/ndk/25.2.9519653}"
API=33
VERSION=7.1.5

case "$(uname -s)" in
  Darwin) PREBUILT=darwin-x86_64 ;;
  Linux)  PREBUILT=linux-x86_64 ;;
  *) echo "ERROR: unsupported host $(uname -s)"; exit 1 ;;
esac
TC="$NDK/toolchains/llvm/prebuilt/$PREBUILT"
[ -x "$TC/bin/clang" ] || { echo "ERROR: no NDK clang at $TC/bin/clang"; exit 1; }

JOBS="$(sysctl -n hw.ncpu 2>/dev/null || nproc)"
mkdir -p "$DL"

if [ -f "$STAGE/lib/libavcodec.a" ] && [ -z "${FORCE:-}" ]; then
  echo "etc/arm64-v8a/ffmpeg already built (FORCE=1 to rebuild)"
  exit 0
fi

TARBALL="$DL/ffmpeg-$VERSION.tar.xz"
if [ ! -s "$TARBALL" ]; then
  echo "fetching ffmpeg-$VERSION.tar.xz"
  curl -fsSL --retry 3 -o "$TARBALL" "https://ffmpeg.org/releases/ffmpeg-$VERSION.tar.xz"
fi

BUILD="$ROOT/tmp/android/ffmpeg-build"
rm -rf "$BUILD"
mkdir -p "$BUILD"
tar xJf "$TARBALL" -C "$BUILD" --strip-components=1
cd "$BUILD"

# --disable-autodetect: cross builds must not let pkg-config sniff host
# libs (a brew ffmpeg on the build box would otherwise leak in).
# Curated components keep libegui_cr_android.so small — FFmpeg's static
# tables (codec_list etc.) reference every enabled component, so an
# "enable all" build links all of it into the APK.
echo "configuring"
# Hidden C visibility: the aarch64 NEON asm references global tables
# (ff_tx_tab_*) with adrp — non-preemptible (hidden) definitions make
# that relocatable when the archives are linked into a shared .so; the
# av* API needs no export there (all references resolve inside
# libegui_cr_android.so). Without it ld fails with "relocation
# R_AARCH64_ADR_PREL_PG_HI21 cannot be used against symbol …
# recompile with -fPIC".
./configure \
  --prefix="$STAGE" \
  --cc="$TC/bin/aarch64-linux-android$API-clang" \
  --cxx="$TC/bin/aarch64-linux-android$API-clang++" \
  --ar="$TC/bin/llvm-ar" \
  --nm="$TC/bin/llvm-nm" \
  --ranlib="$TC/bin/llvm-ranlib" \
  --strip="$TC/bin/llvm-strip" \
  --target-os=android --arch=aarch64 --cpu=armv8-a \
  --enable-cross-compile --sysroot="$TC/sysroot" \
  --enable-pic \
  --extra-cflags="-fvisibility=hidden" \
  --disable-shared --enable-static \
  --disable-programs --disable-doc --disable-avdevice --disable-postproc \
  --disable-network --disable-autodetect \
  --disable-iconv --disable-bzlib --disable-lzma \
  --disable-debug \
  --disable-everything \
  --enable-zlib \
  --enable-demuxer=mov --enable-demuxer=matroska --enable-demuxer=avi \
  --enable-demuxer=mpegps --enable-demuxer=ogg --enable-demuxer=wav \
  --enable-demuxer=flv --enable-demuxer=mpegts --enable-demuxer=asf \
  --enable-demuxer=gif --enable-demuxer=mp3 --enable-demuxer=aac \
  --enable-demuxer=ac3 --enable-demuxer=eac3 --enable-demuxer=flac \
  --enable-decoder=h264 --enable-decoder=hevc --enable-decoder=mpeg4 \
  --enable-decoder=mpeg2video --enable-decoder=vp8 --enable-decoder=vp9 \
  --enable-decoder=theora --enable-decoder=flv --enable-decoder=mjpeg \
  --enable-decoder=png --enable-decoder=gif --enable-decoder=aac \
  --enable-decoder=ac3 --enable-decoder=eac3 --enable-decoder=mp3 \
  --enable-decoder=opus --enable-decoder=flac --enable-decoder=vorbis \
  --enable-decoder=wmav1 --enable-decoder=wmav2 \
  --enable-decoder=pcm_s16le --enable-decoder=pcm_s24le \
  --enable-decoder=pcm_s32le --enable-decoder=pcm_f32le \
  --enable-decoder=pcm_u8 \
  --enable-decoder=pcm_s16be --enable-decoder=pcm_s24be \
  --enable-decoder=pcm_s32be \
  --enable-mediacodec --enable-jni \
  --enable-decoder=h264_mediacodec --enable-decoder=hevc_mediacodec \
  --enable-decoder=mpeg2_mediacodec --enable-decoder=mpeg4_mediacodec \
  --enable-decoder=vp8_mediacodec --enable-decoder=vp9_mediacodec \
  --enable-parser=h264 --enable-parser=hevc --enable-parser=mpeg4video \
  --enable-parser=mpegvideo --enable-parser=vp8 --enable-parser=vp9 \
  --enable-parser=theora --enable-parser=opus --enable-parser=flac \
  --enable-parser=mpegaudio --enable-parser=aac --enable-parser=ac3 \
  --enable-parser=mjpeg --enable-parser=png \
  --enable-protocol=file \
  --enable-filter=buffer --enable-filter=buffersink \
  --enable-filter=scale --enable-filter=format

echo "building (make -j$JOBS)"
make -j"$JOBS"
rm -rf "$STAGE"
make install
cp COPYING.LGPLv2.1 "$STAGE/LICENSE.txt" 2>/dev/null || true

echo "=== STAGE CONTENTS ==="
ls -la "$STAGE/lib"
echo "ffmpeg $VERSION (LGPL) → $STAGE — license: $STAGE/LICENSE.txt"
