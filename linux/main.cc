#include "my_application.h"

#include <cstdlib>
#include <cstring>
#include <string>

#ifdef __linux__
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#endif

// GApplication 唯一实例会把二次启动转发给已运行进程，但原生激活不会自动
// 把新进程的文件参数送进已经运行的 Dart isolate。这里用用户私有 Unix
// socket 先转发命令行；没有运行实例时才继续正常启动窗口。
static bool forward_to_running_instance(int argc, char** argv) {
#ifdef __linux__
  if (argc <= 1) return false;
  const char* runtime = std::getenv("XDG_RUNTIME_DIR");
  if (runtime == nullptr || runtime[0] == '\0') return false;

  std::string path(runtime);
  path += "/com.archive7.studio-cli.sock";
  constexpr size_t kUnixPathMax =
      sizeof(((sockaddr_un*)nullptr)->sun_path);
  if (path.size() >= kUnixPathMax) return false;

  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return false;
  sockaddr_un address{};
  address.sun_family = AF_UNIX;
  std::strncpy(address.sun_path, path.c_str(), sizeof(address.sun_path) - 1);
  if (connect(fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) != 0) {
    close(fd);
    return false;
  }

  for (int i = 1; i < argc; i++) {
    const char* arg = argv[i];
    size_t length = std::strlen(arg);
    size_t sent = 0;
    while (sent < length) {
      ssize_t n = write(fd, arg + sent, length - sent);
      if (n <= 0) {
        close(fd);
        return false;
      }
      sent += static_cast<size_t>(n);
    }
    if (write(fd, "", 1) != 1) {
      close(fd);
      return false;
    }
  }
  close(fd);
  return true;
#else
  return false;
#endif
}

int main(int argc, char** argv) {
  if (forward_to_running_instance(argc, argv)) {
    return 0;
  }

  // Flutter 3.24 在部分 NVIDIA Wayland 驱动上无法创建 EGL/GLArea。
  // 有 XWayland 时默认使用 X11 后端；用户显式设置 GDK_BACKEND 时保持其选择。
  const char* backend = std::getenv("GDK_BACKEND");
  const char* wayland = std::getenv("WAYLAND_DISPLAY");
  const char* x11 = std::getenv("DISPLAY");
  if ((backend == nullptr || backend[0] == '\0') && wayland != nullptr &&
      x11 != nullptr) {
    setenv("GDK_BACKEND", "x11", 0);
  }

  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
