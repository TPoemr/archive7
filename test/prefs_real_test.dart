import 'dart:io';

import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// 真实落盘验证（Linux）。
///
/// 数据目录指向临时目录：既验证「真的写进磁盘文件」，
/// 又不会与正在运行的应用 / 其他测试抢同一份 settings.json。
void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('a7_prefs_');
    AppPaths.overrideDataDir = tmp.path;
  });

  tearDown(() async {
    AppPaths.overrideDataDir = null;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('写入后落盘，重开可读回', () async {
    final p = PreferencesService.open();
    await p.setBool(PreferencesService.kIsDark, false);
    await p.setDouble(PreferencesService.kTextScale, 1.1);
    await p.setString(PreferencesService.kAccent, 'emerald');
    await Future<void>.delayed(const Duration(milliseconds: 400));

    final f = File(AppPaths.settingsFile());
    // ignore: avoid_print
    print('FILE ${f.path} exists=${f.existsSync()}');
    expect(f.existsSync(), isTrue, reason: '设置必须真的落盘');
    // ignore: avoid_print
    print('CONTENT ${f.readAsStringSync()}');

    final p2 = PreferencesService.open();
    expect(p2.getBool(PreferencesService.kIsDark), isFalse);
    expect(p2.getDouble(PreferencesService.kTextScale), 1.1);
    expect(p2.getString(PreferencesService.kAccent), 'emerald');
  });

  test('memory 存储不触碰真实设置文件', () async {
    final before = File(AppPaths.settingsFile()).existsSync()
        ? File(AppPaths.settingsFile()).readAsStringSync()
        : null;
    final prefs = PreferencesService.memory();
    await prefs.setString(PreferencesService.kSyncCenter, 'memory-only');
    prefs.flushNow();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final after = File(AppPaths.settingsFile()).existsSync()
        ? File(AppPaths.settingsFile()).readAsStringSync()
        : null;
    expect(after, before);
    expect(prefs.getString(PreferencesService.kSyncCenter), 'memory-only');
  });

  test('默认压缩级别等偏好也能落盘读回', () async {
    final p = PreferencesService.open();
    await p.setString(PreferencesService.kDefaultLevel, '9');
    await Future<void>.delayed(const Duration(milliseconds: 300));

    final p2 = PreferencesService.open();
    expect(p2.getString(PreferencesService.kDefaultLevel), '9');
  });
}
