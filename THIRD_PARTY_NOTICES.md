# 第三方组件声明

本项目以 MIT 许可发布，但**发行版二进制包中捆绑了若干第三方组件**，它们仍受各自的原始许可约束。以下按用途分类列出。

## 归档内核

| 组件 | 许可 | 用途 |
|---|---|---|
| [7-Zip](https://www.7-zip.org/) | LGPL-2.1+ / BSD-3-Clause（含 unRAR 限制条款） | 压缩解压内核，静态链接进原生插件；命令行版 `7zz` 随包分发 |
| [libarchive](https://www.libarchive.org/) | BSD-2-Clause | 鸿蒙端归档引擎（FFI） |

> **7-Zip 的 unRAR 限制**：7-Zip 的 RAR 解压代码不得用于开发 RAR 压缩器，也不得逆向 RAR 压缩算法。本项目仅用其解压能力。

## 媒体与文档预览

| 组件 | 许可 | 用途 |
|---|---|---|
| [mpv / libmpv](https://mpv.io/) | LGPL-2.1+（启用 GPL 特性时为 GPL-2.0+） | 音视频预览；发行版包不捆绑 libmpv，由系统 `libmpv2` 提供 |
| [mujs](https://mupdf.com/) | ISC | PDF 内嵌脚本引擎 |
| [libsixel](https://github.com/saitoha/libsixel) | MIT | SIXEL 图像解码 |
| [Tesseract OCR](https://github.com/tesseract-ocr/tesseract) | Apache-2.0 | OCR 文字提取 |
| [Leptonica](http://www.leptonica.org/) | BSD-2-Clause | Tesseract 的图像处理依赖 |
| [catdoc](https://www.wagner.pp.ru/~vitus/software/catdoc/) | GPL-2.0 | .doc / .xls / .ppt 文本提取 |
| [antiword](https://www.winfield.demon.nl/) | GPL-2.0 | .doc 文本提取 |
| [wimlib](https://wimlib.net/) | LGPL-3.0+ | WIM 镜像读写 |
| [GNU GRUB](https://www.gnu.org/software/grub/) | GPL-3.0+ | USB 启动盘 BIOS（Legacy）引导：i386-pc `boot.img` / `core.img`（grub-mkimage 生成，构建期装配），链式引导 Windows 安装器 bootmgr |
| [UEFI:NTFS](https://github.com/pbatard/uefi-ntfs)（随 [Rufus](https://rufus.ie) `res/uefi/uefi-ntfs.img` 分发） | 引导器 GPL-3.0+；NTFS 驱动为 ntfs-3g GPL-2.0（经 Microsoft 签名） | USB 启动盘 UEFI:NTFS 路线：盘尾小 FAT 分区整盘 dd 该镜像，UEFI 从 NTFS 主分区引导（免拆分 install.wim/esd） |
| [FreeDOS](https://www.freedos.org/) | GPL-2.0+（KERNEL.SYS / COMMAND.COM，经 [Rufus](https://rufus.ie) `res/freedos` 分发，KERNEL.SYS 已 FORCELBA 修补） | USB 启动盘「创建 FreeDOS 引导盘」功能 |
| [ms-sys](http://ms-sys.sourceforge.net/) | GPL | FreeDOS FAT32 分区引导记录（`br_fat32fd`，经构建脚本提取为 `tool/freedos/fat32-freedos.bs`） |
| [udftools](https://github.com/pali/udftools) | GPL-2.0 | UDF 文件系统创建（`tool/udf/mkudffs`，见 `tool/udf/BUILD.md`） |
| [hivex](http://libguestfs.org) | LGPL-2.1 | Windows To Go / VHD 的 BCD 构造与注册表离线编辑（`tool/hivex/hivexsh`，静态链接，见 `tool/hivex/BUILD.md`） |
| [Rufus 保护提示 MBR](https://github.com/pbatard/rufus/tree/master/res/mbr)（msg.S/msg.bin，Pete Batard） | GPL-3.0+ | UEFI-only 布局的 BIOS 误引导提示（`tool/msg-mbr/`：模板 + ARCHIVE 7 定制消息文本，helper `msg-mbr` 拼接分区表后写入） |
| [libisofs / libisoburn / libburn](https://dev.lovelyhq.com/libburnia) | GPL-2.0+ | ISO 镜像读写 |
| [gcab](https://wiki.gnome.org/msitools) | LGPL-2.1+ | CAB 归档读写 |
| [Syncthing](https://syncthing.net/) | MPL-2.0 | Linux 无服务器 P2P 同步 sidecar（固定版本随包分发，运行时校验 SHA-256） |

## 系统集成

| 组件 | 许可 | 用途 |
|---|---|---|
| [fuse-zip](https://bitbucket.org/agalanin/fuse-zip) | GPL-2.0+ | ZIP 实时挂载 |
| [sndio](https://sndio.org/) | ISC | 音频后端（随包分发以解决 soname 依赖） |
| [libXpresent](https://gitlab.freedesktop.org/xorg/lib/libxpresent) | MIT | X11 呈现扩展 |
| [fuse3](https://github.com/libfuse/libfuse) | LGPL-2.1+ | 挂载运行时（**系统包**，不随包分发） |

## Dart / Flutter 依赖

主要依赖及其许可（完整列表见 `pubspec.lock`）：

| 包 | 许可 |
|---|---|
| `provider` | MIT |
| `http` | BSD-3-Clause |
| `xml` | MIT |
| `crypto` | BSD-3-Clause |
| `path` / `path_provider` | BSD-3-Clause |
| `ffi` | BSD-3-Clause |
| `flutter_svg` | MIT |
| `file_selector` | BSD-3-Clause |
| `desktop_drop` | MIT |
| `media_kit` / `media_kit_video` / `media_kit_libs_linux` | MIT |
| `flutter_localizations` / `flutter` SDK | BSD-3-Clause |
| Flutter 引擎 | BSD-3-Clause |

## 分发说明

- 源代码仓库以 MIT 发布，**不改变**上述组件的许可。
- 二进制发行包（`.pkg.tar.zst` / `.deb`）捆绑的 GPL/LGPL 组件，其源码可从对应上游项目获取；本仓库 `native/third_party/` 亦包含 7-Zip 与 libarchive 的完整源码。
- 若你再分发二进制包，请一并保留本文件与各组件的许可文本（发行包内 `resources/tools/share/licenses/` 与 `data/licenses/` 已包含部分许可原文）。
- `mpv` 默认不随 `.deb` 分发（依赖系统 `libmpv2`）；Arch 包则捆绑了 `mpv` 相关库。
