# Windows To Go（Phase 1）技术方案

> 状态：**已实现（代码侧完成，待真机验证）** —— 版本 7.7.7+55。
> 实现与本文档的差异：BCD 未用 hivex FFI，而是厂牌 `hivexsh` CLI 脚本化；
> 新增 VHD 模式（qemu-img + qemu-nbd + 盘内 vhdx）；BIOS 仍不支持。
> **验证状态**：BCD 设备描述符字节构造有单测覆盖（GPT/MBR/VHD 三种），
> 但整条引导链需真机验证——本环境无 Windows ISO、nbd/loop 均不可用。
> 前置阅读：本方案复用启动盘功能既有机械（helper 白名单子命令、GRUB/引导资产、
> 双分区 sfdisk 布局、取消协议、进度分带），详见 `tool/a7-flash-helper` 与
> `packaging/build_linux.sh`。

## 1. 目标与非目标

**目标（Phase 1）**：把 Windows 10/11 安装镜像中的 install.wim 展开为完整
Windows 系统到 U 盘，使其成为可携带启动的 Windows（fixed-disk 模式），
满足：

- GPT + UEFI（含 Secure Boot）引导；MBR 表亦可（BCD 引用与表无关）
- 安装镜像为单 edition 或多 edition（枚举后默认取第一个，Phase 1 不做选择 UI）
- 一次制作，多台机器可启动（BCD 设备引用与磁盘枚举顺序无关）

**非目标（Phase 1 明确不做）**：

- ~~VHD/VHDX 模式~~ → **已实现**（qemu-img 创建固定大小 vhdx，qemu-nbd 挂载后内部分区 + apply，BCD 指向盘内 vhdx 文件）
- BIOS/Legacy 引导（WTG 的 BIOS 路线涉及磁盘签名 masquerade， Rufus 的
  custom MBR 特性；Phase 1 仅 UEFI）
- 多 edition 选择 UI、Windows 企业版 WTG 组策略项
- Windows 11 24H2+ 特殊适配（BitLocker/TPM 在 PortableOperatingSystem 下
  官方已豁免，实测为准）

## 2. 总体架构

```
┌─ FAT32 引导分区（300 MiB，盘首）──────────────┐
│  \EFI\Microsoft\Boot\bootmgfw.efi  ← 微软签名 │
│  \EFI\Microsoft\Boot\BCD           ← hive 编辑│
│  \EFI\Microsoft\Boot\{fonts,Resources}        │
├─ NTFS 主分区（盘尾全部余量）──────────────────┤
│  \Windows\…        ← wimlib apply 展开        │
│  \Users \Program Files \Boot\BCD 兜底 …        │
└───────────────────────────────────────────────┘
引导链：固件(Secure Boot) → bootmgfw.efi → BCD →
        NTFS 分区 \Windows\system32\winload.efi → Windows
```

组件复用：`win-stage1` 的 sfdisk 双分区机械（新增 wtg 变体：FAT 300MiB +
NTFS 余量）；`uefi-ntfs` 不需要（引导分区本来就是 FAT32）；wimlib 已随包；
`ntfs-3g`/`ntfs3` 已是现有依赖。

## 3. 制作流程（helper 子命令编排）

| 步骤 | 子命令 | 说明 |
|---|---|---|
| 1 | `wtg-stage1 <dev>` | wipefs + sfdisk（FAT32 300MiB + NTFS 余量），各自格式化 |
| 2 | `wtg-mount <dev>` | 挂载两分区（复用挂载点白名单 `/mnt/a7usb.*`） |
| 3 | （Dart 侧） | `7zz x` 提取 `sources/install.wim` 到临时目录 —— **需检查 /var/tmp 空间 ≥ wim 大小（可至 25 GB），不足时诚实报错** |
| 4 | `wimlib-imagex info` | 枚举 edition（index/name），UI 展示 |
| 5 | `wimlib-imagex apply <wim> 1 <ntfs_mp>` | 展开（10-25 GB，30-60 分钟；wimlib stderr 输出百分比可解析为进度） |
| 6 | `wtg-boot <fat_mp> <ntfs_mp>` | 复制 bootmgfw.efi / boot 目录（取自 NTFS 侧 `\Windows\Boot\EFI\`，或安装介质 `\efi\microsoft\boot\`） |
| 7 | `wtg-bcd` | **BCD 构造（见 §4，核心风险）** |
| 8 | `wtg-tweaks <ntfs_mp>` | 离线注册表修补（见 §5，同样走 hivex） |
| 9 | 清理/umount | 复用 `win-cleanup` |

取消协议：apply 阶段接入 `run_cancellable`；已展开 20 GB 后取消 = 半成品盘，
结果页明确提示需重新制作。

## 4. BCD 构造 —— 核心难点与推荐路线

BCD 是 Windows 注册表 hive（regf 格式）。引导链需要两个对象：

- **{bootmgr}**（Windows Boot Manager 应用）：device = 引导分区，
  path = `\EFI\Microsoft\Boot\bootmgfw.efi`
- **OS loader**（{default}）：device/osdevice = NTFS 主分区（disk+partition
  引用，**不是**盘符枚举），path = `\Windows\system32\winload.efi`，
  systemroot = `\Windows`

### 4.1 device 元素的表示（可行性关键）

BCD device 是嵌套结构：MBR 盘 = 4 字节磁盘签名 + 分区起始偏移；
GPT 盘 = 分区 GUID。**与机器枚举顺序无关**，因此一次制作可多机启动
——这是我们可以在 helper 里确定性生成的前提（sfdisk 写入后即可读回
签名/GUID 填入）。

### 4.2 推荐路线：安装介质 BCD 作模板 + hivex 编辑

1. 安装介质自带 `\efi\microsoft\boot\bcd`（setup 引导配置）——结构合法、
   签名区完整，**不需要从零构造 regf**
2. 用 hivex（Arch `extra/hivex` 1.3.24，LGPL-2.1，可随包；CLI `hivexsh`/
   `hivexregedit` 或直接 FFI）：
   - 复制 {bootmgr} 对象（结构与 setup 相同，改 device 指向引导分区）
   - **新增 OS loader 对象**：克隆 setup 的 loader entry 改字段
     （device/osdevice→NTFS 分区、path→winload.efi、systemroot→\Windows）
   - 元素 ID 清单在实现期以「用 hivex 导出安装介质 BCD 全量 dump」为
     事实源逐项比对，**不在本文档预先断言十六进制值**
3. 厂牌 `hivex` 库 + `hivexsh`（~1MB）进 `resources/tools/hivex/`

**回退路径**（写进应用文案，不进主链路）：用户可在一台 Windows 上用
`bcdedit /store` 手工生成 BCD 放入引导分区 —— 作为自救手段。

### 4.3 备选路线（不推荐作主链路）

- 自研最小 regf 写入器：hivex 已存在且 LGPL，自研无收益
- Rufus 式全手写 hive：其模板与修补逻辑经多年真机迭代，直接照搬结构
  不如「模板 + 少量编辑」稳

## 5. WTG 化注册表修补（同样 hivex，离线编辑已展开的 hive）

对 NTFS 分区上 `\Windows\System32\config\` 的 hive：

| Hive | 修补项 | 目的 |
|---|---|---|
| SYSTEM\ControlSet001\Control | `PortableOperatingSystem = 1` | WTG 身份：豁免部分硬件检查、禁用休眠休眠文件 |
| SYSTEM\ControlSet001\Control\Power | `HibernateEnabled = 0`、`HiberFileType=0` | 禁止在 U 盘上写 hiberfil（寿命/空间） |
| SYSTEM\ControlSet001\Control\Session Manager\Memory Management | `PagingFiles` 清空 | 禁用页面文件（可后续做成选项） |
| SYSTEM\Setup | `SystemSetupInProgress = 0` 等 | 确保 OOBE 后状态一致（实现期对照 Rufus `src/wtg*.c` 补全） |

> 实现期必须对照 Rufus 源码（`src/format.c` 的 WinToGo 分支与其 registry
> 修补清单）逐项核对，本表为最小集。

## 6. 向导 UI

- 首步新增「或制作 Windows To Go（便携系统）」入口（与 FreeDOS 入口同级）
- 警告页：耗时（30-60 分钟）、USB3+ 强烈建议（USB2 基本不可用）、数据销毁
- edition 枚举展示（Phase 1 默认第一个，显示名称）
- 进度：apply 阶段按 wimlib 百分比归一（占 60%+ 带宽），BCD/修补阶段分步提示
- 结果页：真机验收要点提示（USB3 口、启动菜单选 UEFI 项）

## 7. 风险清单与缓解

| # | 风险 | 等级 | 缓解 |
|---|---|---|---|
| R1 | BCD device 元素构造错误 → `0xC000000E` 引导失败 | **高** | 从安装介质 BCD dump 为事实源；真机逐字段比对；失败时引导分区完整保留可重试 |
| R2 | hive 编辑破坏 checksum/hive 结构 → Boot Manager 报「BCD 损坏」 | **高** | hivex_commit 保证一致性；每次编辑后 `hivexsh export` 回读验证 |
| R3 | ntfs3 内核驱动与 ntfs-3g 写入行为差异 | 中 | apply 阶段统一用 ntfs-3g（FUSE）挂载；完成后只读校验关键文件 |
| R4 | /var/tmp 临时空间不足（install.wim 25 GB） | 中 | 制作前检查并诚实报错；支持指定临时目录 |
| R5 | Windows 24H2+ 引导策略变化 | 中 | 诚实标注「Windows 10 ~ 23H2 验证过；24H2+ 未承诺」 |
| R6 | 真 USB2 盘性能不可用 | 低 | UI 明示 USB3+ 要求 |
| R7 | 多轮真机迭代占用户时间（预计 5-15 轮） | **高** | 每轮产物可增量修复（分区不重做，只修 BCD/tweaks），把单轮成本压到 5 分钟 |

## 8. 验收测试计划（真机）

1. **制作**：Windows 11 22H2+ ISO → U 盘（USB3）→ 全流程完成无错
2. **引导**：UEFI 机器（Secure Boot 开）→ 启动菜单选 U 盘 UEFI 项 →
   bootmgfw → winload → Windows 启动至 OOBE/桌面
3. **便携性**：同一 U 盘插第二台不同品牌机器启动成功（验证 BCD 设备引用
   与枚举顺序无关）
4. **回归**：原安装盘功能（dd/Windows/FreeDOS）不受影响
5. **取消/失败**：apply 中途取消 → 结果文案正确；空间不足 → 前置诚实报错

## 9. 工作量估算

| 阶段 | 内容 | 会话数 |
|---|---|---|
| A | helper 子命令 + 服务编排 + 临时空间检查 | 1 |
| B | hivex 厂牌 + BCD 模板 dump 分析 + 编辑逻辑 | 1-2 |
| C | 注册表修补 + 向导 UI + 进度 | 0.5-1 |
| D | 真机联调（每轮需用户配合重启验证） | 5-15 轮，跨多会话 |

**总计：代码侧 3-4 个会话；真机联调不可压缩，且为最大不确定性来源。**

## 10. 决策建议

- 若接受多轮真机联调 → 按上述 Phase 1 开工，R7 的增量修复设计能把用户
  每轮负担压到最低
- 若暂缓 → 本文档保留，分区/引导机械已具备，随时可重启
- 无论与否：VHD 模式与 BIOS 引导都不建议做（收益低、复杂度再翻倍）
