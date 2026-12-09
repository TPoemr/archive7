import 'archive_engine.dart';
import 'ffi_archive_engine_stub.dart'
    if (dart.library.ffi) 'ffi_archive_engine.dart';

/// 平台相关的 FFI 引擎入口。
///
/// Web 端 `dart:ffi` 不可用，故通过条件导入回退到桩实现。
ArchiveEngine createFfiEngine() => FfiArchiveEngine();
