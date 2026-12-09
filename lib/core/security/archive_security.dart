import 'dart:convert';
import 'dart:io';

import '../../engine/archive_engine.dart';
import '../../engine/archive_service.dart';

enum SecuritySeverity { info, warning, danger }

class ArchiveSecurityFinding {
  final String label;
  final String detail;
  final SecuritySeverity severity;

  const ArchiveSecurityFinding(
    this.label,
    this.detail, {
    this.severity = SecuritySeverity.info,
  });
}

class ArchiveSecurityResult {
  final List<ArchiveSecurityFinding> findings;
  final bool encrypted;
  final bool antivirusAvailable;

  const ArchiveSecurityResult({
    required this.findings,
    required this.encrypted,
    required this.antivirusAvailable,
  });

  bool get blocking =>
      findings.any((f) => f.severity == SecuritySeverity.danger);
  int get warningCount =>
      findings.where((f) => f.severity != SecuritySeverity.info).length;
}

/// 归档安全检查。
///
/// 路径与压缩比检查始终执行；发现 `clamscan` 时还会调用真实病毒库扫描。
/// 无杀毒引擎时会明确标注“未执行病毒扫描”，不会把未知当成安全。
class ArchiveSecurityScanner {
  const ArchiveSecurityScanner();

  static const _dangerous = {
    'exe',
    'dll',
    'scr',
    'com',
    'msi',
    'bat',
    'cmd',
    'ps1',
    'vbs',
    'vbe',
    'js',
    'jse',
    'wsf',
    'jar',
    'sh',
    'app',
    'lnk',
    'hta',
  };

  Future<ArchiveSecurityResult> scan(
    ArchiveService service,
    String archivePath, {
    String? password,
  }) async {
    final integrity = await service.test(archivePath, password: password);
    final query =
        await service.listInsideChecked(archivePath, password: password);
    ArchiveQuery<List<ArchiveEntry>>? withoutPassword;
    if (password != null && password.isNotEmpty) {
      withoutPassword = await service.listInsideChecked(archivePath);
    }
    final findings = <ArchiveSecurityFinding>[];
    final error = '${query.error ?? ''} ${integrity.message}'.toLowerCase();
    final encrypted = (withoutPassword?.failed ?? false) ||
        (!integrity.success &&
            (error.contains('password') ||
                error.contains('encrypted') ||
                error.contains('加密')));

    if (query.failed) {
      findings.add(ArchiveSecurityFinding(
        '归档结构读取',
        encrypted ? '归档已加密，目录内容在输入密码前不可见' : query.error!,
        severity:
            encrypted ? SecuritySeverity.warning : SecuritySeverity.danger,
      ));
    }

    final files =
        query.data.where((e) => !e.isDirectory).toList(growable: false);
    if (files.isNotEmpty) {
      final escaping = files.where((e) =>
          e.path.startsWith('/') ||
          e.path.contains('../') ||
          e.path.contains('..\\'));
      findings.add(ArchiveSecurityFinding(
        '路径穿越（Zip Slip）',
        escaping.isEmpty ? '未发现越界路径' : '${escaping.length} 个条目可能写出目标目录',
        severity:
            escaping.isEmpty ? SecuritySeverity.info : SecuritySeverity.danger,
      ));

      final totalBytes = files.fold<int>(0, (s, e) => s + e.size);
      final packedBytes = files.fold<int>(
          0, (s, e) => s + (e.packedSize > 0 ? e.packedSize : e.size));
      final bomb = totalBytes > 1024 * 1024 * 1024 &&
          packedBytes > 0 &&
          totalBytes / packedBytes > 1000;
      findings.add(ArchiveSecurityFinding(
        '压缩炸弹',
        bomb
            ? '解压后体积 ${_fmt(totalBytes)}，压缩比超过 1000:1'
            : '总大小 ${_fmt(totalBytes)}，压缩比处于合理范围',
        severity: bomb ? SecuritySeverity.danger : SecuritySeverity.info,
      ));

      final dangerous = files.where((e) => _dangerous.contains(_ext(e.name)));
      findings.add(ArchiveSecurityFinding(
        '可执行文件与脚本',
        dangerous.isEmpty
            ? '未发现高风险扩展名'
            : '发现 ${dangerous.length} 个，如 ${dangerous.first.name}',
        severity: dangerous.isEmpty
            ? SecuritySeverity.info
            : SecuritySeverity.warning,
      ));

      var magicHits = 0;
      for (final entry in dangerous.take(20)) {
        final head = await service.readInside(
          archivePath,
          entry.path,
          maxBytes: 16,
          password: password,
        );
        if (_looksExecutable(head)) magicHits++;
      }
      findings.add(ArchiveSecurityFinding(
        '可执行文件签名',
        magicHits > 0
            ? '$magicHits 个文件包含 PE/ELF/Mach-O 或脚本解释器签名'
            : '未在检查的条目头中发现可执行文件签名',
        severity:
            magicHits > 0 ? SecuritySeverity.danger : SecuritySeverity.info,
      ));
    }

    final clam = await _runClamAv(archivePath, password: password);
    findings.add(ArchiveSecurityFinding(
      '病毒扫描',
      clam.message,
      severity: clam.infected
          ? SecuritySeverity.danger
          : (clam.available ? SecuritySeverity.info : SecuritySeverity.warning),
    ));

    return ArchiveSecurityResult(
      findings: findings,
      encrypted: encrypted,
      antivirusAvailable: clam.available,
    );
  }

  static String _ext(String name) {
    final lower = name.toLowerCase();
    final dot = lower.lastIndexOf('.');
    return dot >= 0 ? lower.substring(dot + 1) : '';
  }

  static bool _looksExecutable(List<int> bytes) {
    if (bytes.length >= 2 && bytes[0] == 0x23 && bytes[1] == 0x21) {
      return true;
    }
    if (bytes.length >= 2 && bytes[0] == 0x4D && bytes[1] == 0x5A) {
      return true;
    }
    if (bytes.length >= 4 &&
        bytes[0] == 0x7F &&
        bytes[1] == 0x45 &&
        bytes[2] == 0x4C &&
        bytes[3] == 0x46) {
      return true;
    }
    if (bytes.length >= 4) {
      final magic =
          (bytes[0] << 24) | (bytes[1] << 16) | (bytes[2] << 8) | bytes[3];
      if (magic == 0xFEEDFACE || magic == 0xFEEDFACF || magic == 0xCAFEBABE) {
        return true;
      }
    }
    return false;
  }

  Future<({bool available, bool infected, String message})> _runClamAv(
    String archivePath, {
    String? password,
  }) async {
    // 安全约束：绝不把归档密码拼进子进程命令行（ps / /proc/<pid>/cmdline 可见）。
    // ClamAV 的 clamscan 只支持 --archive-password= 明文传参，因此有密码时
    // 如实报告限制，不执行扫描——好过为了扫描功能泄露用户密码。
    if (password != null && password.isNotEmpty) {
      return (
        available: true,
        infected: false,
        message: '加密归档未扫描：clamscan 只能从命令行接收密码，'
            '为保护密码不被同机其它进程读取，已跳过。'
            '请先手动解密后再扫描明文文件。',
      );
    }
    try {
      final proc = await Process.start(
        'clamscan',
        [
          '--no-summary',
          '--stdout',
          archivePath,
        ],
      );
      final out = StringBuffer();
      final err = StringBuffer();
      final outDone = proc.stdout
          .transform(utf8.decoder)
          .listen(out.write)
          .asFuture<void>();
      final errDone = proc.stderr
          .transform(utf8.decoder)
          .listen(err.write)
          .asFuture<void>();
      final code = await proc.exitCode.timeout(
        const Duration(seconds: 45),
        onTimeout: () {
          proc.kill();
          return -1;
        },
      );
      await Future.wait([outDone, errDone]);
      if (code == 0) {
        return (
          available: true,
          infected: false,
          message: 'ClamAV 扫描完成，未发现已知恶意特征'
        );
      }
      if (code == 1) {
        return (
          available: true,
          infected: true,
          message: 'ClamAV 发现恶意内容：${_firstLine(out.toString())}'
        );
      }
      return (
        available: false,
        infected: false,
        message: code == -1
            ? 'ClamAV 扫描超时，未完成病毒检测'
            : 'ClamAV 不可用或病毒库错误：${_firstLine(err.toString())}'
      );
    } catch (_) {
      return (
        available: false,
        infected: false,
        message: '未安装 ClamAV，已执行结构与签名检查但未执行病毒库扫描'
      );
    }
  }

  static String _firstLine(String s) {
    final line = const LineSplitter().convert(s).firstWhere(
          (e) => e.trim().isNotEmpty,
          orElse: () => '',
        );
    return line.length > 180 ? line.substring(0, 180) : line;
  }

  static String _fmt(int bytes) {
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }
}
