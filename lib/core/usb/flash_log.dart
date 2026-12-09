import 'dart:io';

/// 写入过程的实时日志条目（对标 Rufus 的日志窗口，增强为结构化+可导出）。
class FlashLogEntry {
  final DateTime at;
  final String source; // helper.stdout / helper.stderr / app
  final String text;

  const FlashLogEntry(this.at, this.source, this.text);

  String format() =>
      '${at.toIso8601String()} [$source] $text';
}

/// 一次写入会话的实时日志缓冲区。
///
/// 与 CrashReporter（崩溃后 JSONL）互补：这里在写入过程中实时累积，
/// 供向导的日志窗口展示，结束后可单独导出或并入诊断包。
class FlashLog {
  static const int maxEntries = 2000;

  final List<FlashLogEntry> _entries = [];

  List<FlashLogEntry> get entries => List.unmodifiable(_entries);

  bool get isEmpty => _entries.isEmpty;

  void add(String source, String text) {
    if (text.trim().isEmpty) return;
    _entries.add(FlashLogEntry(DateTime.now(), source, text.trimRight()));
    if (_entries.length > maxEntries) {
      _entries.removeRange(0, _entries.length - maxEntries);
    }
  }

  void info(String text) => add('app', text);

  void clear() => _entries.clear();

  /// 纯文本导出（Rufus 的 Save log 等价物）。
  String toText() => _entries.map((e) => e.format()).join('\n');

  /// JSONL 导出（并入诊断包时可逐行解析）。
  String toJsonl() => _entries
      .map((e) =>
          '{"at":"${e.at.toIso8601String()}","source":"${e.source}","text":${_quote(e.text)}}')
      .join('\n');

  static String _quote(String s) {
    final buf = StringBuffer('"');
    for (final c in s.runes) {
      switch (c) {
        case 0x22:
          buf.write('\\"');
        case 0x5c:
          buf.write('\\\\');
        case 0x0a:
          buf.write('\\n');
        case 0x0d:
          buf.write('\\r');
        default:
          buf.writeCharCode(c);
      }
    }
    buf.write('"');
    return buf.toString();
  }

  /// 将日志写入指定文件（覆盖）。
  Future<File> saveTo(String path) =>
      File(path).writeAsString('${toText()}\n');
}
