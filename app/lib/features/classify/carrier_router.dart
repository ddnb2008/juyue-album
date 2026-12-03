/// 载体路由纯函数（2026-09-26 SO 载体分流，plan Task 3 / spec §2）。
/// 零依赖，语义由测试锚定，勿轻改。组合链不在本库：生产判层
/// carrier_service.dart 预滤第 0 层（routeHard）与第 0.5 层（dir 缓存）
/// 后直调 routeSo——scan 硬路由不可推翻（即使 SO 判 screen）由该预滤
/// 实现（resolveCarrier 组合入口 2026-11-14 移除，硬/dir/null-SO 三分支
/// 生产不可达，§2.3 挂账销案）。
///
/// - douyin 数学题极端例：paper/0.81/0.30 → screen（载体优先于内容，
///   spec §3 真值审计 89% 一致率的规则版本）；
/// - conf 0.34 边界 → lowconf；目录兜底 conf 0.84 → pass。
///
/// 载体枚举全程一致：'doc' | 'screen' | 'visual' | 'lowconf'
/// （lowconf 归视觉域，不硬判——spec §2）。
library;

/// 第 0 层：物理硬路由（零成本，不可推翻）。
/// 'scan'→doc（CamScanner 扫描件）、'screenshot'→screen（系统截图），
/// 其余 ''（无硬路由，落第 0.5 层）。
String routeHard(String mediaSource) {
  switch (mediaSource) {
    case 'scan':
      return 'doc';
    case 'screenshot':
      return 'screen';
    default:
      return '';
  }
}

/// 第 1 层：SO 文本载体判定组合规则（spec §2）。
/// carrier ∈ {paper, object, screen, signage}，conf 置信门 0.35：
/// - paper ∧ isDoc≥0.5 → doc；
/// - screen，或 paper ∧ isDoc<0.5 → screen（douyin 极端例归此）；
/// - object/signage → visual（回视觉域）；
/// - conf<0.35 或未知载体 → lowconf（回视觉域不硬判）。
String routeSo(String carrier, double conf, double isDoc) {
  if (conf < 0.35) return 'lowconf';
  switch (carrier) {
    case 'paper':
      return isDoc >= 0.5 ? 'doc' : 'screen';
    case 'screen':
      return 'screen';
    case 'object':
    case 'signage':
      return 'visual';
    default:
      return 'lowconf';
  }
}

/// 第 0.5 层：SO 目录名兜底（spec §2）。SO 目录选项为
/// camera/scan/screenshot/saved/other，映射仅两条且须 conf≥0.85：
/// scan→doc、screenshot→screen；其余（camera/saved/other 或低置信）
/// 返回 ''（pass，落第 1 层）。
String routeDir(String soRoute, double soConf) {
  if (soConf < 0.85) return '';
  switch (soRoute) {
    case 'scan':
      return 'doc';
    case 'screenshot':
      return 'screen';
    default:
      return '';
  }
}

