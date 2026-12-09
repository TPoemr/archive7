#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

namespace {
bool ForwardCommandLine(const std::vector<std::string>& arguments);
}

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  ::SetLastError(ERROR_SUCCESS);
  HANDLE single_instance = ::CreateMutexW(
      nullptr, FALSE, L"Local\\ARCHIVE7_SINGLE_INSTANCE");
  if (single_instance != nullptr &&
      ::GetLastError() == ERROR_ALREADY_EXISTS) {
    auto arguments = GetCommandLineArguments();
    const bool forwarded = ForwardCommandLine(arguments);
    HWND existing = ::FindWindowW(nullptr, L"archive7");
    if (existing != nullptr) {
      ::ShowWindow(existing, SW_RESTORE);
      ::SetForegroundWindow(existing);
    }
    ::CloseHandle(single_instance);
    ::CoUninitialize();
    return forwarded ? EXIT_SUCCESS : EXIT_FAILURE;
  }

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"archive7", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}

namespace {

bool ForwardCommandLine(const std::vector<std::string>& arguments) {
  std::string payload;
  for (const auto& argument : arguments) {
    if (argument.empty()) continue;
    payload.append(argument);
    payload.push_back('\0');
  }
  if (payload.empty()) return true;

  const wchar_t* pipe_name = L"\\\\.\\pipe\\com.archive7.studio.cli";
  const ULONGLONG deadline = ::GetTickCount64() + 15000;
  while (::GetTickCount64() < deadline) {
    DWORD bytes_read = 0;
    if (::CallNamedPipeW(
            pipe_name, const_cast<char*>(payload.data()),
            static_cast<DWORD>(payload.size()), nullptr, 0, &bytes_read,
            100)) {
      return true;
    }
    const DWORD error = ::GetLastError();
    if (error != ERROR_PIPE_BUSY && error != ERROR_FILE_NOT_FOUND) {
      return false;
    }
    ::Sleep(100);
  }
  return false;
}

}  // namespace
