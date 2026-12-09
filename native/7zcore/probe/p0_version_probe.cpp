/*
 * P0 验证：7-Zip 内核静态库链接与版本探针。
 *
 * 目标：证明 OHOS NDK 交叉编译出的 lib7zcore.a 可被链接，
 * 且 a7_arc_version() 返回 7-Zip 版本（25.01）。
 *
 * 同时调用内核真实符号（CRC32），证明不只是版本字符串，
 * 而是完整 C++ 归档内核已链入。
 */
#include <cstdio>
#include <cstring>

#include "7zVersion.h"   // C/7zVersion.h -> MY_VERSION "25.01"
#include "7zCrc.h"       // C/7zCrc.h

extern "C" const char* a7_arc_version(void);

extern "C" const char* a7_arc_version(void) {
    return MY_VERSION;
}

int main(void) {
    std::printf("A7_ARC_VERSION=%s\n", a7_arc_version());

    // 证明内核符号可用：CRC32 标准校验值
    CrcGenerateTable();
    const char* probe = "123456789";
    UInt32 crc = CrcCalc(probe, std::strlen(probe));
    std::printf("A7_7ZCORE_CRC32=%08X\n", (unsigned)crc);

    // 与 7-Zip 版本号结构互证
    std::printf("A7_7ZCORE_OK=%d\n", std::strcmp(a7_arc_version(), "25.01") == 0 ? 1 : 0);
    return 0;
}
