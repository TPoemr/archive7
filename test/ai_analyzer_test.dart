import 'package:archive7/core/ai/ai_analyzer.dart';
import 'package:archive7/core/state/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  ArchiveFile file({
    required String name,
    required String kind,
    required int size,
    int packed = 0,
    String path = '/tmp/a7-ai',
  }) =>
      ArchiveFile(
        name: name,
        ext: name.contains('.') ? name.split('.').last : 'bin',
        size: '$size',
        packed: '$packed',
        ratio: 0,
        type: kind,
        date: '2026-01-01',
        crc: '',
        kind: kind,
        path: path,
        color: Colors.grey,
        fullPath: '$path/$name',
        sizeBytes: size,
        packedBytes: packed,
      );

  test('同大小文件生成可执行的重复候选', () {
    final suggestions = AiAnalyzer.analyze([
      file(name: 'a.bin', kind: 'data', size: 10 * 1024 * 1024),
      file(name: 'b.bin', kind: 'data', size: 10 * 1024 * 1024),
    ]);
    final dup = suggestions.where((s) => s.kind == 'duplicate');
    expect(dup, isNotEmpty);
    expect(dup.first.isActionable, isTrue);
    expect(dup.first.paths, hasLength(2));
    expect(dup.first.gainBytes, 10 * 1024 * 1024);
  });

  test('可压缩文档与无收益归档只给提示，不提供路径', () {
    final suggestions = AiAnalyzer.analyze([
      file(name: 'report.pdf', kind: 'pdf', size: 5 * 1024 * 1024),
      file(name: 'already.7z', kind: 'archive', size: 2048, packed: 4096),
    ]);
    final optimize = suggestions.where((s) => s.kind == 'optimize');
    expect(optimize, hasLength(2));
    for (final s in optimize) {
      expect(s.paths, isEmpty);
      expect(s.isActionable, isFalse);
    }
    final insights = AiAnalyzer.insights(suggestions);
    expect(insights, hasLength(2));
    expect(insights.first.gainLabel, isNotEmpty);
  });
}
