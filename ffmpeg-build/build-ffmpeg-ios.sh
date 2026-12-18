#!/bin/bash
# 自编译裁剪 FFmpeg n8.1.3（LGPL，无 GPL/nonfree）iOS arm64 静态库
# 用途：拆流+重封装 fMP4/HLS 喂 AVPlayer 硬解，替代 KS 软解兜底；不含 network，字节走自定义 AVIO
set -euo pipefail
FFMPEG_TAG=n8.1.3
WORK="${1:-$PWD/ffmpeg-work}"; mkdir -p "$WORK"; cd "$WORK"
[ -d FFmpeg ] || git clone --depth 1 --branch "$FFMPEG_TAG" https://github.com/FFmpeg/FFmpeg.git
cd FFmpeg
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
CC=$(xcrun --sdk iphoneos -f clang)
./configure --prefix="$WORK/out-ios" --enable-cross-compile --target-os=darwin --arch=aarch64 \
  --cc="$CC" --sysroot="$SDK" --extra-cflags="-arch arm64 -miphoneos-version-min=17.4" \
  --extra-ldflags="-arch arm64 -miphoneos-version-min=17.4" \
  --disable-programs --disable-doc --disable-debug --enable-static --disable-shared --enable-pic \
  --disable-autodetect --enable-pthreads --enable-zlib --enable-videotoolbox --enable-audiotoolbox \
  --disable-everything --disable-avdevice --disable-network \
  --enable-protocol=file \
  --enable-demuxer=hls,mpegts,mov,flv,matroska,mp3,aac,avi,mpegvideo \
  --enable-muxer=mp4 \
  --enable-decoder=h264,hevc,aac,mp3,ac3,eac3,flac,opus,vorbis,pcm_s16le \
  --enable-encoder=aac,aac_at,h264_videotoolbox,hevc_videotoolbox \
  --enable-parser=h264,hevc,aac,mpegaudio,ac3 \
  --enable-bsf=aac_adtstoasc,h264_mp4toannexb,hevc_mp4toannexb,extract_extradata \
  --enable-hwaccel=h264_videotoolbox,hevc_videotoolbox
make -j"$(sysctl -n hw.ncpu)"
make install
echo "BUILD_OK $WORK/out-ios"
ls -lh "$WORK/out-ios/lib"
