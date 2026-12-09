/// ZIP 与 tar 共用的条目路径边界检查。
bool isSafeUpdateArchiveEntry(String name) {
  if (name.isEmpty || name.contains('\u0000')) return false;
  final normalized = name.replaceAll('\\', '/');
  return !normalized.startsWith('/') &&
      !RegExp(r'^[A-Za-z]:').hasMatch(normalized) &&
      !normalized.split('/').any((segment) => segment == '..');
}
