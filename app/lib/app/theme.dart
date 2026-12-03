import 'package:flutter/material.dart';

import '../ui/tokens.dart';

/// 全局主题：Bento Box + AI-Native UI 混合设计系统。
///
/// 设计原则：
/// - **质感**：暖石 (#6E5F4B) + Indigo (#6366F1) 双色系
/// - **沉浸感**：照片为主角，UI 退后
/// - **层次**：卡片微阴影 + surfaceTint，告别全平面
/// - **呼吸**：间距节奏 4/8/16/24/32，不拥挤
/// - **圆润**：圆角令牌 16/20/24/28，现代感基础
/// - **字体**：Space Grotesk（标题）+ DM Sans（正文），本地打包
/// - **动效**：时长令牌在 ui/motion.dart（150/250ms 两档），
///   切档用 FadeThroughSwitcher，骨架用 Shimmer
///
/// [brightness] 指定亮色/暗色模式，缺省为亮色。
ThemeData buildAppTheme([Brightness? brightness]) {
  // 种子色：暖石 #6E5F4B，根据亮度模式生成对应配色
  final baseScheme = ColorScheme.fromSeed(
    seedColor: const Color(0xFF6E5F4B),
    brightness: brightness ?? Brightness.light,
  );
  // 数值冻结自 dynamic_color-1.9.0 harmonize 输出（2026-11-14 探针），依赖已移除（T32 证据）。
  // Blend.harmonize 对紫 seed 的 M3 红 error 族打满 15° 相位旋转，必须逐字面值
  // 冻结——直接删 harmonize 调用会让 error 族跳回 M3 基准红（观感突变）。
  final scheme = (brightness ?? Brightness.light) == Brightness.light
      ? baseScheme.copyWith(
          error: const Color(0xffbb0947),
          onError: const Color(0xffffffff),
          errorContainer: const Color(0xfffddade),
          onErrorContainer: const Color(0xff910034),
        )
      : baseScheme.copyWith(
          error: const Color(0xfffcb4bd),
          onError: const Color(0xff670023),
          errorContainer: const Color(0xff910034),
          onErrorContainer: const Color(0xfffddade),
        );

  // ── 字体：Space Grotesk（标题）+ DM Sans（正文），本地打包
  //（assets/fonts；中文无 CJK 字形走系统 fallback，层级靠 fontWeight）──
  const headingFamily = 'SpaceGrotesk';
  const bodyFamily = 'DMSans';

  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: scheme.surface,

    // ── AppBar：大标题更突出，滚动时加微阴影 ──
    appBarTheme: AppBarTheme(
      backgroundColor: scheme.surface,
      foregroundColor: scheme.onSurface,
      centerTitle: true,
      elevation: 0,
      scrolledUnderElevation: 2,
      surfaceTintColor: scheme.surfaceTint,
      titleTextStyle: TextStyle(
        fontFamily: headingFamily,
        fontSize: 20,
        fontWeight: FontWeight.w600,
        color: scheme.onSurface,
        // CJK 字距守卫：AppBar 标题中文为主，负字距挤压系统 fallback 中文字形。
        letterSpacing: 0,
      ),
    ),

    // ── Card：微阴影 + tint，告别全平面 ──
    cardTheme: CardThemeData(
      elevation: 1,
      shadowColor: scheme.shadow.withValues(alpha: 0.06),
      color: scheme.surfaceContainerLow,
      surfaceTintColor: scheme.surfaceTint.withValues(alpha: 0.2),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.l),
      ),
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    ),

    // ── ListTile：大圆角 + 按压态 ──
    listTileTheme: ListTileThemeData(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.m),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
    ),

    // ── Divider：更轻 ──
    dividerTheme: DividerThemeData(
      color: scheme.outlineVariant.withValues(alpha: 0.25),
      thickness: 0.5,
      space: 0,
    ),

    // ── Chip：胶囊形 ──
    chipTheme: ChipThemeData(
      shape: StadiumBorder(),
      side: BorderSide.none,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      labelStyle: TextStyle(
        fontFamily: bodyFamily,
        fontSize: 13,
        fontWeight: FontWeight.w500,
        color: scheme.onSurface,
      ),
    ),

    // ── Input：更大圆角 + 更柔和的填充 ──
    inputDecorationTheme: InputDecorationTheme(
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(20),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(20),
        borderSide: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: 0.3),
        ),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(20),
        borderSide: BorderSide(color: scheme.primary, width: 1.5),
      ),
      filled: true,
      fillColor: scheme.surfaceContainerLow,
      contentPadding:
          const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
    ),

    // ── FilledButton：更大圆角 + 按压态 ──
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
        ),
        padding:
            const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
        textStyle: TextStyle(
          fontFamily: bodyFamily,
          fontSize: 15,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.1,
        ),
      ),
    ),

    // ── OutlinedButton ──
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
        ),
        padding:
            const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
        side: BorderSide(color: scheme.outline, width: 1),
      ),
    ),

    // ── TextButton ──
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.m),
        ),
        padding:
            const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      ),
    ),

    // ── Dialog：大圆角 ──
    dialogTheme: DialogThemeData(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(28),
      ),
      backgroundColor: scheme.surfaceContainerHigh,
      surfaceTintColor: scheme.surfaceTint,
    ),

    // ── BottomSheet：大圆角 ──
    bottomSheetTheme: BottomSheetThemeData(
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      backgroundColor: scheme.surfaceContainerHigh,
      surfaceTintColor: scheme.surfaceTint,
    ),

    // ── SnackBar：浮动 + 大圆角 ──
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.m),
      ),
    ),

    // ── 字体层级：Space Grotesk 标题 + DM Sans 正文，拉开层次 ──
    // CJK 字距守卫（U2-theme-surgery）：中文为唯一 UI 语言，任何已定义槽位
    // 都可能承载中文（标题槽位实 RenderObject 级混排），负字距会挤压
    // 系统 fallback 的中文字形——全部槽位 letterSpacing ≥ 0。
    textTheme: TextTheme(
      displayLarge:
          _t(headingFamily, 32, FontWeight.w700, 0, scheme.onSurface),
      displayMedium:
          _t(headingFamily, 28, FontWeight.w700, 0, scheme.onSurface),
      headlineLarge:
          _t(headingFamily, 24, FontWeight.w600, 0, scheme.onSurface),
      // headlineMedium 补齐（TYPO-onboard）：此前缺位→onboarding 页标题
      // 回落 Typography Roboto（「这一页字体不一样」跳脱感根因）；
      // 形状对齐 headlineLarge 同档（24/w600/ls 0）。
      headlineMedium:
          _t(headingFamily, 24, FontWeight.w600, 0, scheme.onSurface),
      titleLarge:
          _t(headingFamily, 20, FontWeight.w600, 0, scheme.onSurface),
      titleMedium:
          _t(headingFamily, 16, FontWeight.w600, 0, scheme.onSurface),
      titleSmall: _t(bodyFamily, 14, FontWeight.w600, 0.1, scheme.onSurface),
      bodyLarge: _t(bodyFamily, 16, FontWeight.w400, 0.2, scheme.onSurface),
      bodyMedium: _t(bodyFamily, 14, FontWeight.w400, 0.2, scheme.onSurface),
      bodySmall:
          _t(bodyFamily, 12, FontWeight.w400, 0.3, scheme.onSurfaceVariant),
      labelLarge: _t(bodyFamily, 14, FontWeight.w600, 0.3, scheme.onSurface),
      // labelMedium/labelSmall 补齐（此前缺位→Chip/Tab 等回落 Roboto，
      // 中西混排「AI 味」根因之一）；尺寸沿 M3 档 12/11。
      labelMedium:
          _t(bodyFamily, 12, FontWeight.w500, 0.2, scheme.onSurface),
      labelSmall: _t(bodyFamily, 11, FontWeight.w500, 0.3, scheme.onSurface),
    ),

    // ── 页面转场：预测性返回 ──
    pageTransitionsTheme: const PageTransitionsTheme(
      builders: {
        TargetPlatform.android: PredictiveBackPageTransitionsBuilder(),
      },
    ),

    // ── Splash：更柔和的水波纹 ──
    splashFactory: InkSparkle.splashFactory,
  );
}

/// TextTheme 条目共用骨架（T29 结构收敛）：只收拢五字段脚手架，
/// family/size/weight/letterSpacing/color 全部由调用点显式传入，值原样。
TextStyle _t(String head, double size, FontWeight w, double ls, Color c) =>
    TextStyle(
      fontFamily: head,
      fontSize: size,
      fontWeight: w,
      letterSpacing: ls,
      color: c,
    );
