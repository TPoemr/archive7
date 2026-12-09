import 'dart:io';

import 'package:path/path.dart' as p;

import '../state/app_paths.dart';

/// 定位随应用发布或系统安装的文本提取工具。
class BundledToolResolver {
  const BundledToolResolver._();

  static String? execute(
    String name, {
    List<String> resourceRoots = const [],
    bool includePath = true,
  }) {
    final executable = _find(
      name,
      resourceRoots: resourceRoots,
      includePath: includePath,
    );
    if (executable != null) return executable;
    if (Platform.isWindows && name == 'bsdtar') {
      return _find(
        'tar',
        resourceRoots: resourceRoots,
        includePath: includePath,
      );
    }
    return null;
  }

  static const archiveBackendCandidates = ['7zz', '7z', '7za', '7zr'];

  static String? executeAny(
    List<String> names, {
    List<String> resourceRoots = const [],
  }) {
    for (final includePath in [false, true]) {
      for (final name in names) {
        final executable = execute(
          name,
          resourceRoots: resourceRoots,
          includePath: includePath,
        );
        if (executable != null) return executable;
      }
    }
    return null;
  }

  static String? _find(
    String name, {
    required List<String> resourceRoots,
    required bool includePath,
  }) {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = <String>[
      for (final root in resourceRoots) ...[
        '$root/resources/tools/bin/$name',
        '$root/resources/tools/$name',
      ],
      '$exeDir/resources/tools/bin/$name',
      '$exeDir/resources/tools/$name',
      '${AppPaths.ensureDataDir()}/tools/rar/bin/$name',
      '${AppPaths.ensureDataDir()}/tools/optional/bin/$name',
      if (!Platform.isWindows && Directory.current.path.isNotEmpty)
        '${Directory.current.path}/.cache/ocr-prefix/usr/bin/$name',
      if (!Platform.isWindows && Directory.current.path.isNotEmpty)
        '${Directory.current.path}/.cache/catdoc-prefix/usr/bin/$name',
      if (!Platform.isWindows && Directory.current.path.isNotEmpty)
        '${Directory.current.path}/.cache/extra-prefix/usr/bin/$name',
    ];
    for (final rawCandidate in candidates) {
      final candidate = p.normalize(rawCandidate);
      if (File(candidate).existsSync()) return candidate;
      for (final executable in _executableNames(candidate)) {
        if (File(executable).existsSync()) return executable;
      }
    }
    if (includePath) {
      final path = Platform.environment['PATH'] ?? '';
      for (final dir in path.split(Platform.isWindows ? ';' : ':')) {
        if (dir.isEmpty) continue;
        final candidate = p.normalize('$dir${Platform.pathSeparator}$name');
        if (File(candidate).existsSync()) return candidate;
        for (final executable in _executableNames(candidate)) {
          if (File(executable).existsSync()) return executable;
        }
      }
    }
    return null;
  }

  static List<String> executableNames(
    String path, {
    required bool windows,
    String? pathExt,
  }) {
    if (!windows) return [path];
    final extensions =
        (pathExt == null || pathExt.isEmpty ? '.EXE;.CMD;.BAT;.COM' : pathExt)
            .split(';')
            .where((value) => value.isNotEmpty)
            .toList();
    if (extensions.any(
        (extension) => path.toLowerCase().endsWith(extension.toLowerCase()))) {
      return [path];
    }
    return [for (final extension in extensions) '$path$extension'];
  }

  static List<String> _executableNames(String path) => executableNames(
        path,
        windows: Platform.isWindows,
        pathExt: Platform.environment['PATHEXT'],
      );

  /// tessdata 目录：优先使用用户下载的语言包目录（可写），
  /// 再回退到随包/系统目录（兼容仍在用旧安装包的用户）。
  ///
  /// 注意 tesseract 的 `--tessdata-dir` 只接受单一目录，不能合并多个来源，
  /// 因此用户目录只要存在就整体优先：里面有什么语言就用什么语言。
  static String? get tessdataDir {
    final userDir = '${AppPaths.ensureDataDir()}/tessdata';
    // 用户目录只有在确实装了语言包时才优先；空目录不应遮蔽随包/系统目录，
    // 否则旧安装包里已有的语言会被「空的用户目录」挡住。
    if (Directory(userDir).existsSync()) {
      final hasPack = Directory(userDir)
          .listSync(followLinks: false)
          .any((e) => e is File && e.path.endsWith('.traineddata'));
      if (hasPack) return userDir;
    }
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final tesseract = execute('tesseract');
    final toolDir = tesseract == null ? null : p.dirname(tesseract);
    final candidates = <String>[
      '$exeDir/resources/tools/tessdata',
      if (toolDir != null) ...[
        p.join(toolDir, 'tessdata'),
        p.join(toolDir, '..', 'tessdata'),
      ],
      if (Platform.isWindows) r'C:\Program Files\Tesseract-OCR\tessdata',
      if (Platform.isWindows) r'C:\Program Files (x86)\Tesseract-OCR\tessdata',
      if (Directory.current.path.isNotEmpty)
        '${Directory.current.path}/.cache/ocr-prefix/usr/share/tessdata',
      '/usr/share/tessdata',
    ];
    for (final candidate in candidates) {
      if (Directory(candidate).existsSync()) return candidate;
    }
    return null;
  }

  static String? get toolLibraryDir {
    final directories = toolLibraryDirs();
    return directories.isEmpty ? null : directories.first;
  }

  static String? _libraryGroup(String? tool) {
    final name =
        tool?.toLowerCase().replaceFirst(RegExp(r'\.(?:exe|cmd|bat|com)$'), '');
    return switch (name) {
      'pdftotext' || 'pdftoppm' => 'poppler',
      'tesseract' => 'tesseract',
      'wimlib-imagex' => 'wimlib',
      'gcab' => 'gcab',
      'xorriso' => 'xorriso',
      _ => null,
    };
  }

  static List<String> toolLibraryDirs({String? tool}) {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final roots = <String>[
      p.join(exeDir, 'resources', 'tools', 'lib'),
      p.join(AppPaths.ensureDataDir(), 'tools', 'optional', 'lib'),
      if (!Platform.isWindows && Directory.current.path.isNotEmpty)
        p.join(Directory.current.path, '.cache', 'ocr-prefix', 'usr', 'lib'),
      if (!Platform.isWindows && Directory.current.path.isNotEmpty)
        p.join(Directory.current.path, '.cache', 'extra-prefix', 'usr', 'lib'),
    ];
    final group = _libraryGroup(tool);
    final directories = <String>{};
    for (final root in roots) {
      if (!Directory(root).existsSync()) continue;
      directories.add(root);
      if (group != null) {
        final grouped = Directory(p.join(root, group));
        if (grouped.existsSync()) directories.add(grouped.path);
      }
    }
    final executable = tool == null ? null : execute(tool);
    if (executable != null && group != null) {
      final sibling = Directory(
        p.normalize(p.join(p.dirname(executable), '..', 'lib', group)),
      );
      if (sibling.existsSync()) directories.add(sibling.path);
    }
    return directories.toList();
  }

  static Map<String, String> processEnvironment({String? tool}) {
    final env = {...Platform.environment};
    final data = tessdataDir;
    if (data != null) env['TESSDATA_PREFIX'] = data;
    final libs = toolLibraryDirs(tool: tool);
    if (libs.isNotEmpty) {
      if (Platform.isWindows) {
        final existing = _removeEnvironmentKey(env, 'PATH');
        final joined = libs.join(';');
        env['PATH'] =
            existing == null || existing.isEmpty ? joined : '$joined;$existing';
      } else {
        final existing = _removeEnvironmentKey(env, 'LD_LIBRARY_PATH');
        final joined = libs.join(':');
        env['LD_LIBRARY_PATH'] =
            existing == null || existing.isEmpty ? joined : '$joined:$existing';
      }
    }
    // The Windows xorriso build is an MSYS program. Without this, its runtime
    // rewrites native paths such as `C:\\archive.iso` into invalid mixed paths.
    if (Platform.isWindows && _libraryGroup(tool) == 'xorriso') {
      env['MSYS2_ARG_CONV_EXCL'] = '*';
    }
    final catdoc = catdocDataDir;
    if (catdoc != null) env['CATDOCLIB'] = catdoc;
    final antiword = antiwordDataDir;
    if (antiword != null) env['ANTIWORDHOME'] = antiword;
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final poppler = execute('pdftoppm');
    final popplerDir = poppler == null ? null : p.dirname(poppler);
    for (final candidate in [
      '$exeDir/resources/tools/share/poppler',
      '${AppPaths.ensureDataDir()}/tools/optional/share/poppler',
      if (popplerDir != null) p.join(popplerDir, '..', 'share', 'poppler'),
    ]) {
      if (Directory(candidate).existsSync()) {
        env['POPPLER_DATADIR'] = candidate;
        break;
      }
    }
    return env;
  }

  static String? _removeEnvironmentKey(
      Map<String, String> environment, String key) {
    final matching = environment.keys
        .where((existing) => existing.toUpperCase() == key.toUpperCase())
        .toList();
    if (matching.isEmpty) return null;
    String? value;
    for (final existing in matching) {
      value = environment.remove(existing) ?? value;
    }
    return value;
  }

  static String? get catdocDataDir {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    for (final candidate in [
      '$exeDir/resources/tools/share/catdoc',
      if (Directory.current.path.isNotEmpty)
        '${Directory.current.path}/.cache/catdoc-prefix/usr/share/catdoc',
      '/usr/share/catdoc',
    ]) {
      if (Directory(candidate).existsSync()) return candidate;
    }
    return null;
  }

  static String? get antiwordDataDir {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    for (final candidate in [
      '$exeDir/resources/tools/share/antiword',
      if (Directory.current.path.isNotEmpty)
        '${Directory.current.path}/.cache/catdoc-prefix/usr/share/antiword',
      '/usr/share/antiword',
    ]) {
      if (Directory(candidate).existsSync()) return candidate;
    }
    return null;
  }

  /// 当没有任何语言包时返回空字符串，调用方据此判断「OCR 未就绪」，
  /// 而不是把 `eng` 传给 tesseract 导致必然失败。
  static String preferredOcrLanguages() {
    final data = tessdataDir;
    if (data == null) return '';
    final hasChi = File('$data/chi_sim.traineddata').existsSync();
    final hasEng = File('$data/eng.traineddata').existsSync();
    if (hasChi && hasEng) return 'chi_sim+eng';
    if (hasChi) return 'chi_sim';
    if (hasEng) return 'eng';
    return '';
  }

  /// 扫描 tessdata 目录，返回真实安装的 OCR 语言代码（升序）。
  ///
  /// 只列 `.traineddata` 实际存在的语言，避免把未安装的语言传给 tesseract
  /// 导致整次识别失败。`osd` 是方向检测数据，不是语言，单独排除。
  static List<String> availableOcrLanguages() {
    final data = tessdataDir;
    if (data == null) return const [];
    final dir = Directory(data);
    if (!dir.existsSync()) return const [];
    final out = <String>[];
    for (final e in dir.listSync(followLinks: false)) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.last;
      if (!name.endsWith('.traineddata')) continue;
      final code = name.substring(0, name.length - '.traineddata'.length);
      if (code.isEmpty || code == 'osd') continue;
      out.add(code);
    }
    out.sort();
    return out;
  }

  /// 语言代码 → 中文显示名（未收录的按原代码显示）。
  static String ocrLanguageLabel(String code) => switch (code) {
        'chi_sim' => '简体中文',
        'chi_tra' => '繁体中文',
        'eng' => '英语',
        'jpn' => '日语',
        'kor' => '韩语',
        'rus' => '俄语',
        'deu' => '德语',
        'fra' => '法语',
        'spa' => '西班牙语',
        'ita' => '意大利语',
        'por' => '葡萄牙语',
        'ara' => '阿拉伯语',
        'hin' => '印地语',
        'tha' => '泰语',
        'vie' => '越南语',
        _ => code,
      };

  /// 把用户偏好解析成 tesseract 可用的 `-l` 参数。
  ///
  /// [requested] 为逗号/加号分隔的语言代码；只保留真实安装的部分。
  /// 全部不可用时回退到 [preferredOcrLanguages]；若仍无语言包则返回空字符串，
  /// 调用方应据此提示用户下载而不是执行 OCR。
  static String resolveOcrLanguages(String? requested) {
    final available = availableOcrLanguages();
    if (requested == null || requested.trim().isEmpty) {
      return preferredOcrLanguages();
    }
    final asked = requested
        .split(RegExp(r'[,+;]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (asked.isEmpty) return preferredOcrLanguages();
    final usable = <String>[];
    for (final code in asked) {
      final ok = available.contains(code);
      if (ok && !usable.contains(code)) usable.add(code);
    }
    if (usable.isEmpty) return preferredOcrLanguages();
    return usable.join('+');
  }
}
