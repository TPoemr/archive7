/*
 * ARCHIVE 7 — libarchive 最小配置（Linux / musl / glibc 通用）
 *
 * 手写而非由 configure 生成，目的是规避 CMake 逐函数探测的漫长耗时。
 * 覆盖：Linux（glibc/musl，含 OpenHarmony musl）、Android。
 *
 * 未定义的功能宏只会让对应特性降级，不影响编译与核心归档能力。
 */
#ifndef ARCHIVE7_CONFIG_H_INCLUDED
#define ARCHIVE7_CONFIG_H_INCLUDED

/* libarchive 内部头文件要求此宏，表示 config.h 已包含 */
#ifndef __LIBARCHIVE_CONFIG_H_INCLUDED
#define __LIBARCHIVE_CONFIG_H_INCLUDED
#endif

/* ── 头文件可用性 ─────────────────────────────────────────── */
#define HAVE_STDINT_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRING_H 1
#define HAVE_STRINGS_H 1
#define HAVE_UNISTD_H 1
#define HAVE_WCHAR_H 1
#define HAVE_WCSCPY 1
#define HAVE_WCSLEN 1
#define HAVE_SYS_STAT_H 1
#define HAVE_SYS_STATVFS_H 1
#define HAVE_STATVFS 1
#define HAVE_FSTATVFS 1
#define HAVE_STATFS 1
#define HAVE_FSTATFS 1
#define HAVE_SYS_TYPES_H 1
#define HAVE_SYS_TIME_H 1
#define HAVE_SYS_WAIT_H 1
#define HAVE_FCNTL_H 1
#define HAVE_LIMITS_H 1
#define HAVE_STDARG_H 1
#define HAVE_TIME_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_STDINT_H 1
#define HAVE_DIRENT_H 1
#define HAVE_ERRNO_H 1
#define HAVE_CTYPE_H 1
#define HAVE_SIGNAL_H 1
#define HAVE_LOCALE_H 1
#define HAVE_SETJMP_H 1
#define HAVE_STDLIB_H 1
#define HAVE_MATH_H 1
#define HAVE_PTHREAD_H 1
#define HAVE_SPAWN_H 1
#define HAVE_GRP_H 1
#define HAVE_PWD_H 1
#define HAVE_ICONV_H 1

/* ── 类型尺寸 ─────────────────────────────────────────────── */
#define SIZEOF_INT 4
#define SIZEOF_LONG 8
#define SIZEOF_LONG_LONG 8
#define SIZEOF_SHORT 2
#define SIZEOF_WCHAR_T 4
#define SIZEOF_SIZE_T 8
#define SIZEOF_OFF_T 8
#define SIZEOF_PID_T 4
#define SIZEOF_DEV_T 8
#define SIZEOF_INO_T 8
#define SIZEOF_UID_T 4
#define SIZEOF_GID_T 4
#define SIZEOF_MODE_T 4
#define SIZEOF_TIME_T 8
#define SIZEOF_VOFF_T 8

/* ── 标准库函数 ───────────────────────────────────────────── */
#define HAVE_STRCHR 1
#define HAVE_STRDUP 1
#define HAVE_STRDUP 1
#define HAVE_STRERROR 1
#define HAVE_STRNLEN 1
#define HAVE_STRTOL 1
#define HAVE_STRTOULL 1
#define HAVE_STRTOL 1
#define HAVE_MEMMOVE 1
#define HAVE_MEMSET 1
#define HAVE_MEMCMP 1
#define HAVE_STRLEN 1
#define HAVE_STRNCMP 1
#define HAVE_STRCHR 1
#define HAVE_STRRCHR 1
#define HAVE_STRCASECMP 1
#define HAVE_STRNCASECMP 1
#define HAVE_MEMPCPY 1
#define HAVE_BASENAME 1
#define HAVE_DIRNAME 1
#define HAVE_MKDIR 1
#define HAVE_FORK 1
#define HAVE_VFORK 1
#define HAVE_PIPE 1
#define HAVE_EXECV 1
#define HAVE_WAITPID 1
#define HAVE_GETPID 1
#define HAVE_GETTIMEOFDAY 1
#define HAVE_FCNTL 1
#define HAVE_FCHDIR 1
#define HAVE_FCHMOD 1
#define HAVE_FUTIMES 1
#define HAVE_FUTIMENS 1
#define HAVE_LSTAT 1
#define HAVE_LINK 1
#define HAVE_READLINK 1
#define HAVE_SYMLINK 1
#define HAVE_UNLINK 1
#define HAVE_CHMOD 1
#define HAVE_CHOWN 1
#define HAVE_GETEUID 1
#define HAVE_GETGRGID 1
#define HAVE_GETGRNAM 1
#define HAVE_GETPID 1
#define HAVE_GETPWNAM 1
#define HAVE_LOCALTIME_R 1
#define HAVE_GMTIME_R 1
#define HAVE_MKTIME 1
#define HAVE_TIMEGM 1
#define HAVE_STATFS 1
#define HAVE_STATVFS 1
#define HAVE_FSTATFS 1
#define HAVE_FSTATVFS 1
#define HAVE_UTIMES 1
#define HAVE_FUTIMES 1
#define HAVE_GETVFSBYNAME 1
#define HAVE_PTHREAD_CREATE 1
#define HAVE_PTHREAD_JOIN 1
#define HAVE_PTHREAD_MUTEX_LOCK 1
#define HAVE_PTHREAD_MUTEX_UNLOCK 1
#define HAVE_PTHREAD_COND_SIGNAL 1
#define HAVE_PTHREAD_COND_WAIT 1
#define HAVE_PTHREAD_COND_BROADCAST 1
#define HAVE_PTHREAD_ATTR_INIT 1
#define HAVE_PTHREAD_KEY_CREATE 1
#define HAVE_PTHREAD_KEY_DELETE 1
#define HAVE_PTHREAD_ONCE 1
#define HAVE_SIGACTION 1
#define HAVE_SIGNAL 1
#define HAVE_SIGEMPTY 1
#define HAVE_SNPRINTF 1
#define HAVE_VSNPRINTF 1
#define HAVE_VSPRINTF 1
#define HAVE_STRTOLL 1
#define HAVE_STRTOULL 1
#define HAVE_ATOLL 1
#define HAVE_ATOL 1
#define HAVE_ATOULL 1
#define HAVE_NL_LANGINFO 1
#define HAVE_LANGINFO_H 1
#define ICONV_CONST
#define ICONV_CONST_T
#define HAVE_WORKING_ICONV 1
#define HAVE_ICONV 1
#define HAVE_SETLOCALE 1
#define HAVE_LOCALECONV 1
#define HAVE_NL_LANGINFO 1
#define HAVE_LANGINFO_H 1
#define HAVE_VPRINTF 1
#define HAVE_PRINTF 1
#define HAVE_FPRINTF 1
#define HAVE_SPRINTF 1
#define HAVE_FSEEKO 1
#define HAVE_FSEEKO 1
#define HAVE_PIPE2 1
#define HAVE_MEMMOVE 1
#define HAVE_UTIMENSAT 1
#define HAVE_FUTIMENSAT 1
#define HAVE_TIMESPEC_GET 1
#define HAVE_CLOCK_GETTIME 1
#define HAVE_NANOSLEEP 1
#define HAVE_SYNC_FILE_RANGE 1
#define HAVE_POSIX_SPAWNP 1

/* ── 常量与限制 ───────────────────────────────────────────── */
#define HAVE_LIMITS_H 1
#define HAVE_WORKING_FS_IOC_GETFLAGS 1

/* ── 平台特性 ─────────────────────────────────────────────── */
#define HAVE_DECL_SIZE_MAX 1
#define HAVE_DECL_SSIZE_MAX 1
#define HAVE_DECL_INT32_MAX 1
#define HAVE_DECL_INT32_MIN 1
#define HAVE_DECL_INT64_MAX 1
#define HAVE_DECL_INT64_MIN 1
#define HAVE_DECL_INTMAX_MAX 1
#define HAVE_DECL_INTMAX_MIN 1
#define HAVE_DECL_UINT32_MAX 1
#define HAVE_DECL_UINT64_MAX 1
#define HAVE_DECL_UINTMAX_MAX 1
#define HAVE_INT16_T 1
#define HAVE_INT32_T 1
#define HAVE_INT64_T 1
#define HAVE_INTMAX_T 1
#define HAVE_UINT8_T 1
#define HAVE_UINT16_T 1
#define HAVE_UINT32_T 1
#define HAVE_UINT64_T 1
#define HAVE_UINTMAX_T 1

#define HAVE_UNSIGNED_LONG_LONG 1
#define HAVE_UNSIGNED_LONG_LONG_INT 1

/* zlib 是可选的；未启用时禁用 gzip/zlib 过滤器 */
#define HAVE_ZLIB_H 1

/* lzma/zstd 依赖外部库，默认关闭（鸿蒙交叉编译时再按需开启） */
/* #define HAVE_LZMA_H 1 */
/* #define HAVE_ZSTD_H 1 */

/* ── 版本与特性开关 ───────────────────────────────────────── */
#define LIBARCHIVE_VERSION_NUMBER 3007007
#define LIBARCHIVE_VERSION_STRING "3.7.7"
#define LIBARCHIVE_VERSION_ONLY_STRING "3.7.7"
#define LIBARCHIVE_VERSION_EXTRA_STRING ""
#define BSDCPIO 1
#define LIBARCHIVE_STATIC 1
#define ARCHIVE_EXTERNAL_ICONV 1
#define HAVE_LIBZ 1
#define HAVE_LIBBZ2 1
#define HAVE_LIBB2 1
#define HAVE_LIBLZMA 1
#define HAVE_LIBZSTD 1
#define HAVE_LIBXML2 1
#define HAVE_LIBEXPAT 1
#define HAVE_LIBPCREPOSIX 1
#define HAVE_LIBACL 1
#define HAVE_LIBATTR 1
#define HAVE_LIBFFI 1
#define HAVE_OPENSSL 0
#define TIME_WITH_SYS_TIME 1
#define HAVE_CLOCK_GETTIME 1
#define HAVE_SOCKLEN_T 1
#define HAVE_STRUCT_TM_TM_GMTOFF 1

#endif /* ARCHIVE7_CONFIG_H_INCLUDED */
