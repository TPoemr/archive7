# ARCHIVE 7 — 7-Zip UI/Common 层源清单（UpdateArchive / CCodecs 路径）
#
# 与 7z_sources.cmake 的区别：
#   7z_sources.cmake 只含归档内核（不含 UI 层），格式注册走 Archive/ArchiveExports.cpp，
#   桥接层自己实现 IInArchive / IOutArchive 的回调与流。
#   本文件加入 UI/Common 的 Update / OpenArchive / LoadCodecs，使桥接层可以直接调用
#   与 7zz 命令行同源的 UpdateArchive()，从而避开手写 UpdateItems 触发的不稳定路径。
#
# 注意：ArchiveExports.cpp 与 LoadCodecs.cpp 各自定义 RegisterArc()/g_NumArcs，
# 同时链接会产生重复符号，故启用本清单时必须从内核清单中移除 ArchiveExports.cpp。

set(A7_7Z_UI_SOURCES
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/ArchiveExtractCallback.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/ArchiveOpenCallback.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/DefaultName.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/EnumDirItems.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/ExtractingFilePath.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/LoadCodecs.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/HashCalc.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/OpenArchive.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/PropIDUtils.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/SetProperties.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/SortUtils.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/TempFiles.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/Update.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/UpdateAction.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/UpdateCallback.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/UpdatePair.cpp"
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/UI/Common/UpdateProduce.cpp"
  # COpenCallbackImp（OpenArchive.cpp::Open2 使用）与它依赖的模块路径/动态库工具
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/Windows/DLL.cpp"
)
