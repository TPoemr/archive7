cmake_minimum_required(VERSION 3.16)
project(archive7_arc_bridge C CXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_CXX_STANDARD 11)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# ---------------------------------------------------------------------------
# ARCHIVE 7 原生归档桥接层
#
# 双层后端：
#   1) 7-Zip 25.01 内核（native/7zcore）——加密、分卷、7z/zip 写入、条目级读取
#   2) libarchive（native/third_party/libarchive）——通用格式读取
#
# 说明：libarchive 的 7z 写入器在 musl 下存在越界读缺陷（设备实测崩溃），
# 因此 7z 写入一律交给 7-Zip 内核；libarchive 只承担读取与 zip/tar 写入。
# ---------------------------------------------------------------------------

set(LIBARCHIVE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/third_party/libarchive/libarchive")
set(GEN_DIR "${CMAKE_CURRENT_SOURCE_DIR}/generated")
set(7ZCORE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/7zcore")

# 7-Zip 内核（OBJECT 库）：提供加密/分卷/写入能力。
#
# 默认开启。此前的悬空指针崩溃已定位并修复：
#   1) 写入路径改为 UpdateArchive()（与 7zz 命令行同源），不再手写
#      IOutArchive::UpdateItems；
#   2) 传给 7-Zip 的 COM 回调必须堆分配（handler 会 AddRef/Release 并
#      delete 之），栈对象会在 Open/Extract 返回时被释放 → SIGSEGV；
#   3) 7-Zip 25.01 的 7z 处理器不再实现 IInArchiveGetStream，条目级读取
#      改为「按索引 Extract 到内存流」。
# 设备验证：native/probe/p1b、p1c、p2 三支探针在 2in1 模拟器上全绿。
option(A7_WITH_7ZCORE "启用 7-Zip 内核后端" ON)
if(A7_WITH_7ZCORE AND EXISTS "${7ZCORE_DIR}/7z_sources.cmake")
  add_subdirectory(7zcore)
  message(STATUS "ARCHIVE7: 启用 7-Zip 内核后端（实验）")
else()
  set(A7_WITH_7ZCORE OFF)
  message(STATUS "ARCHIVE7: 7-Zip 内核后端未启用（默认）")
endif()

if(EXISTS "${LIBARCHIVE_DIR}/archive.h")
  message(STATUS "ARCHIVE7: 检测到 libarchive 源码，启用读取后端")

  file(GLOB LA_SOURCES "${LIBARCHIVE_DIR}/*.c")
  list(FILTER LA_SOURCES EXCLUDE REGEX "archive_(check|read_disk|write_disk|acl_platform)\\.c$")
  list(FILTER LA_SOURCES EXCLUDE REGEX "archive_(read_disk_windows|write_disk_windows)\\.c$")
  # PPMd8 与 7-Zip 内核的 C/Ppmd8.c 同名符号冲突（C 链接）。
  # 保留 libarchive 的实现（zip 的 PPMd 需要），编译时加 la_ 前缀隔离。

  set(A7_SOURCES ${LA_SOURCES} 7z_bridge.c)
  if(A7_WITH_7ZCORE)
    list(APPEND A7_SOURCES 7zcore/glue/a7_7zcore_glue.cpp)
  endif()

  # 与 7-Zip 内核的 C/Ppmd8.c 符号隔离：仅对 libarchive 该文件重命名
  set(A7_PPMD8_RENAMES
    "Ppmd8_Alloc=la_Ppmd8_Alloc"
    "Ppmd8_Construct=la_Ppmd8_Construct"
    "Ppmd8_DecodeSymbol=la_Ppmd8_DecodeSymbol"
    "Ppmd8_EncodeSymbol=la_Ppmd8_EncodeSymbol"
    "Ppmd8_Flush_RangeEnc=la_Ppmd8_Flush_RangeEnc"
    "Ppmd8_Free=la_Ppmd8_Free"
    "Ppmd8_Init=la_Ppmd8_Init"
    "Ppmd8_Init_RangeDec=la_Ppmd8_Init_RangeDec"
    "Ppmd8_MakeEscFreq=la_Ppmd8_MakeEscFreq"
    "Ppmd8_RangeDec_Init=la_Ppmd8_RangeDec_Init"
    "Ppmd8_Update1=la_Ppmd8_Update1"
    "Ppmd8_Update1_0=la_Ppmd8_Update1_0"
    "Ppmd8_Update2=la_Ppmd8_Update2"
    "Ppmd8_UpdateModel=la_Ppmd8_UpdateModel"
  )
  set_source_files_properties("${LIBARCHIVE_DIR}/archive_ppmd8.c"
    PROPERTIES COMPILE_DEFINITIONS "${A7_PPMD8_RENAMES}")

  add_library(7zbridge SHARED ${A7_SOURCES})

  target_include_directories(7zbridge PRIVATE
    "${LIBARCHIVE_DIR}"
    "${GEN_DIR}"
    "${CMAKE_CURRENT_SOURCE_DIR}"
  )

  target_compile_definitions(7zbridge PRIVATE
    HAVE_CONFIG_H=1
    __LIBARCHIVE_BUILD=1
    _LARGEFILE_SOURCE=1
    _FILE_OFFSET_BITS=64
  )

  # libarchive 源文件不主动 include config.h（依赖构建系统预置），故强制首行包含。
  target_compile_options(7zbridge PRIVATE
    "-include" "${GEN_DIR}/config.h"
    -fexceptions
    -fno-stack-protector
    -fno-rtti
    -Wno-unused-parameter
  )

  if(A7_WITH_7ZCORE)
    target_compile_definitions(7zbridge PRIVATE A7_HAVE_7ZCORE=1)
    # 静态链接 C++ 运行库：设备镜像上并没有 libc++_shared.so，
    # 动态依赖会导致 __cxa_throw / __gxx_personality_v0 解析为 NULL，
    # 7-Zip 一抛异常即崩溃。静态化后库自包含，无运行时库依赖。
    target_link_options(7zbridge PRIVATE -static-libstdc++)
    # 链接期强校验：任何未定义符号都直接暴露，避免运行期惰性绑定崩溃
    target_link_options(7zbridge PRIVATE -Wl,--no-undefined)
    target_link_options(7zbridge PRIVATE -Wl,-z,now)
    # 7zcore 是 OBJECT 库：所有对象直接进入 .so，静态注册表得以保留。
    target_link_libraries(7zbridge PRIVATE 7zcore)
  endif()

  find_package(ZLIB)
  if(ZLIB_FOUND)
    target_link_libraries(7zbridge PRIVATE ZLIB::ZLIB)
  endif()

  find_package(BZip2)
  if(BZIP2_FOUND)
    target_link_libraries(7zbridge PRIVATE BZip2::BZip2)
  endif()

  find_package(Threads)
  if(Threads_FOUND)
    target_link_libraries(7zbridge PRIVATE Threads::Threads)
  endif()
else()
  message(WARNING "ARCHIVE7: 未找到 libarchive 源码，仅构建桩实现（降级模式）")
  add_library(7zbridge SHARED 7z_bridge.c)
  target_include_directories(7zbridge PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
endif()

# 产物输出到 ohos/libs/<arch>，供 Flutter 打包
set_target_properties(7zbridge PROPERTIES
  OUTPUT_NAME "7zbridge"
  C_VISIBILITY_PRESET default
)
if(DEFINED OHOS_ARCH)
  set_target_properties(7zbridge PROPERTIES
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/../ohos/libs/${OHOS_ARCH}"
  )
else()
  set_target_properties(7zbridge PROPERTIES
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/build/out"
  )
endif()

# ---------------------------------------------------------------------------
# 可选：设备验证探针（-DA7_BUILD_PROBE=ON）
#
# 编译为独立可执行文件并链接 lib7zbridge.so，用于在真机/模拟器上
# 直接验证 C ABI 行为，不依赖 Flutter 层。推送到设备后：
#   LD_LIBRARY_PATH=/data/local/tmp ./a7_p1a_probe
# ---------------------------------------------------------------------------
option(A7_BUILD_PROBE "构建设备侧 ABI 验证探针" OFF)
if(A7_BUILD_PROBE)
  # P1-A：libarchive 读取路径（不依赖 7-Zip 内核）
  add_executable(a7_p1a_probe probe/p1a_probe.c)
  target_link_libraries(a7_p1a_probe PRIVATE 7zbridge)
  target_link_options(a7_p1a_probe PRIVATE -no-pie)
  set_target_properties(a7_p1a_probe PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/build/probe/${OHOS_ARCH}"
  )

  # P2：桥接层 a7_arc_create 的 7z 路由
  add_executable(a7_p2_probe probe/p2_probe.c)
  target_link_libraries(a7_p2_probe PRIVATE 7zbridge)
  target_link_options(a7_p2_probe PRIVATE -no-pie)
  set_target_properties(a7_p2_probe PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/build/probe/${OHOS_ARCH}"
  )

  # P1-B/P1-C：7-Zip 内核的写/读路径，仅在内核启用时构建
  if(A7_WITH_7ZCORE)
    foreach(p p1b p1c)
      add_executable(a7_${p}_probe probe/${p}_probe.c)
      target_link_libraries(a7_${p}_probe PRIVATE 7zbridge)
      target_link_options(a7_${p}_probe PRIVATE -no-pie)
      set_target_properties(a7_${p}_probe PROPERTIES
        RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/build/probe/${OHOS_ARCH}"
      )
    endforeach()
  endif()
endif()
