import 'archive_engine.dart';
import 'process_archive_engine_stub.dart'
    if (dart.library.io) 'process_archive_engine.dart';

/// 创建进程引擎（桌面可用，Web 端为桩实现）。
ArchiveEngine createProcessEngine() => ProcessArchiveEngine();
