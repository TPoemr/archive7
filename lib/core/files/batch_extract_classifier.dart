import 'package:path/path.dart' as p;

import '../../engine/archive_format_capabilities.dart';

/// 批量解压的分类规则。分类只看文件名扩展名，不读取内容猜测类型。
class BatchExtractClassifier {
  const BatchExtractClassifier._();

  static const images = '图片';
  static const videos = '视频';
  static const audio = '音频';
  static const documents = '文档';
  static const code = '代码';
  static const archives = '归档';
  static const other = '其他';

  static const List<String> categoryOrder = [
    images,
    videos,
    audio,
    documents,
    code,
    archives,
    other,
  ];

  static String categoryFor(String path) {
    final name = p.basename(path).toLowerCase();
    final ext = p.extension(name).replaceFirst('.', '');
    if (ArchiveFormatCapabilities.isArchiveExtension(ext) ||
        ArchiveFormatCapabilities.isArchivePath(name)) {
      return archives;
    }
    if (_images.contains(ext)) return images;
    if (_videos.contains(ext)) return videos;
    if (_audio.contains(ext)) return audio;
    if (_documents.contains(ext)) return documents;
    if (_code.contains(ext)) return code;
    return other;
  }

  static const Set<String> _images = {
    'jpg',
    'jpeg',
    'png',
    'gif',
    'bmp',
    'webp',
    'heic',
    'heif',
    'tif',
    'tiff',
    'svg',
    'psd',
    'raw',
  };

  static const Set<String> _videos = {
    'mp4',
    'mkv',
    'mov',
    'avi',
    'webm',
    'm4v',
    'flv',
    'wmv',
    'mpeg',
    'mpg',
    'ts',
    'm2ts',
  };

  static const Set<String> _audio = {
    'mp3',
    'm4a',
    'aac',
    'flac',
    'ogg',
    'opus',
    'wav',
    'wma',
    'ape',
    'alac',
  };

  static const Set<String> _documents = {
    'pdf',
    'doc',
    'docx',
    'xls',
    'xlsx',
    'ppt',
    'pptx',
    'odt',
    'ods',
    'odp',
    'rtf',
    'txt',
    'md',
    'csv',
    'epub',
  };

  static const Set<String> _code = {
    'dart',
    'js',
    'ts',
    'c',
    'h',
    'cc',
    'cpp',
    'cxx',
    'py',
    'sh',
    'bash',
    'zsh',
    'html',
    'css',
    'scss',
    'json',
    'xml',
    'yaml',
    'yml',
    'toml',
    'java',
    'go',
    'rs',
    'php',
    'sql',
  };
}
