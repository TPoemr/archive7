// S3 SigV4 预签名校验（Dart 侧）：输出固定时间/凭据下的签名。
//
// 与 tool/sigv4_reference_check.py（AWS 官方 botocore）比对，
// 两者 SIGNATURE 完全一致即可证明 S3Storage 的 SigV4 实现符合 AWS 规范，
// 不依赖 moto 等第三方服务端是否校验签名。
//
// 用法：dart run tool/sigv4_reference_check.dart
import 'dart:io';

import 'package:archive7/core/remote/models.dart';
import 'package:archive7/core/remote/s3_storage.dart';

void main() async {
  final storage = S3Storage(
    const RemoteServerConfig(
      id: 'sig',
      name: 'sig',
      kind: RemoteKind.s3,
      baseUrl: 'http://192.168.1.10:9000',
      bucket: 'backups',
      region: 'us-east-1',
      remoteDir: '/archive7',
    ),
    now: () => DateTime.utc(2026, 11, 21, 6, 0, 0),
  )..setCredential(accessKey: 'AKIDEXAMPLE', secretKey: 'SECRET');

  final url = await storage.presignedUrl('a.7z', const Duration(hours: 1));
  final sig = Uri.parse(url).queryParameters['X-Amz-Signature'];
  stdout.writeln('X-Amz-Date=20261121T060000Z');
  stdout.writeln('payload=UNSIGNED-PAYLOAD');
  stdout.writeln('SIGNATURE=$sig');
}
