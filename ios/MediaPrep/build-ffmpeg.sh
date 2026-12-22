#!/bin/bash
# Собирает урезанный FFmpeg (LGPL, без сети) для чтения любых фильмов.
# build-ffmpeg.sh ios|macos|linux <куда> [папка с исходниками]
set -e
VERSION=8.0.4
SHA=6fd5700bee71496b796d6307b0bea69ce9886104d8e7fd6a7ba0717884ca6524
TARGET=$1; mkdir -p "$2"; OUT=$(cd "$2" && pwd); SRC=$3
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
if [ -z "$SRC" ]; then
  curl -fsSL --retry 5 -o "$WORK/ff.tar.gz" "https://github.com/FFmpeg/FFmpeg/archive/refs/tags/n$VERSION.tar.gz"
  echo "$SHA  $WORK/ff.tar.gz" | shasum -a 256 -c -
  tar xzf "$WORK/ff.tar.gz" -C "$WORK"
  SRC="$WORK/FFmpeg-n$VERSION"
fi

FLAGS=(--prefix="$OUT" --enable-static --disable-shared --enable-pic --disable-debug --disable-programs --disable-doc
  --disable-autodetect --disable-network --disable-avdevice --enable-zlib --enable-bzlib
  --disable-encoders --disable-muxers --disable-protocols --disable-filters --disable-hwaccels
  --enable-protocol=file --enable-muxer=mp4 --enable-encoder=aac,movtext
  --enable-filter=scale,format,setsar,bwdif,null,aresample,aformat,anull
  --disable-demuxer=hls,concat,image2,image2pipe,image2_alias_pix,image2_brender_pix)
JOBS=$(getconf _NPROCESSORS_ONLN)
case $TARGET in
  ios)
    SDK=$(xcrun --sdk iphoneos --show-sdk-path)
    FLAGS+=(--enable-cross-compile --target-os=darwin --arch=arm64 --cc="$(xcrun --sdk iphoneos -f clang)" --sysroot="$SDK"
      --extra-cflags="-arch arm64 -miphoneos-version-min=26.0" --extra-ldflags="-arch arm64 -miphoneos-version-min=26.0"
      --enable-videotoolbox --enable-encoder=hevc_videotoolbox) ;;
  macos)
    FLAGS+=(--disable-x86asm --extra-cflags="-mmacosx-version-min=26.0" --extra-ldflags="-mmacosx-version-min=26.0"
      --enable-videotoolbox --enable-encoder=hevc_videotoolbox) ;;
  linux) FLAGS+=(--disable-x86asm --enable-encoder=mpeg4) ;;
  *) echo "ios, macos или linux"; exit 1 ;;
esac
mkdir "$WORK/build"; cd "$WORK/build"
"$SRC/configure" "${FLAGS[@]}" > configure.log 2>&1 || { tail -40 configure.log; tail -60 ffbuild/config.log; exit 1; }
grep -i '^License' configure.log
make -j"$JOBS" > make.log 2>&1 || { grep -E 'error|Error' make.log | head -30; tail -20 make.log; exit 1; }
make install > /dev/null
rm -rf "$OUT/share" "$OUT/lib/pkgconfig"
ls -la "$OUT/lib"
