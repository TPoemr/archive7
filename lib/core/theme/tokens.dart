import 'package:flutter/material.dart';

class A7Colors {
  const A7Colors._();

  // ── 深色主题（原型默认） ──────────────────────────────────
  static const bg = Color(0xFF080b13);
  static const panel = Color(0xFF0f1420);
  static const panel2 = Color(0xFF131926);
  static const panel3 = Color(0xFF1a2131);
  static const rail = Color(0xFF0b0f19);
  static const elev = Color(0xFF1a2234);
  static const hover = Color(0xFF1c2538);

  static const t1 = Color(0xFFeef2fb);
  // 正文/次要文字对比度上调：原 t3/t4 在深色面板上过暗，长文本阅读吃力。
  static const t2 = Color(0xFFb7c2d9);
  static const t3 = Color(0xFF8c98b4);
  static const t4 = Color(0xFF616d8b);

  static const line = Color(0xFF232b3e);
  static const line2 = Color(0xFF1b2232);
  static const hair = Color(0x0Fffffff); // rgba(255,255,255,.06)

  static const brand = Color(0xFF5b6cff);
  static const brand2 = Color(0xFF8b5cf6);
  static const cyan = Color(0xFF22d3ee);
  static const green = Color(0xFF34d399);
  static const amber = Color(0xFFfbbf24);
  static const red = Color(0xFFfb7185);
  static const violet = Color(0xFFa78bfa);

  // ── 浅色主题 ──────────────────────────────────────────────
  static const lBg = Color(0xFFeef1f7);
  static const lPanel = Color(0xFFFFFFFF);
  static const lPanel2 = Color(0xFFF7f9fc);
  static const lPanel3 = Color(0xFFf1f4f9);
  static const lRail = Color(0xFFF8fafc);
  static const lElev = Color(0xFFFFFFFF);
  static const lHover = Color(0xFFeef2f8);

  static const lT1 = Color(0xFF0f172a);
  static const lT2 = Color(0xFF41506d);
  static const lT3 = Color(0xFF6f7d99);
  static const lT4 = Color(0xFF96a2b9);

  static const lLine = Color(0xFFE4e9f2);
  static const lLine2 = Color(0xFFeef2f7);
  static const lHair = Color(0x0F0f172a); // rgba(15,23,42,.06)

  static const lBrand = Color(0xFF4f46e5);
  static const lBrand2 = Color(0xFF7c3aed);
  static const lCyan = Color(0xFF0891b2);
  static const lGreen = Color(0xFF059669);
  static const lAmber = Color(0xFFD97706);
  static const lRed = Color(0xFFE11d48);
  static const lViolet = Color(0xFF7c3aed);
}

/// 强调色预设（原型 `data-accent`，第 153–156 行）。
enum Accent { indigo, emerald, rose, amber, cyan }

extension AccentX on Accent {
  Color get darkBrand => switch (this) {
        Accent.indigo => A7Colors.brand,
        Accent.emerald => const Color(0xFF10b981),
        Accent.rose => const Color(0xFFf43f5e),
        Accent.amber => const Color(0xFFf59e0b),
        Accent.cyan => const Color(0xFF06b6d4),
      };

  Color get darkBrand2 => switch (this) {
        Accent.indigo => A7Colors.brand2,
        Accent.emerald => const Color(0xFF059669),
        Accent.rose => const Color(0xFFE11d48),
        Accent.amber => const Color(0xFFD97706),
        Accent.cyan => const Color(0xFF0891b2),
      };

  Color get lightBrand => switch (this) {
        Accent.indigo => A7Colors.lBrand,
        Accent.emerald => const Color(0xFF059669),
        Accent.rose => const Color(0xFFE11d48),
        Accent.amber => const Color(0xFFD97706),
        Accent.cyan => const Color(0xFF0891b2),
      };

  Color get lightBrand2 => switch (this) {
        Accent.indigo => A7Colors.lBrand2,
        Accent.emerald => const Color(0xFF047857),
        Accent.rose => const Color(0xFFbe123c),
        Accent.amber => const Color(0xFFb45309),
        Accent.cyan => const Color(0xFF0e7490),
      };

  /// 品牌色 RGB 分量，用于构造 `rgba(--brand-rgb, α)` 形式的柔和底色。
  List<double> get rgb => switch (this) {
        Accent.indigo => const [91, 108, 255],
        Accent.emerald => const [16, 185, 129],
        Accent.rose => const [244, 63, 94],
        Accent.amber => const [245, 158, 11],
        Accent.cyan => const [6, 182, 212],
      };

  String get label => switch (this) {
        Accent.indigo => '靛蓝',
        Accent.emerald => '翠绿',
        Accent.rose => '玫红',
        Accent.amber => '琥珀',
        Accent.cyan => '青色',
      };
}

/// 圆角（原型 `--r-xs/s/m/l/xl`）。
class A7Radius {
  const A7Radius._();
  static const double xs = 6, s = 8, m = 11, l = 15, xl = 22;

  static const BorderRadius xsB = BorderRadius.all(Radius.circular(xs));
  static const BorderRadius sB = BorderRadius.all(Radius.circular(s));
  static const BorderRadius mB = BorderRadius.all(Radius.circular(m));
  static const BorderRadius lB = BorderRadius.all(Radius.circular(l));
  static const BorderRadius xlB = BorderRadius.all(Radius.circular(xl));
  static const BorderRadius pill = BorderRadius.all(Radius.circular(100));
}

/// 阴影（原型 `--sh-1/2/3`）。
class A7Shadow {
  const A7Shadow._();

  static List<BoxShadow> dark1 = const [
    BoxShadow(offset: Offset(0, 1), blurRadius: 2, color: Color(0x4D000000)),
  ];
  static List<BoxShadow> dark2 = const [
    BoxShadow(offset: Offset(0, 8), blurRadius: 24, color: Color(0x66000000)),
  ];
  static List<BoxShadow> dark3 = const [
    BoxShadow(offset: Offset(0, 30), blurRadius: 70, color: Color(0x99000000)),
  ];

  static List<BoxShadow> light1 = const [
    BoxShadow(offset: Offset(0, 1), blurRadius: 2, color: Color(0x0D101828)),
  ];
  static List<BoxShadow> light2 = const [
    BoxShadow(offset: Offset(0, 8), blurRadius: 24, color: Color(0x14101828)),
  ];
  static List<BoxShadow> light3 = const [
    BoxShadow(offset: Offset(0, 30), blurRadius: 70, color: Color(0x29101828)),
  ];
}

/// 统一字号刻度：正文/说明文字不再散落硬编码。
class A7Type {
  const A7Type._();

  static const double title = 17;
  static const double subtitle = 14;
  static const double body = 12.5;
  static const double caption = 11.5;
  static const double micro = 10.5;
  static const String family = 'Inter';
}

/// 尺寸与密度（原型 `--row-h / --fs-base`）。
class A7Metrics {
  const A7Metrics._();

  static const double rowHeight = 38;
  static const double rowHeightCompact = 31;
  static const double fontBase = 13;

  static const double topbarH = 53;
  static const double tabbarH = 60;
  static const double railW = 56;
  static const double inspectorW = 300;

  /// 原型向导三形态的宽度上限。
  static const double wizardDesktopW = 760;
  static const double wizardTabletW = 680;
}
