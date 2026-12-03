library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/data/media/preprocessor.dart';

/// #164 顺序断言：sha/EXIF 解析对超大源文件必须先 stat 后读——守卫若在
/// 读取之后，超限文件会被 readAsBytesSync 整读进 isolate 堆并正常算出
/// sha（全零内容可哈希）而不抛；因此 StateError 本身即证明读取从未发生
/// （parseFile 的读取成功路径上没有任何抛点）。
void main() {
  late Directory tmp;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('preproc_oversize');
  });
  tearDown(() {
    tmp.deleteSync(recursive: true);
  });

  test('parseFile：超限文件先 stat 后读，绝不整读进堆（StateError 先于读取）',
      () async {
    final f = File('${tmp.path}/huge.jpg');
    // truncate 撑出超限稀疏文件（不真写 64MB 数据，lengthSync 即超限）。
    final raf = f.openSync(mode: FileMode.write);
    raf.truncateSync(AppConfig.compressSourceCapBytes + 1);
    raf.closeSync();
    expect(f.lengthSync(), AppConfig.compressSourceCapBytes + 1);
    await expectLater(Preprocessor.parseFile(f.path), throwsStateError);
  });

  test('parseFile：未超限文件正常解析（对照组，读取路径不受影响）', () async {
    final f = File('${tmp.path}/small.jpg');
    await f.writeAsBytes(const [0xFF, 0xD8, 0xFF, 0xD9]);
    final (sha, exif) = await Preprocessor.parseFile(f.path);
    expect(sha, isNotEmpty);
    expect(exif.dateTimeOriginal, isNull);
  });
}
