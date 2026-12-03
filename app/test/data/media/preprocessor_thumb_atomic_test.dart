/// #165 缩略图原子落盘单测：成功路径无 .tmp 残留、失败路径清残留并 rethrow。
/// （writeThumbAtomic 是缩略图三处写点的共享落盘原语。）
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:juyue_album/data/media/preprocessor.dart';

void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('thumb_atomic');
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('成功写盘：目标存在、无 .tmp 残留', () async {
    final target = File(p.join(tmp.path, 'a.jpg'));
    await writeThumbAtomic(target, Uint8List.fromList([1, 2, 3]));
    expect(target.existsSync(), isTrue);
    expect(target.readAsBytesSync(), [1, 2, 3]);
    expect(File('${target.path}.tmp').existsSync(), isFalse);
  });

  test('覆盖写盘：旧内容被替换', () async {
    final target = File(p.join(tmp.path, 'a.jpg'))
      ..writeAsBytesSync([9, 9, 9]);
    await writeThumbAtomic(target, Uint8List.fromList([1]));
    expect(target.readAsBytesSync(), [1]);
  });

  test('写失败（目标目录不存在）：rethrow 且无 .tmp 残留', () async {
    final target = File(p.join(tmp.path, 'missing_dir', 'b.jpg'));
    await expectLater(
      writeThumbAtomic(target, Uint8List.fromList([1])),
      throwsA(isA<FileSystemException>()),
    );
    expect(File('${target.path}.tmp').existsSync(), isFalse);
  });
}
