/*
 * P1-B 验证探针：验证 7-Zip 内核适配层（a7z_*）在真实设备上的行为。
 *
 * 覆盖：格式表、加密归档（内容 + 文件名）、分卷、条目级读取、
 *       解压覆盖策略、错误信息。
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <signal.h>
#include <ucontext.h>
#include <unistd.h>
#include <fcntl.h>
#include <dlfcn.h>
#include <pthread.h>

static void on_crash(int sig, siginfo_t* si, void* uc_) {
  ucontext_t* uc = (ucontext_t*)uc_;
  unsigned long rip = 0;
#if defined(__x86_64__)
  rip = (unsigned long)uc->uc_mcontext.gregs[REG_RIP];
#endif
  char buf[512];
  Dl_info info;
  const char* mod = "?";
  const char* sym = "?";
  unsigned long modBase = 0;
  if (rip && dladdr((void*)rip, &info)) {
    if (info.dli_fname) mod = info.dli_fname;
    if (info.dli_sname) sym = info.dli_sname;
    modBase = (unsigned long)info.dli_fbase;
  }
  int n = snprintf(buf, sizeof(buf),
                   "\nA7_CRASH sig=%d addr=%p rip=0x%lx mod=%s base=0x%lx sym=%s\n",
                   sig, si ? si->si_addr : NULL, rip, mod, modBase, sym);
  write(2, buf, (size_t)n);
  int fd = open("/proc/self/maps", O_RDONLY);
  if (fd >= 0) {
    /* 流式扫描，避免整表超过缓冲 */
    char chunk[4096];
    char line[1024];
    size_t ln = 0;
    ssize_t r;
    while ((r = read(fd, chunk, sizeof(chunk))) > 0) {
      for (ssize_t i = 0; i < r; i++) {
        const char c = chunk[i];
        if (c == '\n') {
          line[ln] = 0;
          if (strstr(line, "lib7zbridge.so")) {
            write(2, "MAP ", 4);
            write(2, line, ln);
            write(2, "\n", 1);
          }
          ln = 0;
        } else if (ln + 1 < sizeof(line)) {
          line[ln++] = c;
        }
      }
    }
    close(fd);
  }
  _exit(3);
}

extern int a7z_available(void);
extern const char* a7z_version(void);
extern const char* a7z_last_error(void);
extern const char* a7z_write_formats(void);
extern void* a7z_open(const char* path, const char* password, int* err);
extern void a7z_close(void* handle);
extern int a7z_item_count(void* handle);
extern int a7z_item_info(void* handle, int index, char* out, int outLen);
extern int a7z_extract(void* handle, const char* outDir, int overwrite,
                       int keepStructure, int testMode, const char* password);
extern int a7z_read_item(void* handle, int index, unsigned char* out,
                         int maxBytes, long long* outSize);
extern int a7z_create_ex(const char* arcPath, const char* const* inputs,
                         int count, const char* format, int level,
                         const char* password, int encryptNames,
                         long long volumeSize, int threads, int solid);

static int g_fail = 0;

static void check(int cond, const char* what) {
  printf("%s %s\n", cond ? "PASS" : "FAIL", what);
  fflush(stdout);
  if (!cond) g_fail = 1;
}

static int write_text(const char* path, const char* text) {
  FILE* f = fopen(path, "wb");
  if (!f) return 0;
  const size_t n = strlen(text);
  const int ok = (fwrite(text, 1, n, f) == n);
  fclose(f);
  return ok;
}

static int count_items(void* h, const char** needle) {
  const int n = a7z_item_count(h);
  if (n < 0) return -1;
  int found = 0;
  char buf[4096];
  for (int i = 0; i < n; i++) {
    buf[0] = 0;
    if (a7z_item_info(h, i, buf, (int)sizeof(buf)) != 0) continue;
    if (needle && *needle && strstr(buf, *needle)) found = 1;
  }
  return needle ? found : n;
}

static int probe_main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_sigaction = on_crash;
  sa.sa_flags = SA_SIGINFO;
  sigaction(SIGSEGV, &sa, NULL);

  printf("A7_P1B_AVAILABLE=%d\n", a7z_available());
  if (!a7z_available()) {
    printf("A7_P1B_ERROR=%s\n", a7z_last_error());
    return 2;
  }
  printf("A7_P1B_VERSION=%s\n", a7z_version());
  const char* wf = a7z_write_formats();
  printf("A7_P1B_WRITE_FORMATS=%s\n", wf ? wf : "(null)");
  check(wf && strstr(wf, "7z") != NULL, "可创建格式含 7z");
  check(wf && strstr(wf, "zip") != NULL, "可创建格式含 zip");

  /* 准备输入目录 */
  remove("p1b_data.txt");
  check(write_text("p1b_data.txt",
                   "ARCHIVE7-P1B-7ZCORE-PAYLOAD-abcdefghijklmnopqrstuvwxyz"),
        "写入输入文件");

  const char* files[1] = {"p1b_data.txt"};

  /* ---- 1. 明文归档（格式可用 A7_PROBE_FORMAT 覆盖）---- */
  const char* envFmt = getenv("A7_PROBE_FORMAT");
  const char* fmt = (envFmt && envFmt[0]) ? envFmt : "7z";
  char arcName[64];
  snprintf(arcName, sizeof(arcName), "p1b_plain.%s", fmt);
  printf("A7_P1B_FORMAT=%s\n", fmt);
  remove(arcName);
  int rc = a7z_create_ex(arcName, files, 1, fmt, 5, NULL, 0, 0, 0, 1);
  printf("A7_P1B_CREATE_PLAIN=%d (%s)\n", rc, a7z_last_error());
  check(rc == 0, "创建明文 7z");

  struct stat st;
  check(stat(arcName, &st) == 0 && st.st_size > 0, "明文归档非空");

  int err = 0;
  void* h = a7z_open(arcName, NULL, &err);
  check(h != NULL, "打开明文归档");
  if (h) {
    const char* needle = "p1b_data.txt";
    check(count_items(h, &needle) == 1, "列表含输入文件");
    a7z_close(h);
  }

  /* ---- 2. 加密 7z（内容 + 文件名）---- */
  remove("p1b_enc.7z");
  rc = a7z_create_ex("p1b_enc.7z", files, 1, "7z", 5, "Secret123", 1, 0, 0, 1);
  printf("A7_P1B_CREATE_ENC=%d (%s)\n", rc, a7z_last_error());
  check(rc == 0, "创建加密 7z（含文件名加密）");

  /* 无密码打开应失败 */
  err = 0;
  void* hNo = a7z_open("p1b_enc.7z", NULL, &err);
  printf("A7_P1B_OPEN_NO_PW=%p ERR=%s\n", hNo, a7z_last_error());
  check(hNo == NULL, "无密码打不开加密归档");
  if (hNo) a7z_close(hNo);

  /* 错误密码应失败 */
  err = 0;
  void* hBad = a7z_open("p1b_enc.7z", "wrong-pw", &err);
  check(hBad == NULL, "错误密码打不开加密归档");
  if (hBad) a7z_close(hBad);

  /* 正确密码应成功，且能读出内容 */
  err = 0;
  void* hEnc = a7z_open("p1b_enc.7z", "Secret123", &err);
  printf("A7_P1B_OPEN_OK=%p ERR=%s\n", hEnc, a7z_last_error());
  check(hEnc != NULL, "正确密码可打开加密归档");
  if (hEnc) {
    const int n = a7z_item_count(hEnc);
    printf("A7_P1B_ENC_ITEMS=%d\n", n);
    check(n == 1, "加密归档条目数正确");
    if (n == 1) {
      unsigned char buf[256];
      long long got = 0;
      int rr = a7z_read_item(hEnc, 0, buf, (int)sizeof(buf) - 1, &got);
      buf[got > 0 ? got : 0] = 0;
      printf("A7_P1B_READ=%d SIZE=%lld CONTENT=%s\n", rr, got, (char*)buf);
      check(rr == 0 && got > 0, "条目级读取成功");
      check(strstr((char*)buf, "ARCHIVE7-P1B") != NULL, "读取内容正确");
    }
    a7z_close(hEnc);
  }

  /* ---- 3. 分卷 ---- */
  remove("p1b_vol.7z.001");
  remove("p1b_vol.7z.002");
  remove("p1b_vol.7z.003");
  rc = a7z_create_ex("p1b_vol.7z", files, 1, "7z", 0, NULL, 0, 64, 0, 1);
  printf("A7_P1B_CREATE_VOL=%d (%s)\n", rc, a7z_last_error());
  check(rc == 0, "创建分卷归档");
  check(stat("p1b_vol.7z.001", &st) == 0, "存在 .001 分卷");

  /* ---- 4. 解压与覆盖策略 ---- */
  system("rm -rf p1b_out");
  err = 0;
  void* hx = a7z_open(arcName, NULL, &err);
  check(hx != NULL, "打开用于解压");
  if (hx) {
    int xr = a7z_extract(hx, "p1b_out", 1, 1, 0, NULL);
    printf("A7_P1B_EXTRACT=%d (%s)\n", xr, a7z_last_error());
    check(xr == 0, "解压成功");
    check(stat("p1b_out/p1b_data.txt", &st) == 0, "解出文件存在");
    /* 再次解压 + skip 策略应成功且不报错 */
    int xr2 = a7z_extract(hx, "p1b_out", 2, 1, 0, NULL);
    check(xr2 == 0, "skip 覆盖策略成功");
    a7z_close(hx);
  }

  printf("A7_P1B_OK=%d\n", g_fail ? 0 : 1);
  return g_fail;
}

struct probe_arg {
  int rc;
};

static void* probe_thread(void* p) {
  struct probe_arg* a = (struct probe_arg*)p;
  a->rc = probe_main();
  return NULL;
}

int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
  pthread_attr_t attr;
  pthread_t th;
  struct probe_arg arg = {-1};
  pthread_attr_init(&attr);
  pthread_attr_setstacksize(&attr, 16 * 1024 * 1024);
  if (pthread_create(&th, &attr, probe_thread, &arg) != 0) {
    printf("THREAD_FAIL\n");
    return 2;
  }
  pthread_join(th, NULL);
  pthread_attr_destroy(&attr);
  printf("A7_P1B_THREAD_OK=1\n");
  return arg.rc;
}
