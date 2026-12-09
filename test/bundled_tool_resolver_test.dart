import 'dart:io';

import 'package:archive7/core/search/bundled_tool_resolver.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('Windows tool names honor PATHEXT without duplicating extensions', () {
    expect(
      BundledToolResolver.executableNames(
        r'C:\tools\7za',
        windows: true,
        pathExt: '.COM;.EXE',
      ),
      [r'C:\tools\7za.COM', r'C:\tools\7za.EXE'],
    );
    expect(
      BundledToolResolver.executableNames(
        r'C:\tools\7za.exe',
        windows: true,
        pathExt: '.COM;.EXE',
      ),
      [r'C:\tools\7za.exe'],
    );
    expect(
      BundledToolResolver.executableNames(
        '/usr/bin/7zz',
        windows: false,
      ),
      ['/usr/bin/7zz'],
    );
  });

  test('archive engine discovers a bundled 7-Zip before system probes',
      () async {
    final root = await Directory.systemTemp.createTemp('a7_bundled_7z_');
    addTearDown(() async {
      if (root.existsSync()) await root.delete(recursive: true);
    });
    final name = Platform.isWindows ? '7za.exe' : '7za';
    final executable =
        File(p.join(root.path, 'resources', 'tools', 'bin', name))
          ..createSync(recursive: true)
          ..writeAsStringSync('bundled');
    final resolved = BundledToolResolver.execute(
      '7za',
      resourceRoots: [root.path],
      includePath: false,
    );
    expect(
      Platform.isWindows ? resolved!.toLowerCase() : resolved,
      Platform.isWindows ? executable.path.toLowerCase() : executable.path,
    );
    final engine = ProcessArchiveEngine(resourceRoots: [root.path]);
    expect(await engine.isAvailable(), isTrue);
    expect(engine.name.toLowerCase(), contains(name.toLowerCase()));
    expect(executable.existsSync(), isTrue);
  });

  test('tool environment injects only the selected DLL group', () async {
    final root = await Directory.systemTemp.createTemp('a7_tool_libs_');
    AppPaths.overrideDataDir = root.path;
    addTearDown(() async {
      AppPaths.overrideDataDir = null;
      if (root.existsSync()) await root.delete(recursive: true);
    });
    final tesseract = Directory(
      p.join(
          root.path, AppPaths.appId, 'tools', 'optional', 'lib', 'tesseract'),
    )..createSync(recursive: true);
    final poppler = Directory(
      p.join(root.path, AppPaths.appId, 'tools', 'optional', 'lib', 'poppler'),
    )..createSync(recursive: true);
    final environment =
        BundledToolResolver.processEnvironment(tool: 'tesseract');
    final key = Platform.isWindows ? 'PATH' : 'LD_LIBRARY_PATH';
    expect(environment[key], contains(tesseract.path));
    expect(environment[key], isNot(contains(poppler.path)));
  });

  test(
    'Windows bsdtar lookup accepts the built-in tar.exe fallback',
    () async {
      final executable = BundledToolResolver.execute('bsdtar');
      expect(executable, isNotNull);
      expect(
        executable!.toLowerCase(),
        anyOf(endsWith('bsdtar.exe'), endsWith('tar.exe')),
      );
    },
    skip: !Platform.isWindows,
  );
}
