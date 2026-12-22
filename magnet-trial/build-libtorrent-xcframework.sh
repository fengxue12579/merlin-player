#!/usr/bin/env bash
# CI 自建 libtorrent xcframework（1.2.4 片B）
# 产物：Vendor/MagnetBridge.xcframework（ios-arm64 +
# ios-arm64-simulator），内含 libtorrent v2.0.11 静态库 +
# MagnetBridge C ABI 桥（bridge/MagnetBridge.mm）。
# Swift 侧 dlopen 加载，project.yml 按 NodeMobile 同形态
# embed（父级加，见片B报告）。macos-15 runner 实跑为准，
# 沙箱无 macOS 工具链未实编，首次 CI 日志定版。
# 边界：首版不接 OpenSSL（HTTPS tracker 不可用，DHT/UDP
# tracker 照常）；接 openssl-apple 为后续片。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/magnet-work"
OUT="$ROOT/Vendor/MagnetBridge.xcframework"
LIBTORRENT_REF="${LIBTORRENT_REF:-v2.0.11}"
BOOST_VER="${BOOST_VER:-1.86.0}"
DEPLOY="${DEPLOY:-17.4}"
mkdir -p "$WORK" "$ROOT/Vendor"

# ---- 源码：libtorrent 钉版 + Boost 头文件（header-only 用法）
# libtorrent 的 deps/try_signal 是 git 子模块，非 recursive
# 克隆只留空目录，CMake 配置期找不到 try_signal 直接失败。
# 新克隆带 --recurse-submodules；已有缓存克隆（旧脚本产物）
# 靠下面 submodule update 补齐，两路都必须落到同一状态。
if [ ! -d "$WORK/libtorrent/.git" ]; then
  git clone --depth 1 --branch "$LIBTORRENT_REF" \
    --recurse-submodules --shallow-submodules \
    https://github.com/arvidn/libtorrent "$WORK/libtorrent"
fi
git -C "$WORK/libtorrent" submodule update --init --recursive --depth 1
test -f "$WORK/libtorrent/deps/try_signal/CMakeLists.txt"
BOOST_DIR="$WORK/boost_${BOOST_VER//./_}"
if [ ! -d "$BOOST_DIR/boost" ]; then
  curl -sL -o "$WORK/boost.tar.gz" \
    "https://archives.boost.io/release/${BOOST_VER}/source/boost_${BOOST_VER//./_}.tar.gz"
  tar -xzf "$WORK/boost.tar.gz" -C "$WORK"
fi
test -f "$WORK/libtorrent/include/libtorrent/session.hpp"
test -d "$BOOST_DIR/boost/asio"

build_slice() {
  local sdk="$1" arch="$2" name="$3"
  local build="$WORK/build-$name"
  local sysroot
  sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  cmake -S "$WORK/libtorrent" -B "$build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$sysroot" \
    -DCMAKE_OSX_ARCHITECTURES="$arch" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOY" \
    -DCMAKE_CXX_STANDARD=17 \
    -DBUILD_SHARED_LIBS=OFF \
    -Dstatic_runtime=ON \
    -Dbuild_tests=OFF \
    -Dbuild_examples=OFF \
    -Dbuild_tools=OFF \
    -Dpython-bindings=OFF \
    -Ddeprecated-functions=OFF \
    -DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=TRUE \
    -DBoost_INCLUDE_DIR="$BOOST_DIR" \
    -DBOOST_ROOT="$BOOST_DIR"
  cmake --build "$build" -j"$(sysctl -n hw.ncpu)"
  local lt_lib
  lt_lib="$(find "$build" -name 'libtorrent*.a' | head -1)"
  test -n "$lt_lib"
  # 桥编译 + 与 libtorrent 合并成单静态库
  local min_flag="-mios-version-min=$DEPLOY"
  [ "$sdk" = "iphonesimulator" ] && \
    min_flag="-mios-simulator-version-min=$DEPLOY"
  xcrun --sdk "$sdk" clang++ -std=c++17 -O2 \
    -arch "$arch" -isysroot "$sysroot" "$min_flag" \
    -I"$ROOT/magnet-trial/bridge" \
    -I"$WORK/libtorrent/include" -I"$BOOST_DIR" \
    -c "$ROOT/magnet-trial/bridge/MagnetBridge.mm" \
    -o "$WORK/MagnetBridge-$name.o"
  mkdir -p "$WORK/slice-$name"
  libtool -static -o "$WORK/slice-$name/libMagnetBridge.a" \
    "$WORK/MagnetBridge-$name.o" "$lt_lib"
  # 符号自检：C ABI 必须全在（缺一个 Swift dlopen 整表失败）
  # nm 输出先落文件再 grep：nm|grep -q 时 grep 命中即退，
  # nm 写海量符号表吃 SIGPIPE（LLVM broken pipe），pipefail
  # 把整条判失败误报缺符号（run#486 实锤，符号其实在）。
  nm -g "$WORK/slice-$name/libMagnetBridge.a" \
    > "$WORK/slice-$name/symbols.txt"
  for sym in mb_session_create mb_session_destroy \
             mb_add_magnet mb_wait_metadata \
             mb_file_count mb_file_info mb_piece_length \
             mb_set_file_priority mb_set_piece_deadline \
             mb_clear_piece_deadlines mb_read_file_range \
             mb_progress mb_remove mb_last_error; do
    grep -q " T _$sym" "$WORK/slice-$name/symbols.txt" \
      || { echo "缺符号 $sym ($name)"; exit 1; }
  done
  echo "slice $name ok: $(du -h "$WORK/slice-$name/libMagnetBridge.a" | cut -f1)"
}

build_slice iphoneos arm64 ios-arm64
build_slice iphonesimulator arm64 ios-arm64-simulator

rm -rf "$OUT"
xcodebuild -create-xcframework \
  -library "$WORK/slice-ios-arm64/libMagnetBridge.a" \
  -headers "$ROOT/magnet-trial/bridge" \
  -library "$WORK/slice-ios-arm64-simulator/libMagnetBridge.a" \
  -headers "$ROOT/magnet-trial/bridge" \
  -output "$OUT"
test -d "$OUT/ios-arm64"
du -sh "$OUT"
echo "MagnetBridge.xcframework 就绪：$OUT"
