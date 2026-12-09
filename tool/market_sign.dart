// 给本地市场索引加签名摘要。
//
// 必须与 lib/core/preset/preset_repository.dart 的规范化规则逐字一致：
// id{key=value;...} 按 key 排序，条目按整体字符串排序，用 \n 连接后取 SHA-256。
// 这里只做完整性摘要（与客户端语义一致），不冒充 Ed25519 身份认证。
import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/crypto/a7_digest.dart';

void main(List<String> args) {
  if (args.length != 1) {
    stderr.writeln('用法：dart run tool/market_sign.dart <presets.json>');
    exitCode = 2;
    return;
  }
  final file = File(args.single);
  final data = jsonDecode(file.readAsStringSync());
  final presets = data['presets'];
  if (presets is! List) throw const FormatException('索引缺少 presets 数组');
  final normalized = <String>[];
  for (final item in presets) {
    if (item is! Map) continue;
    final sortedKeys = item.keys.map((k) => k.toString()).toList()..sort();
    final id = item['id']?.toString() ?? item['name']?.toString() ?? '';
    final buf = StringBuffer('$id{');
    for (final k in sortedKeys) {
      buf.write('$k=${item[k]};');
    }
    buf.write('}');
    normalized.add(buf.toString());
  }
  normalized.sort();
  data['signature'] = A7Digest.sha256(utf8.encode(normalized.join('\n')));
  file.writeAsStringSync(
    '${jsonEncode(data)}\n',
    encoding: utf8,
  );
  stdout.writeln('已签名：${file.path} signature=${data['signature']}');
}
