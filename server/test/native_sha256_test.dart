import 'dart:convert';

import 'package:archive7_server/src/storage/native_sha256.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

void main() {
  final native = NativeSha256.create();

  test('native SHA-256 matches standard and chunked Dart digests', () {
    if (native == null) return;
    final empty = NativeSha256.create()!;
    expect(empty.finish(),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
    final abc = NativeSha256.create()!
      ..update(utf8.encode('a'))
      ..update(utf8.encode('bc'));
    expect(abc.finish(),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');

    final bytes = List<int>.generate(1024 * 1024, (i) => i % 251);
    final chunked = NativeSha256.create()!;
    for (var offset = 0; offset < bytes.length; offset += 8191) {
      final end = offset + 8191 < bytes.length ? offset + 8191 : bytes.length;
      chunked.update(bytes.sublist(offset, end));
    }
    expect(chunked.finish(), sha256.convert(bytes).toString());
  });
}
