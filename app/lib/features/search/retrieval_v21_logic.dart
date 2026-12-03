/// v2.1 检索纯逻辑层（search_lab retrieval_sim.py 2026-09-23 收敛版移植）。
/// 编排层在 retrieval_v21.dart；本文件零 IO、零 API，全部可单测。
library;

import 'dart:math' as math;

class V21Params {
  static const int poolK = 24;
  static const int minSeats = 4;
  static const double textFloor = 0.20;
  static const double visFloor = 0.14; // tongyi 空间（词+？口径）
  static const double expandThr = 0.25;
  static const int windowN = 3;
  static const int conc = 4;
  static const int docGateOcrLen = 60;
}

/// 乱码闸：无中文且最长字母串 <4 → 无文本席资格。
///
/// 设计意图：v21 检索主要面向中文场景，非中文非字母的 Unicode 字符
/// （日文假名、阿拉伯文、表情符号）按"非文本"处理。若未来需要支持
/// 多语言，可扩展字符集判断。
bool isGarbageOcr(String? text) {
  if (text == null || text.isEmpty) return true;
  final hasCn = text.runes.any((r) => r >= 0x4E00 && r <= 0x9FFF);
  if (hasCn) return false;
  var maxLen = 0;
  for (final m in RegExp(r'[a-zA-Z]+').allMatches(text)) {
    maxLen = math.max(maxLen, m.group(0)!.length);
  }
  return maxLen < 4;
}

/// 视觉闸文档性判定（2026-09-23 定案）: document 全剔;
/// screenshot 按 OCR 长度细分——≥60 字=文档性截图(剔),
/// <60 字=保存图(留——可乐 800/417/0606 实证)。
bool docJunk({required String? modality, required int maxOcrLen}) {
  if (modality == 'document') return true;
  if (modality == 'screenshot') return maxOcrLen >= V21Params.docGateOcrLen;
  return false;
}

/// 长图护栏（2026-09-20 布偶猫→0822: 673×15185 长截图缩略图压成
/// 23×518 竖条, 嵌入与判官都在猜色块）。
bool extremeAspect(int? w, int? h) {
  if (w == null || h == null || w == 0 || h == 0) return false;
  final r = w / h;
  return r < 0.2 || r > 5;
}

/// 席位切分: text = clamp(round(poolK*p), minSeats, poolK-minSeats);
/// vis = poolK - text。
({int textSeats, int visSeats}) splitSeats(double p,
    {int poolK = V21Params.poolK, int minSeats = V21Params.minSeats}) {
  final text = math.max(minSeats,
      math.min(poolK - minSeats, (poolK * p).round()));
  return (textSeats: text, visSeats: poolK - text);
}

/// 席位规划（mode 感知）：text/visual/balanced 固定分配；auto/null/非法=splitSeats(p)。
({int textSeats, int visSeats}) seatPlan(double p, String? mode) {
  switch (mode) {
    case 'text': return (textSeats: 20, visSeats: 4);
    case 'visual': return (textSeats: 4, visSeats: 20);
    case 'balanced': return (textSeats: 12, visSeats: 12);
    default: return splitSeats(p); // auto/不传/非法
  }
}
