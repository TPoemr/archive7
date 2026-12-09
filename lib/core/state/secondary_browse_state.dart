import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'models.dart';

class SecondaryBrowseState extends ChangeNotifier {
  final Future<List<ArchiveFile>> Function(String directory) scanDirectory;

  String _currentDir;
  List<ArchiveFile> _files = const [];
  final Set<String> _selectedPaths = {};
  String? _focusedPath;
  bool _loading = false;
  String? _error;
  bool _disposed = false;
  bool get mounted => !_disposed;
  int _generation = 0;

  String get currentDir => _currentDir;
  List<ArchiveFile> get files => _files;
  Set<String> get selectedPaths => Set.unmodifiable(_selectedPaths);
  String? get focusedPath => _focusedPath;
  bool get loading => _loading;
  String? get error => _error;

  SecondaryBrowseState({
    required this.scanDirectory,
    required String initialDirectory,
  }) : _currentDir = p.normalize(initialDirectory);

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  ArchiveFile? get focusedFile {
    final path = _focusedPath;
    if (path == null) return null;
    for (final file in _files) {
      if (file.fullPath == path) return file;
    }
    return null;
  }

  int indexOfPath(String path) {
    for (var i = 0; i < _files.length; i++) {
      if (_files[i].fullPath == path) return i;
    }
    return -1;
  }

  Future<void> scan(String directory) async {
    final normalized = p.normalize(directory);
    final changed = normalized != _currentDir;
    final generation = ++_generation;
    _currentDir = normalized;
    if (changed) {
      _selectedPaths.clear();
      _focusedPath = null;
    }
    _files = const [];
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      final result = await scanDirectory(normalized);
      if (!mounted || generation != _generation) return;
      _files = List<ArchiveFile>.unmodifiable(result);
      _pruneSelection();
    } catch (error) {
      if (!mounted || generation != _generation) return;
      _files = const [];
      _error = '$error';
    } finally {
      if (mounted && generation == _generation) {
        _loading = false;
        notifyListeners();
      }
    }
  }

  void cancel() {
    if (!_loading) return;
    _generation++;
    _loading = false;
    _error = '扫描已取消，已保留当前显示的部分结果';
    notifyListeners();
  }

  void toggleSelect(String path) {
    if (path.isEmpty) return;
    if (!_selectedPaths.remove(path)) _selectedPaths.add(path);
    notifyListeners();
  }

  void select(String path) {
    if (path.isEmpty) return;
    _selectedPaths
      ..clear()
      ..add(path);
    _focusedPath = path;
    notifyListeners();
  }

  void focus(String path) {
    if (_focusedPath == path) return;
    _focusedPath = path;
    notifyListeners();
  }

  void clearSelection() {
    _selectedPaths.clear();
    notifyListeners();
  }

  void _pruneSelection() {
    final paths = _files.map((file) => file.fullPath).toSet();
    _selectedPaths.removeWhere((path) => !paths.contains(path));
    if (_focusedPath != null && !paths.contains(_focusedPath)) {
      _focusedPath = null;
    }
  }
}
