#!/usr/bin/env bash
set -euo pipefail

# 权威路径：必须用解析后的真实路径。若从符号链接进入（例如工作区链接到外置盘），
# Flutter 会把 linux/flutter/ephemeral 的绝对路径写进插件 RUNPATH；
# patch_bundle_runtime 依赖 task_root 与这些路径逐字匹配才能改成 $ORIGIN。
task_root="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
task_cache="${A7_BUILD_CACHE:-${task_root}/.cache}"
download_dir="${task_cache}/mpv-download"
mpv_prefix="${task_cache}/mpv-prefix"
patchelf_dir="${task_cache}/patchelf"
ocr_prefix="${task_cache}/ocr-prefix"
catdoc_prefix="${task_cache}/catdoc-prefix"
extra_prefix="${task_cache}/extra-prefix"
dependency_lock="${task_root}/packaging/build_deps.lock"

# Flutter 版本必须与 CI 一致（3.27.4 stable）。OHOS fork 的 engine 与 Linux 桌面不兼容，
# 产出的 libapp.so 会在窗口创建后 SIGSEGV；3.24.5 则缺 Color.withValues 等 API。
# 用 A7_FLUTTER_BIN 指定 SDK 的 bin 目录，默认沿用 ~/sdk/flutter/bin。
flutter_bin="${A7_FLUTTER_BIN:-${HOME}/sdk/flutter/bin}"
if [[ -x "${flutter_bin}/flutter" ]]; then
  actual_version="$("${flutter_bin}/flutter" --version 2>/dev/null | head -1)"
  if [[ "${actual_version}" != Flutter\ 3.27.4* ]]; then
    echo "ERROR: 需要 Flutter 3.27.4 stable（CI 基线），当前为: ${actual_version}" >&2
    echo "       请设置 A7_FLUTTER_BIN 指向 stable 3.27.4 的 bin 目录。" >&2
    exit 1
  fi
fi
export PATH="${HOME}/.workbuddy/binaries/python/envs/default/bin:${flutter_bin}:${HOME}/.local/bin:${PATH}"

fetch_and_extract() {
  local name="$1"
  local dep url sha archive prefix
  while IFS=$'\t' read -r dep url sha archive prefix; do
    [[ "$dep" == "$name" ]] || continue
    local archive_path="${task_cache}/${archive}"
    local prefix_path="${task_cache}/${prefix}"
    mkdir -p "$(dirname "$archive_path")" "$prefix_path"
    if [[ ! -f "$archive_path" ]]; then
      curl -L --fail --retry 3 -o "$archive_path" "$url"
    fi
    printf '%s  %s\n' "$sha" "$archive_path" | sha256sum -c -
    # 受限环境（外置盘 / 非 root）拒绝恢复时间戳，文件仍已正确解出。
    bsdtar -xf "$archive_path" -C "$prefix_path" 2>/dev/null || true
    return
  done < "$dependency_lock"
  echo "Missing locked build dependency: $name" >&2
  exit 1
}

for dependency in mpv mujs libsixel libxpresent patchelf; do
  fetch_and_extract "$dependency"
done

# Arch 的 libmpv 带有一个绝对 NEEDED 路径；改成 soname 并设置
# $ORIGIN 后，随包分发的 libmujs 才能从同一 lib/ 目录加载。
"${patchelf_dir}/usr/bin/patchelf" \
  --replace-needed '/usr/lib/libmujs.so' 'libmujs.so' \
  --set-rpath '$ORIGIN' \
  "${mpv_prefix}/usr/lib/libmpv.so.2.6.0"

export A7_MPV_PREFIX="${mpv_prefix}"
export PKG_CONFIG_PATH="${mpv_prefix}/usr/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
# 不用全局 PKG_CONFIG_SYSROOT_DIR：它会把 gtk.pc 等其它 pc 文件的 /usr
# 也冠上 mpv 前缀，CMake 缓存失效后重新 Generate 必然失败
# （Imported target "PkgConfig::GTK" includes non-existent path）。
# 改为直接把 mpv.pc 的 prefix 重写到缓存路径，只影响 mpv 自身的查询。
# 缓存前缀目录模拟的是根目录（里面是 usr/include、usr/lib），
# 所以 mpv.pc 的 prefix 要重写到 ${mpv_prefix}/usr（幂等，匹配任意当前值）。
sed -i "s|^prefix=.*\$|prefix=${mpv_prefix}/usr|" \
  "${mpv_prefix}/usr/lib/pkgconfig/mpv.pc"

cd "${task_root}"
flutter pub get
flutter build linux --release

# 修正 bundle 的运行期依赖。两处都是「构建机能跑、换机/换发型版就崩」的问题：
#
# 1) libmpv 由 Arch 的 mpv 包提供，它按 sndio 1.9 的 soname（libsndio.so.7）链接；
#    系统已升到 sndio 1.11 的 libsndio.so.9，导致启动即报
#    `error while loading shared libraries: libsndio.so.7`。
#    这里随包分发匹配 soname 的 1.9 版本，放在 bundle/lib（libmpv 的 RPATH 是 $ORIGIN）。
#
# 2) media_kit 等插件的 RUNPATH 被 Flutter 写成构建机绝对路径
#    （linux/flutter/ephemeral、.cache/mpv-prefix/usr/lib）。DT_RUNPATH 不继承，
#    这些插件会绕过 $ORIGIN 去构建机目录找依赖，换机后同样启动失败。
#    统一改成 $ORIGIN。
patch_bundle_runtime() {
  local bundle_lib="${task_root}/build/linux/x64/release/bundle/lib"
  local sndio_prefix="${task_cache}/sndio-prefix"

  if ldd "${bundle_lib}/libmpv.so.2" 2>/dev/null | grep -q 'libsndio.so.7 => not found'; then
    mkdir -p "${sndio_prefix}"
    if [[ ! -f "${sndio_prefix}/usr/lib/libsndio.so.7.2" ]]; then
      if [[ ! -f "${download_dir}/sndio.pkg.tar.zst" ]]; then
        curl -L --fail --retry 3 -o "${download_dir}/sndio.pkg.tar.zst" \
          'https://archive.archlinux.org/packages/s/sndio/sndio-1.9.0-2-x86_64.pkg.tar.zst'
      fi
      # bsdtar 恢复时间戳在受限环境下会被拒（「不允许的操作」），文件仍已解出。
      bsdtar -xf "${download_dir}/sndio.pkg.tar.zst" -C "${sndio_prefix}" || true
    fi
    install -m755 "${sndio_prefix}/usr/lib/libsndio.so.7.2" "${bundle_lib}/"
    ln -sfn libsndio.so.7.2 "${bundle_lib}/libsndio.so.7"
  fi

  local so rpath
  for so in "${bundle_lib}"/*.so*; do
    [[ -L "${so}" ]] && continue
    rpath="$(objdump -p "${so}" 2>/dev/null | awk '/^  (RPATH|RUNPATH)/{print $2}')"
    case "${rpath}" in
      *"${task_root}"*)
        "${patchelf_dir}/usr/bin/patchelf" --set-rpath '$ORIGIN' "${so}"
        ;;
    esac
  done
}
patch_bundle_runtime

for dependency in tesseract leptonica catdoc antiword; do
  fetch_and_extract "$dependency"
done
# 语言数据（*.traineddata，约 65 MB）不再随包分发：
# 应用内「OCR 语言包」按需从官方 tessdata_fast 下载并校验 SHA-256 后安装到用户目录。
# 这里只保留 tesseract 引擎与 leptonica 运行库。

for dependency in wimlib gcab libburn libisofs libisoburn fuse-zip; do
  fetch_and_extract "$dependency"
done

# 装配一律不用 `cp -a`：受限环境拒绝为副本恢复时间戳（「不允许的操作」），
# 而共享库与文档数据本就不需要保留源文件时间。
tools_dir="${task_root}/build/linux/x64/release/bundle/resources/tools"
mkdir -p \
  "${tools_dir}/bin" "${tools_dir}/lib" "${tools_dir}/tessdata" \
  "${tools_dir}/share/catdoc" "${tools_dir}/share/antiword" \
  "${tools_dir}/share/licenses" "${tools_dir}/installers"
install -m755 \
  "${task_root}/packaging/install_rar_tool.sh" \
  "${task_root}/packaging/install_optional_archive_tools.sh" \
  "${tools_dir}/installers/"
install -m755 "${ocr_prefix}/usr/bin/tesseract" "${tools_dir}/bin/tesseract"
install -m644 "${ocr_prefix}/usr/lib/libtesseract.so.5.0.5" "${tools_dir}/lib/"
install -m644 "${ocr_prefix}/usr/lib/libleptonica.so.6.0.0" "${tools_dir}/lib/"
ln -sfn libtesseract.so.5.0.5 "${tools_dir}/lib/libtesseract.so.5"
ln -sfn libleptonica.so.6.0.0 "${tools_dir}/lib/libleptonica.so.6"
# 语言数据按需下载，不随包分发（见上方说明）。
for tool in catdoc catppt xls2csv antiword; do
  install -m755 "${catdoc_prefix}/usr/bin/${tool}" "${tools_dir}/bin/${tool}"
done
for tool in wimlib-imagex gcab xorriso fuse-zip; do
  install -m755 "${extra_prefix}/usr/bin/${tool}" "${tools_dir}/bin/${tool}"
done
# USB 启动盘写入 helper（pkexec 以 root 运行的白名单脚本）。
install -m755 "${task_root}/tool/a7-flash-helper" "${tools_dir}/bin/a7-flash-helper"

# Syncthing sidecar：固定版本随包分发，运行时再次校验 SHA-256。
syncthing_dir="${task_root}/tool/syncthing/linux-amd64"
if [[ -x "${syncthing_dir}/syncthing" ]]; then
  mkdir -p "${tools_dir}/licenses"
  install -m755 "${syncthing_dir}/syncthing" "${tools_dir}/bin/syncthing"
  install -m644 "${syncthing_dir}/LICENSE" "${tools_dir}/licenses/syncthing.txt"
else
  echo "WARN: 缺少 Syncthing sidecar，P2P 同步将不可用" >&2
fi

# mkudffs（udftools / GPL-2.0）：UDF 文件系统创建（非引导盘模式）。
if [[ -x "${task_root}/tool/udf/mkudffs" ]]; then
  mkdir -p "${tools_dir}/udf"
  install -m755 "${task_root}/tool/udf/mkudffs" "${tools_dir}/udf/mkudffs"
  install -m644 "${task_root}/tool/udf/COPYING" "${tools_dir}/udf/COPYING"
else
  echo "WARN: 缺少 tool/udf/mkudffs，UDF 文件系统将不可用" >&2
fi

# hivex（LGPL-2.1）：离线编辑 Windows 注册表 hive，Windows To Go/VHD 的
# BCD 构造依赖它。静态链接二进制，见 tool/hivex/BUILD.md 的构建方式。
if [[ -x "${task_root}/tool/hivex/hivexsh" ]]; then
  mkdir -p "${tools_dir}/hivex"
  install -m755 "${task_root}/tool/hivex/hivexsh" "${tools_dir}/hivex/hivexsh"
  install -m755 "${task_root}/tool/hivex/hivexget" "${tools_dir}/hivex/hivexget"
  install -m644 "${task_root}/tool/hivex/LICENSE" "${tools_dir}/hivex/LICENSE"
else
  echo "WARN: 缺少 tool/hivex/hivexsh，Windows To Go/VHD 将不可用（诚实降级）" >&2
fi

# UEFI:NTFS 引导资产：微软签名的 FAT 分区镜像（Rufus 上游 res/uefi，
# 引导器 GPL-3.0 + ntfs-3g GPLv2 驱动），NTFS 路线的盘尾引导分区整盘 dd。
if [[ -f "${task_root}/tool/uefi-ntfs/uefi-ntfs.img" ]]; then
  mkdir -p "${tools_dir}/uefi-ntfs"
  install -m644 "${task_root}/tool/uefi-ntfs/uefi-ntfs.img" \
    "${tools_dir}/uefi-ntfs/uefi-ntfs.img"
else
  echo "WARN: 缺少 tool/uefi-ntfs/uefi-ntfs.img，NTFS 写入方式将不可用" >&2
fi

# BIOS/引导资产（GRUB i386-pc）：三套内嵌配置的 core ——
#   core-win  : search /bootmgr → configfile（Windows BIOS 路线，grub.cfg 链式 bootmgr）
#   core-fd   : search /KERNEL.SYS → chainloader +1（FreeDOS：链到 FreeDOS PBR）
#   core-iso  : search /boot/grub/grub.cfg → normal（非混合 ISO 修补，iso9660 直读）
# boot.img 写 MBR，core 写 MBR 后空隙。平台无关，任意带 grub 的构建机可生成；
# 缺失时对应选项诚实禁用。
grub_mod_dir="/usr/lib/grub/i386-pc"
grub_out_dir="${task_root}/tool/grub-i386-pc"
if command -v grub-mkimage >/dev/null 2>&1 && [[ -f "${grub_mod_dir}/boot.img" ]]; then
  mkdir -p "${task_root}/.cache" "${grub_out_dir}"
  cat > "${task_root}/.cache/grub-embed-win.cfg" <<'GRUBCFG'
search --no-floppy --file=/bootmgr --set=root
set prefix=($root)/boot/grub
configfile $prefix/grub.cfg
GRUBCFG
  cat > "${task_root}/.cache/grub-embed-fd.cfg" <<'GRUBCFG'
search --no-floppy --file=/KERNEL.SYS --set=root
chainloader +1
boot
GRUBCFG
  cat > "${task_root}/.cache/grub-embed-iso.cfg" <<'GRUBCFG'
search --no-floppy --file=/boot/grub/grub.cfg --set=root
set prefix=($root)/boot/grub
normal
GRUBCFG
  gen_core() {
    grub-mkimage -O i386-pc -d "${grub_mod_dir}" \
      -o "${grub_out_dir}/core-$1.img" \
      -p '(hd0,msdos1)/boot/grub' \
      -c "${task_root}/.cache/grub-embed-$1.cfg" $2 \
      || echo "WARN: grub-mkimage core-$1 失败，对应引导选项将不可用" >&2
  }
  gen_core win "biosdisk part_msdos fat ntfs exfat search search_fs_file search_fs_uuid search_label ntldr configfile normal echo boot"
  gen_core fd  "biosdisk part_msdos fat search search_fs_file chain normal echo boot"
  gen_core iso "biosdisk part_msdos part_gpt iso9660 fat search search_fs_file normal configfile echo boot"
  cp "${grub_mod_dir}/boot.img" "${grub_out_dir}/boot.img"
  if [[ -f "${grub_out_dir}/core-win.img" ]]; then
    mkdir -p "${tools_dir}/grub-i386-pc"
    install -m644 "${grub_out_dir}"/boot.img "${grub_out_dir}"/core-win.img \
      "${grub_out_dir}"/core-fd.img "${grub_out_dir}"/core-iso.img \
      "${tools_dir}/grub-i386-pc/"
  fi
else
  echo "WARN: 未找到 grub-mkimage，跳过 BIOS 引导资产（BIOS 选项将不可用）" >&2
fi

# 保护提示 MBR（Rufus res/mbr msg.S，GPL-3）：UEFI-only 布局的 BIOS
# 误引导提示；helper msg-mbr 拼接分区表后写 MBR，消息体写扇区 34。
if [[ -f "${task_root}/tool/msg-mbr/protective-msg.bin" ]]; then
  mkdir -p "${tools_dir}/msg-mbr"
  install -m644 "${task_root}/tool/msg-mbr/protective-msg.bin" \
    "${task_root}/tool/msg-mbr/uefi-only.txt" "${tools_dir}/msg-mbr/"
fi

# FreeDOS 引导盘资产：ms-sys 的 FreeDOS FAT32 引导记录（GPL）与
# Rufus res/freedos 的 FreeDOS 1.4 文件（KERNEL.SYS 已 FORCELBA 修补）。
if [[ -f "${task_root}/tool/freedos/fat32-freedos.bs" ]]; then
  mkdir -p "${tools_dir}/freedos"
  install -m644 "${task_root}/tool/freedos/fat32-freedos.bs" \
    "${task_root}/tool/freedos/KERNEL.SYS" \
    "${task_root}/tool/freedos/COMMAND.COM" \
    "${tools_dir}/freedos/"
else
  echo "WARN: 缺少 tool/freedos/ 资产，FreeDOS 创建将不可用" >&2
fi
for library in libwim.so.15.27.0 libgcab-1.0.so.0.3.0 \
  libburn.so.4.111.0 libisofs.so.6.94.0 libisoburn.so.1.115.0; do
  install -m644 "${extra_prefix}/usr/lib/${library}" "${tools_dir}/lib/"
done
ln -sfn libwim.so.15.27.0 "${tools_dir}/lib/libwim.so.15"
ln -sfn libgcab-1.0.so.0.3.0 "${tools_dir}/lib/libgcab-1.0.so.0"
ln -sfn libburn.so.4.111.0 "${tools_dir}/lib/libburn.so.4"
ln -sfn libisofs.so.6.94.0 "${tools_dir}/lib/libisofs.so.6"
ln -sfn libisoburn.so.1.115.0 "${tools_dir}/lib/libisoburn.so.1"
cp -r "${catdoc_prefix}/usr/share/catdoc/." "${tools_dir}/share/catdoc/"
if [[ -d "${catdoc_prefix}/usr/share/antiword" ]]; then
  cp -r "${catdoc_prefix}/usr/share/antiword/." \
    "${tools_dir}/share/antiword/"
fi
for license_dir in tesseract leptonica catdoc antiword; do
  if [[ -d "${ocr_prefix}/usr/share/licenses/${license_dir}" ]]; then
    cp -r "${ocr_prefix}/usr/share/licenses/${license_dir}" \
      "${tools_dir}/share/licenses/"
  elif [[ -d "${catdoc_prefix}/usr/share/licenses/${license_dir}" ]]; then
    cp -r "${catdoc_prefix}/usr/share/licenses/${license_dir}" \
      "${tools_dir}/share/licenses/"
  fi
done

cd "${task_root}/packaging/arch"
A7_BUNDLE_DIR="${task_root}/build/linux/x64/release/bundle" \
  makepkg -f --nodeps
