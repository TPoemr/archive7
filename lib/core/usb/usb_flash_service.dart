import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as cc;

import '../security/uefi_media_validator.dart';
import 'flash_mode.dart';
import 'live_iso_flavor.dart';
import 'flash_target.dart';
import 'wtg_bcd.dart';
import 'wim_edition.dart';
import 'windows_experience.dart';
import 'usb_device.dart';

/// 镜像校验算法（对标 Rufus 的四种哈希选项）。
enum ImageHashAlgorithm {
  md5('MD5', 32),
  sha1('SHA-1', 40),
  sha256('SHA-256', 64),
  sha512('SHA-512', 128);

  const ImageHashAlgorithm(this.label, this.hexLength);
  final String label;
  final int hexLength;

  /// 从常见缩写解析（大小写不敏感）。
  static ImageHashAlgorithm? parse(String s) {
    final v = s.toLowerCase().replaceAll('-', '');
    return switch (v) {
      'md5' => ImageHashAlgorithm.md5,
      'sha1' => ImageHashAlgorithm.sha1,
      'sha256' => ImageHashAlgorithm.sha256,
      'sha512' => ImageHashAlgorithm.sha512,
      _ => null,
    };
  }
}

/// 写入阶段。
enum FlashStage {
  hashing, // 计算镜像 SHA-256
  wiping, // 可选：全盘清零
  badblocks, // 可选：坏块检测
  partitioning, // Windows 模式：分区 + 格式化
  writing, // dd 模式写入 / Windows 模式复制
  splitting, // install.wim 拆分
  extracting, // 从 ISO 提取 WIM / 引导模板
  benchmarking, // 设备读写测速
  verifyingCapacity, // 真实容量验证（扩容盘检测）
  verifying, // 读回校验
  finishing, // 收尾（卸载 / 清理）
  finished,
  cancelled,
  failed,
}

/// 进度事件（全程 pct 归一到 0..1）。
class FlashProgress {
  final FlashStage stage;
  final double pct;
  final String detail;
  final String? speed;

  const FlashProgress(this.stage, this.pct, {this.detail = '', this.speed});
}

/// 写入结果。
class FlashResult {
  final bool ok;
  final bool cancelled;
  final String message;

  const FlashResult({required this.ok, this.cancelled = false, this.message = ''});
}

/// 取消令牌：向导的「取消」按钮持有它；引擎在 spawn 后绑定子进程。
///
/// 取消通过 stdin 写 `CANCEL` 行完成；pkexec 不转发 stdin 时由取消标记兜底。
/// helper 在没有取消请求时仍会让当前操作自然完成。
class FlashCancel {
  final Completer<void> _cancelled = Completer<void>();
  Process? _proc;

  /// 取消标记文件：helper 轮询它（不依赖 pkexec 是否转发 stdin）。
  /// 每次向导写入新建，取消时写入标记；root helper 可读。
  final String cancelFilePath;

  FlashCancel()
      : cancelFilePath =
            '${Directory.systemTemp.path}/a7-cancel-${DateTime.now().microsecondsSinceEpoch}';

  bool get isCancelled => _cancelled.isCompleted;

  void _deleteMarker() {
    try {
      File(cancelFilePath).deleteSync();
    } catch (_) {}
  }

  void _writeMarker() {
    try {
      File(cancelFilePath).writeAsStringSync('CANCEL');
    } catch (_) {
      // 写失败仍可走 stdin CANCEL 行 + kill 兜底。
    }
  }

  void dispose() {
    if (!_cancelled.isCompleted) _deleteMarker();
  }

  void complete() {
    _deleteMarker();
  }

  void _cancelProcess(Process p) {
    _writeMarker();
    unawaited(p.exitCode.whenComplete(() {
      if (identical(_proc, p)) _proc = null;
    }));
    Future<void>(() async {
      try {
        p.stdin.writeln('CANCEL');
        await p.stdin.flush();
      } catch (_) {
        // stdin 可能已关闭。
      }
      // 500ms 后仍存活 → 两种情况之一：
      // 1) pkexec 授权等待期：helper 尚未运行，pkexec 不读 stdin，
      //    CANCEL 行无人处理 —— 此时进程属普通用户，可直接终止；
      // 2) 已提权的 root helper：kill 因 EPERM 失败，CANCEL 行兜底。
      await Future<void>.delayed(const Duration(milliseconds: 500));
      try {
        p.kill();
      } catch (_) {
        // root 进程不可杀，忽略。
      }
    });
  }

  void cancel() {
    if (_cancelled.isCompleted) return;
    _writeMarker();
    _cancelled.complete();
    final p = _proc;
    if (p != null) _cancelProcess(p);
  }

  Future<void> get future => _cancelled.future;

  void _bind(Process p) {
    _proc = p;
    if (isCancelled) _cancelProcess(p);
  }
}

/// crypto chunked conversion 的终点：close 后持有十六进制摘要。
class _DigestSink implements Sink<cc.Digest> {
  String? hex;

  @override
  void add(cc.Digest data) {
    hex = data.toString();
  }

  @override
  void close() {}
}

/// helper 运行配置（测试可注入关闭 pkexec）。
class FlashEngineConfig {
  /// helper 绝对路径；空 = 自动定位（bundle 内 resources/tools/bin）。
  final String? helperPath;

  /// 是否经 pkexec 提权。测试环境（root 直接运行 helper）设为 false。
  final bool usePkexec;

  /// 实时日志回调：所有 helper stdout/stderr 行流经此处（向导日志窗口用）。
  /// 默认 null，不影响调用方。
  final void Function(String source, String line)? onLog;

  /// 本次写入选中的目标盘；root helper 会逐次复核其身份。
  final UsbDisk? device;

  /// 测试可关闭最终 EFI 扫描；生产默认开启。
  final bool validateFinalMedia;

  /// helper 挂载点允许的前缀；默认只接受 root helper 的生产目录。
  final List<String> allowedMountPrefixes;

  const FlashEngineConfig({
    this.helperPath,
    this.usePkexec = true,
    this.onLog,
    this.device,
    this.validateFinalMedia = true,
    this.allowedMountPrefixes = const [
      '/mnt/a7usb.',
      '/media/a7usb.',
    ],
  });
}

/// USB 启动盘写入服务门面。
///
/// 两种模式：
/// - dd：镜像字节逐块写入整盘，写后读回校验（SHA-256 对比源镜像）。
/// - Windows：分区 + FAT32 + 复制 ISO 内容 + wimlib 拆分 install.swm。
///
/// 全部 root 操作经 [tool/a7-flash-helper] 白名单子命令完成，
/// 取消协议：关闭子进程 stdin，helper 检测 EOF 自行终止（app 无法
/// kill root 进程）。
class UsbFlashService {
  const UsbFlashService._();

  /// 自动定位 helper（bundle 内）。找不到返回 null（UI 提示重新安装）。
  static String? resolveHelper([FlashEngineConfig? cfg]) {
    final explicit = cfg?.helperPath;
    if (explicit != null && explicit.isNotEmpty) return explicit;
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = [
      '$exeDir/resources/tools/bin/a7-flash-helper',
      'tool/a7-flash-helper', // 仓库内开发运行
    ];
    for (final path in candidates) {
      final f = File(path);
      if (f.existsSync()) return f.absolute.path;
    }
    return null;
  }

  /// helper 需要的逻辑扇区字节数。只透传 helper 认可的取值，
  /// 其余（异常上报）一律按传统 512 处理。
  static String _helperSector(UsbDisk device) {
    const ok = {1024, 2048, 4096};
    return ok.contains(device.logicalSector) ? '${device.logicalSector}' : '512';
  }

  static Future<int> availableTempSpace(String path) async {
    try {
      final result = await Process.run('df', ['-Pk', path]);
      if (result.exitCode != 0) return -1;
      final lines = '${result.stdout}'.trim().split('\n');
      if (lines.length < 2) return -1;
      final fields = lines[1].trim().split(RegExp(r'\s+'));
      if (fields.length < 4) return -1;
      return ((int.tryParse(fields[3]) ?? -1) * 1024).clamp(0, 1 << 62);
    } catch (_) {
      return -1;
    }
  }

  static Future<FlashResult> preflightWrite({
    required UsbDisk device,
    required FlashEngineConfig config,
    String? imagePath,
    int requiredTargetBytes = 0,
    int requiredTempBytes = 0,
    FlashCancel? cancelToken,
  }) async {
    if (!device.safeTarget) {
      return const FlashResult(ok: false, message: '目标设备已不再满足可移动、非系统盘且非僵死的安全条件');
    }
    final serial = device.serial?.trim() ?? '';
    if (serial.isEmpty) {
      return const FlashResult(ok: false, message: '目标设备未提供序列号，无法安全复核身份，已停止写入');
    }
    if (requiredTargetBytes < 0 || requiredTempBytes < 0) {
      return const FlashResult(ok: false, message: '写入空间要求无效');
    }
    if (requiredTargetBytes > device.sizeBytes) {
      return FlashResult(ok: false, message: '目标设备容量不足：需要 ${_fmt(requiredTargetBytes)}，可用 ${_fmt(device.sizeBytes)}');
    }
    final free = await availableTempSpace(Directory.systemTemp.path);
    if (free < 0) {
      return const FlashResult(ok: false, message: '无法读取本地临时目录可用空间，已停止写入');
    }
    if (requiredTempBytes > free) {
      return FlashResult(ok: false, message: '本地临时空间不足：需要 ${_fmt(requiredTempBytes)}，可用 ${_fmt(free)}');
    }
    final secureConfig = FlashEngineConfig(
      helperPath: config.helperPath,
      usePkexec: config.usePkexec,
      onLog: config.onLog,
      device: device,
      validateFinalMedia: config.validateFinalMedia,
      allowedMountPrefixes: config.allowedMountPrefixes,
    );
    final helper = resolveHelper(secureConfig);
    if (helper == null) {
      return const FlashResult(ok: false, message: '找不到写入组件（helper），请重新安装应用');
    }
    final code = await _runCancellableHelper(
      helper,
      secureConfig,
      cancelToken,
      [
        'preflight',
        device.device,
        imagePath ?? '',
        '$requiredTargetBytes',
        '$requiredTempBytes',
        Directory.systemTemp.path,
      ],
      donePattern: RegExp(r'^PREFLIGHT_OK'),
    );
    if (code.cancelled) return _cancelled();
    if (code.authFailed) {
      return const FlashResult(ok: false, message: '管理员授权未完成，未写入任何内容');
    }
    if (code.rc != 0) {
      return FlashResult(ok: false, message: 'root 端设备身份或空间预检失败（退出码 ${code.rc}）');
    }
    return const FlashResult(ok: true, message: '设备身份、目标容量与临时空间预检通过');
  }

  /// GRUB 引导资产通用定位：boot.img + 指定 core-*.img。
  static (String, String)? _resolveGrubPair(String coreName, [String? overrideDir]) {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = [
      if (overrideDir != null && overrideDir.isNotEmpty) overrideDir,
      '$exeDir/resources/tools/grub-i386-pc',
      'tool/grub-i386-pc', // 仓库内开发运行（构建脚本生成）
    ];
    for (final dir in candidates) {
      final boot = File('$dir/boot.img');
      final core = File('$dir/$coreName');
      if (boot.existsSync() && core.existsSync()) {
        return (boot.absolute.path, core.absolute.path);
      }
    }
    return null;
  }

  /// BIOS 引导资产（Windows 路线）：boot.img + core-win.img。
  ///
  /// 由打包脚本（build_linux.sh）用 grub-mkimage 生成并装配进
  /// resources/tools/grub-i386-pc/。缺失时 BIOS 选项不可用（诚实降级）。
  static (String, String)? resolveGrubAssets([String? overrideDir]) =>
      _resolveGrubPair('core-win.img', overrideDir);

  /// 非混合 ISO 修补资产：boot.img + core-iso.img（iso9660 直读）。
  static (String, String)? resolveGrubIsoAssets([String? overrideDir]) =>
      _resolveGrubPair('core-iso.img', overrideDir);

  /// FreeDOS 路线资产：boot.img + core-fd.img（chainloader +1）。
  static (String, String)? resolveGrubFdAssets([String? overrideDir]) =>
      _resolveGrubPair('core-fd.img', overrideDir);

  /// 写前镜像 SHA-256（UI「计算校验值」按钮用）。
  ///
  /// 与 dd 写入时的读回校验算法一致；可排除写入后被引导代码替换的区间。
  static Future<String> computeImageHash(
    String path, {
    ImageHashAlgorithm algorithm = ImageHashAlgorithm.sha256,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
    int skipOffset = 0,
    int skipLength = 0,
  }) async {
    final sink = _DigestSink();
    final conv = switch (algorithm) {
      ImageHashAlgorithm.md5 => cc.md5.startChunkedConversion(sink),
      ImageHashAlgorithm.sha1 => cc.sha1.startChunkedConversion(sink),
      ImageHashAlgorithm.sha256 => cc.sha256.startChunkedConversion(sink),
      ImageHashAlgorithm.sha512 => cc.sha512.startChunkedConversion(sink),
    };
    final total = File(path).lengthSync();
    if (skipOffset < 0 ||
        skipLength < 0 ||
        skipOffset + skipLength > total) {
      return '';
    }
    final hashTotal = total - skipLength;
    var done = 0;
    Future<void> addRange(int start, int end) async {
      if (start >= end) return;
      await for (final chunk in File(path).openRead(start, end)) {
        if (isCancelled?.call() ?? false) return;
        conv.add(chunk);
        done += chunk.length;
        onProgress?.call(hashTotal == 0 ? 1.0 : done / hashTotal);
      }
    }

    await addRange(0, skipOffset);
    if (!(isCancelled?.call() ?? false)) {
      await addRange(skipOffset + skipLength, total);
    }
    if (isCancelled?.call() ?? false) return '';
    conv.close();
    return sink.hex ?? '';
  }

  /// 与实际校验值比对用户提供的官方哈希（忽略大小写与空白）。
  ///
  /// 返回 null = 尚未输入；true/false = 一致/不一致。
  static bool? matchHash(String actual, String expected) {
    var e = expected.trim().toLowerCase();
    if (e.isEmpty) return null;
    // 先剥掉 "sha256:" / "sha-256 = " 之类前缀——注意不能只靠字符过滤，
    // 因为算法名里的 a-f 也是合法十六进制字符（sha256 的 a 会被误保留）。
    e = e.replaceFirst(RegExp(r'^[a-z0-9_\-]+\s*[:=]\s*'), '');
    e = e.replaceAll(RegExp(r'[^0-9a-f]'), '');
    if (e.isEmpty) return null;
    return e == actual.trim().toLowerCase();
  }

  /// FreeDOS 引导盘资产：引导扇区 + KERNEL.SYS + COMMAND.COM。
  static (String, String, String)? resolveFreeDosAssets([String? overrideDir]) {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = [
      if (overrideDir != null && overrideDir.isNotEmpty) overrideDir,
      '$exeDir/resources/tools/freedos',
      'tool/freedos', // 仓库内开发运行
    ];
    for (final dir in candidates) {
      final bs = File('$dir/fat32-freedos.bs');
      final kernel = File('$dir/KERNEL.SYS');
      final command = File('$dir/COMMAND.COM');
      if (bs.existsSync() && kernel.existsSync() && command.existsSync()) {
        return (bs.absolute.path, kernel.absolute.path, command.absolute.path);
      }
    }
    return null;
  }

  /// 保护提示 MBR 资产（Rufus res/mbr msg.S，GPL-3）：UEFI-only 布局的
  /// BIOS 误引导提示。模板 + 消息文本；缺失时静默跳过（非关键增强）。
  static (String, String)? resolveMsgMbrAssets([String? overrideDir]) {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = [
      if (overrideDir != null && overrideDir.isNotEmpty) overrideDir,
      '$exeDir/resources/tools/msg-mbr',
      'tool/msg-mbr', // 仓库内开发运行
    ];
    for (final dir in candidates) {
      final bin = File('$dir/protective-msg.bin');
      final msg = File('$dir/uefi-only.txt');
      if (bin.existsSync() && msg.existsSync()) {
        return (bin.absolute.path, msg.absolute.path);
      }
    }
    return null;
  }

  /// mkudffs（UDF 格式化，udftools / GPL-2.0，随包）。
  static String? resolveMkudffs([String? overrideDir]) {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = [
      if (overrideDir != null && overrideDir.isNotEmpty) overrideDir,
      '$exeDir/resources/tools/udf',
      'tool/udf',
    ];
    for (final dir in candidates) {
      final f = File('$dir/mkudffs');
      if (f.existsSync()) return f.absolute.path;
    }
    return null;
  }

  /// hivex 工具（离线编辑 Windows 注册表 hive / BCD）。
  ///
  /// 由 tool/hivex/ 厂牌（LGPL-2.1，见该目录 LICENSE 与 BUILD.md）。
  /// 缺失时 Windows To Go 诚实禁用——BCD 无法构造，做出来也引导不了。
  static String? resolveHivexSh([String? overrideDir]) {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = [
      if (overrideDir != null && overrideDir.isNotEmpty) overrideDir,
      '$exeDir/resources/tools/hivex',
      'tool/hivex',
    ];
    for (final dir in candidates) {
      final f = File('$dir/hivexsh');
      if (f.existsSync()) return f.absolute.path;
    }
    return null;
  }

  /// 读取本地 WIM/ESD 内建 XML 清单，枚举可安装的 edition。
  ///
  /// 只读取文件，不修改设备；失败时返回空列表，调用方保持默认索引 1。
  static Future<List<WimEdition>> detectWimEditions({
    required String wimPath,
    required String wimlibPath,
    FlashEngineConfig config = const FlashEngineConfig(),
  }) async {
    final helper = resolveHelper(config);
    if (helper == null ||
        wimlibPath.trim().isEmpty ||
        !File(wimPath).existsSync()) {
      return const [];
    }
    final xml = StringBuffer();
    var collecting = false;
    final r = await _runCancellableHelper(
      helper,
      config,
      null,
      ['wim-info', wimPath, wimlibPath],
      onStdout: (line) {
        if (line.trim() == 'WIM_INFO_START') {
          collecting = true;
          return;
        }
        if (line.trim().startsWith('WIM_INFO_DONE')) {
          collecting = false;
          return;
        }
        if (collecting) xml.writeln(line);
      },
      donePattern: RegExp(r'^WIM_INFO_DONE rc=(-?\d+)$'),
    );
    if (r.rc != 0 || r.cancelled || r.authFailed) return const [];
    try {
      return parseWimEditions(xml.toString());
    } catch (_) {
      return const [];
    }
  }

  /// UEFI:NTFS 引导资产（微软签名 FAT 分区镜像，来自 Rufus 上游）。
  ///
  /// NTFS 路线的盘尾小 FAT 分区由它整盘 dd 填充；缺失时 NTFS 选项不可用。
  static String? resolveUefiNtfsAsset([String? overridePath]) {    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = [
      if (overridePath != null && overridePath.isNotEmpty) overridePath,
      '$exeDir/resources/tools/uefi-ntfs/uefi-ntfs.img',
      'tool/uefi-ntfs/uefi-ntfs.img', // 仓库内开发运行
    ];
    for (final path in candidates) {
      final f = File(path);
      if (f.existsSync()) return f.absolute.path;
    }
    return null;
  }

  /// dd 模式写入 + 读回校验。
  ///
  /// 可选前置：全盘清零（[wipe]）、坏块检测（[badblocksPasses] 1-4 轮，
  /// 随机模式写+校验，破坏性）；可选后置：非混合 ISO 的 GRUB BIOS 修补
  /// （[grubIsoFix]，写 iso9660 引导代码到 MBR）。
  static Future<FlashResult> writeDdImage({
    required UsbDisk device,
    required String isoPath,
    required void Function(FlashProgress p) onProgress,
    FlashEngineConfig config = const FlashEngineConfig(),
    FlashCancel? cancelToken,
    bool wipe = false,
    int badblocksPasses = 0,
    bool grubIsoFix = false,
  }) async {
    final helper = resolveHelper(config);
    if (helper == null) {
      return const FlashResult(ok: false, message: '找不到写入组件（helper），请重新安装应用');
    }
    final imageSize = File(isoPath).lengthSync();
    if (grubIsoFix && resolveGrubIsoAssets() == null) {
      return const FlashResult(
          ok: false,
          message: '缺少 GRUB 修补组件（core-iso.img），无法执行非混合 ISO 修补。\n请重新安装应用。');
    }

    // 进度分带：wipe [0, 0.06]，badblocks [0.06, 0.36]，hash [0.36, 0.38]，
    // write [0.38, 0.97]，verify [0.97, 1.0]；无前置阶段时保持原有窄带。
    final wipeEnd = wipe ? 0.06 : 0.0;
    final bbEnd = wipeEnd + (badblocksPasses > 0 ? 0.30 : 0.0);
    final hashEnd = bbEnd + 0.02;

    // 1) 全盘清零（可选）。
    if (wipe) {
      onProgress(const FlashProgress(FlashStage.wiping, 0,
          detail: '全盘清零中（等待管理员授权，如弹出密码框请输入密码）…'));
      final code = await _runCancellableHelper(
        helper, config, cancelToken,
        ['wipe', device.device],
        onStderr: (line) {
          final m = RegExp(r'^(\d+) (?:bytes|字节)').firstMatch(line.trim());
          if (m != null) {
            final bytes = int.parse(m.group(1)!);
            onProgress(FlashProgress(
              FlashStage.wiping,
              wipeEnd * (bytes / device.sizeBytes).clamp(0.0, 1.0),
              detail: '全盘清零 ${_fmt(bytes)} / ${_fmt(device.sizeBytes)}',
            ));
          }
        },
        donePattern: RegExp(r'^WIPE_DONE rc=(\d+)$'),
      );
      if (code.cancelled) return _cancelled();
      if (code.authFailed) {
        return const FlashResult(ok: false, message: '管理员授权未完成，未写入任何内容');
      }
      if (code.rc != 0) {
        return FlashResult(ok: false, message: '全盘清零失败（退出码 ${code.rc}）');
      }
    }

    // 2) 坏块检测（可选，破坏性：随机模式写+读回比对）。
    if (badblocksPasses > 0) {
      final band = bbEnd - wipeEnd;
      final perPass = band / badblocksPasses;
      var pass = 0;
      onProgress(FlashProgress(FlashStage.badblocks, wipeEnd,
          detail: '坏块检测（等待管理员授权，如弹出密码框请输入密码）…'));
      final code = await _runCancellableHelper(
        helper, config, cancelToken,
        ['badblocks', device.device, '$badblocksPasses'],
        onStdout: (line) {
          final p = RegExp(r'^BBPASS (\d+)/(\d+)$').firstMatch(line.trim());
          if (p != null) {
            pass = int.parse(p.group(1)!);
            onProgress(FlashProgress(FlashStage.badblocks,
                wipeEnd + (pass - 1) * perPass,
                detail: '坏块检测 第 $pass/$badblocksPasses 轮'));
            return;
          }
          final m = RegExp(r'([0-9]+\.[0-9]+)%').firstMatch(line);
          if (m != null && pass > 0) {
            final frac = double.parse(m.group(1)!) / 100;
            onProgress(FlashProgress(FlashStage.badblocks,
                wipeEnd + (pass - 1) * perPass + frac * perPass,
                detail: '坏块检测 第 $pass/$badblocksPasses 轮 ${m.group(1)}%'));
          }
        },
        donePattern: RegExp(r'^BB_DONE rc=(\d+)$'),
      );
      if (code.cancelled) return _cancelled();
      if (code.authFailed) {
        return const FlashResult(ok: false, message: '管理员授权未完成，未写入任何内容');
      }
      if (code.rc != 0) {
        return const FlashResult(
            ok: false, message: '坏块检测未通过：设备存在坏块或写入异常，请更换设备');
      }
    }

    // 3) 流式 SHA-256 + 进度回调：6 GB 镜像在低配盘上要几十秒，
    // 必须让用户看到进度而非静止的进度条。
    onProgress(FlashProgress(FlashStage.hashing, bbEnd,
        detail: '计算镜像校验值… 0%'));
    final hashCollector = _DigestSink();
    final hashConv = cc.sha256.startChunkedConversion(hashCollector);
    var hashedBytes = 0;
    var lastHashReport = 0;
    const hashReportStep = 64 << 20; // 64 MB
    try {
      await for (final chunk in File(isoPath).openRead()) {
        if (cancelToken?.isCancelled ?? false) {
          return const FlashResult(ok: false, cancelled: true, message: '已取消');
        }
        hashConv.add(chunk);
        hashedBytes += chunk.length;
        if (hashedBytes - lastHashReport >= hashReportStep) {
          lastHashReport = hashedBytes;
          onProgress(FlashProgress(
            FlashStage.hashing,
            bbEnd + 0.02 * hashedBytes / imageSize,
            detail:
                '计算镜像校验值… ${_fmt(hashedBytes)} / ${_fmt(imageSize)}',
          ));
        }
      }
      hashConv.close();
    } on FileSystemException catch (e) {
      return FlashResult(ok: false, message: '读取镜像失败：${e.message}');
    }
    final isoSha = hashCollector.hex;
    if (isoSha == null || isoSha.isEmpty) {
      return const FlashResult(ok: false, message: '镜像校验值计算失败');
    }
    var expectedHash = isoSha;

    onProgress(const FlashProgress(FlashStage.writing, 0,
        detail: '等待管理员授权（如弹出密码框请输入密码）…'));
    final proc = await _spawnHelper(helper, config, [
      'write-image',
      isoPath,
      device.device,
    ], cancel: cancelToken);
    if (proc == null) {
      return const FlashResult(ok: false, message: '无法启动提权组件（pkexec 被取消或不可用）');
    }
    cancelToken?._bind(proc);

    var cancelled = false;
    var writeBytes = 0;
    final errBuf = <String>[];
    final done = Completer<int>();
    late StreamSubscription<String> errSub;
    late StreamSubscription<String> outSub;

    errSub = proc.stderr
        .transform(const Utf8Decoder())
        .transform(const LineSplitter())
        .listen((line) {
      config.onLog?.call('stderr', line);
      errBuf.add(line);
      // dd status=progress：英文 "123456789 bytes ... copied"、
      // 中文 "123456789 字节 ... 已复制"（helper 已强制 C locale，双保险）。
      final m = RegExp(r'^(\d+) (?:bytes|字节)').firstMatch(line.trim());
      if (m != null && !done.isCompleted) {
        writeBytes = int.parse(m.group(1)!);
        final speed = RegExp(r'([\d.]+\s?[KMGT]?B/s)$').firstMatch(line.trim())?.group(1);
        onProgress(FlashProgress(
          FlashStage.writing,
          hashEnd + (writeBytes / imageSize).clamp(0.0, 1.0) * (0.97 - hashEnd),
          detail: '${_fmt(writeBytes)} / ${_fmt(imageSize)}',
          speed: speed,
        ));
      }
    });
    outSub = proc.stdout
        .transform(const Utf8Decoder())
        .transform(const LineSplitter())
        .listen((line) {
      config.onLog?.call('stdout', line);
      if (line.startsWith('IMAGE_SIZE')) return;
      if (line.trim() == 'CANCELLED') cancelled = true;
      final m = RegExp(r'^WRITE_DONE rc=(\d+)$').firstMatch(line.trim());
      if (m != null) {
        done.complete(int.parse(m.group(1)!));
      }
    }, onDone: () {
      // stdout EOF 看护：EOF 事件保证在最后的数据行之后交付，因此
      // 此刻仍无 WRITE_DONE = pkexec 认证失败/被取消（helper 未运行）。
      // 不能监听 exitCode——它可能抢先于管道数据，把成功的写入误判为失败。
      if (!done.isCompleted) done.complete(-97);
    });

    final code = await done.future.timeout(const Duration(hours: 4), onTimeout: () => -1);
    await errSub.cancel();
    await outSub.cancel();

    if (cancelled || code == 130) {
      return const FlashResult(ok: false, cancelled: true,
          message: '已取消：目标设备内容不完整，重新写入或格式化后方可正常使用');
    }
    if (code == -97) {
      if (cancelToken?.isCancelled ?? false) return _cancelled();
      // stdout 已 EOF 但没有 WRITE_DONE：helper 从未运行（pkexec 层失败）。
      // 略等 stderr 尾部到达，取原因摘要。
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final reason = errBuf
          .lastWhere((l) => l.trim().isNotEmpty, orElse: () => '')
          .trim();
      return FlashResult(
          ok: false,
          message: reason.isEmpty
              ? '管理员授权未完成（密码框被取消或关闭），未写入任何内容'
              : '授权或启动失败：$reason');
    }
    if (code != 0) {
      return FlashResult(ok: false, message: '写入失败（退出码 $code），设备内容不可信');
    }

    // 非混合 ISO 修补（可选）：GRUB（iso9660 模块）引导代码写入 MBR，
    // 内嵌配置在镜像里搜索 /boot/grub/grub.cfg —— 与 isohybrid 同理，
    // 只覆盖未被 ISO 校验的系统区。
    var verifySkipLength = 0;
    if (grubIsoFix) {
      final grubIso = resolveGrubIsoAssets()!;
      final patchedLength = 512 + File(grubIso.$2).lengthSync();
      if (patchedLength > imageSize) {
        return const FlashResult(
            ok: false, message: 'GRUB 修补组件超过镜像可覆盖范围，已停止写入');
      }
      onProgress(const FlashProgress(FlashStage.writing, 0.97,
          detail: '写入 GRUB BIOS 修补引导代码…'));
      final bootCode = await _runCancellableHelper(helper, config, cancelToken,
          ['iso-boot', device.device, grubIso.$1, grubIso.$2],
          donePattern: RegExp(r'^BOOT_DONE$'));
      if (bootCode.cancelled) return _cancelled();
      if (bootCode.rc != 0) {
        return FlashResult(
            ok: false, message: 'GRUB BIOS 修补失败（退出码 ${bootCode.rc}）');
      }
      verifySkipLength = patchedLength;
      final String patchedHash;
      try {
        patchedHash = await computeImageHash(
          isoPath,
          skipLength: verifySkipLength,
          isCancelled: () => cancelToken?.isCancelled ?? false,
        );
      } on FileSystemException catch (e) {
        return FlashResult(ok: false, message: '修补后读取镜像失败：${e.message}');
      }
      if (cancelToken?.isCancelled ?? false) return _cancelled();
      if (patchedHash.isEmpty) {
        return const FlashResult(ok: false, message: '无法计算修补后的镜像校验值');
      }
      expectedHash = patchedHash;
    }

    // 读回校验：DD 校验整个镜像；GRUB 修补只校验未被替换的 ISO 数据区。
    onProgress(const FlashProgress(FlashStage.verifying, 0.97, detail: '读回设备进行校验…'));
    final verifyArgs = [
      'verify-hash',
      device.device,
      '$imageSize',
      if (verifySkipLength > 0) ...['0', '$verifySkipLength'],
    ];
    final verify = await _spawnHelper(helper, config, verifyArgs, cancel: cancelToken);
    if (verify == null) {
      return const FlashResult(ok: false, message: '无法启动校验组件');
    }
    cancelToken?._bind(verify);
    final deviceHash = (await verify.stdout
            .transform(const Utf8Decoder())
            .transform(const LineSplitter())
            .firstWhere((l) => l.trim().length == 64,
                orElse: () => ''))
        .trim();
    await verify.stderr.drain<void>();
    final vrc = await verify.exitCode.timeout(const Duration(hours: 2), onTimeout: () => -1);
    if (cancelToken?.isCancelled ?? false || vrc == 130) return _cancelled();
    if (vrc != 0 || deviceHash.isEmpty) {
      return const FlashResult(ok: false, message: '校验失败：无法完整读回设备内容');
    }
    if (deviceHash != expectedHash) {
      return const FlashResult(ok: false,
          message: '校验不一致：写入内容与镜像不符，设备可能已损坏或写入被中断');
    }
    if (grubIsoFix) {
      final grubIso = resolveGrubIsoAssets()!;
      final grubFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-grub', device.device, grubIso.$1, grubIso.$2],
        RegExp(r'^GRUB_OK'),
        'GRUB 引导代码校验',
      );
      if (grubFailure != null) return grubFailure;
    }
    if (config.validateFinalMedia) {
      final securityFailure =
          await _validateFinalIso(isoPath, cancelToken: cancelToken);
      if (securityFailure != null) return securityFailure;
    }
    onProgress(const FlashProgress(FlashStage.finished, 1.0, detail: '校验通过'));
    return const FlashResult(ok: true, message: '启动盘制作完成，校验通过');
  }

  /// 非引导盘（对标 Rufus 的 Non bootable）：纯分区 + 格式化，无引导写入。
  static Future<FlashResult> writeNonBootDisk({
    required UsbDisk device,
    required void Function(FlashProgress p) onProgress,
    FlashEngineConfig config = const FlashEngineConfig(),
    FlashCancel? cancelToken,
    DiskFileSystem fs = DiskFileSystem.fat32,
    NonBootPartitionScheme scheme = NonBootPartitionScheme.mbr,
    FlashFormatOptions format = const FlashFormatOptions(),
  }) async {
    final helper = resolveHelper(config);
    if (helper == null) {
      return const FlashResult(ok: false, message: '找不到写入组件（helper），请重新安装应用');
    }
    final fmtError = format.validationError;
    if (fmtError != null) {
      return FlashResult(ok: false, message: '格式化选项无效：$fmtError');
    }
    onProgress(FlashProgress(FlashStage.partitioning, 0.05,
        detail: '格式化 ${scheme.label} · ${fs.label}（等待管理员授权，如弹出密码框请输入密码）…'));
    final code = await _runCancellableHelper(
      helper, config, cancelToken,
      [
        'format-disk', device.device, fs.mkfs, scheme.token,
        format.volumeLabel.trim(), '${format.clusterKiB}',
        format.quickFormat ? '1' : '0',
        fs == DiskFileSystem.udf ? (resolveMkudffs() ?? '') : '',
        _helperSector(device),
      ],
      donePattern: RegExp(r'^FORMAT_DONE fs='),
    );
    if (code.cancelled) return _cancelled();
    if (code.authFailed) {
      return const FlashResult(ok: false, message: '管理员授权未完成，未写入任何内容');
    }
    if (code.rc != 0) {
      return FlashResult(ok: false, message: '格式化失败（退出码 ${code.rc}）');
    }
    final layoutFailure = await _verifyStep(
      helper,
      config,
      cancelToken,
      [
        'verify-layout', device.device, scheme.token, fs.mkfs,
        scheme == NonBootPartitionScheme.sfd ? '0' : '1',
      ],
      RegExp(r'^LAYOUT_OK'),
      '分区表/文件系统校验',
    );
    if (layoutFailure != null) return layoutFailure;
    onProgress(const FlashProgress(FlashStage.finished, 1.0, detail: '完成'));
    return FlashResult(
        ok: true,
        message: '非引导盘制作完成（${scheme.label} + ${fs.label}，卷标 ${format.volumeLabel}）');
  }

  /// Windows VHD：把 Windows 装进 U 盘上的 VHDX 文件（Native Boot）。
  ///
  /// 与分区法的差异：系统装在单个 vhdx 容器里，可整文件复制/差分；
  /// BCD 的 OS loader device 指向该文件而非分区。代价是多一层虚拟
  /// 磁盘（qemu-nbd 挂载 → 内部分区 → apply）。
  ///
  /// 注意：qemu-nbd 需要可加载的 nbd 内核模块（modprobe nbd）。
  /// 不具备时诚实失败，不尝试 loop（VHDX 不是 raw，loop 挂不了）。
  static Future<FlashResult> writeWindowsVhd({
    required UsbDisk device,
    required String isoPath,
    required String sevenZipPath,
    required String wimlibPath,
    required void Function(FlashProgress p) onProgress,
    FlashEngineConfig config = const FlashEngineConfig(),
    FlashCancel? cancelToken,
    int editionIndex = 1,
    int vhdMiB = 20480,
    String? tmpDir,
  }) async {
    final helper = resolveHelper(config);
    if (helper == null) {
      return const FlashResult(ok: false, message: '找不到写入组件（helper），请重新安装应用');
    }
    final hivex = resolveHivexSh();
    if (hivex == null) {
      return const FlashResult(
          ok: false, message: '缺少注册表编辑组件（hivexsh），无法构造 BCD');
    }
    final tmp = tmpDir ?? '${Directory.systemTemp.path}/a7vhd-${DateTime.now().millisecondsSinceEpoch}';
    final tmpWim = '$tmp/sources/install.wim';
    final tmpBcd = '$tmp/BCD';
    var espMp = '';
    var ntfsMp = '';
    var nbd = '';
    var vhdMp = '';

    Future<void> umountVhd() async {
      if (vhdMp.isEmpty) return;
      final p = await _spawnHelper(helper, config, ['umount-one', vhdMp]);
      if (p != null) {
        await p.stdout.drain<void>();
        await p.exitCode;
      }
      vhdMp = '';
    }

    try {
      Directory(tmp).createSync(recursive: true);

      onProgress(const FlashProgress(FlashStage.extracting, 0.01,
          detail: '从 ISO 提取 install.wim（可能数分钟）…'));
      final ex = await _extractIsoMembers(
        sevenZip: sevenZipPath,
        isoPath: isoPath,
        members: const [
          'sources/install.wim',
          'sources/install.esd',
          'efi/microsoft/boot/bcd',
        ],
        outDir: tmp,
        onProgress: (p) => onProgress(FlashProgress(FlashStage.extracting,
            0.01 + p * 0.12,
            detail: '提取镜像内容… ${(p * 100).toStringAsFixed(0)}%')),
        cancelToken: cancelToken,
      );
      if (ex != 0) {
        return FlashResult(
            ok: false,
            message: ex == 130 ? '已取消（未写入设备）' : '提取 install.wim 失败（退出码 $ex）');
      }
      if (!File(tmpWim).existsSync()) {
        return const FlashResult(
            ok: false, message: 'ISO 内未找到 sources/install.wim');
      }
      final bcdTemplate = File('$tmp/efi/microsoft/boot/bcd').existsSync()
          ? File('$tmp/efi/microsoft/boot/bcd')
          : (File(tmpBcd).existsSync() ? File(tmpBcd) : null);
      if (bcdTemplate == null) {
        return const FlashResult(
            ok: false, message: 'ISO 内未找到 efi/microsoft/boot/bcd 模板');
      }

      // 1) 分区：ESP + NTFS（NTFS 承载 vhdx 文件）
      onProgress(const FlashProgress(FlashStage.partitioning, 0.14,
          detail: '分区为 GPT（ESP + NTFS 数据区）…'));
      var proc = await _spawnHelper(
          helper, config, ['wtg-stage1', device.device, '300', 'gpt'],
          cancel: cancelToken);
      if (proc == null) return const FlashResult(ok: false, message: '无法启动提权组件');
      cancelToken?._bind(proc);
      final stageOut = <String>[];
      final rc1 = await _drainAndWait(proc, onLine: stageOut.add);
      if (rc1 == 130) return _cancelled();
      if (rc1 != 0) {
        return FlashResult(ok: false, message: '分区/格式化失败（退出码 $rc1）');
      }
      final stageLine = stageOut.firstWhere(
          (l) => l.startsWith('WTG_STAGE1_DONE'),
          orElse: () => '');
      final partGuid =
          RegExp(r'guid=([0-9A-Fa-f-]+)').firstMatch(stageLine)?.group(1) ?? '';
      if (partGuid.isEmpty) {
        return const FlashResult(ok: false, message: '无法读取分区 GUID');
      }

      onProgress(const FlashProgress(FlashStage.partitioning, 0.15, detail: '挂载分区…'));
      proc = await _spawnHelper(helper, config, ['wtg-mount', device.device],
          cancel: cancelToken);
      if (proc == null) return const FlashResult(ok: false, message: '无法启动提权组件');
      final mlines = <String>[];
      await for (final l in proc.stdout
          .transform(const Utf8Decoder())
          .transform(const LineSplitter())) {
        mlines.add(l);
      }
      await proc.stderr.drain<void>();
      final mrc = await proc.exitCode;
      for (final l in mlines) {
        if (l.startsWith('ESP_MP=')) espMp = l.substring(7).trim();
        if (l.startsWith('NTFS_MP=')) ntfsMp = l.substring(8).trim();
      }
      if (mrc != 0 || espMp.isEmpty || ntfsMp.isEmpty) {
        return const FlashResult(ok: false, message: '挂载分区失败');
      }

      // 2) 在 NTFS 分区上创建 VHDX（固定大小）
      onProgress(FlashProgress(FlashStage.partitioning, 0.16,
          detail: '创建 $vhdMiB MiB 虚拟磁盘…'));
      final vhdPath = '$ntfsMp/Windows.vhdx';
      final vhdCode = await _runCancellableHelper(helper, config, cancelToken,
          ['vhd-create', vhdPath, '$vhdMiB', 'vhdx'],
          donePattern: RegExp(r'^VHD_CREATED'));
      if (vhdCode.cancelled) return _cancelled();
      if (vhdCode.rc != 0) {
        return FlashResult(
            ok: false,
            message: '创建虚拟磁盘失败（退出码 ${vhdCode.rc}）。'
                '请确认已安装 qemu-img，且 NTFS 分区空间足够。');
      }

      // 3) 连接为块设备，在内部建 MBR + NTFS
      onProgress(const FlashProgress(FlashStage.partitioning, 0.17,
          detail: '连接虚拟磁盘…'));
      final att = await _spawnHelper(helper, config, ['vhd-attach', vhdPath],
          cancel: cancelToken);
      if (att == null) return const FlashResult(ok: false, message: '无法启动提权组件');
      final attLines = <String>[];
      await for (final l
          in att.stdout.transform(const Utf8Decoder()).transform(const LineSplitter())) {
        attLines.add(l);
      }
      await att.stderr.drain<void>();
      final attRc = await att.exitCode;
      for (final l in attLines) {
        if (l.startsWith('NBD_DEV=')) nbd = l.substring(8).trim();
      }
      if (attRc != 0 || nbd.isEmpty) {
        return const FlashResult(
            ok: false,
            message: '连接虚拟磁盘失败。需要 nbd 内核模块（sudo modprobe nbd max_part=16）'
                '与 qemu-nbd。');
      }

      onProgress(const FlashProgress(FlashStage.partitioning, 0.18,
          detail: '格式化虚拟磁盘（MBR + NTFS）…'));
      final fmtCode = await _runCancellableHelper(helper, config, cancelToken,
          ['format-disk', nbd, 'ntfs', 'mbr', 'A7VHD', '4', '1', '', '512', '1'],
          donePattern: RegExp(r'^FORMAT_DONE'));
      if (fmtCode.cancelled) return _cancelled();
      if (fmtCode.rc != 0) {
        return FlashResult(ok: false, message: '格式化虚拟磁盘失败（退出码 ${fmtCode.rc}）');
      }

      // 4) 挂载 VHD 内部 NTFS 分区
      final nbdPart = '${nbd}p1';
      var mountOk = false;
      for (var i = 0; i < 10 && !mountOk; i++) {
        final mnt = await _spawnHelper(helper, config, ['mount-one', nbdPart, 'ntfs', '1'],
            cancel: cancelToken);
        if (mnt == null) break;
        final lines = <String>[];
        await for (final l in mnt.stdout
            .transform(const Utf8Decoder())
            .transform(const LineSplitter())) {
          lines.add(l);
        }
        await mnt.stderr.drain<void>();
        final rc = await mnt.exitCode;
        if (rc == 0) {
          for (final l in lines) {
            if (l.startsWith('MP=')) {
              vhdMp = l.substring(3).trim();
              mountOk = vhdMp.isNotEmpty;
            }
          }
        }
        if (!mountOk) await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      if (!mountOk) {
        return const FlashResult(ok: false, message: '挂载虚拟磁盘内分区失败');
      }

      // 5) 展开系统
      onProgress(const FlashProgress(FlashStage.writing, 0.19,
          detail: '展开 Windows 系统（可能 30-60 分钟）…'));
      final applyCode = await _runCancellableHelper(
        helper, config, cancelToken,
        ['wtg-apply', tmpWim, '$editionIndex', vhdMp, wimlibPath],
        onStderr: (line) {
          final m = RegExp(r'(\d{1,3})\s*%').firstMatch(line);
          if (m != null) {
            final pct = (int.parse(m.group(1)!) / 100).clamp(0.0, 1.0);
            onProgress(FlashProgress(FlashStage.writing, 0.19 + pct * 0.68,
                detail: '展开系统… ${(pct * 100).toStringAsFixed(0)}%'));
          }
        },
        donePattern: RegExp(r'^APPLY_DONE rc=(\d+)$'),
      );
      if (applyCode.cancelled) return _cancelled();
      if (applyCode.rc != 0) {
        return FlashResult(
            ok: false, message: '展开 Windows 系统失败（退出码 ${applyCode.rc}）');
      }

      // 6) 从 VHD 内复制 EFI 引导文件到 ESP
      onProgress(const FlashProgress(FlashStage.writing, 0.89, detail: '写入 UEFI 引导文件…'));
      final bootCode = await _runCancellableHelper(
          helper, config, cancelToken, ['wtg-boot', espMp, vhdMp],
          donePattern: RegExp(r'^BOOT_DONE'));
      if (bootCode.cancelled) return _cancelled();
      if (bootCode.rc != 0) {
        return FlashResult(
            ok: false, message: '写入 EFI 引导文件失败（退出码 ${bootCode.rc}）');
      }

      // 7) 复制 BCD 模板并改写入（OS loader 指向 vhdx 文件）
      final bcdDir = Directory('$espMp/EFI/Microsoft/Boot');
      bcdDir.createSync(recursive: true);
      bcdTemplate.copySync('$espMp/EFI/Microsoft/Boot/BCD');
      onProgress(const FlashProgress(FlashStage.writing, 0.93,
          detail: '构造 BCD（指向虚拟磁盘）…'));
      final parentHex = WtgBcd.gptPartitionDeviceHex(partGuid);
      final fileHex = WtgBcd.vhdFileDeviceHex(parentHex, r'\Windows.vhdx');
      final bcdCode = await _runCancellableHelper(
        helper, config, cancelToken,
        ['wtg-bcd', espMp, hivex, fileHex, fileHex],
        donePattern: RegExp(r'^BCD_DONE'),
      );
      if (bcdCode.cancelled) return _cancelled();
      if (bcdCode.rc != 0) {
        return const FlashResult(
            ok: false, message: 'BCD 构造失败（VHD 文件描述符格式未验证）。'
                '请导出诊断报告提交日志。');
      }

      final innerFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-windows-files', vhdMp, 'ntfs', 'uefi', 'wtg'],
        RegExp(r'^WINDOWS_FILES_OK'),
        'VHD 内 Windows 关键文件校验',
      );
      if (innerFailure != null) return innerFailure;
      final espFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-files', espMp, 'EFI/Boot/bootx64.efi', 'EFI/Microsoft/Boot/BCD'],
        RegExp(r'^FILES_OK'),
        'VHD ESP 引导文件校验',
      );
      if (espFailure != null) return espFailure;
      if (config.validateFinalMedia) {
        final innerSecurity = await _validateFinalDirectory(
          vhdMp,
          requireEfi: false,
          cancelToken: cancelToken,
        );
        if (innerSecurity != null) return innerSecurity;
        final espSecurity = await _validateFinalDirectory(
          espMp,
          requireEfi: true,
          cancelToken: cancelToken,
        );
        if (espSecurity != null) return espSecurity;
      }

      // 8) 收尾：卸载 VHD 内部 → 断开 nbd → 卸载两分区
      onProgress(const FlashProgress(FlashStage.finishing, 0.97, detail: '收尾…'));
      await umountVhd();
      {
        final p = await _spawnHelper(helper, config, ['vhd-detach', nbd]);
        if (p != null) {
          await p.stdout.drain<void>();
          await p.exitCode;
        }
        nbd = '';
      }
      final um = await _spawnHelper(helper, config, ['wtg-umount', espMp, ntfsMp]);
      if (um != null) {
        await um.stdout.drain<void>();
        await um.exitCode;
      }
      espMp = '';
      ntfsMp = '';

      final espLayoutFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-layout', device.device, 'gpt', 'fat32', '1'],
        RegExp(r'^LAYOUT_OK'),
        'VHD 外层 ESP 校验',
      );
      if (espLayoutFailure != null) return espLayoutFailure;
      final dataLayoutFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-layout', device.device, 'gpt', 'ntfs', '2'],
        RegExp(r'^LAYOUT_OK'),
        'VHD 外层数据分区校验',
      );
      if (dataLayoutFailure != null) return dataLayoutFailure;

      onProgress(const FlashProgress(FlashStage.finished, 1.0, detail: '完成'));
      return FlashResult(
          ok: true,
          message: 'Windows VHD 制作完成（$vhdMiB MiB，UEFI 引导）。\n'
              '系统位于盘内 Windows.vhdx；可整文件复制到其他盘继续使用。');
    } catch (e) {
      return FlashResult(ok: false, message: 'VHD 制作异常：$e');
    } finally {
      await umountVhd();
      if (nbd.isNotEmpty) {
        try {
          final p = await _spawnHelper(helper, config, ['vhd-detach', nbd]);
          if (p != null) {
            await p.stdout.drain<void>();
            await p.exitCode;
          }
        } catch (_) {}
      }
      if (espMp.isNotEmpty || ntfsMp.isNotEmpty) {
        try {
          final p = await _spawnHelper(helper, config, ['wtg-umount', espMp, ntfsMp]);
          if (p != null) {
            await p.stdout.drain<void>();
            await p.exitCode;
          }
        } catch (_) {}
      }
      try {
        if (Directory(tmp).existsSync()) Directory(tmp).deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  /// 顺序写读测速（在已挂载的分区上，256 MiB 测试文件）。
  ///
  /// 返回值单位 MB/s；失败时返回 null。读测试用 O_DIRECT 绕 page cache，
  /// 否则读到的只是内存速度（USB2 慢盘的写速才是瓶颈，但读速同样误导）。
  static Future<({int writeMBps, int readMBps})?> benchmarkDevice({
    required String mountPath,
    required void Function(FlashProgress p) onProgress,
    FlashEngineConfig config = const FlashEngineConfig(),
    FlashCancel? cancelToken,
    int sizeMiB = 256,
  }) async {
    final helper = resolveHelper(config);
    if (helper == null) return null;
    onProgress(FlashProgress(FlashStage.benchmarking, 0,
        detail: '测速中（写 $sizeMiB MiB 测试文件）…'));
    String? doneLine;
    final code = await _runCancellableHelper(
      helper, config, cancelToken,
      ['benchmark', mountPath, '$sizeMiB'],
      onStdout: (line) {
        if (line.startsWith('BENCH_DONE')) doneLine = line;
      },
      donePattern: RegExp(r'^BENCH_DONE'),
    );
    if (code.cancelled) return null;
    final line = doneLine;
    if (line == null) return null;
    final w = RegExp(r'writeMBps=(\d+)').firstMatch(line)?.group(1);
    final r = RegExp(r'readMBps=(\d+)').firstMatch(line)?.group(1);
    if (w == null || r == null) return null;
    onProgress(const FlashProgress(FlashStage.finished, 1.0, detail: '测速完成'));
    return (writeMBps: int.parse(w), readMBps: int.parse(r));
  }

  /// 真实容量验证（扩容盘检测）。
  ///
  /// 全盘写 0xAA 后读回统计异常字节；异常 > 0 说明存在假容量或坏块。
  /// 这是破坏性操作——调用方必须在 UI 明确告知并让用户确认。
  static Future<({bool ok, int badBytes, int deviceSize})?> verifyCapacity({
    required UsbDisk device,
    required void Function(FlashProgress p) onProgress,
    FlashEngineConfig config = const FlashEngineConfig(),
    FlashCancel? cancelToken,
  }) async {
    final secureConfig = FlashEngineConfig(
      helperPath: config.helperPath,
      usePkexec: config.usePkexec,
      onLog: config.onLog,
      device: device,
      validateFinalMedia: config.validateFinalMedia,
      allowedMountPrefixes: config.allowedMountPrefixes,
    );
    final helper = resolveHelper(secureConfig);
    if (helper == null) return null;
    if (!device.safeTarget || (device.serial?.trim() ?? '').isEmpty) return null;
    final size = device.sizeBytes;
    onProgress(const FlashProgress(FlashStage.verifyingCapacity, 0,
        detail: '写入测试模式（全盘，等待管理员授权）…'));
    String? doneLine;
    var written = false;
    final code = await _runCancellableHelper(
      helper, secureConfig, cancelToken,
      ['verify-cap', device.device],
      onStdout: (line) {
        if (line.startsWith('CAP_WRITTEN') && !written) {
          written = true;
          onProgress(const FlashProgress(FlashStage.verifyingCapacity, 0.5,
              detail: '已写满，正在读回校验（大容量盘需要数分钟）…'));
        }
        if (line.startsWith('CAP_DONE')) doneLine = line;
      },
      donePattern: RegExp(r'^CAP_DONE'),
    );
    if (code.cancelled) return null;
    final line = doneLine;
    if (line == null) return null;
    final bad = int.tryParse(
            RegExp(r'badBytes=(\d+)').firstMatch(line)?.group(1) ?? '') ??
        -1;
    onProgress(const FlashProgress(FlashStage.finished, 1.0, detail: '容量验证完成'));
    return (ok: bad == 0, badBytes: bad, deviceSize: size);
  }

  /// Windows To Go：把 install.wim 展开成完整 Windows 到 U 盘（UEFI 引导）。
  ///
  /// 与 Rufus 的差异（重要）：Rufus 在 Windows 上调用宿主 `bcdboot.exe`
  /// 生成 BCD；Linux 没有该程序，因此这里改用「安装介质 BCD 模板 +
  /// hivex 改设备引用」——模板结构合法，只替换 device/osdevice 与 path。
  ///
  /// 已知边界：
  /// - 仅 UEFI（BIOS 需要磁盘签名 masquerade，Rufus 亦用专有 MBR）
  /// - 需要 ISO 自带 `efi/microsoft/boot/bcd`（Win10/11 官方镜像均有）
  /// - 首次 apply 需要临时空间 ≥ install.wim 大小（可至 25 GB）
  static Future<FlashResult> writeWindowsToGo({
    required UsbDisk device,
    required String isoPath,
    required String sevenZipPath,
    required String wimlibPath,
    required void Function(FlashProgress p) onProgress,
    FlashEngineConfig config = const FlashEngineConfig(),
    FlashCancel? cancelToken,
    int editionIndex = 1,
    int espMiB = 300,
    String? tmpDir,
  }) async {
    final helper = resolveHelper(config);
    if (helper == null) {
      return const FlashResult(ok: false, message: '找不到写入组件（helper），请重新安装应用');
    }
    final hivex = resolveHivexSh();
    if (hivex == null) {
      return const FlashResult(
          ok: false,
          message: '缺少注册表编辑组件（hivexsh），无法构造 BCD。\n'
              '请重新安装应用，或改用普通 Windows 安装盘。');
    }
    final tmp = tmpDir ?? '${Directory.systemTemp.path}/a7wtg-${DateTime.now().millisecondsSinceEpoch}';
    final tmpWim = '$tmp/sources/install.wim';
    final tmpBcd = '$tmp/BCD';
    String espMp = '';
    String ntfsMp = '';

    try {
      Directory(tmp).createSync(recursive: true);

      // ── 1) 提取 install.wim + BCD 模板（不需 root）──────────────────
      onProgress(const FlashProgress(FlashStage.extracting, 0.01,
          detail: '从 ISO 提取 install.wim（可能数分钟）…'));
      final ex = await _extractIsoMembers(
        sevenZip: sevenZipPath,
        isoPath: isoPath,
        members: const [
          'sources/install.wim',
          'sources/install.esd',
          'efi/microsoft/boot/bcd',
        ],
        outDir: tmp,
        onProgress: (p) => onProgress(FlashProgress(
            FlashStage.extracting, 0.01 + p * 0.14,
            detail: '提取镜像内容… ${(p * 100).toStringAsFixed(0)}%')),
        cancelToken: cancelToken,
      );
      if (ex != 0) {
        return FlashResult(
            ok: false,
            message: ex == 130
                ? '已取消（未写入设备）'
                : '提取 install.wim 失败（退出码 $ex）。'
                    '常见原因：临时空间不足需要 ≥ 镜像大小，或该 ISO 不含 WIM/ESD。');
      }
      if (!File(tmpWim).existsSync()) {
        // 部分镜像用 install.esd
        final esd = File('$tmp/sources/install.esd');
        if (!esd.existsSync()) {
          return const FlashResult(
              ok: false,
              message: 'ISO 内未找到 sources/install.wim（或 install.esd），'
                  '无法制作 Windows To Go');
        }
        esd.renameSync(tmpWim);
      }
      final bcdTemplate = File(tmpBcd).existsSync()
          ? File(tmpBcd)
          : (File('$tmp/efi/microsoft/boot/bcd').existsSync()
              ? File('$tmp/efi/microsoft/boot/bcd')
              : null);
      if (bcdTemplate == null) {
        return const FlashResult(
            ok: false,
            message: 'ISO 内未找到 efi/microsoft/boot/bcd 模板，无法构造引导配置。\n'
                '该镜像可能不是标准的 Windows 安装镜像。');
      }

      // ── 2) 分区（FAT32 ESP + NTFS）──────────────────────────────────
      onProgress(const FlashProgress(FlashStage.partitioning, 0.16,
          detail: '分区为 GPT（ESP + NTFS）…'));
      var proc = await _spawnHelper(
          helper, config, ['wtg-stage1', device.device, '$espMiB', 'gpt'],
          cancel: cancelToken);
      if (proc == null) return const FlashResult(ok: false, message: '无法启动提权组件');
      cancelToken?._bind(proc);
      final stageOut = <String>[];
      final rc1 = await _drainAndWait(proc, onLine: stageOut.add);
      if (rc1 == 130) return _cancelled();
      if (rc1 != 0) {
        return FlashResult(ok: false, message: '分区/格式化失败（退出码 $rc1）。'
            '常见原因：缺少 ntfs-3g / dosfstools，或设备被占用');
      }
      final stageLine =
          stageOut.firstWhere((l) => l.startsWith('WTG_STAGE1_DONE'), orElse: () => '');
      final guid = RegExp(r'guid=([0-9A-Fa-f-]+)').firstMatch(stageLine)?.group(1) ?? '';
      if (guid.isEmpty) {
        return const FlashResult(ok: false, message: '无法读取分区 GUID，BCD 无法构造');
      }

      // ── 3) 挂载 ─────────────────────────────────────────────────────
      onProgress(const FlashProgress(FlashStage.partitioning, 0.17, detail: '挂载分区…'));
      proc = await _spawnHelper(helper, config, ['wtg-mount', device.device],
          cancel: cancelToken);
      if (proc == null) return const FlashResult(ok: false, message: '无法启动提权组件');
      final mlines = <String>[];
      await for (final l
          in proc.stdout.transform(const Utf8Decoder()).transform(const LineSplitter())) {
        mlines.add(l);
      }
      await proc.stderr.drain<void>();
      final mrc = await proc.exitCode;
      for (final l in mlines) {
        if (l.startsWith('ESP_MP=')) espMp = l.substring(7).trim();
        if (l.startsWith('NTFS_MP=')) ntfsMp = l.substring(8).trim();
      }
      if (mrc != 0 || espMp.isEmpty || ntfsMp.isEmpty) {
        return const FlashResult(ok: false, message: '挂载分区失败');
      }

      // ── 4) 复制 BCD 模板 + 引导文件（Dart 侧 cp，无需 root）──────────
      onProgress(const FlashProgress(FlashStage.writing, 0.18,
          detail: '准备引导环境…'));
      final bcdDst = Directory('$espMp/EFI/Microsoft/Boot');
      bcdDst.createSync(recursive: true);
      bcdTemplate.copySync('$espMp/EFI/Microsoft/Boot/BCD');

      // ── 5) 展开系统（win-copy? 不：直接 wimlib apply，占 18%→90%）────
      onProgress(const FlashProgress(FlashStage.writing, 0.18,
          detail: '展开 Windows 系统（10-25 GB，可能需要 30-60 分钟）…'));
      final applyCode = await _runCancellableHelper(
        helper, config, cancelToken,
        ['wtg-apply', tmpWim, '$editionIndex', ntfsMp, wimlibPath],
        onStderr: (line) {
          // wimlib 输出形如 "  45% done" 或 "Extracting file 1234/5678"
          final m = RegExp(r'(\d{1,3})\s*%').firstMatch(line);
          if (m != null) {
            final pct = (int.parse(m.group(1)!) / 100).clamp(0.0, 1.0);
            onProgress(FlashProgress(FlashStage.writing, 0.18 + pct * 0.72,
                detail: '展开系统… ${(pct * 100).toStringAsFixed(0)}%'));
          }
        },
        donePattern: RegExp(r'^APPLY_DONE rc=(\d+)$'),
      );
      if (applyCode.cancelled) return _cancelled();
      if (applyCode.rc != 0) {
        return FlashResult(
            ok: false,
            message: '展开 Windows 系统失败（退出码 ${applyCode.rc}）。'
                '设备上可能残留半成品，请重新制作。');
      }

      // ── 6) 复制 EFI 引导文件到 ESP ──────────────────────────────────
      onProgress(const FlashProgress(FlashStage.writing, 0.91, detail: '写入 UEFI 引导文件…'));
      final bootCode = await _runCancellableHelper(
        helper, config, cancelToken, ['wtg-boot', espMp, ntfsMp],
        donePattern: RegExp(r'^BOOT_DONE'),
      );
      if (bootCode.cancelled) return _cancelled();
      if (bootCode.rc != 0) {
        return FlashResult(
            ok: false, message: '写入 EFI 引导文件失败（退出码 ${bootCode.rc}）');
      }

      // ── 7) 改 BCD：{default} 指向 NTFS 分区 + winload.efi ───────────
      onProgress(const FlashProgress(FlashStage.writing, 0.94,
          detail: '构造 BCD 引导配置（hivex）…'));
      final devHex = WtgBcd.gptPartitionDeviceHex(guid);
      final bcdCode = await _runCancellableHelper(
        helper, config, cancelToken,
        ['wtg-bcd', espMp, hivex, devHex, devHex],
        donePattern: RegExp(r'^BCD_DONE'),
      );
      if (bcdCode.cancelled) return _cancelled();
      if (bcdCode.rc != 0) {
        return const FlashResult(
            ok: false,
            message: 'BCD 构造失败（hivex 写入被拒绝或模板结构不符）。\n'
                '这是 Windows To Go 最脆弱的一步，请通过「导出设备诊断报告」'
                '提交日志以便修正。');
      }

      final espLayoutFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-layout', device.device, 'gpt', 'fat32', '1'],
        RegExp(r'^LAYOUT_OK'),
        'WTG ESP 分区校验',
      );
      if (espLayoutFailure != null) return espLayoutFailure;
      final dataLayoutFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-layout', device.device, 'gpt', 'ntfs', '2'],
        RegExp(r'^LAYOUT_OK'),
        'WTG 数据分区校验',
      );
      if (dataLayoutFailure != null) return dataLayoutFailure;
      final windowsFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-windows-files', ntfsMp, 'ntfs', 'uefi', 'wtg'],
        RegExp(r'^WINDOWS_FILES_OK'),
        'WTG Windows 关键文件校验',
      );
      if (windowsFailure != null) return windowsFailure;
      final espFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-files', espMp, 'EFI/Boot/bootx64.efi', 'EFI/Microsoft/Boot/BCD'],
        RegExp(r'^FILES_OK'),
        'WTG ESP 引导文件校验',
      );
      if (espFailure != null) return espFailure;
      if (config.validateFinalMedia) {
        final windowsSecurity = await _validateFinalDirectory(
          ntfsMp,
          requireEfi: false,
          cancelToken: cancelToken,
        );
        if (windowsSecurity != null) return windowsSecurity;
        final espSecurity = await _validateFinalDirectory(
          espMp,
          requireEfi: true,
          cancelToken: cancelToken,
        );
        if (espSecurity != null) return espSecurity;
      }

      // ── 8) 卸载 ─────────────────────────────────────────────────────
      onProgress(const FlashProgress(FlashStage.finishing, 0.98, detail: '收尾…'));
      final um = await _spawnHelper(helper, config, ['wtg-umount', espMp, ntfsMp],
          cancel: cancelToken);
      if (um != null) {
        await um.stdout.drain<void>();
        await um.stderr.drain<void>();
        await um.exitCode;
      }
      espMp = '';
      ntfsMp = '';

      onProgress(const FlashProgress(FlashStage.finished, 1.0, detail: '完成'));
      return const FlashResult(
          ok: true,
          message: 'Windows To Go 制作完成（UEFI 引导）。\n'
              '首次启动需在固件菜单选择该设备的 UEFI 项；'
              '强烈建议 USB 3.0 及以上接口。');
    } catch (e) {
      return FlashResult(ok: false, message: 'Windows To Go 制作异常：$e');
    } finally {
      // 无论如何都要卸载（避免残留挂载点）并清理临时文件
      if (espMp.isNotEmpty || ntfsMp.isNotEmpty) {
        try {
          final p = await _spawnHelper(helper, config, ['wtg-umount', espMp, ntfsMp]);
          if (p != null) {
            await p.stdout.drain<void>();
            await p.exitCode;
          }
        } catch (_) {}
      }
      try {
        if (Directory(tmp).existsSync()) Directory(tmp).deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  /// 用 7zz 从 ISO 提取指定成员到目录（带进度与取消）。
  ///
  /// 与 helper 的 win-copy 不同：这里写到临时目录、不需要 root。
  static Future<int> _extractIsoMembers({
    required String sevenZip,
    required String isoPath,
    required List<String> members,
    required String outDir,
    required void Function(double pct) onProgress,
    FlashCancel? cancelToken,
  }) async {
    final args = <String>['x', '-y', '-bsp1', '-bso0', isoPath, '-o$outDir', ...members];
    final Process proc;
    try {
      proc = await Process.start(sevenZip, args);
    } on ProcessException {
      return -97;
    }
    cancelToken?._bind(proc);
    final errSub = proc.stderr
        .transform(const Utf8Decoder())
        .transform(const LineSplitter())
        .listen((line) {
      final m = RegExp(r'(\d{1,3})\s*%').firstMatch(line);
      if (m != null) onProgress(int.parse(m.group(1)!) / 100);
    });
    final outSub = proc.stdout.drain<void>();
    final code = await proc.exitCode;
    await errSub.cancel();
    await outSub;
    // 7zz 对不存在的成员返回 1（warning），install.esd 的镜像会这样：
    // 只要 install.wim 或 install.esd 其一存在即视为成功。
    if (code == 1 &&
        (File('$outDir/sources/install.wim').existsSync() ||
            File('$outDir/sources/install.esd').existsSync())) {
      return 0;
    }
    return code;
  }

  /// Ubuntu 家族 ISO 模式：解包 ISO 到 FAT32 主分区 + ext4 casper-rw
  /// 持久分区，注入 GRUB 的 persistent 启动参数并写 BIOS GRUB 引导代码。
  ///
  /// 与 dd 模式的区别：ISO 模式可持久化（保存 Live 环境改动）、可修补
  /// 非混合镜像；其余发行版继续走 [writeDdImage]。
  /// ISO 模式：解包内容到 FAT32 分区 + GRUB 引导（+ 可选持久化分区）。
  ///
  /// [flavor] 为 null 时是「手动 ISO 模式」：单 FAT32 分区、不建持久化分区，
  /// 只把 GRUB 配置归一到 /boot/grub/grub.cfg 并写 BIOS 引导代码。
  /// 适用于用户明知镜像可解包引导（Rufus 同样允许对未知 ISO 手选模式），
  /// 内核参数与卷标不做适配 —— 失败时应改回 dd。
  static Future<FlashResult> writeUbuntuIso({
    required UsbDisk device,
    required String isoPath,
    required String sevenZipPath,
    int persistentMiB = 0,
    required void Function(FlashProgress p) onProgress,
    FlashEngineConfig config = const FlashEngineConfig(),
    FlashCancel? cancelToken,
    FlashFormatOptions format = const FlashFormatOptions(),
    PartitionScheme scheme = PartitionScheme.mbr,
    TargetSystem target = TargetSystem.bios,
    LiveIsoFlavor? flavor,
  }) async {
    final helper = resolveHelper(config);
    if (helper == null) {
      return const FlashResult(ok: false, message: '找不到写入组件（helper），请重新安装应用');
    }
    // 与 Rufus 一致：GPT 不允许 BIOS 目标（含双引导）。
    if (scheme == PartitionScheme.gpt && target != TargetSystem.uefi) {
      return const FlashResult(
          ok: false, message: 'GPT 分区方案仅支持 UEFI 目标（BIOS 不可用）');
    }
    final fmtError = format.validationError;
    if (fmtError != null) {
      return FlashResult(ok: false, message: '格式化选项无效：$fmtError');
    }
    if (flavor == null) {
      if (persistentMiB != 0) {
        return const FlashResult(
            ok: false, message: '手动 ISO 模式不创建持久化分区（该镜像不是 Ubuntu/Debian 衍生）');
      }
    } else if (persistentMiB < 512 || persistentMiB > 131072) {
      return const FlashResult(ok: false, message: '持久化分区大小须在 512 MiB - 128 GiB');
    }
    final flavorId = flavor?.id ?? 'none';
    final grub = resolveGrubIsoAssets();
    if (grub == null) {
      return const FlashResult(
          ok: false, message: '缺少 GRUB 引导组件（core-iso.img），请重新安装应用');
    }

    // 1) 分区 + 格式化（FAT32 主分区 + 可选 ext4 持久化分区）。
    onProgress(FlashProgress(FlashStage.partitioning, 0.01,
        detail: flavor == null
            ? '分区（单 FAT32 分区）…'
            : '分区（FAT32 + ext4 持久化分区）…'));
    final stage = await _runCancellableHelper(
      helper, config, cancelToken,
      [
        'iso-stage1', device.device, '$persistentMiB',
        format.volumeLabel.trim(), format.quickFormat ? '1' : '0',
        scheme == PartitionScheme.gpt ? 'gpt' : 'mbr',
        flavorId,
        _helperSector(device),
      ],
      donePattern: RegExp(r'^ISO_STAGE1_DONE part1='),
    );
    if (stage.cancelled) return _cancelled();
    if (stage.authFailed) {
      return const FlashResult(ok: false, message: '管理员授权未完成，未写入任何内容');
    }
    if (stage.rc != 0) {
      return FlashResult(ok: false, message: '分区/格式化失败（退出码 ${stage.rc}）');
    }

    // 2) 挂载主分区。
    var proc = await _spawnHelper(helper, config, ['win-mount', device.device],
        cancel: cancelToken);
    if (proc == null) return const FlashResult(ok: false, message: '无法启动提权组件');
    final mountLines = <String>[];
    final mountRc = await _drainAndWait(proc, onLine: mountLines.add);
    final mp = mountLines
        .firstWhere((line) => _isHelperMountPath(line, config), orElse: () => '')
        .trim();
    if (mountRc != 0 || mp.isEmpty) {
      return const FlashResult(ok: false, message: '挂载 FAT32 分区失败');
    }

    // 3) 解包 ISO + 注入 persistent。
    onProgress(const FlashProgress(FlashStage.writing, 0.04, detail: '解包 Ubuntu 镜像…'));
    final copyDone = Completer<int>();
    var cancelled = false;
    proc = await _spawnHelper(
        helper, config, ['iso-copy', isoPath, mp, sevenZipPath, flavorId],
        cancel: cancelToken);
    if (proc == null) {
      await _cleanup(helper, config, mp, '');
      return const FlashResult(ok: false, message: '无法启动提权组件');
    }
    cancelToken?._bind(proc);
    final outSub = proc.stdout
        .transform(const Utf8Decoder())
        .transform(const LineSplitter())
        .listen((line) {
      if (line.trim() == 'CANCELLED') cancelled = true;
      final m = RegExp(r'^\s*(\d+)%').firstMatch(line);
      if (m != null && !copyDone.isCompleted) {
        final pct = int.parse(m.group(1)!) / 100;
        onProgress(FlashProgress(FlashStage.writing, 0.04 + pct * 0.81,
            detail: '解包镜像内容… ${m.group(1)}%'));
      }
      final done = RegExp(r'^ISO_COPY_DONE rc=(-?\d+)$').firstMatch(line.trim());
      if (done != null && !copyDone.isCompleted) {
        copyDone.complete(int.parse(done.group(1)!));
      }
    }, onDone: () {
      if (!copyDone.isCompleted) copyDone.complete(-97);
    });
    final errSub = proc.stderr
        .transform(const Utf8Decoder())
        .transform(const LineSplitter())
        .listen((line) {
      if (line.startsWith('HELPER_ERROR')) {
        onProgress(FlashProgress(FlashStage.failed, 0.04, detail: line));
      }
    });
    final copyCode = await copyDone.future
        .timeout(const Duration(hours: 6), onTimeout: () => -1);
    await outSub.cancel();
    await errSub.cancel();
    if (!cancelled && copyCode == 0) {
      final layoutFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-layout', device.device, scheme.name, 'fat32', '1'],
        RegExp(r'^LAYOUT_OK'),
        'ISO 分区/文件系统校验',
      );
      if (layoutFailure != null) {
        await _cleanup(helper, config, mp, '');
        return layoutFailure;
      }
      final filesFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-files', mp, 'boot/grub/grub.cfg'],
        RegExp(r'^FILES_OK'),
        'ISO GRUB 配置校验',
      );
      if (filesFailure != null) {
        await _cleanup(helper, config, mp, '');
        return filesFailure;
      }
      if (config.validateFinalMedia) {
        final securityFailure = await _validateFinalDirectory(
          mp,
          requireEfi: target == TargetSystem.uefi,
          cancelToken: cancelToken,
        );
        if (securityFailure != null) {
          await _cleanup(helper, config, mp, '');
          return securityFailure;
        }
      }
    }
    await _cleanup(helper, config, mp, '');
    if (cancelled || copyCode == 130) return _cancelled();
    if (copyCode == -97) {
      if (cancelToken?.isCancelled ?? false) return _cancelled();
      return const FlashResult(ok: false, message: '管理员授权未完成或组件启动失败，未写入任何内容');
    }
    if (copyCode != 0) {
      return FlashResult(ok: false, message: '解包失败（退出码 $copyCode）');
    }

    // 4) BIOS GRUB 引导代码（内嵌配置读取刚解包的 /boot/grub/grub.cfg）。
    //    GPT + UEFI 目标无需 BIOS 引导，跳过。
    if (target == TargetSystem.bios) {
      onProgress(const FlashProgress(FlashStage.writing, 0.97,
          detail: '写入 GRUB BIOS 引导代码…'));
      final boot = await _runCancellableHelper(helper, config, cancelToken,
          ['iso-boot', device.device, grub.$1, grub.$2],
          donePattern: RegExp(r'^BOOT_DONE$'));
      if (boot.cancelled) return _cancelled();
      if (boot.rc != 0) {
        return FlashResult(ok: false, message: 'GRUB 引导写入失败（退出码 ${boot.rc}）');
      }
      final grubFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-grub', device.device, grub.$1, grub.$2],
        RegExp(r'^GRUB_OK'),
        'ISO GRUB 引导代码校验',
      );
      if (grubFailure != null) return grubFailure;
    }
    onProgress(const FlashProgress(FlashStage.finished, 1.0, detail: '完成'));
    if (flavor == null) {
      return FlashResult(
          ok: true,
          message: '手动 ISO 模式制作完成（${scheme.label} + ${target.label}，单 FAT32 分区）\n'
              '注意：该镜像不是 Ubuntu/Debian 衍生，内核参数与卷标未适配，'
              '启动失败请改用 DD 模式。');
    }
    return FlashResult(
        ok: true,
        message: '${flavor.label} ISO 模式制作完成（${scheme.label} + ${target.label}，'
            '${flavor.volumeLabel} 分区 $persistentMiB MiB；'
            '${flavor.kind == LivePersistenceKind.persistenceWithConf ? '已写入 persistence.conf；' : ''}'
            'Live 环境改动可保存）');
  }

  /// Windows ISO 模式：分区 + FAT32/NTFS + 复制 + 拆分 + BIOS 引导（按需）。
  static Future<FlashResult> writeWindowsImage({
    required UsbDisk device,
    required String isoPath,
    required FlashModeResult mode,
    required String sevenZipPath,
    required String wimlibPath,
    required void Function(FlashProgress p) onProgress,
    FlashEngineConfig config = const FlashEngineConfig(),
    FlashCancel? cancelToken,
    FlashTargetChoice target = const FlashTargetChoice(
        PartitionScheme.mbr, TargetSystem.uefi),
    FlashFormatOptions format = const FlashFormatOptions(),
    WindowsExperienceOptions wue = const WindowsExperienceOptions(),

    /// 用户自带的 unattend.xml：覆盖应用生成的配置（Rufus 同样允许自带文件）。
    String? customUnattendPath,
  }) async {
    final helper = resolveHelper(config);
    if (helper == null) {
      return const FlashResult(ok: false, message: '找不到写入组件（helper），请重新安装应用');
    }
    if (!target.isValid) {
      return const FlashResult(
          ok: false, message: '非法引导组合：GPT 分区表不支持 BIOS（Legacy）引导');
    }
    final fmtError = format.validationError;
    if (fmtError != null) {
      return FlashResult(ok: false, message: '格式化选项无效：$fmtError');
    }

    // ESD 超限：FAT32 路线先由 wimlib 导出为 WIM 再拆分。是否加密以 wimlib
    // 的真实返回码为准，不能按 .esd 后缀提前断言「不可写」。
    final wimName = (mode.wimPath ?? '').toLowerCase();
    final esdConvert = target.fs == 'fat32' &&
        mode.needsSplit &&
        wimName.endsWith('.esd');
    if (esdConvert && wimlibPath.trim().isEmpty) {
      return const FlashResult(
          ok: false,
          message: 'install.esd 超过 FAT32 上限，但未找到 wimlib，无法导出为 WIM。\n'
              '请重新安装应用，或改用「NTFS（UEFI:NTFS）」方式制作。');
    }

    // NTFS 路线需要 uefi-ntfs.img（盘尾引导 FAT）；缺失时任何写盘前诚实拒绝。
    String? uefiNtfsImg;
    if (target.needsUefiNtfsAsset) {
      uefiNtfsImg = resolveUefiNtfsAsset();
      if (uefiNtfsImg == null) {
        return const FlashResult(
            ok: false,
            message: '缺少 UEFI:NTFS 引导组件（uefi-ntfs.img），无法制作 NTFS 启动盘。\n'
                '请重新安装应用，或改用 FAT32 方式制作。');
      }
    }

    // BIOS 路线需要 GRUB 引导资产，缺失时在任何写盘动作前诚实拒绝。
    (String, String)? grub;
    if (target.target == TargetSystem.bios) {
      grub = resolveGrubAssets();
      if (grub == null) {
        return const FlashResult(
            ok: false,
            message: '缺少 BIOS 引导组件（grub boot.img / core.img），无法制作 BIOS 启动盘。\n'
                '请重新安装应用，或改用 UEFI 方式制作。');
      }
    }

    // 1) 分区 + 格式化。
    onProgress(FlashProgress(
        FlashStage.partitioning, 0.01,
        detail: target.fs == 'ntfs'
            ? '分区为 ${target.scheme.label} + NTFS'
                '${target.target == TargetSystem.bios ? '（BIOS 引导）' : '（UEFI:NTFS）'}…'
            : '分区为 ${target.scheme.label} + FAT32（UEFI 引导）…'));
    var proc = await _spawnHelper(helper, config, [
      'win-stage1',
      device.device,
      target.stage1Mode,
      if (target.needsUefiNtfsAsset) uefiNtfsImg! else '',
      format.volumeLabel.trim(),
      '${format.sectorsPerClusterFor(device.logicalSector)}',
      format.quickFormat ? '1' : '0',
      _helperSector(device),
    ], cancel: cancelToken);
    if (proc == null) return const FlashResult(ok: false, message: '无法启动提权组件');
    cancelToken?._bind(proc);
    final rc = await _drainAndWait(proc, onLine: (l) {
      if (l.startsWith('HELPER_ERROR')) {
        onProgress(FlashProgress(FlashStage.failed, 0.01, detail: l));
      }
    });
    if (rc == 130) return _cancelled();
    if (rc != 0) {
      return FlashResult(ok: false, message: '分区/格式化失败（退出码 $rc）。'
          '常见原因：缺少 dosfstools / ntfs-3g（mkfs）或设备被占用');
    }

    // UEFI-only 布局：写保护提示 MBR（Rufus msg.S 机制）。BIOS 误选该盘时
    // 显示清晰提示而非黑屏；消息体在扇区 34（GPT 主区之后），不碰分区。
    // 非关键增强：资产缺失或写入失败均静默跳过。
    if (target.target == TargetSystem.uefi) {
      final msgAssets = resolveMsgMbrAssets();
      if (msgAssets != null) {
        final msgProc = await _runCancellableHelper(helper, config, cancelToken,
            ['msg-mbr', device.device, msgAssets.$1, msgAssets.$2],
            donePattern: RegExp(r'^MSG_DONE$'));
        if (msgProc.cancelled) return _cancelled();
      }
    }

    // 2) 挂载。
    proc = await _spawnHelper(helper, config, ['win-mount', device.device], cancel: cancelToken);
    if (proc == null) return const FlashResult(ok: false, message: '无法启动提权组件');
    final mountLines = <String>[];
    final mountRc = await _drainAndWait(proc, onLine: mountLines.add);
    final mp = mountLines
        .firstWhere((line) => _isHelperMountPath(line, config), orElse: () => '')
        .trim();
    if (mountRc != 0 || mp.isEmpty) {
      return const FlashResult(ok: false, message: '挂载分区失败');
    }

    // 3) 复制内容 + 拆分（仅 FAT32；NTFS 无 4GB 上限免拆）。
    final tmp = '${Directory.systemTemp.path}/a7wim-${DateTime.now().millisecondsSinceEpoch}';
    onProgress(const FlashProgress(FlashStage.writing, 0.04, detail: '复制镜像内容到设备…'));
    proc = await _spawnHelper(helper, config, [
      'win-copy', isoPath, mp, sevenZipPath, wimlibPath, tmp, target.fs,
      esdConvert ? '1' : '0',
    ], cancel: cancelToken);
    if (proc == null) {
      await _cleanup(helper, config, mp, tmp);
      return const FlashResult(ok: false, message: '无法启动提权组件');
    }
    cancelToken?._bind(proc);
    var cancelled = false;
    final copyDone = Completer<int>();
    late StreamSubscription<String> outSub2;
    late StreamSubscription<String> errSub2;
    outSub2 = proc.stdout
        .transform(const Utf8Decoder())
        .transform(const LineSplitter())
        .listen((line) {
      if (line.trim() == 'CANCELLED') cancelled = true;
      final m = RegExp(r'^\s*(\d+)%').firstMatch(line);
      if (m != null) {
        final pct = int.parse(m.group(1)!) / 100;
        onProgress(FlashProgress(
            FlashStage.writing, 0.04 + pct * 0.81,
            detail: '复制镜像内容… $pct%'));
      }
      final split = RegExp(r'^SPLIT_START size=(\d+)$').firstMatch(line.trim());
      if (split != null) {
        onProgress(const FlashProgress(FlashStage.splitting, 0.86,
            detail: 'install.wim 拆分为 install.swm…'));
      }
      if (line.trim().startsWith('ESD_EXPORT_START')) {
        onProgress(const FlashProgress(FlashStage.splitting, 0.86,
            detail: 'install.esd 导出为 WIM 并拆分…'));
      }
      final doneMark = RegExp(
              r'^(COPY|SPLIT|ESD_EXPORT)_DONE rc=(-?\d+)$')
          .firstMatch(line.trim());
      if (doneMark != null) copyDone.complete(int.parse(doneMark.group(2)!));
    }, onDone: () {
      // stdout EOF 看护（同 write-image）：EOF 后仍无完成标记 = helper 未运行。
      if (!copyDone.isCompleted) copyDone.complete(-97);
    });
    errSub2 = proc.stderr
        .transform(const Utf8Decoder())
        .transform(const LineSplitter())
        .listen((_) {});
    final copyCode = await copyDone.future
        .timeout(const Duration(hours: 6), onTimeout: () => -1);
    await outSub2.cancel();
    await errSub2.cancel();

    // 3.5) Windows 体验定制：写 unattend.xml 到临时文件 → 注入 boot.wim
    //      （Rufus src/wue.c 同款路径），必须在卸载挂载点之前执行。
    final hasCustomUnattend =
        customUnattendPath != null && customUnattendPath.trim().isNotEmpty;
    if (!cancelled && copyCode == 0 && (wue.hasAny || hasCustomUnattend)) {
      String xml;
      if (hasCustomUnattend) {
        try {
          xml = await File(customUnattendPath).readAsString();
        } catch (e) {
          return FlashResult(ok: false, message: '读取自定义 unattend.xml 失败：$e');
        }
      } else {
        xml = wue.toXml();
      }
      final xmlPath =
          '${Directory.systemTemp.path}/a7-unattend-${DateTime.now().microsecondsSinceEpoch}.xml';
      try {
        await File(xmlPath).writeAsString(xml);
        onProgress(const FlashProgress(FlashStage.writing, 0.88,
            detail: '注入 Windows 体验定制（unattend.xml → boot.wim）…'));
        final custom = await _runCancellableHelper(
          helper, config, cancelToken,
          [
            'win-customize', mp, wimlibPath, xmlPath,
            wue.bypassRequirements ? '1' : '0',
          ],
          donePattern: RegExp(r'^CUSTOM_DONE rc=0$'),
        );
        if (custom.cancelled) return _cancelled();
        if (custom.rc != 0) {
          return FlashResult(
              ok: false, message: 'Windows 体验定制注入失败（退出码 ${custom.rc}）');
        }
      } finally {
        try {
          File(xmlPath).deleteSync();
        } catch (_) {
          // 临时文件清理失败不影响结果。
        }
      }
    }

    // 3.6) Windows CA 2023 签名引导器（Rufus 4.10+ 同款 EFI_EX 路线）。
    if (!cancelled && copyCode == 0 && wue.useCa2023Bootloaders) {
      onProgress(const FlashProgress(FlashStage.writing, 0.90,
          detail: '提取 Windows CA 2023 签名引导器…'));
      final ca = await _runCancellableHelper(
        helper,
        config,
        cancelToken,
        ['win-ca2023', mp, wimlibPath],
        donePattern: RegExp(r'^CA2023_DONE'),
      );
      if (ca.cancelled) return _cancelled();
      if (ca.rc != 0) {
        return FlashResult(
          ok: false,
          message: 'CA 2023 引导器注入失败（退出码 ${ca.rc}）：请确认镜像为 Windows 11 25H2+',
        );
      }
    }

    // 3.7) AMI UEFI NTFS workaround：把关键文件按最终大小重建为连续簇。
    if (!cancelled &&
        copyCode == 0 &&
        wue.amiNtfsContinuousWrite &&
        target.fs == 'ntfs') {
      onProgress(const FlashProgress(FlashStage.writing, 0.91,
          detail: '优化 NTFS 文件布局（AMI UEFI 兼容）…'));
      final ami = await _runCancellableHelper(
        helper,
        config,
        cancelToken,
        ['ami-prealloc', mp],
        donePattern: RegExp(r'^AMI_PREALLOC'),
      );
      if (ami.cancelled) return _cancelled();
      // 卷过度碎片化时预分配可能无效，但不会破坏内容；不阻断写入。
      if (ami.rc != 0) {
        onProgress(const FlashProgress(FlashStage.writing, 0.91,
            detail: 'NTFS 连续写入未完全生效，媒体仍可正常使用'));
      }
    }

    if (!cancelled && copyCode == 0) {
      final layoutFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-layout', device.device, target.scheme.name, target.fs, '1'],
        RegExp(r'^LAYOUT_OK'),
        'Windows 分区/文件系统校验',
      );
      if (layoutFailure != null) {
        await _cleanup(helper, config, mp, tmp);
        return layoutFailure;
      }
      final filesFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-windows-files', mp, target.fs, target.target.name, 'install'],
        RegExp(r'^WINDOWS_FILES_OK'),
        'Windows 关键文件校验',
      );
      if (filesFailure != null) {
        await _cleanup(helper, config, mp, tmp);
        return filesFailure;
      }
      if (target.target == TargetSystem.bios && grub != null) {
        final cfgCode = await _runCancellableHelper(
          helper,
          config,
          cancelToken,
          ['win-grubcfg', mp],
          donePattern: RegExp(r'^GRUB_CFG_DONE'),
        );
        if (cfgCode.cancelled) {
          await _cleanup(helper, config, mp, tmp);
          return _cancelled();
        }
        if (cfgCode.rc != 0) {
          await _cleanup(helper, config, mp, tmp);
          return const FlashResult(ok: false, message: 'Windows GRUB 配置写入失败');
        }
        final grubCfgFailure = await _verifyStep(
          helper,
          config,
          cancelToken,
          ['verify-files', mp, 'boot/grub/grub.cfg'],
          RegExp(r'^FILES_OK'),
          'Windows GRUB 配置校验',
        );
        if (grubCfgFailure != null) {
          await _cleanup(helper, config, mp, tmp);
          return grubCfgFailure;
        }
      }
      if (config.validateFinalMedia) {
        final securityFailure = await _validateFinalDirectory(
          mp,
          requireEfi: target.target == TargetSystem.uefi,
          cancelToken: cancelToken,
        );
        if (securityFailure != null) {
          await _cleanup(helper, config, mp, tmp);
          return securityFailure;
        }
      }
    }

    // 无论成败都收尾：卸载 + 清理临时目录。
    await _cleanup(helper, config, mp, tmp);

    if (cancelled || copyCode == 130) return _cancelled();
    if (copyCode == -97) {
      if (cancelToken?.isCancelled ?? false) return _cancelled();
      return const FlashResult(
          ok: false,
          message: '管理员授权未完成或组件启动失败，未写入任何内容');
    }
    if (copyCode != 0) {
      if (esdConvert) {
        return FlashResult(
            ok: false,
            message: 'install.esd 导出为 WIM 失败（退出码 $copyCode）。\n'
                '常见原因是 ESD 已加密（wimlib 无法解密），请改用「NTFS（UEFI:NTFS）」'
                '方式制作，或使用微软官方媒介制作工具。设备可能已有半成品内容。');
      }
      return FlashResult(
          ok: false, message: '写入失败（退出码 $copyCode），建议重新制作或格式化设备');
    }

    // 4) BIOS 路线：写 GRUB 引导代码（boot.img → MBR，core.img → 空隙）
    //    并把 grub.cfg（链式引导 /bootmgr）落到分区。
    if (target.target == TargetSystem.bios && grub != null) {
      onProgress(const FlashProgress(FlashStage.writing, 0.97,
          detail: '写入 BIOS 引导代码（GRUB → bootmgr）…'));
      final bp = await _spawnHelper(helper, config,
          ['win-boot', device.device, '', grub.$1, grub.$2], cancel: cancelToken);
      if (bp == null) {
        return const FlashResult(
            ok: false, message: '无法启动提权组件（BIOS 引导写入失败）');
      }
      cancelToken?._bind(bp);
      var bootCancelled = false;
      final bootDone = Completer<int>();
      final bootOut = bp.stdout
          .transform(const Utf8Decoder())
          .transform(const LineSplitter())
          .listen((line) {
        if (line.trim() == 'CANCELLED') bootCancelled = true;
        if (line.trim() == 'BOOT_DONE' && !bootDone.isCompleted) {
          bootDone.complete(0);
        }
      });
      final bootErr = bp.stderr
          .transform(const Utf8Decoder())
          .transform(const LineSplitter())
          .listen((line) {
        if (line.startsWith('HELPER_ERROR') && !bootDone.isCompleted) {
          bootDone.complete(-1);
        }
      });
      // stdout EOF 看护：helper 崩溃退出时不至于挂死。
      unawaited(bp.stdout.drain<void>().whenComplete(() {
        if (!bootDone.isCompleted) bootDone.complete(-97);
      }));
      final bootRc = await bootDone.future
          .timeout(const Duration(minutes: 2), onTimeout: () => -98);
      await bootOut.cancel();
      await bootErr.cancel();
      if (bootCancelled || bootRc == 130) return _cancelled();
      if (bootRc != 0) {
        return FlashResult(
            ok: false,
            message: 'BIOS 引导代码写入失败（退出码 $bootRc）。'
                '分区内容已完整，可重新运行本向导覆盖修复。');
      }
      final grubFailure = await _verifyStep(
        helper,
        config,
        cancelToken,
        ['verify-grub', device.device, grub.$1, grub.$2],
        RegExp(r'^GRUB_OK'),
        'Windows GRUB 引导代码校验',
      );
      if (grubFailure != null) return grubFailure;
    }

    onProgress(const FlashProgress(FlashStage.finished, 1.0, detail: '完成'));
    return FlashResult(
        ok: true,
        message: switch (target.target) {
          TargetSystem.bios =>
            '启动盘制作完成（BIOS/Legacy：GRUB 链式引导 bootmgr；UEFI 机器亦可引导）',
          _ => target.ntfsUefi
              ? '启动盘制作完成（UEFI:NTFS：微软签名引导器，Secure Boot 可用）'
              : '启动盘制作完成（UEFI / Secure Boot 可引导）',
        });
  }

  static Future<FlashResult> _cancelled() async => const FlashResult(
      ok: false, cancelled: true, message: '已取消：设备内容不完整，请重新制作或格式化');

  static Future<FlashResult?> _verifyStep(
    String helper,
    FlashEngineConfig config,
    FlashCancel? cancelToken,
    List<String> args,
    RegExp donePattern,
    String label,
  ) async {
    final code = await _runCancellableHelper(
      helper,
      config,
      cancelToken,
      args,
      donePattern: donePattern,
    );
    if (code.cancelled) return _cancelled();
    if (code.rc != 0) {
      return FlashResult(ok: false, message: '$label失败（退出码 ${code.rc}），设备内容不可信');
    }
    return null;
  }

  static Future<FlashResult?> _validateFinalDirectory(
    String path, {
    required bool requireEfi,
    FlashCancel? cancelToken,
  }) async {
    if (cancelToken?.isCancelled ?? false) return _cancelled();
    final report = await UefiMediaValidator().validateDirectory(path);
    if (cancelToken?.isCancelled ?? false) return _cancelled();
    if (requireEfi && report.files.isEmpty) {
      return const FlashResult(ok: false, message: '最终介质未发现 EFI 引导文件，设备内容不可信');
    }
    if (report.errors.isNotEmpty || report.revokedCount > 0) {
      final reasons = [...report.errors, ...report.allReasons];
      return FlashResult(
        ok: false,
        message: '最终介质安全扫描未通过：${reasons.join('；')}',
      );
    }
    return null;
  }

  static Future<FlashResult?> _validateFinalIso(
    String isoPath, {
    FlashCancel? cancelToken,
  }) async {
    if (cancelToken?.isCancelled ?? false) return _cancelled();
    final report = await UefiMediaValidator().validateIso(isoPath);
    if (cancelToken?.isCancelled ?? false) return _cancelled();
    if (report.revokedCount > 0) {
      return FlashResult(
        ok: false,
        message: '最终介质安全扫描发现已撤销 EFI：${report.allReasons.join('；')}',
      );
    }
    final blockingErrors = report.errors
        .where((error) => !error.startsWith('ISO 中未发现 EFI 引导文件'))
        .toList();
    if (blockingErrors.isNotEmpty) {
      return FlashResult(ok: false, message: '最终介质安全扫描失败：${blockingErrors.join('；')}');
    }
    return null;
  }

  static Future<void> _cleanup(String helper, FlashEngineConfig cfg, String mp, String tmp) async {
    try {
      final p = await _spawnHelper(helper, cfg, ['win-cleanup', mp, tmp]);
      if (p != null) {
        await p.stdout.drain<void>().timeout(const Duration(seconds: 30), onTimeout: () {});
        await p.exitCode;
      }
    } catch (_) {
      // 收尾失败不影响主流程结果上报。
    }
  }

  static Future<Process?> _spawnHelper(
    String helper,
    FlashEngineConfig cfg,
    List<String> args, {
    FlashCancel? cancel,
  }) async {
    final fullArgs = [
      if (cancel != null) ...['--cancel-file', cancel.cancelFilePath],
      if (cfg.device != null) ...[
        '--expect-device',
        cfg.device!.device,
        cfg.device!.serial?.trim() ?? '',
        '${cfg.device!.sizeBytes}',
        _helperSector(cfg.device!),
      ],
      ...args,
    ];
    try {
      if (cfg.usePkexec) {
        return await Process.start('pkexec', [helper, ...fullArgs],
            mode: ProcessStartMode.normal);
      }
      return await Process.start(helper, fullArgs);
    } on ProcessException {
      return null;
    }
  }

  /// 通用可取消 helper 运行器：stdout 完成标记 / EOF 看护，stderr 转发。
  ///
  /// 返回 (rc, cancelled, authFailed)：EOF 且无完成标记 = pkexec 层失败。
  static Future<({int rc, bool cancelled, bool authFailed})>
      _runCancellableHelper(
    String helper,
    FlashEngineConfig config,
    FlashCancel? cancelToken,
    List<String> args, {
    void Function(String line)? onStdout,
    void Function(String line)? onStderr,
    required RegExp donePattern,
  }) async {
    final proc = await _spawnHelper(helper, config, args, cancel: cancelToken);
    if (proc == null) return (rc: -97, cancelled: false, authFailed: true);
    cancelToken?._bind(proc);
    var cancelled = false;
    final done = Completer<int>();
    late StreamSubscription<String> outSub;
    late StreamSubscription<String> errSub;
    errSub = proc.stderr
        .transform(const Utf8Decoder())
        .transform(const LineSplitter())
        .listen((line) {
      config.onLog?.call('stderr', line);
      onStderr?.call(line);
    });
    outSub = proc.stdout
        .transform(const Utf8Decoder())
        .transform(const LineSplitter())
        .listen((line) {
      config.onLog?.call('stdout', line);
      if (line.trim() == 'CANCELLED') cancelled = true;
      onStdout?.call(line);
      final m = donePattern.firstMatch(line.trim());
      if (m != null) {
        final rawRc = m.groupCount > 0 ? m.group(1) : null;
        done.complete(rawRc == null ? 0 : int.tryParse(rawRc) ?? 0);
        return;
      }
    }, onDone: () {
      // stdout EOF 看护：EOF 后无完成标记 = helper 未运行（pkexec 失败）。
      if (!done.isCompleted) done.complete(-97);
    });
    final rc =
        await done.future.timeout(const Duration(hours: 12), onTimeout: () => -1);
    await outSub.cancel();
    await errSub.cancel();
    // 授权等待期被用户取消：FlashCancel 补刀 kill pkexec → EOF/-97，
    // 此时应上报为「已取消」而非「授权未完成」。
    return (
      rc: rc,
      cancelled: cancelled || rc == 130 || (cancelToken?.isCancelled ?? false),
      authFailed: rc == -97 && !(cancelToken?.isCancelled ?? false),
    );
  }

  /// FreeDOS 引导盘：无镜像，分区 + FAT32 + 内核文件 + FreeDOS PBR +
  /// GRUB MBR 链式引导（chainloader +1）。BIOS 专用。
  static Future<FlashResult> writeFreeDos({
    required UsbDisk device,
    required void Function(FlashProgress p) onProgress,
    FlashEngineConfig config = const FlashEngineConfig(),
    FlashCancel? cancelToken,
  }) async {
    final helper = resolveHelper(config);
    if (helper == null) {
      return const FlashResult(ok: false, message: '找不到写入组件（helper），请重新安装应用');
    }
    final fdAssets = resolveFreeDosAssets();
    if (fdAssets == null) {
      return const FlashResult(
          ok: false,
          message: '缺少 FreeDOS 组件（引导扇区 / KERNEL.SYS / COMMAND.COM），请重新安装应用');
    }
    final grubFd = resolveGrubFdAssets();
    if (grubFd == null) {
      return const FlashResult(
          ok: false,
          message: '缺少 GRUB 引导组件（core-fd.img），无法创建 FreeDOS 启动盘。\n请重新安装应用。');
    }
    if (device.sizeBytes < 64 * 1024 * 1024) {
      return const FlashResult(ok: false, message: '设备容量过小（需至少 64 MB）');
    }

    onProgress(const FlashProgress(FlashStage.partitioning, 0.05,
        detail: '创建 FreeDOS 引导盘（等待管理员授权，如弹出密码框请输入密码）…'));
    final code = await _runCancellableHelper(
      helper, config, cancelToken,
      ['freedos', device.device, fdAssets.$1, fdAssets.$2, fdAssets.$3,
       grubFd.$1, grubFd.$2],
      onStdout: (line) {
        final m = RegExp(r'^FREEDOS_STEP (\S+)$').firstMatch(line.trim());
        if (m != null) {
          final step = switch (m.group(1)) {
            'partition' => '分区（MBR + FAT32）',
            'format' => '格式化为 FAT32',
            'copy' => '复制 FreeDOS 内核与命令解释器',
            'bootsector' => '写入 FreeDOS 引导扇区（BPB 按实际几何修补）',
            'grub' => '写入 GRUB MBR（BIOS 链式引导）',
            _ => m.group(1),
          }!;
          onProgress(FlashProgress(FlashStage.writing, 0.1, detail: step));
        }
      },
      donePattern: RegExp(r'^FREEDOS_DONE rc=(\d+)$'),
    );
    if (code.cancelled) return _cancelled();
    if (code.authFailed) {
      return const FlashResult(ok: false, message: '管理员授权未完成，未写入任何内容');
    }
    if (code.rc != 0) {
      return FlashResult(
          ok: false, message: 'FreeDOS 创建失败（退出码 ${code.rc}），请重试或检查设备');
    }
    final layoutFailure = await _verifyStep(
      helper,
      config,
      cancelToken,
      ['verify-layout', device.device, 'mbr', 'fat32', '1'],
      RegExp(r'^LAYOUT_OK'),
      'FreeDOS 分区/文件系统校验',
    );
    if (layoutFailure != null) return layoutFailure;
    final grubFailure = await _verifyStep(
      helper,
      config,
      cancelToken,
      ['verify-grub', device.device, grubFd.$1, grubFd.$2],
      RegExp(r'^GRUB_OK'),
      'FreeDOS GRUB 引导代码校验',
    );
    if (grubFailure != null) return grubFailure;
    onProgress(const FlashProgress(FlashStage.finished, 1.0, detail: '完成'));
    return const FlashResult(
        ok: true,
        message: 'FreeDOS 引导盘制作完成（BIOS/Legacy 引导）');
  }

  static Future<int> _drainAndWait(Process proc, {void Function(String)? onLine}) async {
    final stderrDone = proc.stderr.drain<void>();
    await for (final line
        in proc.stdout.transform(const Utf8Decoder()).transform(const LineSplitter())) {
      onLine?.call(line);
    }
    await stderrDone;
    return proc.exitCode;
  }

  static bool _isHelperMountPath(String path, FlashEngineConfig config) =>
      config.allowedMountPrefixes.any(path.startsWith);

  static String _fmt(int bytes) {
    final gb = bytes / (1024 * 1024 * 1024);
    if (gb >= 1) return '${gb.toStringAsFixed(1)} GB';
    return '${(bytes / (1024 * 1024)).round()} MB';
  }
}
