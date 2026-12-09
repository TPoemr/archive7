import 'dart:convert';

import 'package:archive7/core/crypto/a7_digest.dart';
import 'package:archive7/core/preset/preset_repository.dart';
import 'package:flutter_test/flutter_test.dart';

/// 在线预设市场索引解码测试。
///
/// 关注三类安全语义：
/// 1. 条目级错误只跳过该条并记预警，**不得静默丢弃整份索引**；
/// 2. schema 版本高于本应用时必须拒绝，而不是按旧规则猜着解析；
/// 3. 索引声明了签名却校验不过时，状态必须是 invalid（调用方据此拒装）。
void main() {
  group('新格式（schema 2）', () {
    test('解析分类、发布者与条目完整字段', () {
      final snapshot = PresetRepository.decodeSnapshot(_marketJson);
      expect(snapshot.schemaVersion, 2);
      expect(snapshot.publisher, 'Archive7 官方');
      expect(snapshot.categories, {'backup': '备份归档', 'media': '媒体'});
      expect(snapshot.total, 3);
      expect(snapshot.warnings, isEmpty);
      expect(snapshot.signatureStatus, MarketSignatureStatus.unsigned);

      final photo = snapshot.entries.firstWhere((e) => e.id == 'media-photo');
      expect(photo.name, '照片归档');
      expect(photo.category, 'media');
      expect(photo.version, '1.2.0');
      expect(photo.author, 'studio');
      expect(photo.downloads, 12800);
      expect(photo.rating, 4.5);
      expect(photo.requiresFormats, ['7z']);
      expect(photo.preset.fmt, '7z');
      expect(photo.preset.lvl, 5);
      expect(photo.description, '按年份分组的高压缩照片备份');
      expect(photo.tags, contains('照片'));
    });

    test('分类计数与筛选：分类、关键词、标签均生效', () {
      final snapshot = PresetRepository.decodeSnapshot(_marketJson);
      expect(snapshot.countsByCategory, {'backup': 2, 'media': 1});

      expect(
        snapshot.filter(category: 'backup').map((e) => e.id),
        ['backup-7z', 'backup-zip'],
      );
      // 关键词匹配名称、描述、标签三者，且不区分大小写。
      expect(
        snapshot.filter(keyword: 'ZIP').map((e) => e.id),
        contains('backup-zip'),
      );
      expect(
        snapshot.filter(keyword: '照片').map((e) => e.id),
        ['media-photo'],
      );
      expect(snapshot.filter(keyword: '不存在的词'), isEmpty);
      // 分类与关键词是 AND 关系。
      expect(snapshot.filter(keyword: '照片', category: 'backup'), isEmpty);
    });

    test('requiresFormats 声明后端依赖，未被支持时标记为不可用', () {
      final snapshot = PresetRepository.decodeSnapshot(_marketJson);
      final photo = snapshot.entries.firstWhere((e) => e.id == 'media-photo');
      expect(photo.supportedBy({'7z', 'zip'}), isTrue);
      // 后端只支持 zip 时，需要 7z 的预设不应被视为可用。
      expect(photo.supportedBy({'zip'}), isFalse);
      // 空集合表示「未知」，不擅自判为不可用。
      expect(photo.supportedBy(const {}), isTrue);

      final backup7z = snapshot.entries.firstWhere((e) => e.id == 'backup-7z');
      expect(backup7z.requiresFormats, isEmpty);
      expect(backup7z.supportedBy({'zip'}), isFalse);
    });

    test('schema 高于本应用时拒绝，提示升级', () {
      final future = jsonEncode({
        'schema': PresetRepository.currentSchema + 1,
        'presets': [],
      });
      expect(
        () => PresetRepository.decodeSnapshot(future),
        throwsA(isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('请升级应用'),
        )),
      );
    });

    test('缺少 presets 数组时报错，不退化成空市场', () {
      expect(
        () => PresetRepository.decodeSnapshot(jsonEncode({'schema': 2})),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('旧格式（扁平数组）', () {
    test('按 schema 1 解析，分类为空', () {
      final snapshot = PresetRepository.decodeSnapshot(_legacyJson);
      expect(snapshot.schemaVersion, 1);
      expect(snapshot.categories, isEmpty);
      expect(snapshot.total, 2);
      expect(snapshot.entries.every((e) => e.category.isEmpty), isTrue);
      expect(snapshot.entries.first.version, '1.0.0');
    });

    test('旧调用点 decode() 仍只返回预设列表', () {
      final presets = PresetRepository.decode(_legacyJson);
      expect(presets.map((p) => p.name), ['快速压缩', '极限压缩']);
    });
  });

  group('条目级容错', () {
    test('非法条目被跳过并记入 warnings，其余条目照常保留', () {
      final raw = jsonEncode({
        'schema': 2,
        'presets': [
          {'id': 'ok', 'name': '好的', 'format': '7z', 'level': 5},
          // 级别越界
          {'id': 'bad-level', 'name': '坏级别', 'format': 'zip', 'level': 12},
          // 缺格式
          {'id': 'no-format', 'name': '缺格式', 'level': 3},
          // 不是对象
          'oops',
        ],
      });
      final snapshot = PresetRepository.decodeSnapshot(raw);
      expect(snapshot.total, 1);
      expect(snapshot.entries.single.id, 'ok');
      expect(snapshot.warnings.length, 3);
      expect(snapshot.warnings.join(), contains('坏级别'));
      expect(
        snapshot.warnings.any((w) => w.contains('不是对象')),
        isTrue,
      );
    });

    test('重复 id 只保留第一项并给出预警', () {
      final raw = jsonEncode({
        'schema': 2,
        'presets': [
          {'id': 'dup', 'name': 'A', 'format': '7z', 'level': 1},
          {'id': 'dup', 'name': 'B', 'format': 'zip', 'level': 2},
        ],
      });
      final snapshot = PresetRepository.decodeSnapshot(raw);
      expect(snapshot.total, 1);
      expect(snapshot.entries.single.name, 'A');
      expect(snapshot.warnings.join(), contains('id 重复'));
    });

    test('无 id 时按「格式+名称」生成稳定标识，不依赖数组位置', () {
      const a = '{"name":"X","format":"7z","level":3}';
      const b = '{"name":"Y","format":"zip","level":1}';
      final first = PresetRepository.decodeSnapshot(
        jsonEncode({
          'schema': 2,
          'presets': [jsonDecode(a), jsonDecode(b)],
        }),
      );
      final second = PresetRepository.decodeSnapshot(
        jsonEncode({
          'schema': 2,
          'presets': [jsonDecode(b), jsonDecode(a)],
        }),
      );
      final idA1 = first.entries.firstWhere((e) => e.name == 'X').id;
      final idA2 = second.entries.firstWhere((e) => e.name == 'X').id;
      expect(idA1, idA2);
      expect(idA1, startsWith('gen-'));
    });

    test('全部条目非法时抛错，而不是返回空市场', () {
      final raw = jsonEncode({
        'schema': 2,
        'presets': [
          {'name': '', 'format': '', 'level': 0},
        ],
      });
      expect(
        () => PresetRepository.decodeSnapshot(raw),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('索引签名', () {
    test('签名正确时标记 verified', () {
      final presets = [
        {'id': 'p1', 'name': 'A', 'format': '7z', 'level': 5},
      ];
      final sig = _signatureOf(presets);
      final snapshot = PresetRepository.decodeSnapshot(jsonEncode({
        'schema': 2,
        'presets': presets,
        'signature': sig,
      }));
      expect(snapshot.signatureStatus, MarketSignatureStatus.verified);
      expect(snapshot.warnings, isEmpty);
    });

    test('内容被改动后签名失效，状态为 invalid 并给预警', () {
      final presets = [
        {'id': 'p1', 'name': 'A', 'format': '7z', 'level': 5},
      ];
      final sig = _signatureOf(presets);
      // 篡改级别但沿用旧签名。
      final tampered = [
        {'id': 'p1', 'name': 'A', 'format': '7z', 'level': 9},
      ];
      final snapshot = PresetRepository.decodeSnapshot(jsonEncode({
        'schema': 2,
        'presets': tampered,
        'signature': sig,
      }));
      expect(snapshot.signatureStatus, MarketSignatureStatus.invalid);
      expect(snapshot.warnings.join(), contains('签名校验失败'));
    });

    test('声明了签名但缺少 presets 时判为 invalid', () {
      final snapshot = PresetRepository.decodeSnapshot(jsonEncode({
        'schema': 2,
        'presets': [
          {'id': 'p1', 'name': 'A', 'format': '7z', 'level': 5},
        ],
        'signature': 'deadbeef',
      }));
      expect(snapshot.signatureStatus, MarketSignatureStatus.invalid);
    });

    test('数组顺序不影响签名（规范化按 id 排序）', () {
      final a = {'id': 'a', 'name': 'A', 'format': '7z', 'level': 5};
      final b = {'id': 'b', 'name': 'B', 'format': 'zip', 'level': 2};
      final sig = _signatureOf([a, b]);
      final reversed = PresetRepository.decodeSnapshot(jsonEncode({
        'schema': 2,
        'presets': [b, a],
        'signature': sig,
      }));
      expect(reversed.signatureStatus, MarketSignatureStatus.verified);
    });
  });

  group('编码往返', () {
    test('encodeSnapshot 产出的索引可被重新解码，字段不丢失', () {
      final original = PresetRepository.decodeSnapshot(_marketJson);
      final roundTrip = PresetRepository.decodeSnapshot(
        PresetRepository.encodeSnapshot(original),
      );
      expect(roundTrip.total, original.total);
      expect(roundTrip.publisher, original.publisher);
      expect(roundTrip.categories, original.categories);
      for (final e in original.entries) {
        final other = roundTrip.entries.firstWhere((x) => x.id == e.id);
        expect(other.preset.fmt, e.preset.fmt);
        expect(other.preset.lvl, e.preset.lvl);
        expect(other.preset.name, e.preset.name);
        expect(other.category, e.category);
        expect(other.version, e.version);
        expect(other.requiresFormats, e.requiresFormats);
        // 颜色按 RGB 往返，alpha 固定为 FF。
        expect(
          [other.preset.color.r, other.preset.color.g, other.preset.color.b],
          [e.preset.color.r, e.preset.color.g, e.preset.color.b],
        );
      }
    });

    test('encode 产出的扁平数组可被 decode 读回', () {
      final presets = PresetRepository.decode(_legacyJson);
      final again = PresetRepository.decode(PresetRepository.encode(presets));
      expect(again.map((p) => p.name), presets.map((p) => p.name));
      expect(again.first.volumeMb, presets.first.volumeMb);
    });
  });

  group('体积与标签边界', () {
    test('volumeMb 为 0 或超上限时条目被判非法', () {
      for (final bad in [0, -1, 1024 * 1024 + 1]) {
        final raw = jsonEncode({
          'schema': 2,
          'presets': [
            {
              'id': 'v',
              'name': 'V',
              'format': '7z',
              'level': 5,
              'volumeMb': bad
            },
          ],
        });
        expect(
          () => PresetRepository.decodeSnapshot(raw),
          throwsA(isA<FormatException>()),
          reason: 'volumeMb=$bad 应被拒绝',
        );
      }
      final ok = PresetRepository.decodeSnapshot(jsonEncode({
        'schema': 2,
        'presets': [
          {'id': 'v', 'name': 'V', 'format': '7z', 'level': 5, 'volumeMb': 100},
        ],
      }));
      expect(ok.entries.single.preset.volumeMb, 100);
    });

    test('标签最多保留 6 个，空标签被过滤', () {
      final snapshot = PresetRepository.decodeSnapshot(jsonEncode({
        'schema': 2,
        'presets': [
          {
            'id': 't',
            'name': 'T',
            'format': '7z',
            'level': 5,
            'tags': ['a', '', 'b', 'c', 'd', 'e', 'f', 'g'],
          },
        ],
      }));
      final tags = snapshot.entries.single.tags;
      expect(tags.length, 6);
      expect(tags.contains(''), isFalse);
    });
  });
}

/// 按与实现相同的规范化规则计算索引签名。
String _signatureOf(List<Map<String, dynamic>> presets) {
  final normalized = <String>[];
  for (final item in presets) {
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
  return A7Digest.sha256(utf8.encode(normalized.join('\n')));
}

const _marketJson = '''{
  "schema": 2,
  "publisher": "Archive7 官方",
  "categories": {"backup": "备份归档", "media": "媒体"},
  "presets": [
    {
      "id": "backup-7z",
      "name": "全量备份",
      "description": "每周全量打包，含清单校验",
      "format": "7z",
      "level": 7,
      "category": "backup",
      "version": "2.1.0",
      "tags": ["备份", "每周"],
      "encryptNames": true
    },
    {
      "id": "backup-zip",
      "name": "兼容 ZIP",
      "description": "给不支持 7z 的旧系统",
      "format": "zip",
      "level": 6,
      "category": "backup",
      "version": "1.0.3"
    },
    {
      "id": "media-photo",
      "name": "照片归档",
      "description": "按年份分组的高压缩照片备份",
      "format": "7z",
      "level": 5,
      "category": "media",
      "version": "1.2.0",
      "author": "studio",
      "downloads": 12800,
      "rating": 4.5,
      "requires": ["7z"],
      "tags": ["照片", "无损"]
    }
  ]
}''';

const _legacyJson = '''[
  {"name": "快速压缩", "format": "zip", "level": 1, "tags": ["快"]},
  {"name": "极限压缩", "format": "7z", "level": 9, "volumeMb": 512}
]''';
