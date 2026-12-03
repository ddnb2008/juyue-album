import 'package:flutter_test/flutter_test.dart';
import 'dart:typed_data';

void main() {
  group('P1-10: 增量域路由向量缺位日志', () {
    test('域路由记录载体已判但向量缺位的照片数', () {
      // 模拟路由逻辑（与 pipeline_controller.dart _assignClustersIncremental 同构）
      final carrierOf = {'p1': 'doc', 'p2': 'doc', 'p3': 'screen', 'p4': null};
      final fullVecs = {'p1': Float32List(512)}; // p2 缺
      final visVecs = {'p4': Float32List(512)};  // p3 缺
      final clustered = <String>{};

      final todoDoc = <String>[];
      final todoScreen = <String>[];
      final todoVisual = <String>[];
      var docNoVec = 0;
      var screenNoVec = 0;

      for (final pid in {...fullVecs.keys, ...visVecs.keys, ...carrierOf.keys}) {
        if (clustered.contains(pid)) continue;
        final carrier = carrierOf[pid];
        if (carrier == 'doc') {
          if (fullVecs.containsKey(pid)) {
            todoDoc.add(pid);
          } else {
            docNoVec++; // P1-10：doc 载体无全文向量
          }
        } else if (carrier == 'screen') {
          if (visVecs.containsKey(pid)) {
            todoScreen.add(pid);
          } else {
            screenNoVec++; // P1-10：screen 载体无视觉向量
          }
        } else if (visVecs.containsKey(pid)) {
          todoVisual.add(pid);
        }
      }

      expect(docNoVec, equals(1)); // p2
      expect(screenNoVec, equals(1)); // p3
      expect(todoDoc, equals(['p1']));
      expect(todoScreen, isEmpty);
      expect(todoVisual, equals(['p4']));
    });
  });
}