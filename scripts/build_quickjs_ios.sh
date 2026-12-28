#!/usr/bin/env bash
# 编译 QuickJS 引擎（huoyi_quickjs）的 iOS 静态库并放进 ios/Frameworks/。
#
# 用法：
#   bash scripts/build_quickjs_ios.sh              # 真机 arm64
#   bash scripts/build_quickjs_ios.sh --simulator  # 额外编模拟器库
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(dirname "$SCRIPT_DIR")"
QJS_DIR="$APP_DIR/native/quickjs"
OUT_DIR="$APP_DIR/ios/Frameworks"
SIMULATOR=0

case "${1:-}" in
  "") ;;
  --simulator) SIMULATOR=1 ;;
  -h|--help) echo "Usage: $0 [--simulator]"; exit 0 ;;
  *) echo "错误：未知参数：$1" >&2; exit 2 ;;
esac

if ! command -v xcrun >/dev/null 2>&1; then
  echo "错误：未找到 xcrun，请先安装完整 Xcode。" >&2
  exit 1
fi

SOURCES=(
  quickjs.c
  libregexp.c
  libunicode.c
  cutils.c
  libbf.c
  huoyi_quickjs.c
)

build_slice() {
  local sdk="$1"
  local arch="$2"
  local min_flag="$3"
  local out_sub="$4"
  local work_dir
  work_dir="$(mktemp -d)"
  trap 'rm -rf "$work_dir"' RETURN

  local cc
  cc="$(xcrun --sdk "$sdk" --find clang)"
  local sysroot
  sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  local objs=()

  echo "==> clang ($sdk / $arch) -> libhuoyi_quickjs.a"
  for src in "${SOURCES[@]}"; do
    local obj="$work_dir/${src%.c}.o"
    "$cc" \
      -arch "$arch" \
      -isysroot "$sysroot" \
      "$min_flag" \
      -std=gnu11 \
      -O2 \
      -fPIC \
      -DCONFIG_VERSION='"2024-01-13"' \
      -DCONFIG_BIGNUM \
      -D_GNU_SOURCE \
      -Wno-unused-parameter \
      -Wno-sign-compare \
      -Wno-implicit-fallthrough \
      -Wno-shorten-64-to-32 \
      -I"$QJS_DIR" \
      -c "$QJS_DIR/$src" \
      -o "$obj"
    objs+=("$obj")
  done

  mkdir -p "$OUT_DIR/$out_sub"
  local out_lib="$OUT_DIR/$out_sub/libhuoyi_quickjs.a"
  rm -f "$out_lib"
  xcrun --sdk "$sdk" ar rcs "$out_lib" "${objs[@]}"
  xcrun --sdk "$sdk" ranlib "$out_lib"
  echo "    $(ls -lh "$out_lib" | awk '{print $5}')  $out_lib"
  lipo -info "$out_lib"
}

build_slice iphoneos arm64 -miphoneos-version-min=15.0 iphoneos

if [ "$SIMULATOR" -eq 1 ]; then
  case "$(uname -m)" in
    arm64) sim_arch=arm64 ;;
    x86_64) sim_arch=x86_64 ;;
    *) echo "错误：不支持的 Mac 架构。" >&2; exit 1 ;;
  esac
  build_slice iphonesimulator "$sim_arch" -mios-simulator-version-min=15.0 iphonesimulator
fi
