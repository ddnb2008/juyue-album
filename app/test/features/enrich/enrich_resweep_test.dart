// 补扫门控（2026-10-17）：间歇窗当轮收敛、硬故障窗停、轮数上限。
// 门控函数为纯函数直测；循环终止语义用真实函数跑仿真（仿
// enrich_race_condition_test 的逻辑级测试先例）。
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';

void main() {
  test('整轮全败=硬故障窗 → 不补扫（禁串行续踩）', () {
    expect(enrichShouldResweep(lastRoundOk: 0, failedCount: 37), isFalse);
  });

  test('间歇窗（有成功有失败）→ 补扫', () {
    expect(enrichShouldResweep(lastRoundOk: 10, failedCount: 6), isTrue);
  });

  test('零失败=已收敛 → 不补扫', () {
    expect(enrichShouldResweep(lastRoundOk: 10, failedCount: 0), isFalse);
  });

  test('补扫循环终止仿真：间歇窗最多 2 轮后停，救不动的尾巴留档', () {
    var round = 0;
    var roundOk = 30; // 主轮：30 成 22 败（间歇窗）
    var failed = 22;
    while (round < 2 &&
        enrichShouldResweep(lastRoundOk: roundOk, failedCount: failed)) {
      round++;
      final rescued = round == 1 ? 18 : 1; // 第1轮救大半，第2轮只救零头
      roundOk = rescued;
      failed = failed - rescued < 0 ? 0 : failed - rescued;
    }
    expect(round, 2); // 轮数上限兜住持续间歇窗
    expect(failed, 3); // 尾部救不动 → 照旧延后下轮管线
  });

  test('补扫循环终止仿真：整轮全败直接停，0 轮补扫', () {
    var round = 0;
    var roundOk = 0; // 主轮全败=硬故障窗
    var failed = 50;
    while (round < 2 &&
        enrichShouldResweep(lastRoundOk: roundOk, failedCount: failed)) {
      round++;
    }
    expect(round, 0);
  });

  test('泳道 partial 计入补扫：lastRoundOk>0 且 lanePartialCount>0 → true', () {
    expect(enrichShouldResweep(lastRoundOk: 10, failedCount: 0, lanePartialCount: 125), isTrue);
  });

  test('整轮全 partial（lastRoundOk=0）→ false（禁串行续踩）', () {
    expect(enrichShouldResweep(lastRoundOk: 0, failedCount: 0, lanePartialCount: 143), isFalse);
  });

  test('零失败零 partial → false（收敛）', () {
    expect(enrichShouldResweep(lastRoundOk: 10, failedCount: 0, lanePartialCount: 0), isFalse);
  });

  test('429 限流（rateLimitedCount>0）→ 不补扫，间歇窗也不例外（2026-11-10 T15）', () {
    expect(
        enrichShouldResweep(
            lastRoundOk: 10, failedCount: 6, rateLimitedCount: 3),
        isFalse);
  });
}
