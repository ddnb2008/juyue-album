/// 载体路由纯函数测试（plan 2026-09-26 Task 3）：每条规则 1 正 1 反，
/// 锚定 spec §3 验证数字——scan 硬路由不可推翻 / douyin 极端例
/// paper·0.81·0.30→screen / conf 0.34 边界 lowconf / 目录兜底 0.84 pass。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/classify/carrier_router.dart';

void main() {
  group('routeHard 第 0 层', () {
    test('scan→doc、screenshot→screen', () {
      expect(routeHard('scan'), 'doc');
      expect(routeHard('screenshot'), 'screen');
    });

    test('其余来源无硬路由（空串）', () {
      expect(routeHard('camera'), '');
      expect(routeHard(''), '');
    });
  });

  group('routeSo 第 1 层', () {
    test('paper ∧ isDoc≥0.5 ∧ conf≥0.35 → doc', () {
      expect(routeSo('paper', 0.81, 0.5), 'doc');
      expect(routeSo('paper', 0.35, 0.9), 'doc'); // conf 恰在门上
    });

    test('douyin 极端例：paper/0.81/0.30 → screen（载体优先）', () {
      expect(routeSo('paper', 0.81, 0.30), 'screen');
      expect(routeSo('paper', 0.49, 0.49), 'screen'); // isDoc 恰在门下
    });

    test('screen 载体 → screen（isDoc 不参与）', () {
      expect(routeSo('screen', 0.9, 0.9), 'screen');
      expect(routeSo('screen', 0.9, 0.0), 'screen');
    });

    test('object/signage → visual', () {
      expect(routeSo('object', 0.9, 0.9), 'visual');
      expect(routeSo('signage', 0.5, 0.1), 'visual');
    });

    test('conf 0.34 边界 → lowconf（无论载体/isDoc）', () {
      expect(routeSo('paper', 0.34, 0.9), 'lowconf');
      expect(routeSo('screen', 0.34, 0.0), 'lowconf');
    });

    test('未知载体高置信 → lowconf', () {
      expect(routeSo('xyz', 0.99, 0.9), 'lowconf');
    });

    test('carrier_service 判层直调契约：classifyCarrier 答案 (carrier, conf, isDoc) 映射', () {
      // carrier_service.dart 判层直调 routeSo(ans.carrier, ans.conf, ans.isDoc)
      // （resolveCarrier 组合入口已删，三分支生产不可达）。实参顺序锁：
      // conf/isDoc 互换即红（0.81/0.30 与 0.30/0.81 异判）。
      expect(routeSo('paper', 0.81, 0.30), 'screen');
      expect(routeSo('paper', 0.30, 0.81), 'lowconf');
      expect(routeSo('paper', 0.9, 0.55), 'doc');
      expect(routeSo('object', 0.9, 0.9), 'visual');
    });
  });

  group('routeDir 第 0.5 层', () {
    test('scan conf≥0.85 → doc', () {
      expect(routeDir('scan', 0.85), 'doc'); // 恰在门上
      expect(routeDir('scan', 0.93), 'doc');
    });

    test('conf 0.84 边界 → pass（空串，落第 1 层）', () {
      expect(routeDir('scan', 0.84), '');
    });

    test('screenshot conf≥0.85 → screen', () {
      expect(routeDir('screenshot', 0.92), 'screen');
    });

    test('camera/saved/other 高置信也 pass（映射仅两条）', () {
      expect(routeDir('camera', 0.95), '');
      expect(routeDir('other', 0.99), '');
    });
  });
}
