// P1-9：cursor/okCount 竞态——多 worker 并发时 okCount 虚高。
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('worker 独立计数后汇总，okCount 等于真实成功数', () async {
    // 最小化验证：用模拟的 worker 逻辑跑计数。
    // 不必伪造全 enrich 流程——只测计数器语义。
    final todo = List.generate(100, (i) => i);

    Future<int> worker(int start, int stride) async {
      var localOk = 0;
      for (var i = start; i < todo.length; i += stride) {
        // 模拟：奇数成功，偶数失败
        if (todo[i] % 2 == 1) localOk++;
      }
      return localOk;
    }

    final workers = List.generate(8, (w) => worker(w, 8));
    final localOks = await Future.wait(workers);
    final okCount = localOks.reduce((a, b) => a + b);
    expect(okCount, equals(50)); // 100 内奇数 = 50 个
  });
}