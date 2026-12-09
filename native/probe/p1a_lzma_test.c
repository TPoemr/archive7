/*
 * 隔离实验：直接调用 libarchive（符号来自 lib7zbridge.so），
 * 比较 7z writer 在 copy 与默认（LZMA2）方法下的行为，
 * 用于判断设备侧崩溃是否由缺失 LZMA 编码器引起。
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <string.h>
#include <signal.h>
#include <ucontext.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdlib.h>

static void on_crash(int sig, siginfo_t* si, void* uc_) {
  ucontext_t* uc = (ucontext_t*)uc_;
  char buf[512];
  unsigned long rip = 0;
#if defined(__x86_64__)
  rip = (unsigned long)uc->uc_mcontext.gregs[REG_RIP];
#endif
  int n = snprintf(buf, sizeof(buf), "CRASH sig=%d addr=%p rip=0x%lx\n", sig,
                   si ? si->si_addr : NULL, rip);
  write(2, buf, (size_t)n);
  int fd = open("/proc/self/maps", O_RDONLY);
  if (fd >= 0) {
    char m[8192];
    ssize_t t = read(fd, m, sizeof(m) - 1);
    close(fd);
    if (t > 0) {
      m[t] = 0;
      char* l = m;
      while (l && *l) {
        char* nl = strchr(l, '\n');
        if (nl) *nl = 0;
        if (strstr(l, "lib7zbridge.so")) {
          write(2, "MAP ", 4);
          write(2, l, strlen(l));
          write(2, "\n", 1);
        }
        l = nl ? nl + 1 : NULL;
      }
    }
  }
  _exit(3);
}

#include "archive.h"
#include "archive_entry.h"

static int make(const char* path, const char* options) {
  printf("--- options=%s\n", options ? options : "(default)");
  fflush(stdout);

  struct archive* a = archive_write_new();
  printf("  new ok\n");
  fflush(stdout);

  int rc = archive_write_set_format_by_name(a, "7zip");
  printf("  set_format rc=%d\n", rc);
  fflush(stdout);

  if (options) {
    int orc = archive_write_set_options(a, options);
    printf("  set_options rc=%d err=%s\n", orc,
           archive_error_string(a) ? archive_error_string(a) : "-");
    fflush(stdout);
  }

  rc = archive_write_open_filename(a, path);
  printf("  open rc=%d\n", rc);
  fflush(stdout);
  if (rc != ARCHIVE_OK) {
    archive_write_free(a);
    return 1;
  }

  struct archive_entry* e = archive_entry_new();
  archive_entry_set_pathname(e, "hello.txt");
  archive_entry_set_size(e, 37);
  archive_entry_set_filetype(e, AE_IFREG);
  archive_entry_set_perm(e, 0644);
  rc = archive_write_header(a, e);
  printf("  header rc=%d\n", rc);
  fflush(stdout);
  archive_entry_free(e);

  const char* data = "ARCHIVE7-P1A-PROBE-PAYLOAD-0123456789";
  la_ssize_t w = archive_write_data(a, data, strlen(data));
  printf("  data rc=%lld\n", (long long)w);
  fflush(stdout);

  printf("  closing...\n");
  fflush(stdout);
  archive_write_close(a);
  printf("  closed\n");
  fflush(stdout);
  archive_write_free(a);
  printf("  freed\n");
  fflush(stdout);
  return 0;
}

int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_sigaction = on_crash;
  sa.sa_flags = SA_SIGINFO;
  sigaction(SIGSEGV, &sa, NULL);
  make("lz_copy.7z", "compression=copy");
  printf("COPY_DONE\n");
  make("lz_default.7z", NULL);
  printf("DEFAULT_DONE\n");
  return 0;
}
