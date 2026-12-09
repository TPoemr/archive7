# ARCHIVE 7

> 一个把「压缩、解压、校验、预览、编辑」做进同一个工作台的归档管理器 —— 基于 7-Zip 内核，用 Flutter 构建。

![主界面](docs/screenshots/main.png)

支持 **Linux** · **Windows** · **HarmonyOS PC / 手机 / 平板**，覆盖 19 种归档格式，可把压缩包**直接挂载为目录**实时编辑，也能对归档内部做增删改而不必先解压再重压。

---

## 为什么值得一试

**三种引擎，各取所长。** 桌面端调用 7-Zip 保证格式覆盖与压缩率；鸿蒙端用 `libarchive` 原生库 FFI；Web 端是纯 Dart 实现（只读）。引擎按能力自动选择，任一不可用时降级而非崩溃。

**不用解压就能改归档。** 通过 FUSE 把 ZIP 挂载成普通目录，改完保存即回写；或直接对归档增删条目，未修改的条目会保留原始时间与执行权限。

**对不可信输入保持警惕。** 所有下载资产校验 SHA-256，工具包摘要来自上游 PGP 签名验证；回收站条目带 HMAC 签名，防止手工伪造还原；WebDAV 路径经沙箱校验，拒绝越界访问。

**说清能做到什么、做不到什么。** 没有第三方签名就不给「已验证」标识；内核没加载 FUSE 就明确告知缺什么，而不是让你点了才发现失败。所有降级都在 UI 上如实呈现。

---

## 功能

### 格式与引擎

| 能力 | 说明 |
|---|---|
| **19 种格式** | 7z / ZIP / RAR / TAR / GZ / BZ2 / XZ / ZSTD / ISO / CAB / WIM / ARJ / CPIO / LZH / RPM / DEB / XAR / LZMA / Z |
| **压缩** | 7z、ZIP、TAR 系列、单流压缩；分卷、加密（含文件名加密）、压缩级别可调 |
| **解压** | 冲突策略（跳过 / 覆盖 / 保留两者 / 自动改名）、可选剥离目录层级 |
| **校验** | CRC / SHA-1 / SHA-256 / SHA-512 流式计算，大文件不占内存 |
| **测试与诊断** | 归档完整性测试、损坏条目定位 |

### 归档编辑

- **原位编辑**：增删条目、重命名、替换内容，不必全量解压重压
- **FUSE 实时挂载**：ZIP 挂载为目录，外部程序写入后保存回写归档
- **版本历史**：每次写回前自动备份，可回滚到任意历史版本
- **格式能力矩阵**：UI 明确标注哪些格式可编辑、哪些只读

### 检索与预览

- 归档内全文搜索（跨条目）
- 文本、PDF、OOXML、图片、音视频元数据读取
- 图片真实像素尺寸解码（不编造色彩模式或 DPI）
- OCR 文字提取（Tesseract，按需下载语言包）
- 旧版 Office 文本提取（.doc / .xls / .ppt）

### 文件管理

- 新建 / 重命名 / 复制 / 移动 / 删除，操作真实文件系统
- **撤销历史**：重命名与永久删除均可撤销，快照跨重启保留
- 权限编辑器（mode / ACL / xattr）、目录合并保留符号链接与硬链接
- 批量重命名（序号、交换名称）
- 真实回收站集成，可从元数据还原

### 存储与集成

- **多后端云存储**：WebDAV / S3 / Nextcloud / SMB / OneDrive / Google Drive
- 内置本地 WebDAV 服务（随机口令）
- 命令行与 IPC：已运行实例可通过 Unix socket 接收拖入路径
- 桌面集成：文件管理器右键动作（`--extract-here` / `--test` / `--compress`）

### USB 启动盘制作

对标 Rufus 的完整写入链路（全部 root 操作经白名单 helper，pkexec 提权）：

| 能力 | 说明 |
|---|---|
| **分区方案 × 目标系统** | MBR / GPT × 仅 BIOS / BIOS 或 UEFI（双引导）/ UEFI，按镜像固件特征自动推荐；GPT+BIOS 恒不可选 |
| **Windows 镜像** | FAT32 + install.swm 拆分，或 NTFS + 微软签名 UEFI:NTFS 引导器（免拆分，解锁 >4GB install.esd） |
| **BIOS 引导** | GRUB i386-pc 链式引导 bootmgr；UEFI-only 布局被抓到 BIOS 启动时显示保护提示 MBR |
| **Linux 镜像** | dd 原始写入 + SHA-256 读回校验；Ubuntu 家族另有 ISO 模式（解包 + GRUB + ext4 casper-rw 持久化分区） |
| **非引导盘 / FreeDOS** | 纯格式化（FAT16 / FAT32 / NTFS / exFAT / UDF / ext2-4 × MBR/GPT/SFD）；一键创建 FreeDOS 1.4 引导盘 |
| **写入前选项** | 全盘清零、坏块检测（1-4 轮破坏性读写）、卷标、簇大小、快速/完全格式化 |
| **镜像校验** | 写前计算 MD5 / SHA-1 / SHA-256 / SHA-512，可直接粘贴官网公布值自动比对 |
| **设备健康** | SMART 预检、读写测速（判断够不够快）、**真实容量验证**（识别标称 128G 实为 8G 的扩容盘） |
| **便携 Windows** | Windows To Go（装到 GPT 分区）与 VHD（装到盘内 vhdx，可整文件复制）；UEFI 引导，BCD 由 hivex 构造（**未经真机验证**） |
| **Windows 体验定制** | 生成 `unattend.xml` 注入 boot.wim：绕过 TPM/Secure Boot/RAM 检查、跳过在线账户、禁用数据收集、本地管理员账户、当前时区 |
| **安全防护** | 设备白名单 + 系统盘/挂载点排除 + 僵死盘检测（在途 I/O 双采样）+ 设备节点手动确认 |
| **诊断** | 实时日志窗口（可导出）、SMART 健康预检（`smartctl`，缺失时诚实降级）、一键导出设备诊断报告（身份/分区/USB 拓扑/内核日志/写入日志） |

> SMART 预检调用系统 `smartctl`（Arch: `smartmontools`，Debian/Ubuntu: `smartmontools`），未安装时该功能自动降级为「不可用」提示，不影响写入。U 盘的 USB-SATA 桥常不暴露 SMART 数据——这种情况会明确提示改用坏块检测判断健康。

---

## 安装

### Arch Linux

从 [Releases](../../releases) 下载 `archive7-<版本>-x86_64.pkg.tar.zst`：

```bash
sudo pacman -U archive7-7.7.7-17-x86_64.pkg.tar.zst
```

### Debian / Ubuntu

从 [Releases](../../releases) 下载 `archive7_<版本>_amd64.deb`：

```bash
sudo apt install ./archive7_7.7.7-34_amd64.deb
```

依赖由包管理器自动处理（GTK3 栈 + `libmpv2`）。媒体预览依赖系统 mpv；ZIP 实时挂载需要 `fuse3` 且内核已加载 `fuse` 模块：

```bash
sudo modprobe fuse                                   # 立即生效
echo fuse | sudo tee /etc/modules-load.d/fuse.conf   # 开机自动加载
```

### Windows

下载 `archive7-<版本>-windows-x64-setup.exe` 安装，或使用同名 ZIP 便携运行；两者均附带 `.sha256` 校验文件。

```powershell
# 需要：Flutter 3.27.4、Visual Studio 2022 C++ 桌面组件、Python 3.12
.\packaging\build_windows.ps1 -BuildInstaller
```

**适配进度（2026-12-02）**：Windows x64 Release ZIP 与 Inno Setup 安装器已构建，安装、升级、卸载和启动烟测通过；严格 analyze 为 0 issue，全量测试为 938 通过 / 87 跳过 / 0 失败。基本压缩、Windows 路径处理、归档编辑路径穿越防护、命名管道单实例转发、更新回滚与启动监护均已接线。正式分发仍需注入 HTTPS 更新/预设市场地址、Ed25519 公钥与 Authenticode 证书；未配置时更新失败关闭，当前安装器未签名。

### 从源码构建

```bash
# 需要：Flutter 3.24+（Dart 3.5.4+）、cmake、7-Zip
flutter pub get
bash packaging/build_linux.sh     # 产出 build/linux/x64/release/bundle
./packaging/arch/mkpkg_root.sh    # Arch 包
./packaging/deb/build_deb.sh      # deb 包
```

原生桥接层（`native/`）内置 7-Zip 与 libarchive 源码，无需额外下载。

---

## 使用

```bash
archive7                        # 启动
archive7 path/to/file.7z        # 直接打开归档
archive7 path/to/dir            # 打开目录
archive7 --extract-here a.zip   # 解压到当前目录
archive7 --test a.7z            # 校验完整性
archive7 --compress file1 dir2  # 创建压缩包
```

应用内还有：命令面板（`Ctrl+K`）、浅色 / 深色主题、诊断包导出（崩溃日志脱敏后打包，不自动上传）。

---

## 技术架构

```
Flutter UI (Dart)
   ├── ProcessArchiveEngine   → 7-Zip 命令行子进程（桌面，格式最全）
   ├── FfiArchiveEngine       → libarchive + 7-Zip 内核 FFI（鸿蒙）
   └── PureDartArchiveEngine  → 纯 Dart 实现（Web，只读）
```

**关键设计**

- **引擎抽象**：统一接口 + 能力探测，按平台与可用工具自动选择
- **条件导入隔离**：`io` / `ffi` / `web` 三套实现编译期隔离，避免 Web 端引入 `dart:ffi`
- **自实现偏好存储**：直接维护 XDG `settings.json`，不依赖 `shared_preferences`
- **无边框窗口**：Linux 下通过 `MethodChannel` 手动处理拖拽缩放（GTK `begin_move_drag` 在 XWayland 会死锁）
- **原生桥接**：`native/7z_bridge.c` 提供 C ABI，7-Zip 以静态库链接进插件

**规模**：`lib/` 186 个 Dart 文件，`test/` 69 个测试文件。

---

## 安全与工程实践

可核查的事实，不是宣传：

**供应链**

- 应用更新：HTTPS + SHA-256 + Ed25519 签名；未配置可信公钥时拒绝更新
- 工具包下载：摘要来自上游 **PGP 签名验证**过的工件（Arch 官方包 `gpg --verify` 通过），而非自行散列；清单本身用 Ed25519 签名
- 无签名上游（如 rarlab 的 rar）标记为 TOFU：首次下载记录摘要，之后内容变化即拒绝
- 增量更新补丁头部绑定旧文件 SHA-256，双校验通过才应用

**数据保护**

- 回收站条目使用 HMAC 签名 + 敏感路径黑名单，阻止手工构造还原记录
- WebDAV 服务使用随机口令、路径沙箱、Host 校验（防 DNS rebinding）
- 归档密码可存系统密钥环，不写入明文配置

**质量门禁**

- CI 强制 `flutter analyze --fatal-infos`（连 info 级 lint 也算失败）
- 测试覆盖引擎、限速协调、回收站安全、更新验签、增量补丁兼容性
- 依赖审计：pub 依赖查 OSV/GHSA，随包原生库查发行版安全公告
- 依赖环境能力的测试在缺能力时精确 SKIP 并说明原因，不伪装成失败

---

## 已知限制

- **Web 端只读** —— 浏览器无文件系统访问
- **SMB 不提供分享链接** —— 协议无此能力，UI 直接说明而非拼假链接
- **Windows 凭据存储** —— 依赖系统凭据管理器，不可用时明确提示
- **同步无服务端** —— 仅本地版本历史，不做跨设备同步
- **更新安装回滚** —— 支持回滚到备份，但未实现多级兜底
- **鸿蒙端** —— 需自行配置 SDK 与签名才能构建 HAP
- **USB 启动盘的边界** —— ISO 模式仅覆盖 Ubuntu 家族（其他发行版走 dd）；Windows To Go / VHD 未实现（技术方案见 `docs/wtg-proposal.md`）；U 盘 SMART 数据常因桥芯片不可见，此时以坏块检测为准

---

## 开发

```bash
flutter pub get
flutter analyze --fatal-infos   # 必须 0 issue
flutter test                    # 缺环境能力的用例自动 SKIP
flutter run -d linux
```

原生层改动后需重建桥接库：

```bash
bash native/7zcore/build_7zcore.sh all
```

---

## 许可

[MIT](LICENSE) © 2026 TPoemr

第三方组件许可见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)：7-Zip（LGPL-2.1 / BSD-3-Clause）、libarchive（BSD-2-Clause）、mpv（LGPL-2.1+ / GPL-2.0+）、Tesseract（Apache-2.0）等。发行版二进制包中捆绑的组件仍受其原始许可约束。
