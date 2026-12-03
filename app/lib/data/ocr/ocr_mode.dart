/// OCR 引擎模式（2026-09-11 在线/离线可选）。
///
/// offline：paddle native（设备自适应并发池）+ ML Kit fallback——现状默认。
/// online：AI Studio PP-OCRv6 云（BaiduCloudOcrService 升任主引擎，
/// 每日 2 万页免费额度；质量略高于本地 768 快扫）；单张云端失败
/// 自动回落本地 paddle，断网/429 不停摆。
library;

import '../enum_prefs_store.dart';

enum OcrMode { offline, online }

class OcrModeStore {
  static const _store = EnumPrefsStore<OcrMode>('ocr_mode', OcrMode.values);

  static Future<OcrMode> load() => _store.load();

  /// 通道死返 null（设置瓦片消费面：null=禁用+「加载中」，不谎报档位 #275/#276）。
  static Future<OcrMode?> loadOrNull() => _store.loadOrNull();

  static Future<bool> save(OcrMode mode) => _store.save(mode);
}
