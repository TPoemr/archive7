// 从 Microsoft 官方 secureboot_objects 的 DBX JSON 生成随包精简快照。
//
// 用法：
//   curl -fsSL <dbx_info_msft_latest.json> -o /tmp/dbx.json
//   dart run tool/gen_dbx_snapshot.dart /tmp/dbx.json
//
// 只保留 x64 条目、证书与 SVN；输出 assets/dbx_snapshot.json。
import 'dart:convert';
import 'dart:io';

void main(List<String> args) {
  if (args.isEmpty) {
    stderr.writeln('用法: dart run tool/gen_dbx_snapshot.dart <官方dbx.json>');
    exitCode = 2;
    return;
  }
  final src = File(args.first);
  if (!src.existsSync()) {
    stderr.writeln('文件不存在: ${src.path}');
    exitCode = 2;
    return;
  }
  final decoded = jsonDecode(src.readAsStringSync()) as Map<String, dynamic>;
  final arches = decoded['images'] as Map<String, dynamic>;
  final images = (arches['x64'] as List?) ?? const <dynamic>[];
  if (images.isEmpty) {
    stderr.writeln('官方 JSON 缺少 images.x64');
    exitCode = 2;
    return;
  }

  final out = <String, dynamic>{
    'arch': 'x64',
    'source': 'https://raw.githubusercontent.com/microsoft/secureboot_objects/main/PreSignedObjects/DBX/dbx_info_msft_latest.json',
    'fetchedAt': DateTime.now().toUtc().toIso8601String(),
    'images': images,
    'certificates': decoded['certificates'] ?? const <dynamic>[],
    'svns': decoded['svns'] ?? const <dynamic>[],
  };

  final target = File('assets/dbx_snapshot.json');
  target.writeAsStringSync(jsonEncode(out));
  stdout.writeln('已生成 ${target.path}（${images.length} 条 x64 撤销项，'
      '${(decoded['certificates'] as List?)?.length ?? 0} 张证书，'
      '${(decoded['svns'] as List?)?.length ?? 0} 项 SVN）');
}
