import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/scan/modality_heuristics.dart' show judgeModality, topDirName, judgeMediaSource, textDominantOf, deriveModality;

/// modality 启发式规则测试（含 P0 真实测试集目录/难例口径）。
void main() {
  test('CamScanner 目录 → document（P0 扫描件目录）', () {
    expect(
      judgeModality(
          dirName: 'CamScanner', fileName: 'x.jpg', hasExifTime: false),
      MediaModality.document,
    );
  });

  test('文件名含 snapshot → screenshot（P0 根目录 1776684036270-snapshot.png）',
      () {
    expect(
      judgeModality(
          dirName: '', fileName: '1776684036270-snapshot.png', hasExifTime: false),
      MediaModality.screenshot,
    );
  });

  test('Screenshots 目录 → screenshot（通用安卓目录名）', () {
    expect(
      judgeModality(
          dirName: 'Screenshots', fileName: 'Screenshot_2026-05-01.png', hasExifTime: false),
      MediaModality.screenshot,
    );
  });

  test('无 EXIF 时间 → screenshot（下载/保存图：douyin/HeyBox/Alipay 等）', () {
    expect(
      judgeModality(dirName: 'douyin', fileName: 'a.jpeg', hasExifTime: false),
      MediaModality.screenshot,
    );
    expect(
      judgeModality(dirName: 'Alipay', fileName: '1778501180439.jpg', hasExifTime: false),
      MediaModality.screenshot, // 票据截图（S4 三通道仲裁细化）
    );
  });

  test('有 EXIF 时间 + 无特征 → photo（相机照片兜底）', () {
    expect(
      judgeModality(
          dirName: 'Camera', fileName: 'IMG20251108133136.jpg', hasExifTime: true),
      MediaModality.photo,
    );
  });

  test('扫描件关键词优先于截图关键词与 EXIF', () {
    expect(
      judgeModality(
          dirName: '扫描件', fileName: 'doc.png', hasExifTime: true),
      MediaModality.document,
    );
  });

  test('topDirName 对齐 P0 manifest dir_name 口径', () {
    expect(topDirName('DCIM/Camera'), 'Camera');
    expect(topDirName('DCIM/Alipay'), 'Alipay');
    expect(topDirName('DCIM/Lift and shift'), 'Lift and shift');
    expect(topDirName('DCIM'), ''); // 根目录散图 → 空串
    expect(topDirName(null), isNull);
    expect(topDirName('Pictures/Screenshots'), 'Screenshots');
  });

  group('2026-09-23 正交拆分：媒介 × 内容域', () {
    test('judgeMediaSource：目录/EXIF 四分', () {
      expect(judgeMediaSource(dirName: 'CamScanner', fileName: 'a.pdf', hasExifTime: false), MediaSource.scan);
      expect(judgeMediaSource(dirName: 'Screenshots', fileName: 'Screenshot_1.png', hasExifTime: false), MediaSource.screenshot);
      expect(judgeMediaSource(dirName: 'Camera', fileName: 'IMG_1.jpg', hasExifTime: true), MediaSource.camera);
      expect(judgeMediaSource(dirName: 'HeyBox', fileName: 'x.png', hasExifTime: false), MediaSource.saved);
      // EXIF 存在但目录是截图目录 → 目录优先（系统截图目录即媒介事实）。
      expect(judgeMediaSource(dirName: 'Screenshots', fileName: 's.png', hasExifTime: true), MediaSource.screenshot);
    });

    test('textDominantOf：τ+块数护栏（沿用现有阈值）', () {
      expect(textDominantOf(ocrDensity: 0.30, nBlocks: 20), isTrue);
      expect(textDominantOf(ocrDensity: 0.30, nBlocks: 2), isFalse);  // p00514 护栏
      expect(textDominantOf(ocrDensity: 0.01, nBlocks: 20), isFalse);
    });

    test('deriveModality：契约§二派生规则', () {
      // 拍的纸（A 病例 254/393/299 形态）→ document。
      expect(deriveModality(source: MediaSource.camera, textDominant: true), MediaModality.document);
      expect(deriveModality(source: MediaSource.scan, textDominant: true), MediaModality.document);
      // 屏摄/保存的文字图 → screenshot（大类由 arbiter 锚终审纠正到文档票据）。
      expect(deriveModality(source: MediaSource.screenshot, textDominant: true), MediaModality.screenshot);
      expect(deriveModality(source: MediaSource.saved, textDominant: true), MediaModality.screenshot);
      // 非文字：系统截图仍截图（HeyBox 梗图展示归截图），其余 photo。
      expect(deriveModality(source: MediaSource.screenshot, textDominant: false), MediaModality.screenshot);
      expect(deriveModality(source: MediaSource.camera, textDominant: false), MediaModality.photo);
      expect(deriveModality(source: MediaSource.saved, textDominant: false), MediaModality.photo);
    });
  });
}
