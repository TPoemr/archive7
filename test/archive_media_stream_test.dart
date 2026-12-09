import 'dart:io';

import 'package:archive7/core/files/archive_media_stream.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/ui/widgets/media_playlist_dialog.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('归档媒体 HTTP 流式字节一致，缓存后 Range 可 seek', () async {
    final service = ArchiveService();
    if (!await service.engine.isAvailable()) return;
    final tmp = await Directory.systemTemp.createTemp('a7_media_stream_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final bytes = List<int>.generate(256 * 1024, (i) => i % 251);
    final src = File('${tmp.path}/clip.mp3')..writeAsBytesSync(bytes);
    final arc = '${tmp.path}/media.7z';
    final created = await service.compress(
      inputs: [src.path],
      outputPath: arc,
      format: '7z',
      level: 1,
    );
    expect(created.success, isTrue, reason: created.message);

    final stream = await ArchiveMediaStream.open(arc, 'clip.mp3');
    addTearDown(stream.close);
    final client = HttpClient();
    addTearDown(client.close);
    final req = await client.getUrl(stream.url);
    final resp = await req.close();
    expect(resp.statusCode, HttpStatus.ok);
    final full = <int>[];
    await for (final chunk in resp) {
      full.addAll(chunk);
    }
    expect(full, bytes);

    final rangeReq = await client.getUrl(stream.url);
    rangeReq.headers.set(HttpHeaders.rangeHeader, 'bytes=100-199');
    final rangeResp = await rangeReq.close();
    expect(rangeResp.statusCode, HttpStatus.partialContent);
    final ranged = <int>[];
    await for (final chunk in rangeResp) {
      ranged.addAll(chunk);
    }
    expect(ranged, bytes.sublist(100, 200));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('播放列表条目类型判定', () {
    const audio = MediaPlaylistItem(
      archivePath: '/a.7z',
      entryPath: 'x.mp3',
      name: 'x.mp3',
    );
    const video = MediaPlaylistItem(
      archivePath: '/a.7z',
      entryPath: 'x.mp4',
      name: 'x.mp4',
    );
    expect(audio.audioOnly, isTrue);
    expect(video.audioOnly, isFalse);
  });
}