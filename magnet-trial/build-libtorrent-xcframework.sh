#!/usr/bin/env bash
# CI 自建 libtorrent xcframework（1.2.4 片B）
# 产物：Vendor/MagnetBridge.xcframework（ios-arm64 +
# ios-arm64-simulator），内含 libtorrent v2.0.11 +
# MagnetBridge C ABI 桥（bridge/MagnetBridge.mm）的
# 动态 framework。静态 .a 形态 Xcode embed 不拷入
# App Frameworks/（Package IPA 缺 MagnetBridge 实锤），
# dlopen 也加载不了 .a，故必须 dynamiclib framework。
# Swift 侧 dlopen 加载，project.yml 按 NodeMobile 同形态
# embed（父级加，见片B报告）。macos-15 runner 实跑为准，
# 沙箱无 macOS 工具链未实编，首次 CI 日志定版。
# 61 接 OpenSSL 3.0.18（krzyzanowskim 预编译 xcframework）：
# 无加密时很多 peer 拒明文，真机 peer 几个、元数据下不完。
# GnuTLS/LibGcrypt 同样禁 find：runner 上 brew 装有其
# macOS 版时 CMake 会误检出并定义 TORRENT_USE_GNUTLS，
# 静态库带 gnutls_* 未定义符号，dynamiclib 链接必挂
# （run#491 undefined symbols 定性，日志原文待 CI 回读）。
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
if [ ! -d "$WORK/openssl/OpenSSL.xcframework" ]; then
  mkdir -p "$WORK/openssl"
  curl -sL -o "$WORK/openssl.zip" \
    "https://github.com/krzyzanowskim/OpenSSL/releases/download/3.0.1800/OpenSSL.xcframework.zip"
  unzip -q -o "$WORK/openssl.zip" -d "$WORK/openssl"
fi
test -f "$WORK/openssl/OpenSSL.xcframework/ios-arm64/OpenSSL.framework/OpenSSL"

build_slice() {
  local sdk="$1" arch="$2" name="$3"
  local build="$WORK/build-$name"
  local sysroot
  sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  local ssl_slice="ios-arm64"
  [ "$sdk" = "iphonesimulator" ] && ssl_slice="ios-arm64_x86_64-simulator"
  local ssl_fw="$WORK/openssl/OpenSSL.xcframework/$ssl_slice/OpenSSL.framework"
  test -f "$ssl_fw/OpenSSL"
  local ssl_stage="$WORK/openssl-stage-$name"
  rm -rf "$ssl_stage"; mkdir -p "$ssl_stage/include" "$ssl_stage/lib"
  ln -s "$ssl_fw/Headers" "$ssl_stage/include/openssl"
  ln -s "$ssl_fw/OpenSSL" "$ssl_stage/lib/libssl.a"
  ln -s "$ssl_fw/OpenSSL" "$ssl_stage/lib/libcrypto.a"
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
    -DOPENSSL_ROOT_DIR="$ssl_stage" \
    -DOPENSSL_INCLUDE_DIR="$ssl_stage/include" \
    -DOPENSSL_CRYPTO_LIBRARY="$ssl_stage/lib/libcrypto.a" \
    -DOPENSSL_SSL_LIBRARY="$ssl_stage/lib/libssl.a" \
    -Dencryption=ON \
    -DCMAKE_DISABLE_FIND_PACKAGE_GnuTLS=TRUE \
    -DCMAKE_DISABLE_FIND_PACKAGE_LibGcrypt=TRUE \
    -DBoost_INCLUDE_DIR="$BOOST_DIR" \
    -DBOOST_ROOT="$BOOST_DIR"
  cmake --build "$build" -j"$(sysctl -n hw.ncpu)"
  local lt_lib
  lt_lib="$(find "$build" -name 'libtorrent*.a' | head -1)"
  test -n "$lt_lib"
  echo "lt_lib=$lt_lib size=$(stat -f%z "$lt_lib")"
  # 桥编译 + 与 libtorrent 合并成单静态库
  local min_flag="-mios-version-min=$DEPLOY"
  [ "$sdk" = "iphonesimulator" ] && \
    min_flag="-mios-simulator-version-min=$DEPLOY"
  # 桥编译宏须与 libtorrent PUBLIC 定义对齐（run#493 实锤：
  # 缺 TORRENT_NO_DEPRECATE 等宏时头文件形态与静态库不一致，
  # 链接缺 libtorrent:: 析构/add_torrent 等自身符号）。
  xcrun --sdk "$sdk" clang++ -std=c++17 -O2 \
    -DTORRENT_NO_DEPRECATE -DBOOST_ASIO_ENABLE_CANCELIO \
    -DBOOST_ASIO_NO_DEPRECATED \
    -arch "$arch" -isysroot "$sysroot" "$min_flag" \
    -I"$ROOT/magnet-trial/bridge" \
    -I"$WORK/libtorrent/include" -I"$BOOST_DIR" -I"$ssl_stage/include" \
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
  # 动态 framework：force_load 静态合并库 + 只导出 C ABI，
  # install_name 对齐 dlopen 路径 Frameworks/MagnetBridge。
  local fw="$WORK/slice-$name/MagnetBridge.framework"
  rm -rf "$fw"
  mkdir -p "$fw/Headers"
  cp "$ROOT/magnet-trial/bridge/MagnetBridge.h" "$fw/Headers/"
  printf '%s\n' _mb_session_create _mb_session_destroy \
    _mb_add_magnet _mb_wait_metadata _mb_file_count \
    _mb_file_info _mb_piece_length _mb_set_file_priority \
    _mb_set_piece_deadline _mb_clear_piece_deadlines \
    _mb_read_file_range _mb_progress _mb_remove \
    _mb_last_error > "$WORK/slice-$name/exports.txt"
  cat > "$fw/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>MagnetBridge</string>
  <key>CFBundleIdentifier</key><string>com.merlin.magnetbridge</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>MagnetBridge</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>MinimumOSVersion</key><string>$DEPLOY</string>
</dict>
</plist>
PLIST
  # 动态库直连桥 .o + force_load libtorrent 静态库，
  # 不经 libtool 合并中转（run#493 合并后链接缺自身符号）。
  xcrun --sdk "$sdk" clang++ -dynamiclib \
    -arch "$arch" -isysroot "$sysroot" "$min_flag" \
    -install_name @rpath/MagnetBridge.framework/MagnetBridge \
    "$WORK/MagnetBridge-$name.o" \
    -Wl,-force_load,"$lt_lib" \
    -Wl,-exported_symbols_list,"$WORK/slice-$name/exports.txt" \
    -framework Foundation -framework CoreFoundation \
    -framework SystemConfiguration \
    -framework Security -framework CFNetwork \
    "$ssl_fw/OpenSSL" -liconv -lz -lresolv \
    -o "$fw/MagnetBridge"
  chmod 755 "$fw/MagnetBridge"
  test -f "$fw/MagnetBridge"
  nm -gU "$fw/MagnetBridge" > "$WORK/slice-$name/fw-symbols.txt"
  for s in mb_session_create mb_session_destroy mb_add_magnet \
           mb_wait_metadata mb_file_count mb_file_info \
           mb_piece_length mb_set_file_priority \
           mb_set_piece_deadline mb_clear_piece_deadlines \
           mb_read_file_range mb_progress mb_remove \
           mb_last_error; do
    grep -q " T _$s" "$WORK/slice-$name/fw-symbols.txt" \
      || { echo "framework 缺导出符号 $s ($name)"; exit 1; }
  done
  echo "slice $name ok: $(du -h "$fw/MagnetBridge" | cut -f1)"
}

build_slice iphoneos arm64 ios-arm64
build_slice iphonesimulator arm64 ios-arm64-simulator

rm -rf "$OUT"
xcodebuild -create-xcframework \
  -framework "$WORK/slice-ios-arm64/MagnetBridge.framework" \
  -framework "$WORK/slice-ios-arm64-simulator/MagnetBridge.framework" \
  -output "$OUT"
test -f "$OUT/ios-arm64/MagnetBridge.framework/MagnetBridge"
test -f "$OUT/ios-arm64-simulator/MagnetBridge.framework/MagnetBridge"
du -sh "$OUT"
echo "MagnetBridge.xcframework 就绪：$OUT"
