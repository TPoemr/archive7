import 'archive_engine.dart';
import 'pure_dart_archive_engine_stub.dart'
    if (dart.library.io) 'pure_dart_archive_engine.dart';

/// 创建纯 Dart 引擎。
ArchiveEngine createPureDartEngine() => PureDartArchiveEngine();
