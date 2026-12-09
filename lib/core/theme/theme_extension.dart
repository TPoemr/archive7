import 'package:flutter/material.dart';

import './tokens.dart';

class A7Theme extends ThemeExtension<A7Theme> {
  final Color bg, panel, panel2, panel3, rail, elev, hover;
  final Color t1, t2, t3, t4;
  final Color line, line2, hair;
  final Color brand, brand2;
  final Color cyan, green, amber, red, violet;
  final bool highContrast;
  final double densityGap;

  const A7Theme({
    required this.bg,
    required this.panel,
    required this.panel2,
    required this.panel3,
    required this.rail,
    required this.elev,
    required this.hover,
    required this.t1,
    required this.t2,
    required this.t3,
    required this.t4,
    required this.line,
    required this.line2,
    required this.hair,
    required this.brand,
    required this.brand2,
    required this.cyan,
    required this.green,
    required this.amber,
    required this.red,
    required this.violet,
    required this.highContrast,
    required this.densityGap,
  });

  /// 品牌色的柔和底色：`rgba(--brand-rgb, .14)`。
  Color get soft =>
      Color.alphaBlend(brand.withValues(alpha: 0.14), Colors.transparent);
  Color get softStrong => brand.withValues(alpha: 0.18);
  Color get cyanSoft => cyan.withValues(alpha: 0.10);
  Color get greenSoft => green.withValues(alpha: 0.10);
  Color get amberSoft => amber.withValues(alpha: 0.10);
  Color get redSoft => red.withValues(alpha: 0.10);
  Color get violetSoft => violet.withValues(alpha: 0.10);

  /// 行高：紧凑 31 / 舒适 38。
  double get rowHeight =>
      densityGap <= 0.5 ? A7Metrics.rowHeightCompact : A7Metrics.rowHeight;

  List<BoxShadow> get shadow1 =>
      bg == A7Colors.bg ? A7Shadow.dark1 : A7Shadow.light1;
  List<BoxShadow> get shadow2 =>
      bg == A7Colors.bg ? A7Shadow.dark2 : A7Shadow.light2;
  List<BoxShadow> get shadow3 =>
      bg == A7Colors.bg ? A7Shadow.dark3 : A7Shadow.light3;

  static const A7Theme dark = A7Theme(
    bg: A7Colors.bg,
    panel: A7Colors.panel,
    panel2: A7Colors.panel2,
    panel3: A7Colors.panel3,
    rail: A7Colors.rail,
    elev: A7Colors.elev,
    hover: A7Colors.hover,
    t1: A7Colors.t1,
    t2: A7Colors.t2,
    t3: A7Colors.t3,
    t4: A7Colors.t4,
    line: A7Colors.line,
    line2: A7Colors.line2,
    hair: A7Colors.hair,
    brand: A7Colors.brand,
    brand2: A7Colors.brand2,
    cyan: A7Colors.cyan,
    green: A7Colors.green,
    amber: A7Colors.amber,
    red: A7Colors.red,
    violet: A7Colors.violet,
    highContrast: false,
    densityGap: 1,
  );

  static const A7Theme light = A7Theme(
    bg: A7Colors.lBg,
    panel: A7Colors.lPanel,
    panel2: A7Colors.lPanel2,
    panel3: A7Colors.lPanel3,
    rail: A7Colors.lRail,
    elev: A7Colors.lElev,
    hover: A7Colors.lHover,
    t1: A7Colors.lT1,
    t2: A7Colors.lT2,
    t3: A7Colors.lT3,
    t4: A7Colors.lT4,
    line: A7Colors.lLine,
    line2: A7Colors.lLine2,
    hair: A7Colors.lHair,
    brand: A7Colors.lBrand,
    brand2: A7Colors.lBrand2,
    cyan: A7Colors.lCyan,
    green: A7Colors.lGreen,
    amber: A7Colors.lAmber,
    red: A7Colors.lRed,
    violet: A7Colors.lViolet,
    highContrast: false,
    densityGap: 1,
  );

  /// 应用强调色（原型 data-accent 覆盖 --brand/--brand-2）。
  A7Theme withAccent(Accent accent, {bool isDark = true}) {
    return copyWith(
      brand: isDark ? accent.darkBrand : accent.lightBrand,
      brand2: isDark ? accent.darkBrand2 : accent.lightBrand2,
    );
  }

  /// 应用高对比度（原型 data-contrast="high"）。
  A7Theme withContrast(bool on) {
    if (!on) return copyWith(highContrast: false);
    final isDark = bg == A7Colors.bg;
    return copyWith(
      highContrast: true,
      t2: isDark ? const Color(0xFFdbe2f0) : const Color(0xFF26344c),
      t3: isDark ? const Color(0xFFb6c0d6) : const Color(0xFF44536e),
      line: isDark ? const Color(0xFF3a4560) : const Color(0xFFb9c2d4),
      line2: isDark ? const Color(0xFF2f3850) : const Color(0xFFcdd4e2),
    );
  }

  /// 应用密度（原型 data-density）。
  A7Theme withDensity(bool compact) => copyWith(densityGap: compact ? 0 : 1);

  @override
  A7Theme copyWith({
    Color? bg,
    Color? panel,
    Color? panel2,
    Color? panel3,
    Color? rail,
    Color? elev,
    Color? hover,
    Color? t1,
    Color? t2,
    Color? t3,
    Color? t4,
    Color? line,
    Color? line2,
    Color? hair,
    Color? brand,
    Color? brand2,
    Color? cyan,
    Color? green,
    Color? amber,
    Color? red,
    Color? violet,
    bool? highContrast,
    double? densityGap,
  }) {
    return A7Theme(
      bg: bg ?? this.bg,
      panel: panel ?? this.panel,
      panel2: panel2 ?? this.panel2,
      panel3: panel3 ?? this.panel3,
      rail: rail ?? this.rail,
      elev: elev ?? this.elev,
      hover: hover ?? this.hover,
      t1: t1 ?? this.t1,
      t2: t2 ?? this.t2,
      t3: t3 ?? this.t3,
      t4: t4 ?? this.t4,
      line: line ?? this.line,
      line2: line2 ?? this.line2,
      hair: hair ?? this.hair,
      brand: brand ?? this.brand,
      brand2: brand2 ?? this.brand2,
      cyan: cyan ?? this.cyan,
      green: green ?? this.green,
      amber: amber ?? this.amber,
      red: red ?? this.red,
      violet: violet ?? this.violet,
      highContrast: highContrast ?? this.highContrast,
      densityGap: densityGap ?? this.densityGap,
    );
  }

  @override
  A7Theme lerp(covariant A7Theme? other, double t) {
    if (other == null) return this;
    return A7Theme(
      bg: Color.lerp(bg, other.bg, t)!,
      panel: Color.lerp(panel, other.panel, t)!,
      panel2: Color.lerp(panel2, other.panel2, t)!,
      panel3: Color.lerp(panel3, other.panel3, t)!,
      rail: Color.lerp(rail, other.rail, t)!,
      elev: Color.lerp(elev, other.elev, t)!,
      hover: Color.lerp(hover, other.hover, t)!,
      t1: Color.lerp(t1, other.t1, t)!,
      t2: Color.lerp(t2, other.t2, t)!,
      t3: Color.lerp(t3, other.t3, t)!,
      t4: Color.lerp(t4, other.t4, t)!,
      line: Color.lerp(line, other.line, t)!,
      line2: Color.lerp(line2, other.line2, t)!,
      hair: Color.lerp(hair, other.hair, t)!,
      brand: Color.lerp(brand, other.brand, t)!,
      brand2: Color.lerp(brand2, other.brand2, t)!,
      cyan: Color.lerp(cyan, other.cyan, t)!,
      green: Color.lerp(green, other.green, t)!,
      amber: Color.lerp(amber, other.amber, t)!,
      red: Color.lerp(red, other.red, t)!,
      violet: Color.lerp(violet, other.violet, t)!,
      highContrast: t < 0.5 ? highContrast : other.highContrast,
      densityGap: t < 0.5 ? densityGap : other.densityGap,
    );
  }
}

/// 便捷访问器：`context.a7.brand`。
extension A7ThemeX on BuildContext {
  A7Theme get a7 => Theme.of(this).extension<A7Theme>()!;
}
