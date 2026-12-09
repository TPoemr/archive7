/*
 * ARCHIVE 7 — 7-Zip 内核适配层（C++ → C ABI）
 * ------------------------------------------------------------------
 * 目的：让鸿蒙端具备与桌面 7zz 等价的能力——加密归档、分卷、条目级读取、
 * 覆盖策略——而不是像 libarchive 那样只能读、且 7z 写入器在 musl 下不安全。
 *
 * 实现要点：
 *   - 直接使用 7-Zip 接口（IInArchive / IOutArchive），不经过 UI 层
 *     （Censor / UpdateOptions），避免引入 Windows 专属依赖。
 *   - 格式注册表直接用 ArchiveExports 的 GetNumberOfFormats / GetHandlerProperty2。
 *   - 分卷用本层 COutMultiVolStream 实现，行为对齐 7zz 的 -v。
 *   - 对外全部为 a7z_ 前缀 + extern "C"，供 7z_bridge.c 调用。
 */

#include <dirent.h>
#include <fcntl.h>
#include <locale.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include <string>
#include <vector>

#include "Common/MyInitGuid.h"  /* 唯一的 GUID 定义 TU（7-Zip 约定） */
#include "Common/MyWindows.h"
#include "Common/MyCom.h"
#include "Common/MyString.h"
#include "Common/StringConvert.h"

#include "Windows/PropVariant.h"
#include "Windows/FileDir.h"
#include "Windows/FileFind.h"

#include "7zVersion.h"

#include "IDecl.h"
#include "ICoder.h"
#include "Archive/IArchive.h"
#include "IPassword.h"
#include "IStream.h"
#include "Common/FileStreams.h"
#include "Common/RegisterArc.h"

/* UI/Common 层：与 7zz 命令行同源的归档内核入口。
 * 引入目的见文件头注释——写入路径改用 UpdateArchive()。 */
#include "Common/Wildcard.h"
#include "UI/Common/LoadCodecs.h"
#include "UI/Common/OpenArchive.h"
#include "UI/Common/Update.h"
#include "UI/Common/Property.h"
#include "UI/Common/ArchiveOpenCallback.h"
/* 本 TU 是唯一的 GUID 定义单元（MyInitGuid.h → INITGUID），
 * 把 UI 层用到的接口头一并引入，使 IFolderArchive* / IGetProp 等 IID 在此落地。 */
#include "UI/Common/ArchiveExtractCallback.h"
#include "UI/Common/IFileExtractCallback.h"

using namespace NWindows;
using namespace NFile;

namespace {

/* ================= 基础工具 ================= */

char g_error[512];

int TraceOn() {
  static int v = -1;
  if (v < 0) {
    const char* e = getenv("A7Z_TRACE");
    v = (e && e[0] == '1') ? 1 : 0;
  }
  return v;
}

#define A7Z_TRACE(...)                     \
  do {                                     \
    if (TraceOn()) {                       \
      fprintf(stderr, "[a7z] " __VA_ARGS__); \
      fprintf(stderr, "\n");                 \
      fflush(stderr);                      \
    }                                      \
  } while (0)

void SetError(const char* msg) {
  if (!msg) {
    g_error[0] = 0;
    return;
  }
  snprintf(g_error, sizeof(g_error), "%s", msg);
}

void SetErrorU(const UString& u) {
  const AString a = UnicodeStringToMultiByte(u, CP_UTF8);
  SetError(a.Ptr());
}

UString U8(const char* s) {
  if (!s) return UString();
  return GetUnicodeString(s, CP_UTF8);
}

std::string ToU8(const UString& u) {
  const AString a = UnicodeStringToMultiByte(u, CP_UTF8);
  return std::string(a.Ptr());
}

std::string BaseName(const std::string& p) {
  const size_t pos = p.find_last_of("/\\");
  return (pos == std::string::npos) ? p : p.substr(pos + 1);
}

std::string DirName(const std::string& p) {
  const size_t pos = p.find_last_of('/');
  return (pos == std::string::npos) ? std::string() : p.substr(0, pos);
}

std::string JoinPath(const std::string& a, const std::string& b) {
  if (a.empty()) return b;
  if (a.back() == '/') return a + b;
  return a + "/" + b;
}

bool ExistsOnDisk(const std::string& p) {
  NFind::CFileInfo fi;
  return fi.Find(p.c_str());
}

/* 生成不冲突的“保留两者”文件名：a.txt -> a_1.txt */
std::string UniqueOnDisk(const std::string& path) {
  if (!ExistsOnDisk(path)) return path;
  const std::string dir = DirName(path);
  std::string base = BaseName(path);
  std::string stem = base, ext;
  const size_t dot = base.find_last_of('.');
  if (dot != std::string::npos && dot > 0) {
    stem = base.substr(0, dot);
    ext = base.substr(dot);
  }
  for (int n = 1; n < 10000; n++) {
    char num[16];
    snprintf(num, sizeof(num), "_%d", n);
    const std::string cand = JoinPath(dir, stem + num + ext);
    if (!ExistsOnDisk(cand)) return cand;
  }
  return path;
}

/* ================= locale 排序覆盖 ================= */

/* OHOS 镜像上 musl 的 locale 排序表可能未初始化/缺失，
 * 7-Zip 的 MyStringCollate 会走 wcscoll → wcsxfrm，实测在设备上崩在
 * loader 的 locale 代码里。归档内文件名排序不需要真正的本地化顺序，
 * 用码位比较即可，同时避免依赖 locale 数据。
 * 定义在本 .so 内可覆盖 libc 的同名符号（对 7-Zip 的调用生效）。 */
extern "C" {

int wcscoll(const wchar_t* a, const wchar_t* b) {
  if (a == b) return 0;
  if (!a) return -1;
  if (!b) return 1;
  while (*a && *a == *b) {
    ++a;
    ++b;
  }
  if (*a == *b) return 0;
  return (*a < *b) ? -1 : 1;
}

int wcscoll_l(const wchar_t* a, const wchar_t* b, locale_t /*loc*/) {
  return wcscoll(a, b);
}

size_t wcsxfrm(wchar_t* dst, const wchar_t* src, size_t n) {
  const size_t len = src ? wcslen(src) : 0;
  if (dst && n > 0) {
    const size_t copy = (len < n - 1) ? len : n - 1;
    if (src) memcpy(dst, src, copy * sizeof(wchar_t));
    dst[copy] = 0;
  }
  return len;
}

size_t wcsxfrm_l(wchar_t* dst, const wchar_t* src, size_t n,
                 locale_t /*loc*/) {
  return wcsxfrm(dst, src, n);
}

int strcoll(const char* a, const char* b) { return strcmp(a, b); }

size_t strxfrm(char* dst, const char* src, size_t n) {
  const size_t len = src ? strlen(src) : 0;
  if (dst && n > 0) {
    const size_t copy = (len < n - 1) ? len : n - 1;
    if (src) memcpy(dst, src, copy);
    dst[copy] = 0;
  }
  return len;
}

}  // extern "C"

/* ================= 格式表（ArchiveExports 注册表） ================= */

/* 格式表来自 CCodecs（UI/Common/LoadCodecs.cpp），与 7zz 命令行同一份注册表：
 * g_Arcs[] 由各 *Register.cpp 的静态构造填充，CCodecs::Load() 再转成 CArcInfoEx。
 * 相比 ArchiveExports 的 CLSID 表，这里是"程序内建"路径，CreateInArchive /
 * CreateOutArchive 直接调用注册的工厂，无需 GUID 匹配。 */
struct FormatInfo {
  UString name;
  bool canUpdate;
  UString ext; /* 扩展名串，如 "7z" / "zip zipx" */
  bool valid;
};

std::vector<FormatInfo> g_formats;
CCodecs* g_codecs = nullptr;
bool g_formatsLoaded = false;

bool LoadFormats() {
  if (g_formatsLoaded) return !g_formats.empty();
  g_formatsLoaded = true;

  /* musl 的排序/字符表在进程从未调用 setlocale 时可能为空，
   * 7-Zip 的字符串比较会走到 wcscoll → wcsxfrm，进而解引用空表崩溃。
   * 这里显式初始化 C locale（不改变用户可见行为，只保证表有效）。 */
  setlocale(LC_ALL, "C");

  if (!g_codecs) {
    g_codecs = new CCodecs;
    if (g_codecs->Load() != S_OK) {
      delete g_codecs;
      g_codecs = nullptr;
      SetError("7-Zip 格式注册表加载失败");
      return false;
    }
  }

  const unsigned n = g_codecs->Formats.Size();
  if (n == 0) {
    SetError("7-Zip 格式注册表为空");
    return false;
  }

  g_formats.resize(n);
  for (unsigned i = 0; i < n; i++) {
    const CArcInfoEx& fi = g_codecs->Formats[i];
    FormatInfo& f = g_formats[i];
    f.name = fi.Name;
    f.canUpdate = fi.UpdateEnabled;
    f.ext.Empty();
    for (unsigned e = 0; e < fi.Exts.Size(); e++) {
      if (!f.ext.IsEmpty()) f.ext.Add_Space();
      f.ext += fi.Exts[e].Ext;
    }
    /* 索引必须与 CCodecs 对齐，供 CreateInArchive/CreateOutArchive 使用 */
    f.valid = true;
  }
  return true;
}

bool NameEqualsNoCase(const UString& a, const char* b) {
  const std::string u = ToU8(a);
  if (u.size() != strlen(b)) return false;
  for (size_t i = 0; i < u.size(); i++) {
    char x = u[i], y = b[i];
    if (x >= 'A' && x <= 'Z') x = (char)(x - 'A' + 'a');
    if (y >= 'A' && y <= 'Z') y = (char)(y - 'A' + 'a');
    if (x != y) return false;
  }
  return true;
}

std::string LowerAscii(std::string v) {
  for (size_t i = 0; i < v.size(); i++) {
    if (v[i] >= 'A' && v[i] <= 'Z') v[i] = (char)(v[i] - 'A' + 'a');
  }
  return v;
}

int FindFormatByName(const char* name) {
  if (!LoadFormats()) return -1;
  if (!name || !name[0]) return -1;
  for (size_t i = 0; i < g_formats.size(); i++) {
    if (g_formats[i].valid && NameEqualsNoCase(g_formats[i].name, name))
      return (int)i;
  }
  return -1;
}

int FindFormatByPath(const std::string& path) {
  if (!LoadFormats()) return -1;
  const std::string base = BaseName(path);
  const size_t dot = base.find_last_of('.');
  if (dot == std::string::npos) return -1;
  const std::string want = LowerAscii(base.substr(dot + 1));
  for (size_t i = 0; i < g_formats.size(); i++) {
    if (!g_formats[i].valid) continue;
    const std::string exts = LowerAscii(ToU8(g_formats[i].ext));
    /* kExtension 可能是空格分隔的多个扩展名 */
    size_t pos = 0;
    while (pos < exts.size()) {
      while (pos < exts.size() && exts[pos] == ' ') pos++;
      const size_t sp = exts.find(' ', pos);
      const std::string tok =
          exts.substr(pos, (sp == std::string::npos) ? std::string::npos
                                                     : sp - pos);
      if (tok == want) return (int)i;
      if (sp == std::string::npos) break;
      pos = sp + 1;
    }
  }
  return -1;
}

HRESULT CreateIn(int idx, CMyComPtr<IInArchive>& out) {
  if (idx < 0 || !g_codecs || (unsigned)idx >= g_codecs->Formats.Size())
    return E_FAIL;
  return g_codecs->CreateInArchive((unsigned)idx, out);
}

HRESULT CreateOut(int idx, CMyComPtr<IOutArchive>& out) {
  if (idx < 0 || !g_codecs || (unsigned)idx >= g_codecs->Formats.Size())
    return E_FAIL;
  return g_codecs->CreateOutArchive((unsigned)idx, out);
}

bool FormatCanUpdate(int idx) {
  return idx >= 0 && (size_t)idx < g_formats.size() && g_formats[idx].canUpdate;
}

/* ================= 密码接口 ================= */

class CPasswordHolder {
 public:
  CPasswordHolder(const char* password)
      : _pw(U8(password)), _defined(password && password[0]) {}
  const UString& Value() const { return _pw; }
  bool Defined() const { return _defined; }

 private:
  UString _pw;
  bool _defined;
};

/* ================= 内存输出流 ================= */

/* 内存输出流：把条目内容累积到调用方持有的 std::string。
 * 容量不设上限（条目大小已由调用方通过 maxBytes 截断），
 * 因此可用于任意大小的条目级读取。 */
class CMemOutStream Z7_final : public ISequentialOutStream,
                            public CMyUnknownImp {
 public:
  explicit CMemOutStream(std::string* out) : _out(out) {}

  Z7_COM_UNKNOWN_IMP_1(ISequentialOutStream)
  Z7_IFACE_COM7_IMP(ISequentialOutStream)

 private:
  std::string* _out;
};

Z7_COM7F_IMF(CMemOutStream::Write(const void* data, UInt32 size,
                                  UInt32* processedSize)) {
  if (processedSize) *processedSize = 0;
  if (!_out) return E_FAIL;
  try {
    _out->append((const char*)data, (size_t)size);
  } catch (...) {
    return E_OUTOFMEMORY;
  }
  if (processedSize) *processedSize = size;
  return S_OK;
}

/* 单条目读取回调：只对目标索引提供内存流，其余索引返回空流跳过。
 * 回调对象由 7-Zip 释放，故结果数据放在调用方持有的 string 里。 */
class CMemReadCallback Z7_final : public IArchiveExtractCallback,
                                  public ICryptoGetTextPassword2,
                                  public ICryptoGetTextPassword,
                                  public CMyUnknownImp {
 public:
  CMemReadCallback(UInt32 want, std::string* out, const CPasswordHolder& pw)
      : _want(want), _out(out), _pw(pw) {}

  Z7_COM_UNKNOWN_IMP_3(IArchiveExtractCallback, ICryptoGetTextPassword2,
                       ICryptoGetTextPassword)
  Z7_IFACE_COM7_IMP(IProgress)
  Z7_IFACE_COM7_IMP(IArchiveExtractCallback)
  Z7_IFACE_COM7_IMP(ICryptoGetTextPassword2)
  Z7_IFACE_COM7_IMP(ICryptoGetTextPassword)

 private:
  UInt32 _want;
  std::string* _out;
  CPasswordHolder _pw;
};

Z7_COM7F_IMF(CMemReadCallback::SetTotal(UInt64)) { return S_OK; }
Z7_COM7F_IMF(CMemReadCallback::SetCompleted(const UInt64*)) { return S_OK; }

Z7_COM7F_IMF(CMemReadCallback::GetStream(UInt32 index,
                                         ISequentialOutStream** outStream,
                                         Int32 askExtractMode)) {
  (void)askExtractMode;
  *outStream = NULL;
  if (index != _want) return S_OK;
  CMemOutStream* s = new CMemOutStream(_out);
  CMyComPtr<ISequentialOutStream> ref = s;
  *outStream = ref.Detach();
  return S_OK;
}

Z7_COM7F_IMF(CMemReadCallback::PrepareOperation(Int32)) { return S_OK; }
Z7_COM7F_IMF(CMemReadCallback::SetOperationResult(Int32)) { return S_OK; }

Z7_COM7F_IMF(CMemReadCallback::CryptoGetTextPassword(BSTR* password)) {
  if (!_pw.Defined()) return E_ABORT;
  *password = ::SysAllocStringLen(_pw.Value(), (UINT)_pw.Value().Len());
  return *password ? S_OK : E_OUTOFMEMORY;
}

Z7_COM7F_IMF(CMemReadCallback::CryptoGetTextPassword2(
    Int32* passwordIsDefined, BSTR* password)) {
  if (!_pw.Defined()) {
    *passwordIsDefined = 0;
    *password = NULL;
    return S_OK;
  }
  *passwordIsDefined = 1;
  *password = ::SysAllocStringLen(_pw.Value(), (UINT)_pw.Value().Len());
  return *password ? S_OK : E_OUTOFMEMORY;
}

/* ================= 文件输入流（POSIX 直连） ================= */

/* 7-Zip 自带的 CInFileStream 依赖 CPP/Windows/FileIO.cpp 的 POSIX 分支，
 * 在 OHOS 上实测会在读取阶段崩溃。这里用最直接的 open/read 实现，
 * 行为可预期，也便于后续接进度与取消。 */
class CMyInStream Z7_final : public IInStream,
                             public CMyUnknownImp {
 public:
  CMyInStream() : _fd(-1) {}
  ~CMyInStream() { Close(); }

  bool Open(const char* path) {
    Close();
    _fd = open(path, O_RDONLY);
    return _fd >= 0;
  }

  void Close() {
    if (_fd >= 0) {
      close(_fd);
      _fd = -1;
    }
  }

  Z7_COM_UNKNOWN_IMP_1(IInStream)
  Z7_IFACE_COM7_IMP(ISequentialInStream)
  Z7_IFACE_COM7_IMP(IInStream)

 private:
  int _fd;
};

Z7_COM7F_IMF(CMyInStream::Read(void* data, UInt32 size, UInt32* processedSize)) {
  if (processedSize) *processedSize = 0;
  if (_fd < 0 || size == 0) return S_OK;
  const ssize_t n = ::read(_fd, data, size);
  if (n < 0) return E_FAIL;
  if (processedSize) *processedSize = (UInt32)n;
  return S_OK;
}

Z7_COM7F_IMF(CMyInStream::Seek(Int64 offset, UInt32 seekOrigin,
                               UInt64* newPosition)) {
  if (_fd < 0) return E_FAIL;
  int whence;
  switch (seekOrigin) {
    case STREAM_SEEK_SET:
      whence = SEEK_SET;
      break;
    case STREAM_SEEK_CUR:
      whence = SEEK_CUR;
      break;
    case STREAM_SEEK_END:
      whence = SEEK_END;
      break;
    default:
      return STG_E_INVALIDFUNCTION;
  }
  const off_t pos = ::lseek(_fd, (off_t)offset, whence);
  if (pos < 0) return E_FAIL;
  if (newPosition) *newPosition = (UInt64)pos;
  return S_OK;
}

/* ================= 文件输出流（POSIX 直连） ================= */

/* 与输入流同理：不依赖 7-Zip 的 COutFileStream（POSIX 分支在 OHOS 上不可信）。 */
class CMyOutStream Z7_final : public IOutStream,
                              public CMyUnknownImp {
 public:
  CMyOutStream() : _fd(-1) {}
  ~CMyOutStream() { Close(); }

  bool Create(const char* path) {
    Close();
    _fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    return _fd >= 0;
  }

  void Close() {
    if (_fd >= 0) {
      close(_fd);
      _fd = -1;
    }
  }

  Z7_COM_UNKNOWN_IMP_1(IOutStream)
  Z7_IFACE_COM7_IMP(ISequentialOutStream)
  Z7_IFACE_COM7_IMP(IOutStream)

 private:
  int _fd;
};

Z7_COM7F_IMF(CMyOutStream::Write(const void* data, UInt32 size,
                                 UInt32* processedSize)) {
  if (processedSize) *processedSize = 0;
  if (_fd < 0) return E_FAIL;
  const Byte* p = (const Byte*)data;
  UInt32 done = 0;
  while (done < size) {
    const ssize_t n = ::write(_fd, p + done, size - done);
    if (n <= 0) return E_FAIL;
    done += (UInt32)n;
  }
  if (processedSize) *processedSize = done;
  return S_OK;
}

Z7_COM7F_IMF(CMyOutStream::Seek(Int64 offset, UInt32 seekOrigin,
                                UInt64* newPosition)) {
  if (_fd < 0) return E_FAIL;
  int whence;
  switch (seekOrigin) {
    case STREAM_SEEK_SET:
      whence = SEEK_SET;
      break;
    case STREAM_SEEK_CUR:
      whence = SEEK_CUR;
      break;
    case STREAM_SEEK_END:
      whence = SEEK_END;
      break;
    default:
      return STG_E_INVALIDFUNCTION;
  }
  const off_t pos = ::lseek(_fd, (off_t)offset, whence);
  if (pos < 0) return E_FAIL;
  if (newPosition) *newPosition = (UInt64)pos;
  return S_OK;
}

Z7_COM7F_IMF(CMyOutStream::SetSize(UInt64 newSize)) {
  if (_fd < 0) return E_FAIL;
  return (ftruncate(_fd, (off_t)newSize) == 0) ? S_OK : E_FAIL;
}

/* ================= 分卷输出流 ================= */

class CVolOutStream Z7_final : public ISequentialOutStream,
                            public CMyUnknownImp {
 public:
  CVolOutStream(const std::string& basePath, UInt64 volumeSize)
      : _base(basePath), _volSize(volumeSize) {}

  ~CVolOutStream() { CloseCurrent(); }

  bool HasError() const { return _failed; }

  Z7_COM_UNKNOWN_IMP_1(ISequentialOutStream)
  Z7_IFACE_COM7_IMP(ISequentialOutStream)

 private:
  bool OpenNext() {
    CloseCurrent();
    char suffix[24];
    snprintf(suffix, sizeof(suffix), ".%03u", _part + 1);
    const std::string name = _base + suffix;

    CMyOutStream* s = new CMyOutStream;
    if (!s->Create(name.c_str())) {
      delete s;
      _failed = true;
      return false;
    }
    _part_file = s;
    CMyComPtr<ISequentialOutStream> view = s;
    _stream = view;
    _curSize = 0;
    _part++;
    return true;
  }

  void CloseCurrent() {
    _stream.Release();
    if (_part_file) {
      _part_file->Close();
      _part_file = NULL;
    }
  }

  std::string _base;
  UInt64 _volSize;
  CMyOutStream* _part_file = NULL;
  CMyComPtr<ISequentialOutStream> _stream;
  UInt64 _curSize = 0;
  UInt32 _part = 0;
  bool _failed = false;
};

Z7_COM7F_IMF(CVolOutStream::Write(const void* data, UInt32 size,
                                  UInt32* processedSize)) {
  if (processedSize) *processedSize = 0;
  if (_failed) return E_FAIL;
  if (!_stream && !OpenNext()) return E_FAIL;

  const Byte* p = (const Byte*)data;
  UInt32 remaining = size;
  while (remaining > 0) {
    if (_volSize > 0 && _curSize >= _volSize) {
      if (!OpenNext()) return E_FAIL;
    }
    const UInt32 room =
        (_volSize > 0) ? (UInt32)(_volSize - _curSize) : remaining;
    const UInt32 take = (remaining < room) ? remaining : room;
    UInt32 done = 0;
    const HRESULT hr = _stream->Write(p, take, &done);
    if (hr != S_OK) {
      _failed = true;
      return hr;
    }
    _curSize += done;
    p += done;
    remaining -= done;
    if (processedSize) *processedSize += done;
    if (done == 0) break;
  }
  return S_OK;
}

/* ================= 解压回调 ================= */

enum {
  kOwAsk = 0,
  kOwAll = 1,
  kOwSkip = 2,
  kOwRenameNew = 3,
  kOwRenameOld = 4,
};

/* 回调对象由 7-Zip 侧持有并在结束时 delete，调用方不能在其返回后再读成员，
 * 故把统计结果放在调用方拥有的结构里。 */
struct A7zExtractStat {
  UInt64 errors;
  UInt64 ok;
  A7zExtractStat() : errors(0), ok(0) {}
};

class CExtractCallback Z7_final : public IArchiveExtractCallback,
                                  public ICryptoGetTextPassword2,
                                  public CMyUnknownImp {
 public:
  CExtractCallback(IInArchive* arc, const std::string& outDir, int overwrite,
                   bool keepStructure, bool testMode,
                   const CPasswordHolder& pw, A7zExtractStat* stat)
      : _arc(arc),
        _outDir(outDir),
        _overwrite(overwrite),
        _keepStructure(keepStructure),
        _testMode(testMode),
        _pw(pw),
        _stat(stat) {}

  UInt64 ErrorCount() const { return _errors; }
  UInt64 OkCount() const { return _ok; }
  void IncError() { ++_errors; if (_stat) ++_stat->errors; }
  void IncOk() { ++_ok; if (_stat) ++_stat->ok; }

  Z7_COM_UNKNOWN_IMP_2(IArchiveExtractCallback, ICryptoGetTextPassword2)
  Z7_IFACE_COM7_IMP(IProgress)
  Z7_IFACE_COM7_IMP(IArchiveExtractCallback)
  Z7_IFACE_COM7_IMP(ICryptoGetTextPassword2)

 private:
  bool OpenTarget(const std::string& fullPath, ISequentialOutStream** out);

  CMyComPtr<IInArchive> _arc;
  std::string _outDir;
  int _overwrite;
  bool _keepStructure;
  bool _testMode;
  CPasswordHolder _pw;
  A7zExtractStat* _stat = nullptr;

  UInt64 _errors = 0;
  UInt64 _ok = 0;
  bool _skipCurrent = false;
};

Z7_COM7F_IMF(CExtractCallback::SetTotal(UInt64)) { return S_OK; }
Z7_COM7F_IMF(CExtractCallback::SetCompleted(const UInt64*)) { return S_OK; }

Z7_COM7F_IMF(CExtractCallback::CryptoGetTextPassword2(
    Int32* passwordIsDefined, BSTR* password)) {
  *passwordIsDefined = _pw.Defined() ? 1 : 0;
  if (_pw.Defined()) {
    *password = ::SysAllocStringLen(_pw.Value(), (UINT)_pw.Value().Len());
    if (!*password) return E_OUTOFMEMORY;
  } else {
    *password = NULL;
  }
  return S_OK;
}

bool CExtractCallback::OpenTarget(const std::string& fullPath,
                                  ISequentialOutStream** out) {
  const std::string parent = DirName(fullPath);
  if (!parent.empty()) NDir::CreateComplexDir(parent.c_str());

  if (ExistsOnDisk(fullPath)) {
    if (_overwrite == kOwSkip) {
      _skipCurrent = true;
      return false;
    }
    if (_overwrite == kOwRenameNew) {
      /* 保留两者：新解出的文件改名 */
      const std::string dir = DirName(fullPath);
      std::string base = BaseName(fullPath);
      std::string stem = base, ext;
      const size_t dot = base.find_last_of('.');
      if (dot != std::string::npos && dot > 0) {
        stem = base.substr(0, dot);
        ext = base.substr(dot);
      }
      for (int n = 1; n < 10000; n++) {
        char num[16];
        snprintf(num, sizeof(num), "_%d", n);
        const std::string cand = JoinPath(dir, stem + num + ext);
        if (!ExistsOnDisk(cand)) {
          /* 用候选名覆盖 fullPath 的语义：直接创建它并返回 */
          COutFileStream* fs = new COutFileStream;
          CMyComPtr<ISequentialOutStream> ref = fs;
          if (!fs->Create_ALWAYS(cand.c_str())) return false;
          *out = ref.Detach();
          return true;
        }
      }
    } else if (_overwrite == kOwRenameOld) {
      /* 保留两者：让已存在的文件先改名 */
      const std::string moved = UniqueOnDisk(fullPath);
      if (moved != fullPath) {
        NDir::MyMoveFile(fullPath.c_str(), moved.c_str());
      }
    }
  }

  COutFileStream* fs = new COutFileStream;
  CMyComPtr<ISequentialOutStream> ref = fs;
  if (!fs->Create_ALWAYS(fullPath.c_str())) return false;
  *out = ref.Detach();
  return true;
}

Z7_COM7F_IMF(CExtractCallback::GetStream(UInt32 index,
                                         ISequentialOutStream** outStream,
                                         Int32 askExtractMode)) {
  *outStream = NULL;
  _skipCurrent = false;

  if (askExtractMode != NArchive::NExtract::NAskMode::kExtract) return S_OK;

  NCOM::CPropVariant prop;
  if (_arc->GetProperty(index, kpidPath, &prop) != S_OK || prop.vt != VT_BSTR)
    return S_OK;
  std::string path = ToU8(prop.bstrVal);

  prop.Clear();
  bool isDir = false;
  if (_arc->GetProperty(index, kpidIsDir, &prop) == S_OK && prop.vt == VT_BOOL)
    isDir = (prop.boolVal != VARIANT_FALSE);

  /* 目录安全：统一分隔符、去掉前导 /、拒绝 .. 段 */
  for (size_t i = 0; i < path.size(); i++) {
    if (path[i] == '\\') path[i] = '/';
  }
  while (!path.empty() && path[0] == '/') path.erase(0, 1);
  if (path.find("..") != std::string::npos) {
    _skipCurrent = true;
    return S_OK;
  }

  if (isDir) {
    if (_keepStructure && !path.empty()) {
      NDir::CreateComplexDir(JoinPath(_outDir, path).c_str());
    }
    return S_OK;
  }

  const std::string target =
      _keepStructure ? JoinPath(_outDir, path) : JoinPath(_outDir, BaseName(path));
  if (target.empty()) return S_OK;

  if (!OpenTarget(target, outStream)) {
    if (_skipCurrent) IncOk(); /* 主动跳过不算错误 */
    return S_OK;
  }
  return S_OK;
}

Z7_COM7F_IMF(CExtractCallback::PrepareOperation(Int32)) { return S_OK; }

Z7_COM7F_IMF(CExtractCallback::SetOperationResult(Int32 opRes)) {
  if (opRes == NArchive::NExtract::NOperationResult::kOK) {
    if (!_skipCurrent) IncOk();
  } else {
    IncError();
  }
  _skipCurrent = false;
  return S_OK;
}

/* ================= 打开归档 ================= */

class COpenCallback Z7_final : public IArchiveOpenCallback,
                               public ICryptoGetTextPassword,
                               public CMyUnknownImp {
 public:
  COpenCallback(const CPasswordHolder& pw) : _pw(pw) {}

  Z7_COM_UNKNOWN_IMP_2(IArchiveOpenCallback, ICryptoGetTextPassword)
  Z7_IFACE_COM7_IMP(IArchiveOpenCallback)
  Z7_IFACE_COM7_IMP(ICryptoGetTextPassword)

 private:
  CPasswordHolder _pw;
};

Z7_COM7F_IMF(COpenCallback::SetTotal(const UInt64*, const UInt64*)) {
  return S_OK;
}
Z7_COM7F_IMF(COpenCallback::SetCompleted(const UInt64*, const UInt64*)) {
  return S_OK;
}
Z7_COM7F_IMF(COpenCallback::CryptoGetTextPassword(BSTR* password)) {
  if (!_pw.Defined()) return E_ABORT;
  *password = ::SysAllocStringLen(_pw.Value(), (UINT)_pw.Value().Len());
  if (!*password) return E_OUTOFMEMORY;
  return S_OK;
}

struct A7zHandle {
  CMyComPtr<IInArchive> arc;
  CMyComPtr<IInStream> stream;
  int formatIndex = -1;
  std::string password; /* 打开时使用的密码（UTF-8）：条目级读取需要再次解密 */
};

bool OpenByFormat(const std::string& path, int formatIndex,
                  const CPasswordHolder& pw, CMyComPtr<IInArchive>& arc,
                  CMyComPtr<IInStream>& stream) {
  if (!LoadFormats()) return false;
  if (formatIndex < 0 || (size_t)formatIndex >= g_formats.size()) return false;
  A7Z_TRACE("open: fmt=%d path=%s", formatIndex, path.c_str());

  CMyInStream* fs = new CMyInStream;
  if (!fs->Open(path.c_str())) {
    delete fs;
    SetError("无法打开归档文件");
    return false;
  }
  CMyComPtr<IInStream> inStream = fs;

  CMyComPtr<IInArchive> a;
  const HRESULT hrCreateIn = CreateIn(formatIndex, a);
  A7Z_TRACE("open: CreateIn hr=0x%x obj=%p", (unsigned)hrCreateIn, (void*)(IInArchive*)a);
  if (hrCreateIn != S_OK || !a) return false;

  /* 必须堆分配：handler 内部用 CMyComPtr<IArchiveOpenCallback> 持有并在
   * 退出作用域时 Release，栈对象会被 delete 掉（实测 SIGSEGV）。
   * 引用计数初始为 0，AddRef/Release 一轮后由 7-Zip 负责 delete。 */
  COpenCallback* cb = new COpenCallback(pw);
  A7Z_TRACE("open: calling Open ...");
  const HRESULT hr = a->Open(inStream, NULL, cb);
  A7Z_TRACE("open: Open hr=0x%x", (unsigned)hr);
  if (hr != S_OK) {
    NCOM::CPropVariant errProp;
    UString msg;
    if (a->GetArchiveProperty(kpidError, &errProp) == S_OK &&
        errProp.vt == VT_BSTR) {
      msg = errProp.bstrVal;
    }
    const std::string text = ToU8(msg);
    if (text.find("assword") != std::string::npos ||
        text.find("rypto") != std::string::npos) {
      SetError("归档已加密，需要密码或密码不正确");
    } else if (!text.empty()) {
      SetErrorU(msg);
    } else {
      char tmp[64];
      snprintf(tmp, sizeof(tmp), "打开归档失败（0x%x）", (unsigned)hr);
      SetError(tmp);
    }
    return false;
  }

  arc = a;
  stream = inStream;
  return true;
}

bool OpenArchive(const std::string& path, const CPasswordHolder& pw,
                 CMyComPtr<IInArchive>& arc, CMyComPtr<IInStream>& stream,
                 int* usedFormat) {
  if (!LoadFormats()) return false;
  if (!ExistsOnDisk(path)) {
    SetError("归档文件不存在");
    return false;
  }

  const int byName = FindFormatByPath(path);
  if (byName >= 0 && OpenByFormat(path, byName, pw, arc, stream)) {
    if (usedFormat) *usedFormat = byName;
    return true;
  }

  const unsigned n = (unsigned)g_formats.size();
  for (unsigned i = 0; i < n; i++) {
    if ((int)i == byName) continue;
    if (!g_formats[i].valid) continue;
    CMyComPtr<IInArchive> a;
    CMyComPtr<IInStream> s;
    if (OpenByFormat(path, (int)i, pw, a, s)) {
      arc = a;
      stream = s;
      if (usedFormat) *usedFormat = (int)i;
      return true;
    }
  }
  return false;
}

/* ================= 待写入条目 ================= */

struct Item {
  std::string diskPath;
  std::string arcPath;
  UInt64 size;
  UInt64 mtime;
  bool isDir;
};

bool CollectItems(const std::string& disk, const std::string& arcPath,
                  std::vector<Item>& out, int depth) {
  if (depth > 64) return false;

  struct stat st;
  if (lstat(disk.c_str(), &st) != 0) return false;

  if (S_ISDIR(st.st_mode)) {
    if (!arcPath.empty()) {
      Item d;
      d.diskPath = disk;
      d.arcPath = arcPath;
      d.size = 0;
      d.mtime = (UInt64)st.st_mtime;
      d.isDir = true;
      out.push_back(d);
    }
    DIR* dir = opendir(disk.c_str());
    if (!dir) return false;
    std::vector<std::string> names;
    struct dirent* e;
    while ((e = readdir(dir)) != NULL) {
      if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
      names.push_back(e->d_name);
    }
    closedir(dir);
    for (size_t i = 0; i < names.size(); i++) {
      const std::string childArc =
          arcPath.empty() ? names[i] : arcPath + "/" + names[i];
      if (!CollectItems(JoinPath(disk, names[i]), childArc, out, depth + 1))
        return false;
    }
    return true;
  }

  if (S_ISREG(st.st_mode)) {
    Item f;
    f.diskPath = disk;
    f.arcPath = arcPath;
    f.size = (UInt64)st.st_size;
    f.mtime = (UInt64)st.st_mtime;
    f.isDir = false;
    out.push_back(f);
  }
  return true; /* 其它类型跳过 */
}

/* ================= 更新回调 ================= */

class CUpdateCallback Z7_final : public IArchiveUpdateCallback,
                                 public ICryptoGetTextPassword2,
                                 public CMyUnknownImp {
 public:
  CUpdateCallback(const std::vector<Item>* items, const CPasswordHolder& pw)
      : _items(items), _pw(pw) {}

  UInt64 ErrorCount() const { return _errors; }

  Z7_COM_UNKNOWN_IMP_2(IArchiveUpdateCallback, ICryptoGetTextPassword2)
  Z7_IFACE_COM7_IMP(IProgress)
  Z7_IFACE_COM7_IMP(IArchiveUpdateCallback)
  Z7_IFACE_COM7_IMP(ICryptoGetTextPassword2)

 private:
  const std::vector<Item>* _items;
  CPasswordHolder _pw;
  UInt64 _errors = 0;
};

Z7_COM7F_IMF(CUpdateCallback::SetTotal(UInt64)) { return S_OK; }
Z7_COM7F_IMF(CUpdateCallback::SetCompleted(const UInt64*)) { return S_OK; }

Z7_COM7F_IMF(CUpdateCallback::CryptoGetTextPassword2(
    Int32* passwordIsDefined, BSTR* password)) {
  *passwordIsDefined = _pw.Defined() ? 1 : 0;
  if (_pw.Defined()) {
    *password = ::SysAllocStringLen(_pw.Value(), (UINT)_pw.Value().Len());
    if (!*password) return E_OUTOFMEMORY;
  } else {
    *password = NULL;
  }
  return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::GetUpdateItemInfo(UInt32 index, Int32* newData,
                                                Int32* newProps,
                                                UInt32* indexInArchive)) {
  A7Z_TRACE("cb: GetUpdateItemInfo idx=%u", (unsigned)index);
  if (newData) *newData = 1;
  if (newProps) *newProps = 1;
  if (indexInArchive) *indexInArchive = (UInt32)(Int32)-1;
  return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::GetProperty(UInt32 index, PROPID propID,
                                          PROPVARIANT* value)) {
  A7Z_TRACE("cb: GetProperty idx=%u prop=%u", (unsigned)index,
            (unsigned)propID);
  NCOM::CPropVariant prop;
  if (index >= _items->size()) {
    prop.Detach(value);
    return S_OK;
  }
  const Item& it = (*_items)[index];
  switch (propID) {
    case kpidPath:
      prop = U8(it.arcPath.c_str());
      break;
    case kpidIsDir:
      prop = it.isDir;
      break;
    case kpidSize:
      if (!it.isDir) prop = (UInt64)it.size;
      break;
    case kpidAttrib:
      prop = (UInt32)(it.isDir ? 0x10 : 0x20);
      break;
    case kpidMTime: {
      if (it.mtime != 0) {
        const UInt64 v = (it.mtime + 11644473600ULL) * 10000000ULL;
        FILETIME ft;
        ft.dwLowDateTime = (DWORD)(v & 0xFFFFFFFF);
        ft.dwHighDateTime = (DWORD)(v >> 32);
        prop = ft;
      }
      break;
    }
    default:
      break;
  }
  prop.Detach(value);
  return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::GetStream(UInt32 index,
                                        ISequentialInStream** inStream)) {
  A7Z_TRACE("cb: GetStream idx=%u", (unsigned)index);
  *inStream = NULL;
  if (index >= _items->size()) return E_INVALIDARG;
  const Item& it = (*_items)[index];
  if (it.isDir) return S_OK;

  CMyInStream* fs = new CMyInStream;
  if (!fs->Open(it.diskPath.c_str())) {
    delete fs;
    ++_errors;
    return S_OK;
  }
  CMyComPtr<ISequentialInStream> in = fs;
  *inStream = in.Detach();
  return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::SetOperationResult(Int32 opRes)) {
  if (opRes != 0) ++_errors;
  return S_OK;
}

/* ================= 输出流选择 ================= */

bool CreateOutStream(const std::string& arcPath, UInt64 volumeSize,
                     CMyComPtr<ISequentialOutStream>& out,
                     CVolOutStream** volOut) {
  if (volumeSize > 0) {
    CVolOutStream* v = new CVolOutStream(arcPath, volumeSize);
    CMyComPtr<ISequentialOutStream> ref = v;
    out = ref;
    if (volOut) *volOut = v;
    return true;
  }
  CMyOutStream* fs = new CMyOutStream;
  if (!fs->Create(arcPath.c_str())) {
    delete fs;
    SetError("无法创建输出文件");
    return false;
  }
  CMyComPtr<ISequentialOutStream> ref = fs;
  out = ref;
  if (volOut) *volOut = NULL;
  return true;
}

/* ================= UpdateArchive 回调（UI 层） ================= */

/* 写入路径改走 UpdateArchive()（UI/Common/Update.cpp），由 7-Zip 自己完成
 * 目录扫描、属性填充、编码器创建与流绑定；本层只转发密码与错误。
 * 这取代了此前手写 IArchiveUpdateCallback + IOutArchive::UpdateItems 的做法
 * （后者在 OHOS 上会于 7-Zip 内部解引用悬空指针）。 */

class A7zOpenCallbackUI Z7_final : public IOpenCallbackUI {
 public:
  explicit A7zOpenCallbackUI(const CPasswordHolder& pw) : _pw(pw) {}

  HRESULT Open_CheckBreak() Z7_override { return S_OK; }
  HRESULT Open_SetTotal(const UInt64*, const UInt64*) Z7_override {
    return S_OK;
  }
  HRESULT Open_SetCompleted(const UInt64*, const UInt64*) Z7_override {
    return S_OK;
  }
  HRESULT Open_Finished() Z7_override { return S_OK; }

  HRESULT Open_CryptoGetTextPassword(BSTR* password) Z7_override {
    if (!_pw.Defined()) return E_ABORT;
    *password = ::SysAllocStringLen(_pw.Value(), (UINT)_pw.Value().Len());
    return *password ? S_OK : E_OUTOFMEMORY;
  }

 private:
  CPasswordHolder _pw;
};

class A7zUpdateCallbackUI Z7_final : public IUpdateCallbackUI2 {
 public:
  explicit A7zUpdateCallbackUI(const CPasswordHolder& pw) : _pw(pw) {}

  std::string firstError; /* 首个错误/警告的可读描述 */

  /* --- IUpdateCallbackUI --- */
  HRESULT WriteSfx(const wchar_t*, UInt64) Z7_override { return S_OK; }
  HRESULT SetTotal(UInt64) Z7_override { return S_OK; }
  HRESULT SetCompleted(const UInt64*) Z7_override { return S_OK; }
  HRESULT SetRatioInfo(const UInt64*, const UInt64*) Z7_override { return S_OK; }
  HRESULT CheckBreak() Z7_override { return S_OK; }
  HRESULT SetNumItems(const CArcToDoStat&) Z7_override { return S_OK; }
  HRESULT GetStream(const wchar_t*, bool, bool, UInt32) Z7_override {
    return S_OK;
  }
  HRESULT OpenFileError(const FString& path, DWORD err) Z7_override {
    Record("打开输入文件失败", path, err);
    return S_OK;
  }
  HRESULT ReadingFileError(const FString& path, DWORD err) Z7_override {
    Record("读取输入文件失败", path, err);
    return S_OK;
  }
  HRESULT SetOperationResult(Int32) Z7_override { return S_OK; }
  HRESULT ReportExtractResult(Int32, Int32, const wchar_t*) Z7_override {
    return S_OK;
  }
  HRESULT ReportUpdateOperation(UInt32, const wchar_t*, bool) Z7_override {
    return S_OK;
  }
  HRESULT CryptoGetTextPassword2(Int32* passwordIsDefined,
                                 BSTR* password) Z7_override {
    if (!_pw.Defined()) {
      *passwordIsDefined = 0;
      *password = NULL;
      return S_OK;
    }
    *passwordIsDefined = 1;
    *password = ::SysAllocStringLen(_pw.Value(), (UINT)_pw.Value().Len());
    return *password ? S_OK : E_OUTOFMEMORY;
  }
  HRESULT CryptoGetTextPassword(BSTR* password) Z7_override {
    if (!_pw.Defined()) return E_ABORT;
    *password = ::SysAllocStringLen(_pw.Value(), (UINT)_pw.Value().Len());
    return *password ? S_OK : E_OUTOFMEMORY;
  }
  HRESULT ShowDeleteFile(const wchar_t*, bool) Z7_override { return S_OK; }

  /* --- IDirItemsCallback --- */
  HRESULT ScanError(const FString& path, DWORD err) Z7_override {
    Record("扫描输入路径失败", path, err);
    return S_OK;
  }
  HRESULT ScanProgress(const CDirItemsStat&, const FString&, bool) Z7_override {
    return S_OK;
  }

  /* --- IUpdateCallbackUI2 --- */
  HRESULT OpenResult(const CCodecs*, const CArchiveLink&, const wchar_t*,
                     HRESULT) Z7_override {
    return S_OK;
  }
  HRESULT StartScanning() Z7_override { return S_OK; }
  HRESULT FinishScanning(const CDirItemsStat&) Z7_override { return S_OK; }
  HRESULT StartOpenArchive(const wchar_t*) Z7_override { return S_OK; }
  HRESULT StartArchive(const wchar_t*, bool) Z7_override { return S_OK; }
  HRESULT FinishArchive(const CFinishArchiveStat&) Z7_override { return S_OK; }
  HRESULT DeletingAfterArchiving(const FString&, bool) Z7_override {
    return S_OK;
  }
  HRESULT FinishDeletingAfterArchiving() Z7_override { return S_OK; }
  HRESULT MoveArc_Start(const wchar_t*, const wchar_t*, UInt64,
                        Int32) Z7_override {
    return S_OK;
  }
  HRESULT MoveArc_Progress(UInt64, UInt64) Z7_override { return S_OK; }
  HRESULT MoveArc_Finish() Z7_override { return S_OK; }

 private:
  void Record(const char* what, const FString& path, DWORD err) {
    if (!firstError.empty()) return;
    char eb[32];
    snprintf(eb, sizeof(eb), " (0x%08X)", (unsigned)err);
    firstError = what;
    firstError += "：";
#if defined(USE_UNICODE_FSTRING)
    firstError += ToU8(path);
#else
    firstError += path.Ptr() ? path.Ptr() : "";
#endif
    firstError += eb;
  }

  CPasswordHolder _pw;
};

/* 单流格式（gzip/bzip2/xz/lzma/zstd）不能把目录本身写成条目 */
bool IsSingleStreamFormat(const UString& name) {
  const std::string n = ToU8(name);
  return n == "gzip" || n == "bzip2" || n == "xz" || n == "lzma" ||
         n == "zstd";
}

}  // namespace

/* 7-Zip 的 POSIX 分支（CPP/Windows/DLL.cpp 的 #else）未实现 GetModuleDirPrefix()，
 * 只有 _WIN32 分支实现；而 UI/Common/Update.cpp 的 SFX 分支会引用它。
 * 本工程不使用 SFX，但链接需要该符号，这里按相同语义（模块所在目录）补一个
 * 基于 /proc/self/exe 的 POSIX 实现。 */
namespace NWindows {
namespace NDLL {

FString GetModuleDirPrefix() {
  FString s;
  char buf[4096];
  const ssize_t n = ::readlink("/proc/self/exe", buf, sizeof(buf) - 1);
  if (n > 0) {
    buf[n] = 0;
    int pos = (int)n - 1;
    while (pos >= 0 && buf[pos] != '/') pos--;
    if (pos >= 0) {
      buf[pos + 1] = 0;
      s = buf;
      return s;
    }
  }
  s = "./";
  return s;
}

}  // namespace NDLL
}  // namespace NWindows

/* ================================================================== */
/*  对外 C ABI                                                         */
/* ================================================================== */

extern "C" {

int a7z_available(void) { return LoadFormats() ? 1 : 0; }

const char* a7z_version(void) { return MY_VERSION; }

const char* a7z_last_error(void) { return g_error; }

const char* a7z_write_formats(void) {
  static std::string s;
  if (!LoadFormats()) return "";
  s.clear();
  for (size_t i = 0; i < g_formats.size(); i++) {
    if (!g_formats[i].valid || !g_formats[i].canUpdate) continue;
    const std::string name = ToU8(g_formats[i].name);
    if (name.empty()) continue;
    if (!s.empty()) s += ",";
    s += name;
  }
  return s.c_str();
}

void* a7z_open(const char* path, const char* password, int* err) {
  if (err) *err = 0;
  if (!path) {
    SetError("参数错误");
    if (err) *err = 5;
    return NULL;
  }
  SetError("");

  CMyComPtr<IInArchive> arc;
  CMyComPtr<IInStream> stream;
  int used = -1;
  const CPasswordHolder pw(password);
  if (!OpenArchive(path, pw, arc, stream, &used)) {
    if (err) *err = 2;
    return NULL;
  }

  A7zHandle* h = new A7zHandle;
  h->arc = arc;
  h->stream = stream;
  h->formatIndex = used;
  h->password = (password && password[0]) ? std::string(password) : std::string();
  return h;
}

void a7z_close(void* handle) {
  A7zHandle* h = (A7zHandle*)handle;
  if (!h) return;
  if (h->arc) h->arc->Close();
  delete h;
}

int a7z_item_count(void* handle) {
  A7zHandle* h = (A7zHandle*)handle;
  if (!h || !h->arc) return -1;
  UInt32 n = 0;
  if (h->arc->GetNumberOfItems(&n) != S_OK) return -1;
  return (int)n;
}

/* 输出与 7zz -slt 兼容的键值块，由 Dart 侧统一解析 */
int a7z_item_info(void* handle, int index, char* out, int outLen) {
  A7zHandle* h = (A7zHandle*)handle;
  if (!h || !h->arc || !out || outLen <= 0 || index < 0) return 5;
  out[0] = 0;

  std::string s;
  NCOM::CPropVariant prop;

  if (h->arc->GetProperty((UInt32)index, kpidPath, &prop) == S_OK &&
      prop.vt == VT_BSTR) {
    s += "Path = ";
    s += ToU8(prop.bstrVal);
    s += "\n";
  }
  prop.Clear();

  if (h->arc->GetProperty((UInt32)index, kpidIsDir, &prop) == S_OK &&
      prop.vt == VT_BOOL && prop.boolVal != VARIANT_FALSE) {
    s += "Folder = +\n";
  }
  prop.Clear();

  if (h->arc->GetProperty((UInt32)index, kpidSize, &prop) == S_OK) {
    UInt64 v = 0;
    if (prop.vt == VT_UI8) v = prop.uhVal.QuadPart;
    else if (prop.vt == VT_UI4) v = prop.ulVal;
    char tmp[32];
    snprintf(tmp, sizeof(tmp), "%llu", (unsigned long long)v);
    s += "Size = ";
    s += tmp;
    s += "\n";
  }
  prop.Clear();

  if (h->arc->GetProperty((UInt32)index, kpidPackSize, &prop) == S_OK) {
    UInt64 v = 0;
    if (prop.vt == VT_UI8) v = prop.uhVal.QuadPart;
    else if (prop.vt == VT_UI4) v = prop.ulVal;
    char tmp[32];
    snprintf(tmp, sizeof(tmp), "%llu", (unsigned long long)v);
    s += "Packed Size = ";
    s += tmp;
    s += "\n";
  }
  prop.Clear();

  if (h->arc->GetProperty((UInt32)index, kpidMTime, &prop) == S_OK &&
      prop.vt == VT_FILETIME) {
    const UInt64 v = ((UInt64)prop.filetime.dwHighDateTime << 32) |
                     prop.filetime.dwLowDateTime;
    const UInt64 unixSec = v / 10000000ULL - 11644473600ULL;
    char tmp[32];
    snprintf(tmp, sizeof(tmp), "%llu", (unsigned long long)unixSec);
    s += "Modified = ";
    s += tmp;
    s += "\n";
  }
  prop.Clear();

  s += "\n";
  if ((int)s.size() + 1 > outLen) return 10; /* A7_E_TOO_SMALL */
  memcpy(out, s.c_str(), s.size() + 1);
  return 0;
}

int a7z_extract(void* handle, const char* outDir, int overwrite,
                int keepStructure, int testMode, const char* password) {
  A7zHandle* h = (A7zHandle*)handle;
  if (!h || !h->arc || !outDir) return 5;

  const std::string out = outDir;
  if (!testMode) {
    if (!NDir::CreateComplexDir(out.c_str())) {
      SetError("无法创建输出目录");
      return 4;
    }
  }

  const CPasswordHolder pw(password);
  /* 回调对象必须堆分配，且由 7-Zip 侧持有到底（返回时已 delete），
   * 故统计结果经由本函数栈上的 stat 传回。 */
  A7zExtractStat stat;
  CExtractCallback* cb = new CExtractCallback(
      h->arc, out, overwrite, keepStructure != 0, testMode != 0, pw, &stat);

  const HRESULT hr =
      h->arc->Extract(NULL, (UInt32)(Int32)-1, testMode ? 1 : 0, cb);
  if (stat.errors > 0) {
    char tmp[160];
    snprintf(tmp, sizeof(tmp), "%llu 个条目未能处理（可能损坏或密码不正确）",
             (unsigned long long)stat.errors);
    SetError(tmp);
    return 3;
  }
  if (hr != S_OK) {
    SetError("解压失败");
    return 3;
  }
  return 0;
}

int a7z_read_item(void* handle, int index, unsigned char* out, int maxBytes,
                  long long* outSize) {
  A7zHandle* h = (A7zHandle*)handle;
  if (outSize) *outSize = 0;
  if (!h || !h->arc || !out || index < 0 || maxBytes <= 0) return 5;

  /* 7-Zip 25.01 的 7z 处理器不再实现 IInArchiveGetStream，
   * 故用「按索引 Extract 到内存流」等价实现条目级读取。 */
  std::string data;
  const CPasswordHolder pw(h->password.empty() ? NULL : h->password.c_str());
  CMemReadCallback* cb = new CMemReadCallback((UInt32)index, &data, pw);

  UInt32 indices[1];
  indices[0] = (UInt32)index;
  const HRESULT hr = h->arc->Extract(indices, 1, 0, cb);
  if (hr != S_OK) {
    char tmp[96];
    snprintf(tmp, sizeof(tmp), "读取条目失败（0x%x）", (unsigned)hr);
    SetError(tmp);
    return 7;
  }
  if (data.empty() && maxBytes > 0) {
    /* 空条目（目录）或无法解出内容 */
    return 0;
  }
  const size_t take = (data.size() < (size_t)maxBytes) ? data.size()
                                                       : (size_t)maxBytes;
  memcpy(out, data.data(), take);
  if (outSize) *outSize = (long long)data.size();
  return 0;
}

int a7z_create_ex(const char* arcPath, const char* const* inputs, int count,
                  const char* format, int level, const char* password,
                  int encryptNames, long long volumeSize, int threads,
                  int solid) {
  if (!arcPath || !inputs || count <= 0) {
    SetError("参数错误");
    return 5;
  }
  SetError("");

  A7Z_TRACE("create: start path=%s", arcPath);
  if (!LoadFormats()) return 1;
  A7Z_TRACE("create: formats=%zu", g_formats.size());

  int fmtIndex = -1;
  if (format && format[0]) fmtIndex = FindFormatByName(format);
  if (fmtIndex < 0) fmtIndex = FindFormatByPath(arcPath);
  if (fmtIndex < 0) {
    SetError("无法识别目标格式");
    return 7;
  }
  if (!FormatCanUpdate(fmtIndex)) {
    SetError("该格式不支持创建");
    return 7;
  }
  A7Z_TRACE("create: fmtIndex=%d", fmtIndex);

  /* 写入语义：本次调用代表"新建归档"，目标已存在时先删除，
   * 否则 UpdateArchive 会按"追加/更新"处理。 */
  {
    struct stat st;
    if (stat(arcPath, &st) == 0 && S_ISREG(st.st_mode)) {
      if (unlink(arcPath) != 0) {
        SetError("无法覆盖已存在的归档文件");
        return 4;
      }
      A7Z_TRACE("create: removed existing %s", arcPath);
    }
  }

  /* 输入路径交给 7-Zip 自己扫描（Update.cpp → EnumDirItems） */
  NWildcard::CCensor censor;
  for (int i = 0; i < count; i++) {
    if (!inputs[i] || !inputs[i][0]) continue;
    NWildcard::CCensorPathProps props;
    props.WildcardMatching = false;
    censor.AddItem(NWildcard::k_RelatPath, true, U8(inputs[i]), props);
    A7Z_TRACE("create: src[%d]=%s", i, inputs[i]);
  }
  censor.AddPathsToCensor(NWildcard::k_AbsPath);
  if (IsSingleStreamFormat(g_formats[fmtIndex].name)) {
    censor.ExcludeDirItems = true;
  }

  CUpdateOptions opts;
  opts.UpdateArchiveItself = true;
  opts.ArcNameMode = k_ArcNameMode_Smart;
  opts.PathMode = NWildcard::k_RelatPath;
  opts.MethodMode.Type_Defined = false;
  opts.SetActionCommand_Add();

  {
    wchar_t tmp[32];
    swprintf(tmp, 32, L"%d", level < 0 ? 5 : level);
    CProperty p;
    p.Name = L"x";
    p.Value = tmp;
    opts.MethodMode.Properties.Add(p);

    if (threads > 0) {
      swprintf(tmp, 32, L"%d", threads);
      CProperty pm;
      pm.Name = L"mt";
      pm.Value = tmp;
      opts.MethodMode.Properties.Add(pm);
    }

    const bool is7z = (ToU8(g_formats[fmtIndex].name) == "7z");
    if (is7z && !solid) {
      CProperty ps;
      ps.Name = L"s";
      ps.Value = L"off";
      opts.MethodMode.Properties.Add(ps);
    }
    if (is7z && encryptNames && password && password[0]) {
      CProperty ph;
      ph.Name = L"he";
      ph.Value = L"on";
      opts.MethodMode.Properties.Add(ph);
    }
  }

  if (volumeSize > 0) {
    opts.VolumesSizes.Add((UInt64)volumeSize);
    A7Z_TRACE("create: volume=%lld", volumeSize);
  }

  CObjectVector<COpenType> types;
  {
    COpenType ot;
    ot.FormatIndex = fmtIndex;
    types.Add(ot);
  }

  const CPasswordHolder pw(password);
  A7zOpenCallbackUI openCB(pw);
  A7zUpdateCallbackUI cb(pw);
  CUpdateErrorInfo errorInfo;

  const UString destU = U8(arcPath);
  A7Z_TRACE("create: UpdateArchive ...");
  const HRESULT hr = UpdateArchive(g_codecs, types, destU, censor, opts,
                                   errorInfo, &openCB, &cb, true);
  A7Z_TRACE("create: UpdateArchive hr=0x%x", (unsigned)hr);

  if (hr != S_OK) {
    if (!cb.firstError.empty()) {
      SetError(cb.firstError.c_str());
    } else if (!errorInfo.Message.IsEmpty()) {
      SetError(errorInfo.Message.Ptr());
    } else {
      char tmp[128];
      snprintf(tmp, sizeof(tmp), "写入归档失败（0x%x）", (unsigned)hr);
      SetError(tmp);
    }
    return (hr == E_ABORT) ? 6 : 4;
  }
  if (!cb.firstError.empty()) {
    /* 归档已产出，但部分条目不完整：如实上报，避免静默丢文件 */
    SetError(cb.firstError.c_str());
    return 4;
  }
  if (errorInfo.ThereIsError()) {
    if (!errorInfo.Message.IsEmpty()) SetError(errorInfo.Message.Ptr());
    return 4;
  }
  return 0;
}

}  // extern "C"
