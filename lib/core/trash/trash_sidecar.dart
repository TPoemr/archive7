import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// 回收站条目的防篡改元数据。
///
/// `.trashinfo` 是 freedesktop 规定的纯文本，任何本地进程都能改写其中的
/// `Path`，从而在还原时把文件投放到任意路径。这里增加应用私有的 sidecar：
/// - 原路径与父目录分别独立记录；
/// - 对四元组做 HMAC-SHA256；
/// - 还原时校验签名 + 路径约束，签名缺失/不符一律拒绝自动还原。
class TrashSidecar {
  const TrashSidecar({
    required this.originalPath,
    required this.originalParent,
    required this.deletedAt,
    required this.itemName,
    required this.mac,
  });

  final String originalPath;
  final String originalParent;
  final String deletedAt;
  final String itemName;
  final String mac;

  /// 应用级签名密钥。
  ///
  /// 用途只是「防本地篡改」，不是加密或保密，因此固定值随应用分发即可；
  /// 攻击者若自行编译应用可绕过，但那已超出本层威胁模型。
  static final List<int> _key = utf8.encode('a7-trash-integrity-v1');

  static String sidecarPathFor(String trashPath) {
    final name = p.basename(trashPath);
    final filesDir = p.dirname(trashPath);
    final trashRoot = p.dirname(filesDir);
    return p.join(trashRoot, 'info', '$name.a7meta.json');
  }

  static String computeMac({
    required String originalPath,
    required String originalParent,
    required String deletedAt,
    required String itemName,
  }) {
    final payload = utf8.encode(
      '$originalPath\n$originalParent\n$deletedAt\n$itemName',
    );
    return Hmac(sha256, _key).convert(payload).toString();
  }

  Map<String, dynamic> toJson() => {
        'version': 1,
        'originalPath': originalPath,
        'originalParent': originalParent,
        'deletedAt': deletedAt,
        'itemName': itemName,
        'mac': mac,
      };

  static TrashSidecar? fromJson(Map<String, dynamic> json) {
    if (json['version'] != 1) return null;
    final originalPath = json['originalPath']?.toString();
    final originalParent = json['originalParent']?.toString();
    final deletedAt = json['deletedAt']?.toString();
    final itemName = json['itemName']?.toString();
    final mac = json['mac']?.toString();
    if (originalPath == null ||
        originalParent == null ||
        deletedAt == null ||
        itemName == null ||
        mac == null) {
      return null;
    }
    return TrashSidecar(
      originalPath: originalPath,
      originalParent: originalParent,
      deletedAt: deletedAt,
      itemName: itemName,
      mac: mac,
    );
  }

  /// 签名是否匹配内容。
  bool get isValid =>
      computeMac(
        originalPath: originalPath,
        originalParent: originalParent,
        deletedAt: deletedAt,
        itemName: itemName,
      ) ==
      mac;

  static Future<void> write(
    String trashPath, {
    required String originalPath,
    required String originalParent,
    required String deletedAt,
  }) async {
    final name = trashPath.split(RegExp(r'[/\\]')).last;
    final side = TrashSidecar(
      originalPath: originalPath,
      originalParent: originalParent,
      deletedAt: deletedAt,
      itemName: name,
      mac: computeMac(
        originalPath: originalPath,
        originalParent: originalParent,
        deletedAt: deletedAt,
        itemName: name,
      ),
    );
    final file = File(sidecarPathFor(trashPath));
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode(side.toJson()));
  }

  static TrashSidecar? read(String trashPath) {
    try {
      final file = File(sidecarPathFor(trashPath));
      if (!file.existsSync()) return null;
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return null;
      return fromJson(decoded.cast<String, dynamic>());
    } catch (_) {
      return null;
    }
  }
}
