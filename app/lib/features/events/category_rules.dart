/// S5 类目推断（零 API）：簇名关键词 → P0 11 类口径。
///
/// 依赖顺序：成员 modality（screenshot/document/photo，S1 已有）>
/// 簇名关键词（S4d 命名后有效）> 默认 '其他'。
library;

const Map<String, String> _keywords = {
  '风景': '山海|日出|日落|海边|湖|山|草原|雪|花海|自然|风光|星空|晚霞|栈桥|江景|临水|海|桥|瀑布|溪',
  '城市街景': '街景|马路|街道|城市|高架|建筑|高楼|大桥|外滩|天际线',
  '美食': '美食|菜|餐|吃|食|火锅|烧烤|咖啡|饮料|蛋糕|甜品',
  '宠物': '猫|狗|宠物|布偶|橘猫|犬',
  '人物': '合影|人像|自拍|朋友|家人|生日|情侣',
  '植物': '植物|花|树|绿植|叶|盆栽',
  '文档': '文档|合同|试卷|资料|笔记|招生|计划表',
  '票据': '发票|票据|凭证|账单|收据|订单',
  '截图': '截图|聊天|微信|验证码|支付宝|屏幕',
  '物品': '物品|商品|包装|盒子|手办|模型',
  '运动': '运动|球|跑|健身|滑板|羽毛球|乒乓|台球|篮球|足球',
};

/// 簇名 → 类目（关键词优先级=表序；无命中 '其他'）。
String categoryOfName(String clusterName) {
  for (final e in _keywords.entries) {
    for (final kw in e.value.split('|')) {
      if (kw.isNotEmpty && clusterName.contains(kw)) return e.key;
    }
  }
  return '其他';
}

/// 截图/文档 modality（S1 photo_meta）→ P0 类目。
String categoryOfModality(String modality) {
  switch (modality) {
    case 'screenshot':
      return '截图';
    case 'document':
      return '文档';
    default:
      return '其他';
  }
}

/// 8 大类 main_tag → P0 11 类（决策收敛 C，2026-09-23）。
///
/// 时间轴类目主判据（此前是簇名关键词表——簇名不带关键词即掉
/// '其他'，真机病例："同学聚会"簇无关键词命中）。7（其他）是锚分类器
/// 的失准集、-1 无 tag——两者不信任，返回 null 由调用方回退簇名关键词。
/// 2（表情包梗图）映射'截图'：同文字豁免域（不进时间轴主轴）。
String? categoryOfMainTag(int idx) {
  const map = {
    0: '截图',
    1: '文档',
    2: '截图',
    3: '美食',
    4: '宠物',
    5: '人物',
    6: '风景',
  };
  return map[idx];
}
