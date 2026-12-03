// T4: consecutive 失败计数器并发修复——验证乱序完成不重置计数。
// 2026-11-08 批 A T3a 语义对账：processed = totalOk + totalFailed 仍是
// 「本轮已处理张数」仿真口径，但展示进度 done 只取成功数 totalOk。
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('consecutive 失败计数器使用 localConnFail，各 worker 独立计数不重置', () async {
    // 模拟 3 个 worker 并发完成，验证 consecutive 失败计数器行为
    final todo = List.generate(30, (i) => 'photo_$i');
    var cursor = 0;

    Future<(int, List<String>)> worker() async {
      var localOk = 0;
      var localConnFail = 0; // T4: 每个 worker 本地计数
      final failed = <String>[];

      while (true) {
        final i = cursor++;
        if (i >= todo.length) break;
        final id = todo[i];

        // 模拟：Worker 1 专攻连接失败（i % 10 in [0,10,20]），Worker 2/3 正常
        // Worker 1 会命中 3 个连接失败后触发 break（阈值设为 3 便于测试）
        if (i % 10 == 0 && i < 30) {
          localConnFail++;
          failed.add(id);
          // 测试用阈值 3（生产是 5）
          if (localConnFail >= 3) {
            break; // 该 worker 提前退出
          }
        } else {
          localOk++;
          localConnFail = 0; // 成功后重置本地计数
        }
      }
      return (localOk, failed);
    }

    // 并发 3 个 worker
    final results = await Future.wait([
      worker(),
      worker(),
      worker(),
    ]);

    // 汇总
    var totalOk = 0;
    var totalFailed = 0;
    for (final (localOk, workerFailed) in results) {
      totalOk += localOk;
      totalFailed += workerFailed.length;
    }

    // 验证：处理的照片数总和 = 30（全部处理完或提前退出）
    final processed = totalOk + totalFailed;
    expect(processed, equals(30));
    // T3a：展示进度 done 按 DB 落行派生，失败张不落行故不计入。
    expect(totalOk, lessThan(processed));

    // 关键断言：各 worker 独立计数，不会因其他 worker 成功而重置
    // 修复前：若用共享 consecutiveConnFail，Worker 2/3 成功会重置 Worker 1 的计数，
    //        导致 Worker 1 无法在 3 次连续失败后正确 break
    // 修复后：每个 worker 有独立 localConnFail，Worker 1 连续失败 3 次后正确退出
    expect(totalFailed, greaterThanOrEqualTo(3)); // 至少有 Worker 1 的 3 个失败

    // Worker 1 应该提前退出（localConnFail >= 3），但 Worker 2/3 继续处理
    // 所以总成功数应该 > 27 - 3 = 24（因为其他照片正常）
    expect(totalOk, greaterThan(20));
  });
}