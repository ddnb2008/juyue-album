import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// U1-font-assets（2026-11-14 去 AI 味排版批）：Fraunces 衬线资产注册验证。
///
/// 两层判别：
/// 1. rootBundle 按路径加载两份 TTF——pubspec fonts: 段漏注册/路径写错时此测试失败；
/// 2. FontLoader 注册后 TextPainter 测宽——数字串用 Fraunces 与
///    未知字体族回退宽度不同（字形真被引擎消费），且 w400/w600 两实例
///    选重生效（宽度不同=两个静态实例都已注册）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const regularPath = 'assets/fonts/Fraunces-Regular.ttf';
  const semiBoldPath = 'assets/fonts/Fraunces-SemiBold.ttf';

  test('Fraunces TTF 资产按 pubspec 路径可加载且为合法 TrueType', () async {
    for (final path in const <String>[regularPath, semiBoldPath]) {
      final data = await rootBundle.load(path);
      expect(data.lengthInBytes, greaterThan(50000), reason: '$path 尺寸异常');
      // TrueType magic 0x00010000（big-endian 读首 4 字节）。
      expect(data.getUint32(0, Endian.big), 0x00010000, reason: path);
    }
  });

  test('Fraunces 字形可加载且与回退字体、两字重实例判别可分', () async {
    final loader = FontLoader('Fraunces')
      ..addFont(rootBundle.load(regularPath))
      ..addFont(rootBundle.load(semiBoldPath));
    await loader.load();

    const text = '2026·11·14';
    double widthOf(String family, FontWeight weight) {
      final painter = TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(fontFamily: family, fontSize: 24, fontWeight: weight),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final w = painter.width;
      painter.dispose();
      return w;
    }

    final bogus = widthOf('FrauncesNoSuchFamily', FontWeight.w400);
    final regular = widthOf('Fraunces', FontWeight.w400);
    final semiBold = widthOf('Fraunces', FontWeight.w600);

    // 字形真被引擎消费：与未知族回退（FlutterTest 字体）宽度不同。
    expect(regular, isNot(equals(bogus)),
        reason: 'Fraunces Regular 未生效，仍走回退字体');
    expect(semiBold, isNot(equals(bogus)),
        reason: 'Fraunces SemiBold 未生效，仍走回退字体');
    // 两个静态实例（400/600）都已注册且字重选择生效。
    expect(regular, isNot(equals(semiBold)),
        reason: 'w400 与 w600 测宽一致，字重实例选择未生效');
  });
}
