#!/bin/bash
# 把 Swiftgram/TDLibFramework 的 ios-arm64 静态库重链接成单个可选 dylib：
# CloudnTGCore.dylib（只导出 tdjson 四符号 + 日志回调 + 接口版本号）。
# 用法：Tools/TGCore/build.sh [TDLibFramework release tag] [输出目录]
# 环境变量 TDLIB_ZIP_SHA256 非空时校验下载的 zip。
set -euo pipefail

TAG="${1:-1.8.71-96f502d3}"
OUT_DIR="${2:-tgcore-out}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "== 下载 TDLibFramework $TAG =="
curl -fL --retry 3 -o "$WORK/TDLibFramework.zip" \
  "https://github.com/Swiftgram/TDLibFramework/releases/download/$TAG/TDLibFramework.zip"
if [ -n "${TDLIB_ZIP_SHA256:-}" ]; then
  echo "$TDLIB_ZIP_SHA256  $WORK/TDLibFramework.zip" | shasum -a 256 -c -
fi
unzip -q "$WORK/TDLibFramework.zip" -d "$WORK/unzipped"

# ios-arm64 真机 slice（不要 ios-arm64_x86_64-simulator）
STATIC_LIB="$(find "$WORK/unzipped" -path '*ios-arm64/TDLibFramework.framework/TDLibFramework' -type f | head -1)"
if [ -z "$STATIC_LIB" ]; then
  echo "::error::zip 里没找到 ios-arm64 slice，目录结构可能变了："
  find "$WORK/unzipped" -maxdepth 4 | head -50
  exit 1
fi
echo "静态库：$STATIC_LIB"
file "$STATIC_LIB"
lipo -info "$STATIC_LIB"
# 先把 nm 输出落文件再 grep：静态库有几千个对象，nm 输出很长，
# 直接 `nm | grep -q` 时 grep 命中即退出，nm 吃 SIGPIPE，
# 在 set -o pipefail 下整条管道被判失败，符号明明在也会误报缺少。
nm "$STATIC_LIB" > "$WORK/static-nm.txt" 2>/dev/null || true
for symbol in _td_create_client_id _td_send _td_receive _td_execute; do
  if ! grep -q " T $symbol\$" "$WORK/static-nm.txt"; then
    echo "::error::静态库里缺少符号 $symbol"
    grep -E "td_(create_client_id|send|receive|execute)" "$WORK/static-nm.txt" | head -20 || true
    exit 1
  fi
done

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
mkdir -p "$OUT_DIR"
OUT="$OUT_DIR/CloudnTGCore.dylib"

echo "== 链接 dylib（arm64 / iOS 17.0+）=="
clang -c -arch arm64 -isysroot "$SDK" -miphoneos-version-min=17.0 \
  -O2 -o "$WORK/shim.o" "$SCRIPT_DIR/cloudn_tgcore_shim.c"
# -all_load：静态库里没有被直接引用的对象也不能被死代码消除剪掉，
# TDLib 内部靠静态注册的组件很多，剪掉会在运行时缺功能。
# 系统依赖只有 libc++ / libz（与 Swiftgram Package.swift 的 linkerSettings 一致）。
clang -dynamiclib -arch arm64 -isysroot "$SDK" -miphoneos-version-min=17.0 \
  -install_name @rpath/CloudnTGCore.dylib \
  -Wl,-all_load "$STATIC_LIB" "$WORK/shim.o" \
  -Wl,-exported_symbols_list,"$SCRIPT_DIR/exported_symbols.txt" \
  -lc++ -lz \
  -o "$OUT"
strip -x "$OUT"

echo "== 校验产物 =="
file "$OUT"
lipo -info "$OUT"
echo "-- 依赖 --"
otool -L "$OUT"
echo "-- 导出符号 --"
nm -gU "$OUT" > "$WORK/dylib-nm.txt"
cat "$WORK/dylib-nm.txt"
for symbol in _td_create_client_id _td_send _td_receive _td_execute _cloudn_tgcore_version; do
  if ! grep -q " T $symbol\$" "$WORK/dylib-nm.txt"; then
    echo "::error::dylib 缺少导出符号 $symbol"
    exit 1
  fi
done
# 只允许导出清单里的符号，多一个都说明 exported_symbols_list 没生效
EXTRA="$(awk '{print $NF}' "$WORK/dylib-nm.txt" | grep -v -F -x -f "$SCRIPT_DIR/exported_symbols.txt" || true)"
if [ -n "$EXTRA" ]; then
  echo "::error::dylib 导出了清单外的符号：$EXTRA"
  exit 1
fi
echo "-- 最低系统版本 --"
otool -l "$OUT" | grep -A 3 LC_BUILD_VERSION || true

cp "$SCRIPT_DIR/LICENSES.md" "$OUT_DIR/CloudnTGCore-LICENSES.md"
(cd "$OUT_DIR" && shasum -a 256 CloudnTGCore.dylib | tee CloudnTGCore.dylib.sha256)
ls -lh "$OUT"
echo "完成：$OUT"
