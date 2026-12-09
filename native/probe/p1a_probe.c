#define _GNU_SOURCE  /* musl 的 REG_RIP/REG_RSP 仅在 _GNU_SOURCE 下可见 */
/*
 * P1-A 验证探针：在真实设备上验证读取类扩展 ABI 的行为。
 *
 * 覆盖：
 *   a7_arc_create_formats / a7_arc_is_encrypted / a7_arc_is_corrupt
 *   a7_arc_list_alloc / a7_arc_read_inside / a7_arc_extract_entry
 *   a7_arc_conflicts / a7_arc_list（固定缓冲兼容路径）
 *
 * 退出码 0 表示全部断言通过。
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <pthread.h>
#include <signal.h>
#include <unistd.h>
#include <execinfo.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <ucontext.h>

extern int a7_arc_available(void);
extern const char* a7_arc_version(void);
extern const char* a7_arc_formats(void);
extern const char* a7_arc_create_formats(void);
extern int a7_arc_create(const char* archivePath, const char* const* files,
                         int fileCount, const char* format, int level,
                         const char* password);
extern int a7_arc_list(const char* archivePath, char* out, int outLen);
extern int a7_arc_list_pw(const char* archivePath, const char* password,
                          char* out, int outLen);
extern char* a7_arc_list_alloc(const char* archivePath, const char* password,
                               int* outLen, int* err);
extern void a7_arc_free_mem(void* p);
extern int a7_arc_is_encrypted(const char* archivePath);
extern int a7_arc_is_corrupt(const char* archivePath);
extern int a7_arc_read_inside(const char* archivePath, const char* entryPath,
                              const char* password, unsigned char* out,
                              int maxBytes, long long* outSize);
extern int a7_arc_extract_entry(const char* archivePath, const char* entryPath,
                               const char* outPath, const char* password);
extern int a7_arc_conflicts(const char* archivePath, const char* targetDir,
                            const char* password, char* out, int outLen);
extern const char* a7_arc_last_error(void);

static int g_fail = 0;

static void check(int cond, const char* what) {
  printf("%s %s\n", cond ? "PASS" : "FAIL", what);
  fflush(stdout);
  if (!cond) g_fail = 1;
}

/* 逐步打点：崩溃时能定位到具体 ABI 调用 */
static void step(const char* what) {
  printf("STEP %s\n", what);
  fflush(stdout);
}

static int write_text(const char* path, const char* text) {
  FILE* f = fopen(path, "wb");
  if (!f) return 0;
  size_t n = strlen(text);
  int ok = (fwrite(text, 1, n, f) == n);
  fclose(f);
  return ok;
}


/* 崩溃兜底：打印故障地址、模块加载区间与回溯 PC，便于离线符号化。 */
static void crash_handler(int sig, siginfo_t* si, void* uc_) {
  ucontext_t* uc = (ucontext_t*)uc_;
  char buf[256];
  unsigned long rip = 0, rsp = 0;
#if defined(__x86_64__)
  rip = (unsigned long)uc->uc_mcontext.gregs[REG_RIP];
  rsp = (unsigned long)uc->uc_mcontext.gregs[REG_RSP];
#elif defined(__aarch64__)
  rip = (unsigned long)uc->uc_mcontext.pc;
  rsp = (unsigned long)uc->uc_mcontext.sp;
#endif
  int n = snprintf(buf, sizeof(buf),
                   "\nA7_CRASH_SIGNAL=%d ADDR=%p RIP=0x%lx RSP=0x%lx\n", sig,
                   si ? si->si_addr : NULL, rip, rsp);
  write(2, buf, (size_t)n);

  int fd = open("/proc/self/maps", O_RDONLY);
  if (fd >= 0) {
    char map[16384];
    ssize_t total = 0, r;
    while ((r = read(fd, map + total, sizeof(map) - 1 - (size_t)total)) > 0) {
      total += r;
      if ((size_t)total >= sizeof(map) - 1) break;
    }
    close(fd);
    map[total] = 0;
    char* line = map;
    while (line && *line) {
      char* nl = strchr(line, '\n');
      if (nl) *nl = 0;
      if (strstr(line, "lib7zbridge.so")) {
        write(2, "A7_MAP ", 7);
        write(2, line, strlen(line));
        write(2, "\n", 1);
      }
      line = nl ? nl + 1 : NULL;
    }
  }
  _exit(3);
}

static int probe_main(void) {
  setvbuf(stdout, NULL, _IONBF, 0); /* 崩溃现场也要能看到已完成的断言 */
  step("available");
  printf("A7_P1A_AVAILABLE=%d\n", a7_arc_available());

  step("version");
  printf("A7_P1A_VERSION=%s\n", a7_arc_version());

  step("create_formats");
  const char* formats = a7_arc_create_formats();
  printf("A7_P1A_CREATE_FORMATS=%s\n", formats ? formats : "(null)");
  check(formats && strstr(formats, "zip") != NULL, "create_formats 含 zip");
  /* 7z 写入在 7-Zip 内核接入前必须不列为可创建，否则会触发 libarchive 缺陷 */
  check(formats && strstr(formats, "7zip") == NULL,
        "create_formats 不含 7zip（避免不安全写入）");

  /* 准备输入 */
  const char* payload = "ARCHIVE7-P1A-PROBE-PAYLOAD-0123456789";
  check(write_text("p1a_input.txt", payload), "写入输入文件");

  /* 格式可通过 A7_PROBE_FORMAT 覆盖，便于逐格式定位写入器问题 */
  const char* envFmt = getenv("A7_PROBE_FORMAT");
  const char* fmt = (envFmt && envFmt[0]) ? envFmt : "zip";
  char arcName[128];
  snprintf(arcName, sizeof(arcName), "p1a_plain.%s", fmt);
  step("create");
  printf("A7_P1A_FORMAT=%s\n", fmt);

  const char* files[1] = {"p1a_input.txt"};

  /* 回归护栏：7z 写入必须安全拒绝，而不是走到 libarchive 的缺陷路径 */
  remove("p1a_reject.7z");
  int rcReject = a7_arc_create("p1a_reject.7z", files, 1, "7z", 5, NULL);
  printf("A7_P1A_7Z_REJECT_RC=%d\n", rcReject);
  printf("A7_P1A_7Z_REJECT_MSG=%s\n", a7_arc_last_error());
  check(rcReject != 0, "7z 写入被安全拒绝（不崩溃）");

  int rc = a7_arc_create(arcName, files, 1, fmt, 5, NULL);
  printf("A7_P1A_CREATE_RC=%d\n", rc);
  check(rc == 0, "创建明文归档");

  struct stat st;
  check(stat(arcName, &st) == 0 && st.st_size > 0, "归档文件非空");

  /* 加密探测：明文应为 0 */
  int enc = a7_arc_is_encrypted(arcName);
  printf("A7_P1A_ENC_PLAIN=%d\n", enc);
  check(enc == 0, "明文归档 is_encrypted==0");

  /* 损坏探测：完好应为 0 */
  int corrupt = a7_arc_is_corrupt(arcName);
  printf("A7_P1A_CORRUPT_PLAIN=%d\n", corrupt);
  check(corrupt == 0, "完好归档 is_corrupt==0");

  /* 动态列表 */
  int len = 0, err = 0;
  char* listing = a7_arc_list_alloc(arcName, NULL, &len, &err);
  printf("A7_P1A_LIST_ERR=%d LEN=%d\n", err, len);
  check(listing != NULL && err == 0, "list_alloc 成功");
  check(listing && strstr(listing, "p1a_input.txt") != NULL,
        "列表含输入文件名");
  if (listing) a7_arc_free_mem(listing);

  /* 固定缓冲兼容路径（a7_arc_list） */
  char small[8192];
  int rc2 = a7_arc_list(arcName, small, (int)sizeof(small));
  check(rc2 == 0 && strstr(small, "p1a_input.txt") != NULL,
        "固定缓冲 list 仍可用");

  /* read_inside：读取内容并比对 */
  unsigned char buf[512];
  long long got = 0;
  int rc3 = a7_arc_read_inside(arcName, "p1a_input.txt", NULL, buf,
                               (int)sizeof(buf) - 1, &got);
  printf("A7_P1A_READ_RC=%d SIZE=%lld\n", rc3, got);
  check(rc3 == 0 && got == (long long)strlen(payload), "read_inside 长度正确");
  if (rc3 == 0 && got > 0) {
    buf[got] = '\0';
    check(strcmp((const char*)buf, payload) == 0, "read_inside 内容一致");
  }

  /* read_inside 截断：只取 8 字节 */
  long long cut = 0;
  int rc4 = a7_arc_read_inside(arcName, "p1a_input.txt", NULL, buf, 8,
                               &cut);
  check(rc4 == 0 && cut == 8, "read_inside 支持 maxBytes 截断");

  /* 不存在的条目 */
  long long none = 0;
  int rc5 = a7_arc_read_inside(arcName, "no_such_entry", NULL, buf, 64,
                               &none);
  printf("A7_P1A_READ_MISSING_RC=%d\n", rc5);
  check(rc5 != 0, "缺失条目返回非 0");

  /* extract_entry */
  remove("p1a_out.txt");
  int rc6 = a7_arc_extract_entry(arcName, "p1a_input.txt", "p1a_out.txt",
                                 NULL);
  printf("A7_P1A_EXTRACT_ENTRY_RC=%d\n", rc6);
  check(rc6 == 0, "extract_entry 成功");
  FILE* f = fopen("p1a_out.txt", "rb");
  check(f != NULL, "extract_entry 产出文件");
  if (f) {
    char rd[256];
    size_t n = fread(rd, 1, sizeof(rd) - 1, f);
    rd[n] = '\0';
    fclose(f);
    check(strcmp(rd, payload) == 0, "extract_entry 内容一致");
  }

  /* conflicts：同一目标目录下再次解压应检出冲突 */
  char conflicts[4096];
  int rc7 = a7_arc_conflicts(arcName, ".", NULL, conflicts,
                             (int)sizeof(conflicts));
  printf("A7_P1A_CONFLICTS_RC=%d LIST=%s\n", rc7, conflicts);
  check(rc7 == 0, "conflicts 调用成功");
  check(strstr(conflicts, "p1a_input.txt") != NULL, "conflicts 检出已存在文件");

  /* 损坏归档探测：截断文件应判定为损坏 */
  FILE* src = fopen(arcName, "rb");
  FILE* dst = fopen("p1a_broken.7z", "wb");
  if (src && dst) {
    char tmp[64];
    size_t n = fread(tmp, 1, sizeof(tmp), src); /* 只保留头部一小段 */
    fwrite(tmp, 1, n, dst);
    fclose(src);
    fclose(dst);
    int c2 = a7_arc_is_corrupt("p1a_broken.7z");
    printf("A7_P1A_CORRUPT_BROKEN=%d\n", c2);
    check(c2 == 1, "截断归档 is_corrupt==1");
  } else {
    check(0, "构造截断归档");
  }

  printf("A7_P1A_OK=%d\n", g_fail ? 0 : 1);
  return g_fail;
}

/* musl 主线程栈默认仅约 128KB，libarchive 的 7z 写入路径会栈溢出。
 * 用带大栈的线程运行，同时验证「栈不足」这一假设。 */
struct probe_arg {
  int rc;
};

static void* probe_thread(void* p) {
  struct probe_arg* arg = (struct probe_arg*)p;
  arg->rc = probe_main();
  return NULL;
}

int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
  pthread_attr_t attr;
  pthread_t th;
  struct probe_arg arg = {-1};
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_sigaction = crash_handler;
  sa.sa_flags = SA_SIGINFO;
  sigaction(SIGSEGV, &sa, NULL);
  sigaction(SIGBUS, &sa, NULL);
  sigaction(SIGABRT, &sa, NULL);

  pthread_attr_init(&attr);
  pthread_attr_setstacksize(&attr, 8 * 1024 * 1024);
  if (pthread_create(&th, &attr, probe_thread, &arg) != 0) {
    printf("THREAD_CREATE_FAILED\n");
    return 2;
  }
  pthread_join(th, NULL);
  pthread_attr_destroy(&attr);
  printf("A7_P1A_THREAD_OK=1\n");
  return arg.rc;
}
