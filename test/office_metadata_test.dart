import 'dart:io';
import 'dart:typed_data';

import 'package:archive7/core/search/archive_content_search.dart';
import 'package:archive7/core/search/bundled_tool_resolver.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// Office 元数据扩展测试（文档属性 / 图表 / 公式 / 备注 / 嵌入媒体）。
///
/// 构造真实 OOXML 包（zip 容器）并打包成 7z，走完整「解压 → 解析」链路；
/// 不 mock 归档后端，也不依赖本机安装 LibreOffice。
void main() {
  final engine = ProcessArchiveEngine();
  final bsdtar = BundledToolResolver.execute('bsdtar');

  Future<ArchiveService?> serviceOrSkip() async {
    if (bsdtar == null) {
      markTestSkipped('bsdtar is unavailable');
      return null;
    }
    if (!await engine.isAvailable()) return null;
    return ArchiveService(engine: engine);
  }

  /// 最小 PNG：用一段合法 IHDR 头即可被尺寸解析器识别。
  Uint8List pngOf(int width, int height) {
    final bytes = Uint8List(33);
    bytes.setAll(0, [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
    // IHDR 长度固定 13。
    bytes.setAll(8, [0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52]);
    bytes[16] = (width >> 24) & 0xFF;
    bytes[17] = (width >> 16) & 0xFF;
    bytes[18] = (width >> 8) & 0xFF;
    bytes[19] = width & 0xFF;
    bytes[20] = (height >> 24) & 0xFF;
    bytes[21] = (height >> 16) & 0xFF;
    bytes[22] = (height >> 8) & 0xFF;
    bytes[23] = height & 0xFF;
    return bytes;
  }

  /// 把若干「包内路径 → 文本/字节」写成 zip，再打包成 7z 归档。
  Future<String> buildOfficeArchive(
    String workDir,
    String name,
    Map<String, Object> parts,
  ) async {
    final bundle = Directory('$workDir/${name}_bundle')
      ..createSync(recursive: true);
    for (final e in parts.entries) {
      final f = File('${bundle.path}/${e.key}');
      f.parent.createSync(recursive: true);
      final v = e.value;
      if (v is List<int>) {
        f.writeAsBytesSync(v);
      } else {
        f.writeAsStringSync(v.toString());
      }
    }
    final container = '$workDir/$name';
    // 用 bsdtar 生成 zip 容器：沙箱内没有 zip 命令，bsdtar 的 --format=zip
    // 产出的仍然是标准 OOXML 包结构。
    final zipped = await Process.run(
      bsdtar!,
      ['-a', '--format=zip', '-cf', container, '.'],
      workingDirectory: bundle.path,
    );
    if (zipped.exitCode != 0) {
      throw StateError('zip 容器生成失败：${zipped.stderr}');
    }
    final archive = '$workDir/$name.7z';
    final created = await engine
        .create(inputs: [container], outputPath: archive, format: '7z');
    if (!created.success) throw StateError('7z 打包失败：${created.message}');
    return archive;
  }

  /// 只生成 OOXML 容器（zip），不套 7-Zip 归档。
  Future<String> buildOfficePackage(
    String workDir,
    String name,
    Map<String, Object> parts,
  ) async {
    final bundle = Directory('$workDir/${name}_pkg')
      ..createSync(recursive: true);
    for (final e in parts.entries) {
      final f = File('${bundle.path}/${e.key}');
      f.parent.createSync(recursive: true);
      final v = e.value;
      if (v is List<int>) {
        f.writeAsBytesSync(v);
      } else {
        f.writeAsStringSync(v.toString());
      }
    }
    final container = '$workDir/$name';
    final zipped = await Process.run(
      bsdtar!,
      ['-a', '--format=zip', '-cf', container, '.'],
      workingDirectory: bundle.path,
    );
    if (zipped.exitCode != 0) {
      throw StateError('zip 容器生成失败：${zipped.stderr}');
    }
    return container;
  }

  Future<ArchiveEntry> entryOf(
      ArchiveService service, String archive, String suffix) async {
    final listed = await service.listInsideChecked(archive);
    return listed.data.firstWhere(
      (e) => e.path.toLowerCase().endsWith(suffix.toLowerCase()),
      orElse: () => throw StateError('归档内未找到 $suffix'),
    );
  }

  test('docx：文档属性与正文同时进入可检索文本', () async {
    final service = await serviceOrSkip();
    if (service == null) return;
    final tmp = await Directory.systemTemp.createTemp('a7_offdocx_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    final archive = await buildOfficeArchive(tmp.path, 'report.docx', {
      'docProps/core.xml': '''<?xml version="1.0" encoding="UTF-8"?>
<cp:coreProperties xmlns:dc="http://purl.org/dc/elements/1.1/">
  <dc:title>季度归档策略</dc:title>
  <dc:creator>张三</dc:creator>
  <cp:lastModifiedBy>李四</cp:lastModifiedBy>
  <dc:subject>归档</dc:subject>
  <cp:keywords>压缩;备份</cp:keywords>
  <dc:description>内部文档 &amp; 仅供测试</dc:description>
  <cp:category>技术</cp:category>
</cp:coreProperties>''',
      'docProps/app.xml': '''<?xml version="1.0" encoding="UTF-8"?>
<Properties><Company>归档实验室</Company><Application>Microsoft Office Word</Application><AppVersion>16.0000</AppVersion></Properties>''',
      'word/document.xml': '''<?xml version="1.0" encoding="UTF-8"?>
<w:document><w:body><w:p><w:r><w:t>正文独占关键词ALPHAONLY</w:t></w:r></w:p></w:body></w:document>''',
    });

    final entry = await entryOf(service, archive, '.docx');
    final parsed = await ArchiveContentSearchService(service).extractForIndex(
      archive,
      entry,
    );
    expect(parsed, isNotNull);
    final text = parsed!.text;

    // 1) 文档属性
    expect(text, contains('标题：季度归档策略'));
    expect(text, contains('作者：张三'));
    expect(text, contains('最后修改人：李四'));
    expect(text, contains('关键词：压缩;备份'));
    // 2) XML 实体反转义
    expect(text, contains('内部文档 & 仅供测试'));
    // 3) app.xml 的公司/应用
    expect(text, contains('公司：归档实验室'));
    expect(text, contains('应用：Microsoft Office Word'));
    // 4) 正文仍在
    expect(text, contains('ALPHAONLY'));
  });

  test('xlsx：公式被单独列出，单元格值仍可检索', () async {
    final service = await serviceOrSkip();
    if (service == null) return;
    final tmp = await Directory.systemTemp.createTemp('a7_offxlsx_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    final archive = await buildOfficeArchive(tmp.path, 'calc.xlsx', {
      'xl/workbook.xml': '''<?xml version="1.0" encoding="UTF-8"?>
<workbook><sheets><sheet name="汇总表"/></sheets></workbook>''',
      'xl/worksheets/sheet1.xml': '''<?xml version="1.0" encoding="UTF-8"?>
<worksheet><sheetData>
  <row r="1"><c r="A1"><v>单元格值BETAONLY</v></c></row>
  <row r="2"><c r="A2"><f>SUM(A1:A9)</f></c></row>
  <row r="3"><c r="A3"><f>IF(A2&gt;10,"高","低")</f></c></row>
</sheetData></worksheet>''',
    });

    final entry = await entryOf(service, archive, '.xlsx');
    final parsed = await ArchiveContentSearchService(service).extractForIndex(
      archive,
      entry,
    );
    expect(parsed, isNotNull);
    final text = parsed!.text;

    expect(text, contains('BETAONLY'));
    expect(text, contains('【公式】'));
    expect(text, contains('SUM(A1:A9)'));
    // 公式里的 XML 实体必须还原成可读的比较符。
    expect(text, contains('IF(A2>10,"高","低")'));
  });

  test('pptx：图表文本、备注与嵌入图片尺寸都可检索', () async {
    final service = await serviceOrSkip();
    if (service == null) return;
    final tmp = await Directory.systemTemp.createTemp('a7_offpptx_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    final archive = await buildOfficeArchive(tmp.path, 'deck.pptx', {
      'ppt/slides/slide1.xml': '''<?xml version="1.0" encoding="UTF-8"?>
<p:sld><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>幻灯片正文GAMMAONLY</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:sld>''',
      'ppt/charts/chart1.xml': '''<?xml version="1.0" encoding="UTF-8"?>
<c:chartSpace><c:chart><c:title><c:tx><c:rich><a:p><a:r><a:t>季度销量对比</a:t></a:r></a:p></c:rich></c:tx></c:title>
<c:ser><c:tx><c:strRef><c:strCache><c:pt><c:v>华北区</c:v></c:pt></c:strCache></c:strRef></c:tx></c:ser></c:chart></c:chartSpace>''',
      'ppt/notesSlides/notesSlide1.xml':
          '''<?xml version="1.0" encoding="UTF-8"?>
<p:notes><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>讲稿要点DELTAONLY</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:notes>''',
      'ppt/media/image1.png': pngOf(640, 480),
    });

    final entry = await entryOf(service, archive, '.pptx');
    final parsed = await ArchiveContentSearchService(service).extractForIndex(
      archive,
      entry,
    );
    expect(parsed, isNotNull);
    final text = parsed!.text;

    expect(text, contains('GAMMAONLY'));
    expect(text, contains('【图表】'));
    expect(text, contains('季度销量对比'));
    expect(text, contains('华北区'));
    expect(text, contains('【备注】'));
    expect(text, contains('DELTAONLY'));
    // 嵌入媒体只报告元数据，不读像素。
    expect(text, contains('【嵌入媒体】'));
    expect(text, contains('image1.png'));
    expect(text, contains('PNG 640x480'));
  });

  test('嵌入图片尺寸解析支持 JPEG 与 GIF', () async {
    final tmp = await Directory.systemTemp.createTemp('a7_offimg_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    // JPEG：SOI + APP0(JFIF) + SOF0 + EOI，高度 200、宽度 300。
    final jpeg = <int>[
      0xFF, 0xD8, // SOI
      0xFF, 0xE0, 0x00, 0x10, // APP0，长度 16
      0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00,
      0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
      0xFF, 0xC0, 0x00, 0x11, 0x08, // SOF0，长度 17，精度 8
      0x00, 0xC8, // height 200
      0x01, 0x2C, // width 300
      0x03, 0x01, 0x11, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01,
      0xFF, 0xD9, // EOI
    ];
    // GIF89a：宽 120、高 90（小端）。
    final gif = <int>[
      0x47, 0x49, 0x46, 0x38, 0x39, 0x61,
      0x78, 0x00, // width 120
      0x5A, 0x00, // height 90
      0x00, 0x00, 0x00,
    ];

    // 直接喂给 OOXML 解析器：嵌入媒体尺寸解析与归档层无关，
    // 单独验证可让断言失败时定位到解析逻辑而非解包链路。
    final pkg = await buildOfficePackage(tmp.path, 'media_pkg.docx', {
      'docProps/core.xml':
          '<cp:coreProperties><dc:title>媒体测试</dc:title></cp:coreProperties>',
      'word/document.xml': '<w:document><w:body/></w:document>',
      'word/media/photo.jpg': jpeg,
      'word/media/anim.gif': gif,
    });
    final text = await ArchiveContentSearchService.officeTextOf(pkg);

    expect(text, contains('【嵌入媒体】'));
    expect(text, contains('photo.jpg：JPEG 300x200'));
    expect(text, contains('anim.gif：GIF 120x90'));
    // 只报告元数据，不得把像素数据写进索引文本。
    expect(text.length, lessThan(400));
  });
}
