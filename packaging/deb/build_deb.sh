#!/usr/bin/env bash
# 构建 Debian/Ubuntu 安装包（.deb）。
#
# 关键决策：**不打包 libmpv**，改为依赖系统的 `libmpv2`。
#   原因：bundle 里自带的 libmpv 是 Arch 用 ffmpeg 9.x（libavcodec.so.63）编的，
#   而 Debian 12/13、Ubuntu 24.04 分别是 59/61/60，soname 对不上必然加载失败。
#   反过来，我们的插件只依赖稳定的 soname `libmpv.so.2`，
#   由发行版的 libmpv2 提供并与它自己的 ffmpeg 配套，版本自然一致。
#
# 其余依赖（GTK3、glib、pango、cairo 等）都是各发行版 soname 长期稳定的标准库，
# 所以本包体积小（约 15 MB）且跨 Debian 12+/Ubuntu 22.04+ 可用。
#
# 用法：
#   ./packaging/deb/build_deb.sh
#   A7_BUNDLE=/path/to/bundle ./packaging/deb/build_deb.sh
#
# 依赖：ar、tar、xz、install（binutils/coreutils 自带，无需 dpkg）
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUNDLE="${A7_BUNDLE:-$ROOT/build/linux/x64/release/bundle}"
OUT="${A7_DEB_OUT:-$ROOT/packaging/deb/out}"
PKG=archive7
ARCH=amd64

[[ -d "$BUNDLE" ]] || { echo "错误：未找到 bundle：$BUNDLE" >&2; exit 1; }
[[ -f "$BUNDLE/archive7" ]] || { echo "错误：bundle 内缺少 archive7 可执行文件" >&2; exit 1; }

# 版本：读取 pubspec 的 version（+ 表示构建号），
# deb 版本规范是 [upstream]-[revision]，且 + 在 URL/文件名中易被当成空格，
# 因此转换为 7.11.0-92。
RAW_VER="$(sed -n 's/^version:[[:space:]]*//p' "$ROOT/pubspec.yaml" | head -1 | tr -d '\r')"
[[ -n "$RAW_VER" ]] || { echo "错误：无法从 pubspec.yaml 读取版本" >&2; exit 1; }
VER="$(printf '%s' "$RAW_VER" | sed 's/+/\-/')" 

# stage 放在临时目录：既避免在项目里做大规模删除（本环境有 safe-delete 保护，
# 单次删除超过阈值会中断并隔离目标），也保证构建产物不污染仓库。
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/a7deb.XXXXXXXX")"
trap 'rm -rf "$STAGE" 2>/dev/null || true' EXIT
mkdir -p "$OUT"
mkdir -p "$STAGE/DEBIAN" \
         "$STAGE/usr/lib/$PKG" \
         "$STAGE/usr/bin" \
         "$STAGE/usr/share/applications"

echo "==> 复制 bundle（排除 libmpv，改由系统 libmpv2 提供）"
# 用 --no-preserve=timestamps：容器/受限环境下无法设置文件时间戳，
# cp -a 会因此返回非 0 并中断（deb 包内时间戳无实际意义）。
cp -a --no-preserve=timestamps "$BUNDLE/." "$STAGE/usr/lib/$PKG/"
rm -f "$STAGE/usr/lib/$PKG/lib/libmpv.so" \
      "$STAGE/usr/lib/$PKG/lib/libmpv.so.2"

echo "==> 命令入口与桌面项"
ln -sf "../lib/$PKG/archive7" "$STAGE/usr/bin/archive7"

# desktop 文件里的 Exec 用 PATH 中的 archive7，避免写死安装路径
cat > "$STAGE/usr/share/applications/$PKG.desktop" <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=ARCHIVE 7
GenericName=归档工作台
Comment=基于 7-Zip 的跨平台归档工作台 — 压缩、解压、校验、哈希
Exec=archive7 %F
Icon=archive7
Terminal=false
Categories=Utility;Archiving;Compression;FileTools;GTK;
Keywords=archive;zip;7z;compress;extract;归档;压缩;解压;
StartupNotify=true
StartupWMClass=archive7
MimeType=application/x-7z-compressed;application/zip;application/x-rar;application/x-tar;application/gzip;application/x-bzip2;application/x-xz;application/zstd;application/x-iso9660-image;application/vnd.ms-cab-compressed;application/x-lzh-compressed;application/x-arj;application/x-cpio;application/x-rpm;application/x-debian-package;application/vnd.ms-wim;application/x-compress;application/x-lzma;application/x-xar;

[Desktop Action ExtractHere]
Name=用 ARCHIVE 7 解压到此处
Exec=archive7 --extract-here %F
Icon=archive7

[Desktop Action TestArchive]
Name=用 ARCHIVE 7 校验完整性
Exec=archive7 --test %F
Icon=archive7

[Desktop Action Compress]
Name=添加到 ARCHIVE 7 压缩包
Exec=archive7 --compress %F
Icon=archive7
DESKTOP

echo "==> 安装图标"
if [[ -d "$ROOT/packaging/deb/icons" ]]; then
  for d in "$ROOT/packaging/deb/icons"/*/; do
    size="$(basename "$d")"
    dest="$STAGE/usr/share/icons/hicolor/$size/apps"
    mkdir -p "$dest"
    cp "$d/archive7.png" "$dest/archive7.png"
  done
else
  # 无多尺寸素材时至少放一张，桌面会自行缩放
  mkdir -p "$STAGE/usr/share/icons/hicolor/256x256/apps"
  cp "$BUNDLE/resources/archive7.png" \
     "$STAGE/usr/share/icons/hicolor/256x256/apps/archive7.png"
fi

INSTALLED_KB="$(du -sk --exclude=DEBIAN "$STAGE" | cut -f1)"

echo "==> 生成 control"
cat > "$STAGE/DEBIAN/control" <<CONTROL
Package: $PKG
Version: $VER
Architecture: $ARCH
Maintainer: ARCHIVE 7 <archive7@localhost>
Installed-Size: $INSTALLED_KB
Section: utils
Priority: optional
Depends: libc6 (>= 2.34), libstdc++6, zlib1g, libgtk-3-0 | libgtk-3-0t64, libglib2.0-0 | libglib2.0-0t64, libpango-1.0-0 | libpango-1.0-0t64, libcairo2 | libcairo2t64, libgdk-pixbuf-2.0-0 | libgdk-pixbuf-2.0-0t64, libatk1.0-0 | libatk1.0-0t64, libmpv2 (>= 0.37), policykit-1, dosfstools, exfatprogs, util-linux (>= 2.37), parted | gdisk
Recommends: fuse3
Suggests: p7zip-full, libarchive-tools, ghostscript, libreoffice, clamav, verapdf
Description: ARCHIVE 7 — 基于 7-Zip 的跨平台归档工作台
 压缩、解压、校验、哈希、归档内容编辑与实时挂载。
 支持 7z/zip/rar/tar/gz/bz2/xz/zst/iso/cab/wim/arj/cpio/deb/rpm 等格式。
 .
 媒体预览依赖系统 libmpv2；ZIP 实时挂载需要 fuse3。
CONTROL

echo "==> 生成维护脚本"
install -d "$STAGE/usr/share/polkit-1/actions"
install -m644 "$ROOT/packaging/polkit/com.archive7.usbflash.policy" \
  "$STAGE/usr/share/polkit-1/actions/"

cat > "$STAGE/DEBIAN/postinst" <<'POSTINST'
#!/bin/sh
set -e
if [ "$1" = "configure" ]; then
  command -v update-desktop-database >/dev/null 2>&1 && \
    update-desktop-database -q /usr/share/applications || true
  command -v gtk-update-icon-cache >/dev/null 2>&1 && \
    gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi
exit 0
POSTINST

cat > "$STAGE/DEBIAN/postrm" <<'POSTRM'
#!/bin/sh
set -e
if [ "$1" = "remove" ] || [ "$1" = "purge" ]; then
  command -v update-desktop-database >/dev/null 2>&1 && \
    update-desktop-database -q /usr/share/applications || true
  command -v gtk-update-icon-cache >/dev/null 2>&1 && \
    gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi
exit 0
POSTRM

chmod 0755 "$STAGE/DEBIAN/postinst" "$STAGE/DEBIAN/postrm"

echo "==> 生成 md5sums"
( cd "$STAGE" && find usr -type f -exec md5sum {} + | sed 's|  | |' > DEBIAN/md5sums )

echo "==> 组装 deb（ar 格式：debian-binary / control.tar.xz / data.tar.xz）"
cd "$STAGE/DEBIAN"
tar --owner=0 --group=0 --numeric-owner -cJf "$OUT/control.tar.xz" -m ./control ./postinst ./postrm ./md5sums
cd "$STAGE"
tar --owner=0 --group=0 --numeric-owner -cJf "$OUT/data.tar.xz" -m ./usr
printf '2.0\n' > "$OUT/debian-binary"
cd "$OUT"
rm -f "${PKG}_${VER}_${ARCH}.deb"
ar rcD "${PKG}_${VER}_${ARCH}.deb" debian-binary control.tar.xz data.tar.xz
rm -f debian-binary control.tar.xz data.tar.xz

echo
echo "已生成：$OUT/${PKG}_${VER}_${ARCH}.deb"
ls -lh "$OUT/${PKG}_${VER}_${ARCH}.deb" | awk '{print "  大小：" $5}'
echo "  安装：sudo apt install ./${PKG}_${VER}_${ARCH}.deb"
echo "  卸载：sudo apt remove $PKG"
