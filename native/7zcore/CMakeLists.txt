# ARCHIVE 7 — 7-Zip 25.01 内核静态库（OHOS NDK 交叉编译）
#
# 以 7-Zip Alone2/makefile.gcc 的对象清单为蓝本，把完整 7-Zip 归档内核
# 编译为静态库 lib7zcore.a，供 lib7zbridge.so 链接，替代 libarchive 后端。
#
# 用法：
#   cmake -S . -B build/ohos_arm64 -DCMAKE_TOOLCHAIN_FILE=$NDK/build/cmake/ohos.toolchain.cmake -DOHOS_ARCH=arm64-v8a
#   cmake --build build/ohos_arm64
#
cmake_minimum_required(VERSION 3.16)
project(archive7_7zcore C CXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 11)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

set(SRC7Z "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip")
set(CPP7Z "${SRC7Z}/CPP/7zip")
set(C7Z "${SRC7Z}/C")

# 从预生成的源文件清单读取（由 tool/extract_7z_sources.py 从 makefile 解析）
set(SOURCES_FILE "${CMAKE_CURRENT_SOURCE_DIR}/7z_sources.cmake")
if(NOT EXISTS "${SOURCES_FILE}")
  message(FATAL_ERROR "Missing ${SOURCES_FILE}; run tool/extract_7z_sources.py first")
endif()
include("${SOURCES_FILE}")

# UI/Common 层（UpdateArchive / CCodecs / CArchiveLink）。
# 与 ArchiveExports.cpp 的 RegisterArc 定义冲突，故先剔除后者。
include("${CMAKE_CURRENT_SOURCE_DIR}/7z_ui_sources.cmake")
list(REMOVE_ITEM A7_7Z_SOURCES
  "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/7zip/CPP/7zip/Archive/ArchiveExports.cpp")

# OBJECT 库：所有目标文件直接进入最终 .so。
# 7-Zip 的格式注册靠静态初始化，静态库+普通链接会把注册表丢掉，
# whole-archive 又会拖入未使用的对象，故用 OBJECT。
add_library(7zcore OBJECT ${A7_7Z_SOURCES} ${A7_7Z_UI_SOURCES})

target_include_directories(7zcore PUBLIC
  "${SRC7Z}/CPP"
  "${SRC7Z}/C"
  "${CPP7Z}"
  "${CPP7Z}/Common"
  "${CPP7Z}/UI"
  "${CPP7Z}/UI/Common"
  "${CPP7Z}/../Common"
)

# 7-Zip 平台适配宏
target_compile_definitions(7zcore PUBLIC
  Z7_OHOS=1
  Z7_PROG_VARIANT_A=1
  _REENTRANT
  _FILE_OFFSET_BITS=64
  _LARGEFILE_SOURCE
  NDEBUG
)

target_compile_options(7zcore PRIVATE
  -fPIC
  -fno-stack-protector
  -fno-rtti
  -Wno-unused-parameter
  -Wno-unused-function
  -Wno-sign-compare
)

# OHOS NDK 的 libc++ 通过 CMAKE_CXX_FLAGS 自动链接
find_package(Threads)
if(Threads_FOUND)
  target_link_libraries(7zcore PUBLIC Threads::Threads)
endif()

message(STATUS "ARCHIVE7 7zcore: ${CMAKE_CXX_COMPILER_ID} ${CMAKE_CXX_COMPILER_VERSION}")
message(STATUS "ARCHIVE7 7zcore sources: ${A7_7Z_SOURCE_COUNT}")

set_target_properties(7zcore PROPERTIES
  OUTPUT_NAME "7zcore"
  ARCHIVE_OUTPUT_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/build/${OHOS_ARCH}/lib"
)
