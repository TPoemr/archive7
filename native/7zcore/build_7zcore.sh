#!/usr/bin/env bash
#
# 构建 7-Zip 25.01 内核静态库（OHOS NDK 交叉编译）
#
# 用法：
#   ./native/7zcore/build_7zcore.sh              # 编 arm64-v8a + x86_64
#   ./native/7zcore/build_7zcore.sh x86_64       # 只编指定架构
#
# 产物：
#   native/7zcore/build/<arch>/lib/lib7zcore.a
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

NDK="${OHOS_NDK_HOME:-$HOME/.local/opt/ohos-cli/command-line-tools/sdk/default/openharmony/native}"
CMAKE="${CMAKE_BIN:-$NDK/build-tools/cmake/bin/cmake}"
TOOLCHAIN="$NDK/build/cmake/ohos.toolchain.cmake"

[ -x "$CMAKE" ] || { echo "✗ cmake not found: $CMAKE" >&2; exit 1; }
[ -f "$TOOLCHAIN" ] || { echo "✗ toolchain not found: $TOOLCHAIN" >&2; exit 1; }

export TMPDIR="${TMPDIR:-/tmp}"
mkdir -p "$TMPDIR"

build_arch() {
  local arch="$1"
  local bdir="$SCRIPT_DIR/build/$arch"
  echo "▸ 配置 $arch"
  "$CMAKE" -S "$SCRIPT_DIR" -B "$bdir" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" \
    -DOHOS_ARCH="$arch" -DOHOS_PLATFORM=OHOS >/dev/null
  echo "▸ 编译 $arch"
  "$CMAKE" --build "$bdir" -j"${JOBS:-4}" > "$TMPDIR/a7_7zcore_$arch.log" 2>&1 || {
    echo "✗ $arch 编译失败，见 $TMPDIR/a7_7zcore_$arch.log" >&2
    grep -E 'error:' "$TMPDIR/a7_7zcore_$arch.log" | head -20 >&2
    exit 1
  }
  local lib="$bdir/lib/lib7zcore.a"
  [ -f "$lib" ] || { echo "✗ 未产出 $lib" >&2; exit 1; }
  echo "✓ $arch: $lib ($(du -h "$lib" | cut -f1))"
}

case "${1:-all}" in
  all)        build_arch arm64-v8a; build_arch x86_64 ;;
  arm64-v8a|x86_64) build_arch "$1" ;;
  *) echo "usage: $0 [all|arm64-v8a|x86_64]" >&2; exit 1 ;;
esac

echo "完成。产物目录：$SCRIPT_DIR/build/<arch>/lib/"
