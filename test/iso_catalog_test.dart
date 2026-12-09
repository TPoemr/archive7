import 'dart:convert';

import 'package:archive7/core/download/iso_source.dart';
import 'package:archive7/core/download/providers/linux_sources.dart';
import 'package:archive7/core/download/providers/windows_iso_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _MapClient extends http.BaseClient {
  _MapClient(this.bodies);
  final Map<String, String> bodies;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    await request.finalize().drain<void>();
    final body = bodies[request.url.toString()] ?? '';
    final bytes = utf8.encode(body);
    return http.StreamedResponse(
      Stream<List<int>>.value(bytes),
      body.isEmpty ? 404 : 200,
      headers: {'content-type': 'text/plain; charset=utf-8'},
      contentLength: bytes.length,
      request: request,
    );
  }
}

void main() {
  final h = 'a' * 64;
  final h2 = 'b' * 64;

  test('Ubuntu 官方 SHA256SUMS 解析', () async {
    final client = _MapClient({
      'https://releases.ubuntu.com/24.04/SHA256SUMS':
          '$h *ubuntu-24.04-live-server-amd64.iso\n'
          '$h2 *ubuntu-24.04-desktop-amd64.iso\n'
          '$h2 *ubuntu-24.04-wsl-amd64.wsl\n',
    });
    final list = await UbuntuIsoSource(client: client).fetch();
    expect(list, hasLength(2));
    expect(list.first.url, contains('releases.ubuntu.com'));
    expect(list.first.sha256, h);
    expect(list.any((c) => c.name.contains('wsl')), isFalse);
  });

  test('Debian 官方 SHA256SUMS 只取标准 netinst', () async {
    final client = _MapClient({
      'https://cdimage.debian.org/debian-cd/current/amd64/iso-cd/SHA256SUMS':
          '$h  debian-13.8.0-amd64-netinst.iso\n'
          '$h2  debian-edu-13.8.0-amd64-netinst.iso\n',
    });
    final list = await DebianIsoSource(client: client).fetch();
    expect(list, hasLength(1));
    expect(list.single.name, 'debian-13.8.0-amd64-netinst.iso');
  });

  test('Arch 官方校验清单 + 官方镜像 ISO', () async {
    final client = _MapClient({
      'https://archlinux.org/download/':
          '<a href="https://archlinux.org/iso/2026.11.01/sha256sums.txt">sums</a>'
          '<a href="https://fastly.mirror.pkgbuild.com/iso/2026.11.01/">mirror</a>',
      'https://archlinux.org/iso/2026.11.01/sha256sums.txt':
          '$h *archlinux-2026.11.01-x86_64.iso\n'
          '$h2 *archlinux-bootstrap-2026.11.01-x86_64.tar.zst\n',
    });
    final list = await ArchIsoSource(client: client).fetch();
    expect(list, hasLength(1));
    expect(list.single.url, contains('fastly.mirror.pkgbuild.com'));
    expect(list.single.sha256, h);
  });

  test('Fedora CHECKSUM PGP 文本解析', () async {
    const base =
        'https://download.fedoraproject.org/pub/fedora/linux/releases/43/Server/x86_64/iso/';
    final client = _MapClient({
      base: '<a href="Fedora-Server-43-1.6-x86_64-CHECKSUM">CHECKSUM</a>',
      '${base}Fedora-Server-43-1.6-x86_64-CHECKSUM':
          '-----BEGIN PGP SIGNED MESSAGE-----\nHash: SHA256\n\n'
          'SHA256 (Fedora-Server-netinst-x86_64-43-1.6.iso) = $h\n',
    });
    final list = await FedoraIsoSource(client: client).fetch();
    expect(list, hasLength(1));
    expect(list.single.sha256, h);
    expect(list.single.url, contains('Fedora-Server-netinst'));
  });

  test('UEFI Shell 官方 Release asset digest', () async {
    final client = _MapClient({
      'https://api.github.com/repos/pbatard/UEFI-Shell/releases/latest':
          jsonEncode({
        'tag_name': '26H2',
        'assets': [
          {
            'name': 'UEFI-Shell-2.2-26H2-DEBUG.iso',
            'digest': 'sha256:$h2',
            'browser_download_url': 'https://github.com/x/DEBUG.iso',
          },
          {
            'name': 'UEFI-Shell-2.2-26H2-RELEASE.iso',
            'digest': 'sha256:$h',
            'browser_download_url': 'https://github.com/x/RELEASE.iso',
          },
        ],
      }),
    });
    final list = await UefiShellIsoSource(client: client).fetch();
    expect(list, hasLength(1));
    expect(list.single.name, contains('RELEASE'));
    expect(list.single.sha256, h);
  });

  test('Windows 半自动源拒绝第三方域名与弱校验值', () async {
    expect(
      WindowsIsoSource.candidate(
        url: 'https://evil-microsoft.com/win.iso',
        sha256: h,
      ),
      isNull,
    );
    expect(
      WindowsIsoSource.candidate(
        url: 'https://download.microsoft.com/win.iso',
        sha256: 'abc',
      ),
      isNull,
    );
    final ok = WindowsIsoSource.candidate(
      url: 'https://download.microsoft.com/win.iso',
      sha256: h,
    );
    expect(ok, isNotNull);
    expect(ok!.source, IsoSourceKind.windows);
  });
}
