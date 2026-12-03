/// 设计令牌：圆角阶梯与语义色。theme.dart 与页面共用，别再散落字面量。
/// （间距令牌暂不设——存量魔法数 sweep 无视觉收益，新代码再自然收口。）
library;

import 'package:flutter/material.dart';

/// 圆角阶梯：xs=小缩略图/徽标 s=卡片内图/网格 m=ListTile 级 l=卡片 xl=对话框/Sheet。
/// 与 theme.dart 各组件主题的取值一致（20=Card l、28=Dialog/Sheet xl）。
class AppRadius {
  static const double xs = 8;
  static const double s = 12;
  static const double m = 16;
  static const double l = 20;
  static const double xl = 28;

  AppRadius._();
}

/// 语义色（M3 ColorScheme 无 success 槽位，成功态图标用）。
abstract final class AppColors {
  static const Color success = Color(0xFF16A34A);
}

/// 数字/日期展示槽位（Fraunces 衬线，去 AI 味批 U2 定形、U3/U4 消费）：
/// 月份数字/日期数字/计数数字。中文字符（「月」「张」等）走系统
/// fallback 自动回退，混排时仅数字换衬线；字色不设，随上下文继承。
abstract final class AppType {
  /// 月份数字（如月头大号「8」）。
  static const TextStyle monthNum = TextStyle(
    fontFamily: 'Fraunces',
    fontSize: 22,
    fontWeight: FontWeight.w600,
  );

  /// 日期数字（日期行「11/14」档）。
  static const TextStyle dateNum = TextStyle(
    fontFamily: 'Fraunces',
    fontSize: 15,
    fontWeight: FontWeight.w400,
  );

  /// 计数数字（「12 张」的数字部分档）。
  static const TextStyle countNum = TextStyle(
    fontFamily: 'Fraunces',
    fontSize: 12,
    fontWeight: FontWeight.w600,
  );
}