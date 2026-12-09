import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

class A7Icons {
  const A7Icons._();

  // ── 导航与外壳 ────────────────────────────────────────────
  static const archive = 'archive';
  static const grid = 'grid';
  static const folder = 'folder';
  static const tools = 'tools';
  static const settings = 'settings';
  static const help = 'help';
  static const search = 'search';
  static const bell = 'bell';
  static const moon = 'moon';
  static const sun = 'sun';
  static const left = 'left';
  static const right = 'right';
  static const down = 'down';
  static const up = 'up';
  static const plus = 'plus';
  static const upload = 'upload';
  static const refresh = 'refresh';
  static const list = 'list';
  static const gridv = 'gridv';
  static const sort = 'sort';
  static const copy = 'copy';
  static const check = 'check';
  static const x = 'x';

  // ── 工具与功能 ────────────────────────────────────────────
  static const hash = 'hash';
  static const gauge = 'gauge';
  static const shield = 'shield';
  static const key = 'key';
  static const keylock = 'keylock';
  static const layers = 'layers';
  static const merge = 'merge';
  static const wrench = 'wrench';
  static const searcharc = 'searcharc';
  static const info = 'info';
  static const file = 'file';
  static const image = 'image';
  static const video = 'video';
  static const sheet = 'sheet';
  static const code = 'code';
  static const lock = 'lock';
  static const clock = 'clock';
  static const eye = 'eye';
  static const eyeoff = 'eyeoff';
  static const star = 'star';
  static const play = 'play';
  static const pause = 'pause';
  static const more = 'more';
  static const wifi = 'wifi';
  static const battery = 'battery';
  static const signal = 'signal';
  static const folderopen = 'folderopen';
  static const trash = 'trash';
  static const database = 'database';
  static const trend = 'trend';
  static const package = 'package';
  static const zap = 'zap';
  static const activity = 'activity';
  static const chart = 'chart';
  static const treemap = 'treemap';
  static const bulb = 'bulb';
  static const palette = 'palette';
  static const contrast = 'contrast';
  static const type = 'type';
  static const command = 'command';
  static const maximize = 'maximize';
  static const minus = 'minus';
  static const alert = 'alert';
  static const copyall = 'copyall';
  static const inbox = 'inbox';
  static const rocket = 'rocket';

  /// 原型 `.ic` 类的默认尺寸 16×16。
  static const double defaultSize = 16;

  /// 渲染一个图标。
  ///
  /// [size] 同时控制宽高；[color] 为描边色（默认继承 currentColor → 用
  /// [IconTheme] / [DefaultTextStyle] 传入）。
  static Widget icon(
    String name, {
    double size = defaultSize,
    Color? color,
    double strokeWidth = 1.8,
  }) {
    return SvgPicture.asset(
      'assets/icons/$name.svg',
      width: size,
      height: size,
      colorFilter:
          color == null ? null : ColorFilter.mode(color, BlendMode.srcIn),
      // SVG 内部 stroke-width 通过 semantics 无法覆盖，这里用主题色继承即可；
      // 原型所有图标统一 1.8。
      matchTextDirection: false,
    );
  }
}

/// 便于在 IconTheme 中使用的包装（返回可缩放的 svg）。
class A7Icon extends StatelessWidget {
  final String name;
  final double size;
  final Color? color;

  const A7Icon(
    this.name, {
    super.key,
    this.size = A7Icons.defaultSize,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final c = color ?? IconTheme.of(context).color ?? const Color(0xFFeef2fb);
    return A7Icons.icon(name, size: size, color: c);
  }
}
