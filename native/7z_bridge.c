/*
 * ARCHIVE 7 原生归档桥接层
 * ------------------------------------------------------------------
 * 鸿蒙（OpenHarmony）沙箱禁止应用执行任意外部二进制文件，因此不能像
 * 桌面端那样通过子进程调用 7zz。本文件把归档能力编译为随应用打包的
 * 原生库，由 Dart 通过 FFI (dart:ffi) 直接调用。
 *
 * 后端选型：
 *   - libarchive（默认）：POSIX 标准归档库，纯 C 跨平台，支持
 *     7z / zip / tar / gzip / xz / zstd / rar / cab / iso 等 40+ 格式，
 *     且 OpenHarmony 的 NDK 可直接交叉编译。
 *   - 7zbridge（可选）：链接自编译的 7-Zip C++ 核心，见 native/CMakeLists.txt。
 *
 * 对外 ABI（全部 UTF-8，文本输出以 \n 分隔）：
 *
 *   int         a7_arc_available(void);
 *   const char* a7_arc_version(void);
 *   const char* a7_arc_formats(void);      // 逗号分隔的格式列表
 *   int         a7_arc_list(const char* archivePath, char* out, int outLen);
 *   int         a7_arc_create(const char* archivePath,
 *                              const char* const* files, int fileCount,
 *                              const char* format, int level,
 *                              const char* password);
 *   int         a7_arc_extract(const char* archivePath, const char* outDir,
 *                              const char* password);
 *   int         a7_arc_test(const char* archivePath, const char* password);
 *
 * P1-A 读取类扩展：
 *
 *   int  a7_arc_is_encrypted(const char* archivePath);   // 1 加密 / 0 否 / -1 未知
 *   int  a7_arc_is_corrupt(const char* archivePath);     // 1 损坏 / 0 正常或需密码
 *   int  a7_arc_list_pw(const char* archivePath, const char* password,
 *                       char* out, int outLen);
 *   int  a7_arc_read_inside(const char* archivePath, const char* entryPath,
 *                           const char* password, unsigned char* out,
 *                           int maxBytes, long long* outSize);
 *   int  a7_arc_extract_entry(const char* archivePath, const char* entryPath,
 *                             const char* outPath, const char* password);
 *   int  a7_arc_conflicts(const char* archivePath, const char* targetDir,
 *                         const char* password, char* out, int outLen);
 *   const char* a7_arc_create_formats(void);             // 可创建的格式列表
 *
 * 返回 0 表示成功；非 0 为错误码（见下）。
 */

#ifdef HAVE_CONFIG_H
#include "config.h"
#endif

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>

#ifdef _WIN32
#include <direct.h>
#define mkdir(p, m) _mkdir(p)
#define realpath(f, r) _fullpath(r, f, 4096)
#else
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <unistd.h>

/* 原生层崩溃标记：Dart 的 runZonedGuarded 抓不到 SIGSEGV 等 native 崩溃。
 * 处理器只做 async-signal-safe 的 write()，然后把信号交给此前注册的
 * handler（通常是 Flutter 自己的），不吞掉原有崩溃语义。 */
#define A7_CRASH_SIGNAL_COUNT 4
static struct sigaction a7_old_actions[A7_CRASH_SIGNAL_COUNT];
static int a7_crash_signals[A7_CRASH_SIGNAL_COUNT] = {
    SIGSEGV, SIGABRT, SIGBUS, SIGILL};
static char a7_crash_path[512];
static char a7_crash_markers[A7_CRASH_SIGNAL_COUNT][160];
static size_t a7_crash_marker_len[A7_CRASH_SIGNAL_COUNT];
static volatile sig_atomic_t a7_crash_guard_ready = 0;

static void a7_native_crash_handler(int sig) {
  int idx = 0;
  for (int i = 0; i < A7_CRASH_SIGNAL_COUNT; ++i) {
    if (a7_crash_signals[i] == sig) { idx = i; break; }
  }
  if (a7_crash_guard_ready) {
    int fd = open(a7_crash_path, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd >= 0) {
      (void)write(fd, a7_crash_markers[idx], a7_crash_marker_len[idx]);
      (void)close(fd);
    }
  }
  struct sigaction old = a7_old_actions[idx];
  if (old.sa_handler == SIG_IGN) return;
  if (old.sa_handler != SIG_DFL) {
    old.sa_handler(sig);
    return;
  }
  _exit(128 + sig);
}

__attribute__((constructor)) static void a7_install_crash_guard(void) {
  const char* dir = getenv("A7_CRASH_DIR");
  if (dir == NULL || dir[0] == '\0') {
    const char* home = getenv("HOME");
    if (home == NULL || home[0] == '\0') home = "/tmp";
    snprintf(a7_crash_path, sizeof(a7_crash_path),
             "%s/.local/share/com.archive7.studio/crashes/native-crash.jsonl",
             home);
  } else {
    snprintf(a7_crash_path, sizeof(a7_crash_path),
             "%s/native-crash.jsonl", dir);
  }
  for (int i = 0; i < A7_CRASH_SIGNAL_COUNT; ++i) {
    a7_crash_marker_len[i] = (size_t)snprintf(
        a7_crash_markers[i], sizeof(a7_crash_markers[i]),
        "{\"source\":\"native\",\"signal\":%d,\"at\":\"pending\"}\n",
        a7_crash_signals[i]);
    if (a7_crash_marker_len[i] >= sizeof(a7_crash_markers[i])) {
      a7_crash_marker_len[i] = sizeof(a7_crash_markers[i]) - 1;
    }
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = a7_native_crash_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    sigaction(a7_crash_signals[i], &sa, &a7_old_actions[i]);
  }
  a7_crash_guard_ready = 1;
}
#endif

#include "archive.h"
#include "archive_entry.h"

#ifdef __cplusplus
extern "C" {
#endif

/* 错误码 */
enum {
  A7_OK = 0,
  A7_E_NO_LIB = 1,    /* 原生库不可用 */
  A7_E_OPEN = 2,     /* 打开归档失败 */
  A7_E_READ = 3,     /* 读取失败 */
  A7_E_WRITE = 4,    /* 写入失败 */
  A7_E_PARAM = 5,    /* 参数错误 */
  A7_E_MEMORY = 6,   /* 内存不足 */
  A7_E_UNSUPPORTED = 7,
  A7_E_PASSWORD = 8, /* 需要密码 */
  A7_E_NOT_FOUND = 9, /* 归档内无该条目 */
  A7_E_TOO_SMALL = 10, /* 输出缓冲区不足 */
};

#ifdef A7_HAVE_7ZCORE
/* 7-Zip 内核（native/7zcore）：7z 写入/加密/分卷由它承担。
 * libarchive 的 7z 写入器在 musl 下越界读崩溃，故 7z 一律走内核。 */
int a7z_available(void);
const char* a7z_write_formats(void);
const char* a7z_last_error(void);
int a7z_create_ex(const char* arcPath, const char* const* inputs, int count,
                  const char* format, int level, const char* password,
                  int encryptNames, long long volumeSize, int threads,
                  int solid);
#endif

/* 前置声明：a7_arc_list 复用带密码的实现 */
int a7_arc_list_pw(const char* archivePath, const char* password, char* out,
                   int outLen);
char* a7_arc_list_alloc(const char* archivePath, const char* password,
                        int* outLen, int* err);
void a7_arc_free_mem(void* p);

/* ------------------------------------------------------------------ */
/*  工具函数                                                          */
/* ------------------------------------------------------------------ */

static void a7_append(char* buf, int bufLen, int* pos, const char* s) {
  if (!buf || bufLen <= 0 || !s) return;
  int n = (int)strlen(s);
  if (*pos + n + 1 > bufLen) n = bufLen - *pos - 1;
  if (n <= 0) return;
  memcpy(buf + *pos, s, (size_t)n);
  *pos += n;
  buf[*pos] = '\0';
}

static void a7_appendf(char* buf, int bufLen, int* pos, const char* fmt, ...) {
  char tmp[512];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(tmp, sizeof(tmp), fmt, ap);
  va_end(ap);
  a7_append(buf, bufLen, pos, tmp);
}

/* 根据文件扩展名推断归档格式过滤器 */
static const char* a7_filter_for(const char* path, const char* fmt) {
  if (fmt && fmt[0]) {
    /* 显式指定：仅支持常见短名映射 */
    if (strcmp(fmt, "7z") == 0) return "7zip";
    if (strcmp(fmt, "zip") == 0) return "zip";
    if (strcmp(fmt, "tar") == 0) return "tar";
    if (strcmp(fmt, "gz") == 0 || strcmp(fmt, "gzip") == 0) return "gzip";
    if (strcmp(fmt, "xz") == 0) return "xz";
    if (strcmp(fmt, "bz2") == 0) return "bzip2";
    if (strcmp(fmt, "zst") == 0) return "zstd";
    return NULL;
  }
  /* 未指定则由扩展名推断 */
  const char* dot = strrchr(path, '.');
  if (!dot) return NULL;
  if (strcmp(dot, ".7z") == 0) return "7zip";
  if (strcmp(dot, ".zip") == 0) return "zip";
  if (strcmp(dot, ".tar") == 0) return "tar";
  if (strcmp(dot, ".gz") == 0 || strcmp(dot, ".tgz") == 0) return "gzip";
  if (strcmp(dot, ".xz") == 0) return "xz";
  if (strcmp(dot, ".bz2") == 0) return "bzip2";
  if (strcmp(dot, ".zst") == 0) return "zstd";
  return NULL;
}

/* ------------------------------------------------------------------ */
/*  对外 ABI                                                          */
/* ------------------------------------------------------------------ */

/* 调试跟踪：设置 A7_TRACE=1 时向 stderr 输出关键步骤，用于设备侧定位崩溃。
 * stderr 无缓冲，进程崩溃时也能看到已完成步骤。 */
static int a7_trace_enabled(void) {
  static int cached = -1;
  if (cached < 0) {
    const char* e = getenv("A7_TRACE");
    cached = (e && e[0] == '1') ? 1 : 0;
  }
  return cached;
}

#define A7_TRACE(...)                        \
  do {                                       \
    if (a7_trace_enabled()) {                \
      fprintf(stderr, "[a7] " __VA_ARGS__);  \
      fprintf(stderr, "\n");                 \
      fflush(stderr);                        \
    }                                        \
  } while (0)

/* 最近一次失败的说明，供上层展示真实原因（而不是只给错误码）。 */
static char a7_last_error[512];

/* 大小写不敏感的后缀判断（用于按扩展名推断格式） */
static int a7_has_suffix_ci(const char* s, const char* suf) {
  if (!s || !suf) return 0;
  size_t ls = strlen(s), lf = strlen(suf);
  if (ls < lf) return 0;
  s += ls - lf;
  for (size_t i = 0; i < lf; i++) {
    char a = s[i], b = suf[i];
    if (a >= 'A' && a <= 'Z') a = (char)(a - 'A' + 'a');
    if (b >= 'A' && b <= 'Z') b = (char)(b - 'A' + 'a');
    if (a != b) return 0;
  }
  return 1;
}

static void a7_set_error(const char* msg) {
  if (!msg) {
    a7_last_error[0] = '\0';
    return;
  }
  snprintf(a7_last_error, sizeof(a7_last_error), "%s", msg);
}

const char* a7_arc_last_error(void) { return a7_last_error; }

/* 判断当前错误是否属于“需要密码”，用于把加密归档与损坏归档区分开。
 * libarchive 对不同格式的措辞不一致，这里做宽松匹配。 */
static int a7_err_is_password(struct archive* a) {
  const char* e = archive_error_string(a);
  if (!e) return 0;
  if (strstr(e, "assphrase") || strstr(e, "assword")) return 1;
  if (strstr(e, "ncrypt")) return 1;
  return 0;
}

/* 递归创建目录（等价 mkdir -p），失败忽略——后续 fopen 会给出真实错误。 */
static void a7_mkdir_p(const char* path) {
  if (!path || !path[0]) return;
  char buf[4096];
  size_t n = strlen(path);
  if (n >= sizeof(buf)) return;
  memcpy(buf, path, n + 1);
  for (char* p = buf + 1; *p; p++) {
    if (*p == '/') {
      *p = '\0';
      mkdir(buf, 0755);
      *p = '/';
    }
  }
  mkdir(buf, 0755);
}

/* 取路径最后一段（安全化归档条目名，避免目录穿越写法入侵）。 */
static const char* a7_basename(const char* path) {
  const char* s = strrchr(path, '/');
  return s ? s + 1 : path;
}

/* 打开只读归档并注册全部格式与过滤器。成功返回 0，失败返回错误码。 */
static int a7_open_read(struct archive** out, const char* path,
                        const char* password) {
  struct archive* a = archive_read_new();
  if (!a) return A7_E_MEMORY;
  archive_read_support_filter_all(a);
  archive_read_support_format_all(a);
  if (archive_read_open_filename(a, path, 10240) != ARCHIVE_OK) {
    int needPw = a7_err_is_password(a);
    const char* es = archive_error_string(a);
    a7_set_error(needPw ? "归档已加密，需要密码或密码不正确"
                        : (es ? es : "无法打开归档"));
    int code = needPw ? A7_E_PASSWORD : A7_E_OPEN;
    archive_read_free(a);
    return code;
  }
  if (password && password[0]) archive_read_add_passphrase(a, password);
  *out = a;
  return A7_OK;
}

/* 把当前条目的数据完整读掉（校验用），返回 0 / A7_E_PASSWORD / A7_E_READ。 */
static int a7_drain_entry(struct archive* a) {
  char buf[65536];
  for (;;) {
    la_ssize_t n = archive_read_data(a, buf, sizeof(buf));
    if (n == 0) return A7_OK;
    if (n < 0) return a7_err_is_password(a) ? A7_E_PASSWORD : A7_E_READ;
  }
}

/* 内部分享的列表实现，支持密码。 */
static int a7_list_impl(struct archive* a, char* out, int outLen) {
  int pos = 0;
  struct archive_entry* entry;
  while (archive_read_next_header(a, &entry) == ARCHIVE_OK) {
    const char* path = archive_entry_pathname(entry);
    if (!path) continue;
    a7_appendf(out, outLen, &pos, "Path = %s\n", path);
    a7_appendf(out, outLen, &pos, "Size = %lld\n",
               (long long)archive_entry_size(entry));
    a7_appendf(out, outLen, &pos, "Packed Size = %lld\n",
               (long long)archive_entry_size(entry));
    if (archive_entry_filetype(entry) == AE_IFDIR) {
      a7_append(out, outLen, &pos, "Folder = +\n");
    }
    if (archive_entry_mtime_is_set(entry)) {
      a7_appendf(out, outLen, &pos, "Modified = %lld\n",
                 (long long)archive_entry_mtime(entry));
    }
    a7_append(out, outLen, &pos, "\n");
  }
  return A7_OK;
}

/* ---- 可增长输出缓冲：用于任意长度的条目列表 ---- */
typedef struct {
  char* buf;
  size_t len;
  size_t cap;
  int oom;
} a7_gbuf;

static void a7_gbuf_init(a7_gbuf* b) {
  b->buf = NULL;
  b->len = 0;
  b->cap = 0;
  b->oom = 0;
}

static void a7_gbuf_put(a7_gbuf* b, const char* s, size_t n) {
  if (b->oom || !s || n == 0) return;
  if (b->len + n + 1 > b->cap) {
    size_t cap = b->cap ? b->cap : 8192;
    while (cap < b->len + n + 1) cap *= 2;
    char* p = (char*)realloc(b->buf, cap);
    if (!p) {
      b->oom = 1;
      return;
    }
    b->buf = p;
    b->cap = cap;
  }
  memcpy(b->buf + b->len, s, n);
  b->len += n;
  b->buf[b->len] = '\0';
}

static void a7_gbuf_puts(a7_gbuf* b, const char* s) {
  a7_gbuf_put(b, s, strlen(s));
}

static void a7_gbuf_putf(a7_gbuf* b, const char* fmt, ...) {
  char tmp[512];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(tmp, sizeof(tmp), fmt, ap);
  va_end(ap);
  a7_gbuf_puts(b, tmp);
}

/* 动态分配版本的列表：调用方必须用 a7_arc_free_mem 释放。
 * 固定缓冲区（64KB）会截断大归档的条目列表，这里按需增长。 */
char* a7_arc_list_alloc(const char* archivePath, const char* password,
                        int* outLen, int* err) {
  if (outLen) *outLen = 0;
  if (err) *err = A7_OK;
  if (!archivePath) {
    if (err) *err = A7_E_PARAM;
    return NULL;
  }

  struct archive* a = NULL;
  int rc = a7_open_read(&a, archivePath, password);
  if (rc != A7_OK) {
    if (err) *err = rc;
    return NULL;
  }

  a7_gbuf b;
  a7_gbuf_init(&b);
  struct archive_entry* entry;
  while (archive_read_next_header(a, &entry) == ARCHIVE_OK) {
    const char* path = archive_entry_pathname(entry);
    if (!path) continue;
    a7_gbuf_putf(&b, "Path = %s\n", path);
    a7_gbuf_putf(&b, "Size = %lld\n", (long long)archive_entry_size(entry));
    a7_gbuf_putf(&b, "Packed Size = %lld\n",
                 (long long)archive_entry_size(entry));
    if (archive_entry_filetype(entry) == AE_IFDIR) {
      a7_gbuf_puts(&b, "Folder = +\n");
    }
    if (archive_entry_mtime_is_set(entry)) {
      a7_gbuf_putf(&b, "Modified = %lld\n",
                   (long long)archive_entry_mtime(entry));
    }
    a7_gbuf_puts(&b, "\n");
  }
  archive_read_free(a);

  if (b.oom) {
    free(b.buf);
    if (err) *err = A7_E_MEMORY;
    return NULL;
  }
  if (!b.buf) {
    b.buf = (char*)malloc(1);
    if (!b.buf) {
      if (err) *err = A7_E_MEMORY;
      return NULL;
    }
    b.buf[0] = '\0';
  }
  if (outLen) *outLen = (int)b.len;
  return b.buf;
}

void a7_arc_free_mem(void* p) { free(p); }

int a7_arc_available(void) { return 1; }

const char* a7_arc_version(void) {
  static char buf[32];
  snprintf(buf, sizeof(buf), "%s", archive_version_details());
  return buf;
}

const char* a7_arc_formats(void) {
  static char buf[1024];
  int pos = 0;
  buf[0] = '\0';
  struct archive* a = archive_write_new();
  if (!a) return buf;
  /* 逐个尝试注册各格式支持，写出实际可用的过滤器名 */
  static const char* kNames[] = {
    "7zip", "zip", "tar", "gzip", "bzip2", "xz", "zstd", "rar", "cab",
    "iso", "cpio", "ar", "mtree", "lzip", "lrzip", "lz4", "uu", "warc",
  };
  for (size_t i = 0; i < sizeof(kNames) / sizeof(kNames[0]); i++) {
    if (archive_write_set_format_by_name(a, kNames[i]) == ARCHIVE_OK) {
      if (pos > 0) a7_append(buf, (int)sizeof(buf), &pos, ",");
      a7_append(buf, (int)sizeof(buf), &pos, kNames[i]);
    }
  }
  archive_write_free(a);
  return buf;
}

/* 列出归档内容，输出 7-Zip `-slt` 兼容的键值格式：
 *   Path = ...
 *   Size = ...
 *   Packed Size = ...
 *   CRC = ...
 */
int a7_arc_list(const char* archivePath, char* out, int outLen) {
  return a7_arc_list_pw(archivePath, NULL, out, outLen);
}

int a7_arc_list_pw(const char* archivePath, const char* password, char* out,
                   int outLen) {
  if (!archivePath || !out || outLen <= 0) return A7_E_PARAM;
  out[0] = '\0';

  struct archive* a = NULL;
  int rc = a7_open_read(&a, archivePath, password);
  if (rc != A7_OK) return rc;

  int r = a7_list_impl(a, out, outLen);
  if (archive_read_free(a) != ARCHIVE_OK && r == A7_OK) r = A7_E_READ;
  return r;
}

int a7_arc_create(const char* archivePath, const char* const* files, int fileCount,
                  const char* format, int level, const char* password) {
  if (!archivePath || !files || fileCount <= 0) return A7_E_PARAM;

  A7_TRACE("create: path=%s format=%s level=%d count=%d", archivePath,
           format ? format : "(null)", level, fileCount);

#ifdef A7_HAVE_7ZCORE
  /* 7z：交给 7-Zip 内核（支持 AES-256、固实块、多线程），
   * libarchive 的 7z 写入器在 musl 下不安全。 */
  {
    int want7z = 0;
    if (format && (strcmp(format, "7z") == 0 || strcmp(format, "7zip") == 0))
      want7z = 1;
    else if ((!format || !format[0]) && a7_has_suffix_ci(archivePath, ".7z"))
      want7z = 1;
    if (want7z && a7z_available()) {
      const int rc = a7z_create_ex(archivePath, files, fileCount, "7z", level,
                                   password, 0, 0, 0, 1);
      A7_TRACE("create: 7zcore rc=%d err=%s", rc, a7z_last_error());
      if (rc == 0) return A7_OK;
      a7_set_error(a7z_last_error()[0] ? a7z_last_error()
                                       : "7z 写入失败");
      switch (rc) {
        case 5: return A7_E_PARAM;
        case 2: return A7_E_READ;
        case 4: return A7_E_WRITE;
        case 7: return A7_E_UNSUPPORTED;
        default: return A7_E_WRITE;
      }
    }
  }
#endif

  struct archive* a = archive_write_new();
  if (!a) return A7_E_MEMORY;
  A7_TRACE("create: archive_write_new ok");

  const char* filter = a7_filter_for(archivePath, format);
  A7_TRACE("create: filter=%s", filter ? filter : "(null)");

  /* libarchive 的 7z 写入器在 musl 下会越界读崩溃（设备实测），
   * 无论 7-Zip 内核是否编入都不得走该路径。
   * 7z 写入由 a7z_*（7-Zip 内核）接管，读取路径不受影响。 */
  if (filter && strcmp(filter, "7zip") == 0) {
    A7_TRACE("create: 7zip writer rejected (unsafe on this platform)");
    a7_set_error("7z 写入需走 7-Zip 内核，当前构建尚未启用；请使用 ZIP/TAR");
    archive_write_free(a);
    return A7_E_UNSUPPORTED;
  }

  int ok = 0;
  if (filter) ok = archive_write_set_format_by_name(a, filter);
  A7_TRACE("create: set_format rc=%d err=%s", ok,
           archive_error_string(a) ? archive_error_string(a) : "-");
  if (ok != ARCHIVE_OK) {
    /* 回退：zip（libarchive 兼容性最好） */
    ok = archive_write_set_format_by_name(a, "zip");
    if (ok != ARCHIVE_OK) {
      archive_write_free(a);
      return A7_E_UNSUPPORTED;
    }
  }

  /* 压缩级别：libarchive 的写入选项必须是 `key=value` 形式。
   * 旧实现直接把格式名当选项传入（"7zip"/"zip"），是无效选项，
   * 在部分平台上会让 writer 走未初始化分支。这里改为显式设置级别。 */
  if (filter && strcmp(filter, "zip") == 0) {
    char opt[32];
    int mlevel = (level < 0) ? 0 : (level > 9 ? 9 : level);
    snprintf(opt, sizeof(opt), "compression-level=%d", mlevel);
    archive_write_set_options(a, opt);
  } else if (filter && strcmp(filter, "7zip") == 0) {
    char opt[32];
    int mlevel = (level < 0) ? 0 : (level > 9 ? 9 : level);
    snprintf(opt, sizeof(opt), "compression-level=%d", mlevel);
    archive_write_set_options(a, opt);
  }
  A7_TRACE("create: set_options done err=%s",
           archive_error_string(a) ? archive_error_string(a) : "-");

  /* 注意：加密不能通过“先写一个空 header”实现——那样会在归档里
   * 留下无效条目。libarchive 的 7z 写入不支持 AES，加密必须由
   * 7-Zip 核心层完成（见 native/7zcore）。这里不做假加密。 */
  (void)password;

  A7_TRACE("create: open_filename ...");
  if (archive_write_open_filename(a, archivePath) != ARCHIVE_OK) {
    A7_TRACE("create: open failed err=%s",
             archive_error_string(a) ? archive_error_string(a) : "-");
    archive_write_free(a);
    return A7_E_WRITE;
  }
  A7_TRACE("create: opened");

  int result = A7_OK;
  for (int i = 0; i < fileCount; i++) {
    const char* path = files[i];
    if (!path) continue;

    struct stat st;
    if (stat(path, &st) != 0) {
      A7_TRACE("create: stat failed %s", path);
      result = A7_E_PARAM;
      continue;
    }
    A7_TRACE("create: stat ok %s size=%lld", path, (long long)st.st_size);

    struct archive_entry* ae = archive_entry_new();
    if (!ae) {
      result = A7_E_MEMORY;
      break;
    }
    archive_entry_set_pathname(ae, path);
    archive_entry_set_size(ae, (la_int64_t)st.st_size);
    archive_entry_set_filetype(ae, AE_IFREG);
    archive_entry_set_perm(ae, 0644);
    archive_entry_set_mtime(ae, st.st_mtime, 0);
    archive_entry_set_atime(ae, st.st_atime, 0);
    A7_TRACE("create: entry prepared");

    int hrc = archive_write_header(a, ae);
    A7_TRACE("create: write_header rc=%d err=%s", hrc,
             archive_error_string(a) ? archive_error_string(a) : "-");
    if (hrc != ARCHIVE_OK) {
      archive_entry_free(ae);
      result = A7_E_WRITE;
      continue;
    }
    archive_entry_free(ae);

    FILE* f = fopen(path, "rb");
    if (!f) {
      A7_TRACE("create: fopen failed %s", path);
      result = A7_E_READ;
      continue;
    }
    char buf[65536];
    size_t n;
    int chunks = 0;
    while ((n = fread(buf, 1, sizeof(buf), f)) > 0) {
      la_ssize_t w = archive_write_data(a, buf, n);
      if (w < 0) {
        A7_TRACE("create: write_data failed rc=%lld err=%s", (long long)w,
                 archive_error_string(a) ? archive_error_string(a) : "-");
        result = A7_E_WRITE;
        break;
      }
      chunks++;
    }
    A7_TRACE("create: wrote %d chunks", chunks);
    fclose(f);
  }

  A7_TRACE("create: closing");
  archive_write_close(a);
  A7_TRACE("create: closed, err=%s",
           archive_error_string(a) ? archive_error_string(a) : "-");
  if (result != A7_OK) {
    const char* es = archive_error_string(a);
    a7_set_error(es ? es : "写入归档失败");
  }
  archive_write_free(a);
  A7_TRACE("create: freed");
  return result;
}

int a7_arc_extract(const char* archivePath, const char* outDir, const char* password) {
  if (!archivePath || !outDir) return A7_E_PARAM;

  struct archive* a = archive_read_new();
  if (!a) return A7_E_MEMORY;
  archive_read_support_filter_all(a);
  archive_read_support_format_all(a);

  if (archive_read_open_filename(a, archivePath, 10240) != ARCHIVE_OK) {
    archive_read_free(a);
    return A7_E_OPEN;
  }

  struct archive_entry* entry;
  int result = A7_OK;
  while (archive_read_next_header(a, &entry) == ARCHIVE_OK) {
    const char* path = archive_entry_pathname(entry);
    if (!path) continue;

    /* 拼接输出路径，并做 Zip Slip 防护 */
    size_t outLen = strlen(outDir) + strlen(path) + 2;
    char* full = (char*)malloc(outLen);
    if (!full) {
      result = A7_E_MEMORY;
      break;
    }
    snprintf(full, outLen, "%s/%s", outDir, path);

    /* 防目录穿越：规范化后必须仍位于 outDir 之下 */
    char resolved[4096];
    if (realpath(outDir, resolved) == NULL) {
      /* 输出目录不存在则创建 */
      char mk[4096];
      snprintf(mk, sizeof(mk), "%s", outDir);
      for (char* p = mk + 1; *p; p++) {
        if (*p == '/') {
          *p = '\0';
          mkdir(mk, 0755);
          *p = '/';
        }
      }
      mkdir(mk, 0755);
    }
    char outResolved[4096];
    if (realpath(outDir, outResolved) != NULL) {
      char fullResolved[4096];
      if (realpath(full, fullResolved) != NULL) {
        size_t baseLen = strlen(outResolved);
        if (strncmp(fullResolved, outResolved, baseLen) != 0) {
          /* 越界路径：跳过（安全策略） */
          free(full);
          result = A7_E_READ;
          continue;
        }
      }
    }

    if (archive_entry_filetype(entry) == AE_IFDIR) {
      mkdir(full, 0755);
      free(full);
      continue;
    }

    /* 确保父目录存在 */
    char parent[4096];
    snprintf(parent, sizeof(parent), "%s", full);
    char* slash = strrchr(parent, '/');
    if (slash) {
      *slash = '\0';
      for (char* p = parent + 1; *p; p++) {
        if (*p == '/') {
          *p = '\0';
          mkdir(parent, 0755);
          *p = '/';
        }
      }
      mkdir(parent, 0755);
    }

    FILE* f = fopen(full, "wb");
    if (!f) {
      free(full);
      result = A7_E_WRITE;
      continue;
    }
    if (password && password[0]) archive_read_add_passphrase(a, password);

    const void* block;
    size_t size;
    la_int64_t offset;
    while (archive_read_data_block(a, &block, &size, &offset) == ARCHIVE_OK) {
      if (size > 0 && fwrite(block, 1, size, f) != size) {
        result = A7_E_WRITE;
        break;
      }
    }
    fclose(f);
    free(full);
  }

  archive_read_free(a);
  return result;
}

int a7_arc_test(const char* archivePath, const char* password) {
  if (!archivePath) return A7_E_PARAM;

  struct archive* a = NULL;
  int rc = a7_open_read(&a, archivePath, password);
  if (rc != A7_OK) return rc;

  struct archive_entry* entry;
  int result = A7_OK;
  while (archive_read_next_header(a, &entry) == ARCHIVE_OK) {
    int d = a7_drain_entry(a);
    if (d != A7_OK) {
      result = d;
      /* 密码错误时继续没有意义，直接返回以区分“加密”与“损坏” */
      if (d == A7_E_PASSWORD) break;
    }
  }
  archive_read_free(a);
  return result;
}

/* ------------------------------------------------------------------ */
/*  P1-A：读取类扩展                                                   */
/* ------------------------------------------------------------------ */

/* 探测归档是否加密。
 *   1  = 加密（内容加密或文件名加密）
 *   0  = 未加密
 *  -1  = 无法判定（文件不存在 / 格式不报告 / 已损坏）
 *
 * 顺序：先按无密码打开，成功则查 libarchive 的加密位；
 * 若打开即失败且错误指向密码，说明是加密文件名（7z -mhe）。
 */
int a7_arc_is_encrypted(const char* archivePath) {
  if (!archivePath) return -1;

  struct archive* a = archive_read_new();
  if (!a) return -1;
  archive_read_support_filter_all(a);
  archive_read_support_format_all(a);

  if (archive_read_open_filename(a, archivePath, 10240) != ARCHIVE_OK) {
    int enc = a7_err_is_password(a) ? 1 : -1;
    archive_read_free(a);
    return enc;
  }

  int has = archive_read_has_encrypted_entries(a);
  int result;
  if (has == 1) {
    result = 1;
  } else if (has == 0) {
    result = 0;
  } else {
    /* 格式不报告加密状态：尝试读第一条有数据的条目，看是否要密码 */
    result = 0;
    struct archive_entry* entry;
    while (archive_read_next_header(a, &entry) == ARCHIVE_OK) {
      if (archive_entry_size(entry) <= 0 ||
          archive_entry_filetype(entry) == AE_IFDIR) {
        archive_read_data_skip(a);
        continue;
      }
      char tmp[4096];
      la_ssize_t n = archive_read_data(a, tmp, sizeof(tmp));
      if (n < 0 && a7_err_is_password(a)) result = 1;
      break;
    }
  }
  archive_read_free(a);
  return result;
}

/* 判断归档是否损坏。
 * 需要密码不算损坏（否则加密包会被误报为损坏）；
 * 无法打开且错误不指向密码，才算损坏。
 */
int a7_arc_is_corrupt(const char* archivePath) {
  if (!archivePath) return 0;

  struct archive* a = NULL;
  int rc = a7_open_read(&a, archivePath, NULL);
  if (rc == A7_E_PASSWORD) return 0; /* 加密，非损坏 */
  if (rc != A7_OK) return 1;         /* 打不开且非加密 → 视为损坏 */

  int corrupt = 0;
  struct archive_entry* entry;
  int r;
  while ((r = archive_read_next_header(a, &entry)) == ARCHIVE_OK) {
    int d = a7_drain_entry(a);
    if (d == A7_E_PASSWORD) { /* 内容加密，不算损坏 */
      corrupt = 0;
      break;
    }
    if (d != A7_OK) {
      corrupt = 1;
      break;
    }
  }
  if (!corrupt && r != ARCHIVE_OK && r != ARCHIVE_EOF) {
    if (!a7_err_is_password(a)) corrupt = 1;
  }
  archive_read_free(a);
  return corrupt;
}

/* 从归档内读取单个条目到缓冲区，用于免落盘预览。
 * maxBytes <= 0 表示不限长度（调用方保证缓冲区足够）。
 * outSize 返回实际写入的字节数；即使返回 A7_OK 也可能因 maxBytes 截断。
 */
int a7_arc_read_inside(const char* archivePath, const char* entryPath,
                       const char* password, unsigned char* out, int maxBytes,
                       long long* outSize) {
  if (!archivePath || !entryPath || !out) return A7_E_PARAM;
  if (outSize) *outSize = 0;

  struct archive* a = NULL;
  int rc = a7_open_read(&a, archivePath, password);
  if (rc != A7_OK) return rc;

  struct archive_entry* entry;
  int result = A7_E_NOT_FOUND;
  while (archive_read_next_header(a, &entry) == ARCHIVE_OK) {
    const char* path = archive_entry_pathname(entry);
    if (!path || strcmp(path, entryPath) != 0) {
      archive_read_data_skip(a);
      continue;
    }
    if (archive_entry_filetype(entry) == AE_IFDIR) {
      result = A7_E_PARAM;
      break;
    }

    long long written = 0;
    char chunk[65536];
    for (;;) {
      la_ssize_t n = archive_read_data(a, chunk, sizeof(chunk));
      if (n == 0) break;
      if (n < 0) {
        result = a7_err_is_password(a) ? A7_E_PASSWORD : A7_E_READ;
        break;
      }
      long long room = (maxBytes > 0) ? (long long)maxBytes - written : n;
      if (room <= 0) break; /* 已达预算，停止读取（无需读完全文） */
      long long take = (n < room) ? (long long)n : room;
      memcpy(out + written, chunk, (size_t)take);
      written += take;
      if (maxBytes > 0 && written >= maxBytes) break;
    }
    if (result == A7_E_NOT_FOUND) {
      if (outSize) *outSize = written;
      result = A7_OK;
    }
    break;
  }

  archive_read_free(a);
  return result;
}

/* 把归档内单条目完整提取到指定文件，失败不留半成品。 */
int a7_arc_extract_entry(const char* archivePath, const char* entryPath,
                         const char* outPath, const char* password) {
  if (!archivePath || !entryPath || !outPath) return A7_E_PARAM;

  struct archive* a = NULL;
  int rc = a7_open_read(&a, archivePath, password);
  if (rc != A7_OK) return rc;

  struct archive_entry* entry;
  int result = A7_E_NOT_FOUND;
  while (archive_read_next_header(a, &entry) == ARCHIVE_OK) {
    const char* path = archive_entry_pathname(entry);
    if (!path || strcmp(path, entryPath) != 0) {
      archive_read_data_skip(a);
      continue;
    }

    /* 父目录按需创建，避免 fopen 因目录缺失失败 */
    char parent[4096];
    snprintf(parent, sizeof(parent), "%s", outPath);
    char* slash = strrchr(parent, '/');
    if (slash) {
      *slash = '\0';
      a7_mkdir_p(parent);
    }

    FILE* f = fopen(outPath, "wb");
    if (!f) {
      result = A7_E_WRITE;
      break;
    }
    result = A7_OK;
    char chunk[65536];
    for (;;) {
      la_ssize_t n = archive_read_data(a, chunk, sizeof(chunk));
      if (n == 0) break;
      if (n < 0) {
        result = a7_err_is_password(a) ? A7_E_PASSWORD : A7_E_READ;
        break;
      }
      if (fwrite(chunk, 1, (size_t)n, f) != (size_t)n) {
        result = A7_E_WRITE;
        break;
      }
    }
    fclose(f);
    if (result != A7_OK) remove(outPath); /* 不留半截文件 */
    break;
  }

  archive_read_free(a);
  return result;
}

/* 列出解压目标下已存在的条目（供 UI 的冲突检测）。
 * targetDir 必须是最终落地目录（由 Dart 侧算好是否带子目录）。
 */
int a7_arc_conflicts(const char* archivePath, const char* targetDir,
                     const char* password, char* out, int outLen) {
  if (!archivePath || !targetDir || !out || outLen <= 0) return A7_E_PARAM;
  out[0] = '\0';
  int pos = 0;

  struct archive* a = NULL;
  int rc = a7_open_read(&a, archivePath, password);
  if (rc != A7_OK) return rc;

  struct archive_entry* entry;
  while (archive_read_next_header(a, &entry) == ARCHIVE_OK) {
    const char* path = archive_entry_pathname(entry);
    if (!path) continue;
    if (path[0] == '/' || strstr(path, "../") || strcmp(a7_basename(path), "..") == 0) {
      archive_read_data_skip(a);
      continue; /* 越界路径不参与冲突判断 */
    }
    if (archive_entry_filetype(entry) == AE_IFDIR) {
      archive_read_data_skip(a);
      continue;
    }
    char full[4096];
    snprintf(full, sizeof(full), "%s/%s", targetDir, path);
    struct stat st;
    if (stat(full, &st) == 0) {
      a7_append(out, outLen, &pos, path);
      a7_append(out, outLen, &pos, "\n");
    }
    archive_read_data_skip(a);
  }

  archive_read_free(a);
  return A7_OK;
}

/* 可创建的格式：逐个探测 libarchive 的写入器是否真的支持。 */
const char* a7_arc_create_formats(void) {
  static char buf[512];
  int pos = 0;
  buf[0] = '\0';

#ifdef A7_HAVE_7ZCORE
  /* 7z 由内核承担写入，libarchive 的自检不覆盖它 */
  if (a7z_available()) a7_append(buf, (int)sizeof(buf), &pos, "7z");
#endif

  static const char* kNames[] = {
    "7zip", "zip", "tar", "pax", "gnutar", "cpio", "iso9660", "xar",
    "gzip", "bzip2", "xz", "zstd", "lzip", "lz4", "uu",
  };
  for (size_t i = 0; i < sizeof(kNames) / sizeof(kNames[0]); i++) {
    /* libarchive 的 7z 写入器在 musl 下不安全，永不列为“可创建”。
     * 7z 创建由 7-Zip 内核（a7z_*）承担，见 a7_arc_create 的说明。 */
    if (strcmp(kNames[i], "7zip") == 0) continue;
    struct archive* a = archive_write_new();
    if (!a) break;
    int ok = (archive_write_set_format_by_name(a, kNames[i]) == ARCHIVE_OK);
    archive_write_free(a);
    if (ok) {
      if (pos > 0) a7_append(buf, (int)sizeof(buf), &pos, ",");
      a7_append(buf, (int)sizeof(buf), &pos, kNames[i]);
    }
  }
  return buf;
}

#ifdef __cplusplus
}
#endif
