// Web 端没有 dart:io，本地文件流不可用。
// 明确抛错而不是静默降级——用户必须知道 Web 端不支持上传/下载本地文件。

Stream<List<int>> readRemoteFile(String path) =>
    throw UnsupportedError('Web 端不支持从本地文件系统流式上传');

int remoteFileLength(String path) =>
    throw UnsupportedError('Web 端不支持读取本地文件大小');

Future<void> writeRemoteFile(String path, Stream<List<int>> source) =>
    throw UnsupportedError('Web 端不支持直接写入本地文件系统');
