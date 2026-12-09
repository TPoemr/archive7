#!/usr/bin/env bash
#
# 构建 ARCHIVE 7 的原生归档库（libarchive 后端）
#
# 用法：
#   ./native/build_native.sh                       # 本机构建（自动探测 NDK）
#   ./native/build_native.sh arm64-v8a             # 指定鸿蒙架构
#   OHOS_NDK=/path/to/ndk ./native/build_native.sh arm64-v8a
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

ARCH="${1:-}"
BUILD_TYPE="${BUILD_TYPE:-Release}"

# ── 定位鸿蒙 NDK ────────────────────────────────────────────────
find_ohos_ndk() {
  local candidates=()
  if [ -n "${OHOS_NDK_HOME:-}" ]; then
    candidates+=("$OHOS_NDK_HOME")
  fi
  if [ -n "${OHOS_SDK_HOME:-}" ]; then
    candidates+=("$OHOS_SDK_HOME/native")
  fi
  # 常见安装位置
  local home="${HOME}"
  candidates+=(
    "$home/.local/opt/ohos-cli/command-line-tools/sdk/default/openharmony/native"
    "$home/OpenHarmony/Sdk/native"
    "/opt/ohos-sdk/native"
  )
  for d in "${candidates[@]}"; do
    if [ -f "$d/build/cmake/ohos.toolchain.cmake" ]; then
      echo "$d"
      return 0
    fi
  done
  return 1
}

if [ -z "$ARCH" ]; then
  echo "▸ 本机构建（x86_64）"
  BUILD_DIR="$SCRIPT_DIR/build/host"
  cmake -S "$SCRIPT_DIR" -B "$BUILD_DIR" \
    -DCMAKE_BUILD_TYPE="$BUILD_TYPE" \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5
  cmake --build "$BUILD_DIR" -j"$(nproc 2>/dev/null || echo 4)"
  echo "✓ 产物：$BUILD_DIR/out/lib7zbridge.so"
  exit 0
fi

# ── 鸿蒙交叉编译 ────────────────────────────────────────────────
NDK="$(find_ohos_ndk || true)"
if [ -z "$NDK" ]; then
  echo "✗ 未找到鸿蒙 NDK。请设置 OHOS_NDK_HOME 环境变量。" >&2
  exit 1
fi
echo "▸ 鸿蒙 NDK：$NDK"

BUILD_DIR="$SCRIPT_DIR/build/ohos_$ARCH"
cmake -S "$SCRIPT_DIR" -B "$BUILD_DIR" \
  -DCMAKE_BUILD_TYPE="$BUILD_TYPE" \
  -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/ohos.toolchain.cmake" \
  -DOHOS_ARCH="$ARCH" \
  -DOHOS_PLATFORM=OHOS \
  -DOHOS_STL=c++_shared \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5

cmake --build "$BUILD_DIR" -j"$(nproc 2>/dev/null || echo 4)"

OUT="$PROJECT_DIR/ohos/libs/$ARCH"
mkdir -p "$OUT"
cp -f "$BUILD_DIR/lib7zbridge.so" "$OUT/" 2>/dev/null || \
  find "$BUILD_DIR" -name "lib7zbridge.so" -exec cp -f {} "$OUT/" \;
echo "✓ 产物：$OUT/lib7zbridge.so"
