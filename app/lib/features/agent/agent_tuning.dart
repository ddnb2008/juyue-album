/// agent 链调参集中地（A24/T16）：AgentLoop 四旋钮唯一定义处，改动在
/// 这里，不在调用方散写。单站点常量（kShowCap/kDetailCap 等）仍留在各自
/// impl 文件——集中只为消灭跨文件重复与无主不变式（kViewCap 双站点，
/// 已按此理收编 agent_tools.dart）。
library;

abstract final class AgentTuning {
  /// 整轮上限（唯一循环兜底；步数无上限是用户拍板）。
  static const Duration roundTimeout = Duration(seconds: 120);

  /// 单步 SSE 静默上限：无任何事件超过此时长视同悬挂。
  /// 不变式：≤ roundTimeout（超过则整轮超时先触发，静默守卫形同虚设）。
  static const Duration silenceTimeout = Duration(seconds: 90);

  /// 历史条数上限（_truncate 窗口）。
  static const int historyLimit = 20;

  /// 单个工具执行上限（A8）。
  static const Duration toolTimeout = Duration(seconds: 30);

  /// find_duplicates 的单独上限（K1）：全库扫描在大库上 30 秒不够；循环按
  /// 整轮剩余时间夹紧，整轮 120 秒不变。
  static const Duration dedupToolTimeout = Duration(seconds: 75);
}

/// 安全批次 2（D2）：单轮预算。写操作按「执行成功」计数（只出卡不算写）。
/// 正常轮次 ≤2 次写（守则 1 的流程：命名+收藏、建册+加图），5 留余量，
/// 又能在 120 秒内截住被诱导的「查一批→写一批」循环；轮末有披露行（S2）。
const int kRoundWriteCap = 5;

/// 单轮累计附图上限 = 单步上限 12 × 2：注入只能多送 24 张，不再按步无上限累加。
const int kRoundAttachCap = 24;

/// 单轮工具调用总上限（含只读）。11-30 量测 116 轮：87% 的轮次 ≤4 次模型请求、
/// 每次请求 1～3 个调用；30 高于任何正常轮，只截被劫持的循环。
const int kRoundToolCallCap = 30;

/// M6：单步附图加载整批的超时（12 张 512px 缩略图正常约 100ms）。
const Duration kAttachTimeout = Duration(seconds: 5);
