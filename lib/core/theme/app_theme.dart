import 'package:flutter/material.dart';

import './theme_extension.dart';

class A7ThemeBuilder {
  const A7ThemeBuilder._();

  static ThemeData build(A7Theme a7, {required bool isDark}) {
    final base = isDark ? ThemeData.dark() : ThemeData.light();
    return base.copyWith(
      scaffoldBackgroundColor: a7.bg,
      canvasColor: a7.bg,
      dividerColor: a7.line,
      splashColor: a7.softStrong,
      highlightColor: a7.softStrong,
      hoverColor: a7.hover,
      focusColor: a7.softStrong,
      colorScheme:
          (isDark ? const ColorScheme.dark() : const ColorScheme.light())
              .copyWith(
        primary: a7.brand,
        secondary: a7.brand2,
        surface: a7.panel,
        error: a7.red,
        onPrimary: Colors.white,
      ),
      textTheme: _textTheme(a7),
      iconTheme: IconThemeData(color: a7.t2, size: 16),
      extensions: <ThemeExtension<dynamic>>[a7],
    );
  }

  /// 字号体系以 `--fs-base: 13px` 为基准，等比映射到 Material 文本样式。
  static TextTheme _textTheme(A7Theme a7) {
    TextStyle s(double size, FontWeight w, Color c, {double? h, double? ls}) =>
        TextStyle(
          fontSize: size,
          fontWeight: w,
          color: c,
          height: h,
          letterSpacing: ls,
          fontFamily: 'Inter',
          fontFamilyFallback: const [
            'PingFang SC',
            'Microsoft YaHei',
            'Noto Sans CJK SC',
            'Source Han Sans SC',
            'sans-serif',
          ],
        );

    return TextTheme(
      displayLarge: s(28, FontWeight.w800, a7.t1, h: 1.15, ls: -0.5),
      displayMedium: s(24, FontWeight.w800, a7.t1, h: 1.2, ls: -0.4),
      displaySmall: s(20, FontWeight.w700, a7.t1, h: 1.25, ls: -0.3),
      headlineMedium: s(18, FontWeight.w700, a7.t1, h: 1.3),
      headlineSmall: s(16, FontWeight.w700, a7.t1, h: 1.35),
      titleLarge: s(15, FontWeight.w700, a7.t1, h: 1.4),
      titleMedium: s(13.5, FontWeight.w600, a7.t1, h: 1.45),
      titleSmall: s(12.5, FontWeight.w600, a7.t2, h: 1.45),
      bodyLarge: s(13.5, FontWeight.w400, a7.t1, h: 1.6),
      bodyMedium: s(13, FontWeight.w400, a7.t2, h: 1.6),
      bodySmall: s(11.5, FontWeight.w400, a7.t3, h: 1.55),
      labelLarge: s(12.5, FontWeight.w600, a7.t1),
      labelMedium: s(11.5, FontWeight.w600, a7.t2),
      labelSmall: s(10.5, FontWeight.w500, a7.t3),
    );
  }

  /// 等宽字体样式（原型 `--mono: JetBrains Mono`），用于哈希值、命令、路径。
  static TextStyle mono(A7Theme a7, double size,
          {Color? color, FontWeight? w}) =>
      TextStyle(
        fontSize: size,
        fontFamily: 'JetBrains Mono',
        fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
        color: color ?? a7.t2,
        fontWeight: w ?? FontWeight.w400,
        height: 1.45,
      );
}
