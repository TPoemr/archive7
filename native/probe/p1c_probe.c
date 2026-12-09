/*
 * P1-C 验证探针：7-Zip 内核的读取路径。
 *
 * 用法：a7_p1c_probe <plain.7z> <enc.7z> [password]
 * 断言：明文可列出/读取/解压；加密包无密码失败、正确密码成功。
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

extern int a7z_available(void);
extern const char* a7z_last_error(void);
extern void* a7z_open(const char* path, const char* password, int* err);
extern void a7z_close(void* handle);
extern int a7z_item_count(void* handle);
extern int a7z_item_info(void* handle, int index, char* out, int outLen);
extern int a7z_extract(void* handle, const char* outDir, int overwrite,
                       int keepStructure, int testMode, const char* password);
extern int a7z_read_item(void* handle, int index, unsigned char* out,
                         int maxBytes, long long* outSize);

static int g_fail = 0;

static void check(int cond, const char* what) {
  printf("%s %s\n", cond ? "PASS" : "FAIL", what);
  fflush(stdout);
  if (!cond) g_fail = 1;
}

/* 在所有条目里找名字含 needle 的索引 */
static int find_item(void* h, const char* needle) {
  const int n = a7z_item_count(h);
  if (n < 0) return -1;
  char buf[2048];
  for (int i = 0; i < n; i++) {
    buf[0] = 0;
    if (a7z_item_info(h, i, buf, (int)sizeof(buf)) != 0) continue;
    if (strstr(buf, needle)) return i;
  }
  return -1;
}

int main(int argc, char** argv) {
  setvbuf(stdout, NULL, _IONBF, 0);
  if (argc < 3) {
    printf("usage: %s <plain.7z> <enc.7z> [password]\n", argv[0]);
    return 2;
  }
  const char* plain = argv[1];
  const char* enc = argv[2];
  const char* pw = (argc > 3) ? argv[3] : "Pass123";

  printf("A7_P1C_AVAILABLE=%d\n", a7z_available());
  if (!a7z_available()) {
    printf("A7_P1C_ERROR=%s\n", a7z_last_error());
    return 2;
  }

  /* ---- 明文包 ---- */
  int err = 0;
  void* h = a7z_open(plain, NULL, &err);
  printf("A7_P1C_OPEN_PLAIN=%p ERR=%s\n", h, a7z_last_error());
  check(h != NULL, "打开明文 7z");
  if (h) {
    const int n = a7z_item_count(h);
    printf("A7_P1C_PLAIN_ITEMS=%d\n", n);
    check(n >= 2, "明文条目数 >= 2");

    const int idx = find_item(h, "r.txt");
    check(idx >= 0, "找到 r.txt");
    if (idx >= 0) {
      unsigned char buf[256];
      long long got = 0;
      const int rc = a7z_read_item(h, idx, buf, (int)sizeof(buf) - 1, &got);
      if (got > 0 && got < (long long)sizeof(buf)) buf[got] = 0;
      printf("A7_P1C_READ rc=%d size=%lld\n", rc, got);
      check(rc == 0 && got > 0, "条目级读取成功");
      check(got > 0 && strstr((char*)buf, "READ-PATH") != NULL, "内容正确");
    }

    /* 全量解压（含子目录） */
    system("rm -rf p1c_out");
    const int xr = a7z_extract(h, "p1c_out", 1, 1, 0, NULL);
    printf("A7_P1C_EXTRACT=%d (%s)\n", xr, a7z_last_error());
    check(xr == 0, "明文解压成功");
    struct stat st;
    check(stat("p1c_out/r.txt", &st) == 0, "解出 r.txt");
    check(stat("p1c_out/sub/n.txt", &st) == 0, "解出 sub/n.txt（保持结构）");

    /* 测试模式（校验） */
    const int tr = a7z_extract(h, "p1c_out", 1, 1, 1, NULL);
    printf("A7_P1C_TEST=%d (%s)\n", tr, a7z_last_error());
    check(tr == 0, "完整性校验通过");
    a7z_close(h);
  }

  /* ---- 加密包 ---- */
  err = 0;
  void* hNo = a7z_open(enc, NULL, &err);
  printf("A7_P1C_OPEN_ENC_NO_PW=%p ERR=%s\n", hNo, a7z_last_error());
  check(hNo == NULL, "无密码打不开加密包");
  if (hNo) a7z_close(hNo);

  err = 0;
  void* hBad = a7z_open(enc, "wrong", &err);
  check(hBad == NULL, "错误密码打不开加密包");
  if (hBad) a7z_close(hBad);

  err = 0;
  void* hEnc = a7z_open(enc, pw, &err);
  printf("A7_P1C_OPEN_ENC=%p ERR=%s\n", hEnc, a7z_last_error());
  check(hEnc != NULL, "正确密码打开加密包（文件名加密）");
  if (hEnc) {
    check(a7z_item_count(hEnc) >= 1, "加密包可列出条目");
    const int idx = find_item(hEnc, "r.txt");
    if (idx >= 0) {
      unsigned char buf[256];
      long long got = 0;
      const int rc = a7z_read_item(hEnc, idx, buf, (int)sizeof(buf) - 1, &got);
      if (got > 0 && got < (long long)sizeof(buf)) buf[got] = 0;
      check(rc == 0 && got > 0 && strstr((char*)buf, "READ-PATH") != NULL,
            "加密条目内容正确");
    } else {
      check(0, "加密包内找到 r.txt");
    }
    a7z_close(hEnc);
  }

  printf("A7_P1C_OK=%d\n", g_fail ? 0 : 1);
  return g_fail;
}
