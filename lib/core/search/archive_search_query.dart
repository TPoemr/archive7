import '../../engine/archive_engine.dart';

/// 跨归档搜索条件。
///
/// 单独建模，确保向导里的关键词、文件类型和最小大小都会真正参与过滤，
/// 而不是只在界面展示。
class ArchiveSearchQuery {
  final String keyword;
  final String type;
  final int minBytes;

  const ArchiveSearchQuery({
    this.keyword = '',
    this.type = '所有类型',
    this.minBytes = 0,
  });

  static const Map<String, Set<String>> _extensions = {
    '图像': {'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'tif', 'tiff', 'svg'},
    '文档': {
      'pdf',
      'doc',
      'docx',
      'xls',
      'xlsx',
      'ppt',
      'pptx',
      'txt',
      'md',
      'rtf'
    },
    '视频': {'mp4', 'mkv', 'mov', 'avi', 'webm', 'm4v', 'flv', 'wmv'},
    '源代码': {
      'dart',
      'js',
      'ts',
      'tsx',
      'jsx',
      'py',
      'go',
      'rs',
      'java',
      'kt',
      'c',
      'cc',
      'cpp',
      'h',
      'hpp',
      'cs',
      'swift',
      'sh',
      'json',
      'yaml',
      'yml',
      'toml',
      'xml',
      'html',
      'css',
    },
  };

  bool matches(ArchiveEntry entry) {
    if (entry.isDirectory) return false;
    if (minBytes > 0 && entry.size < minBytes) return false;

    final name = entry.name.toLowerCase();
    final slash = name.lastIndexOf('.');
    final ext = slash >= 0 ? name.substring(slash + 1) : '';
    final allowed = _extensions[type];
    if (allowed != null && !allowed.contains(ext)) return false;

    final kw = keyword.trim().toLowerCase();
    return kw.isEmpty || name.contains(kw);
  }

  /// 只应用类型/大小过滤，不要求关键词命中条目名。
  ///
  /// 全文搜索命中正文时，条目名本来就不包含关键词；如果复用
  /// [matches] 会先把这些真实命中过滤掉。
  bool matchesFilters(ArchiveEntry entry) {
    if (entry.isDirectory) return false;
    if (minBytes > 0 && entry.size < minBytes) return false;
    final name = entry.name.toLowerCase();
    final slash = name.lastIndexOf('.');
    final ext = slash >= 0 ? name.substring(slash + 1) : '';
    final allowed = _extensions[type];
    return allowed == null || allowed.contains(ext);
  }
}
