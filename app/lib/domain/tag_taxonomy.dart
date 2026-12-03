/// 8 类主标签词汇表（2026-09-17 统一单点定义）。
///
/// 修既有缺陷：event_vlm_controller 曾硬编码 ['人物','萌宠',...] 与
/// DanbooruTagger.tagNames ['截图录屏',...] 顺序不一致（VLM prompt 里
/// 类名张冠李戴）。现全工程引用本表；索引语义与 ram 词表标注对齐。
///
/// 索引 → 类名 → 锚 prompt 见 fc_enrich/anchors.json（FC 空间校准产物）。
library;

const List<String> kMainTagNames = [
  '截图录屏', // 0
  '文档票据', // 1
  '表情包梗图', // 2
  '美食', // 3
  '宠物', // 4
  '人物', // 5
  '风景建筑', // 6
  '其他', // 7（2026-09-18 去「废片」措辞）
];

/// 风景建筑 tag 索引（B2 旅行 v2 判据消费）。
const int kScenicTagIdx = 6;