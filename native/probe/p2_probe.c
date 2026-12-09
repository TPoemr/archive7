/*
 * P2 验证探针：桥接层 a7_arc_create 的 7z 路由。
 *
 * 目的：确认 Flutter 走的 C ABI（a7_arc_*）在启用 7-Zip 内核后
 *       能真正创建 7z（而非回退到 ZIP 或直接拒绝）。
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

extern int a7_arc_create(const char* archivePath, const char* const* files,
                         int fileCount, const char* format, int level,
                         const char* password);
extern const char* a7_arc_last_error(void);
extern const char* a7_arc_create_formats(void);
extern int a7_arc_list(const char* archivePath, char* out, int outLen);
extern int a7_arc_extract(const char* archivePath, const char* outDir,
                          const char* password);
extern int a7_arc_test(const char* archivePath, const char* password);
extern void* a7_arc_list_alloc(const char* archivePath, const char* password,
                               int* outLen, int* err);
extern void a7_arc_free_mem(void* p);

static int g_fail = 0;

static void check(int cond, const char* what) {
  printf("%s %s\n", cond ? "PASS" : "FAIL", what);
  fflush(stdout);
  if (!cond) g_fail = 1;
}

static int write_text(const char* path, const char* text) {
  FILE* f = fopen(path, "wb");
  if (!f) return 0;
  fwrite(text, 1, strlen(text), f);
  fclose(f);
  return 1;
}

int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
  printf("A7_P2_CREATE_FORMATS=%s\n", a7_arc_create_formats());

  const char* txt = "p2_payload.txt";
  check(write_text(txt, "ARCHIVE7-P2-BRIDGE-7Z\n"), "写入输入文件");

  const char* files[1] = {txt};
  const char* arc = "p2_bridge.7z";
  remove(arc);

  int rc = a7_arc_create(arc, files, 1, "7z", 5, NULL);
  printf("A7_P2_CREATE7Z rc=%d err=%s\n", rc, a7_arc_last_error());
  check(rc == 0, "a7_arc_create 创建 7z");

  struct stat st;
  check(stat(arc, &st) == 0 && st.st_size > 0, "7z 产物非空");
  /* 7z 魔数 '7' 'z' 0xBC 0xAF 0x27 0x1C */
  {
    unsigned char sig[6] = {0};
    FILE* f = fopen(arc, "rb");
    if (f) {
      if (fread(sig, 1, 6, f) != 6) sig[0] = 0;
      fclose(f);
    }
    const int okSig = (sig[0] == '7' && sig[1] == 'z' && sig[2] == 0xBC &&
                       sig[3] == 0xAF && sig[4] == 0x27 && sig[5] == 0x1C);
    check(okSig, "产物是真正的 7z（魔数校验）");
  }

  {
    char buf[4096];
    const int lr = a7_arc_list(arc, buf, (int)sizeof(buf));
    printf("A7_P2_LIST rc=%d\n", lr);
    check(lr == 0 && strstr(buf, "p2_payload.txt") != NULL, "列表含输入文件");
  }

  {
    char* p = a7_arc_list_alloc(arc, NULL, NULL, NULL);
    check(p != NULL, "a7_arc_list_alloc 可用");
    if (p) a7_arc_free_mem(p);
  }

  /* 加密 7z */
  const char* enc = "p2_bridge_enc.7z";
  remove(enc);
  rc = a7_arc_create(enc, files, 1, "7z", 5, "P2Pass");
  printf("A7_P2_CREATE7Z_ENC rc=%d err=%s\n", rc, a7_arc_last_error());
  check(rc == 0, "创建加密 7z");
  check(a7_arc_test(enc, "P2Pass") == 0, "加密 7z 校验通过");
  check(a7_arc_test(enc, NULL) != 0, "无密码校验失败");

  system("rm -rf p2_out");
  const int xr = a7_arc_extract(arc, "p2_out", NULL);
  printf("A7_P2_EXTRACT rc=%d err=%s\n", xr, a7_arc_last_error());
  check(xr == 0, "解压桥接层创建的 7z");
  check(stat("p2_out/p2_payload.txt", &st) == 0, "解出输入文件");

  printf("A7_P2_OK=%d\n", g_fail ? 0 : 1);
  return g_fail;
}
