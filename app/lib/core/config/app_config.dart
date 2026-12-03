import 'package:flutter/foundation.dart';

import 'app_secrets.dart';

/// P0 原型校准常量与模型配置（唯一事实来源，勿散落到业务代码）。
///
/// 全部数值来自《P0原型计划》实测结论（v1.9 收官定稿），
/// 修改前先读 `P0原型计划/P0结论报告.md` 对应章节。
class AppConfig {
  AppConfig._();

  // ---- 双通道融合（P0 tau_scan 实测，细化 §1.5）----
  /// 文字密度阈值 τ：d = OCR 文字像素面积 / 图面积。
  static const double textDensityTau = 0.045;

  /// S4 三通道仲裁文字通道最小块数（2026-09-18）：density 是**面积**口径，
  /// 装饰性大字（壁纸梗图"錯覺"类）单块面积膨胀可过 τ——真截图块数分布
  /// 8-47、误判样本 1-3（设备库 63 截图实测），块数分离干净。
  static const int textMinBlocks = 4;

  // ---- M2 检索链路（src/m2_retrieval.py 实测口径）----
  // v2 rerank 链 2026-10-08 移除（recallK/rerankN/rerankKeep/rerankReject/
  // evidenceSupport*/dynK/loV1/hiV1/kFull/kEarly/plusN/plusGap/plusWindows/
  // b5PHashDedup/rerankInstruct/defaultRerankKey 全随 v2 死链清理）。

  // ---- 检索链 v3/v18（P0 m2_retrieval.py v18 成熟版，2026-09-07 同步）----
  /// 意图判定 max_tokens（P0 _query_is_textual：纯文本 0.5s 调用，
  /// 只回答「画面/文字」两词之一；失败 fail-open→visual）。
  static const int intentMaxTokens = 8;

  /// 簇代表选取的质心 cos 并列带（0.005，P0 build_cluster_reps.py
  /// tie-break 带宽）：带内视为并列，全量重聚类时用 lap-var（清晰度）
  /// 决胜负；增量路径带内保持原 rep（稳定性优先）。
  static const double repTieBand = 0.005;

  /// 图折叠候选上限（P0 GRAPH_K=48）：全库按 cos 降序折叠去重后的
  /// 单元池上限（非 top50 内折叠——深位真值可达）。
  static const int graphK = 48;

  /// OCR 常开注入数（P0 OCR_OPEN_K=6；doc 意图时取 10，
  /// 2026-09-05 说明书卡 rank7 摇摆实证）。
  static const int ocrOpenK = 6;
  static const int ocrOpenKDoc = 10;

  /// 视觉意图下 OCR unit 混排折算系数（P0 0.55→0.45，2026-09-06；
  /// 2026-09-20 0.45→0.28：真机「教堂」回归——真值 cos 0.143-0.145 被
  /// OCR 噪声折算分（v3 文本域 0.5 级 × 0.45 ≈ 0.17+）挤到队列 15+ 位，
  /// 头 12 全否即停，判官从未见到真值。0.28 使折算分低于真值线 0.145；
  /// doc 意图走 max(ocr, vis) 不受影响）。
  static const double ocrVisualMix = 0.28;

  /// OCR 池簇多样性（P0 OCR_CLUS_CAP=4/OCR_FREE_HEAD=10）：前 10 席
  /// 自由，之后每簇最多 4 张——试卷 query 下 30+ 张志愿文档霸榜实证。
  static const int ocrClusCap = 4;
  static const int ocrFreeHead = 10;

  /// 兄弟注入上限（P0 SIBLING_CAP=12，2026-09-06 8→12）：命中图的
  /// 同簇兄弟插队待验（簇帮召回不帮判定），防大簇爆炸（c0008=45张）。
  static const int siblingCap = 12;

  /// dedup 组展开上限（SO-dedupcap 2026-11-14）：命中单元整组展开每组
  /// 最多进候选池 20（与 tool_impl_search fmtGroups 展示口径一致），
  /// keep 头集合首位 head-first 恒保留（2026-09-19 回归硬前提=keep 不可
  /// 丢）；防 513 张单一连拍组一次命中灌穿 limit。
  static const int dedupGroupCap = 20;

  /// 窗验 v18：每窗 6 图（graphPlusN），2 窗并发；android 批上限 12
  /// （P0 无上限裸奔，2026-09-07 拍板加闸，配合预算兜底）。
  /// plusN=4/plusWindows=4 是 v2 rerank A/B 路径的，不动。
  static const int graphPlusN = 6;
  static const int windowBatchSize = 2;
  static const int windowBatchLimit = 12;

  /// 单图救援门（P0 0.28）：窗全否时对最高 cos 单图再问一次。
  static const double rescueCosMin = 0.28;

  /// 小 kept cos 门（P0 SMALL_KEEP_HEAD=0.30 v2 头部豁免版）：kept≤2
  /// 且最高 cos < 此值 = 陷阱孤证形态（合同.26/直升机.21 实证）。
  static const double smallKeepHead = 0.30;

  /// 锚定终审（P0 ANCHOR_REVIEW_MAX=8，2026-09-05）：kept≤8 时非头部
  /// 与锚组两两重判（二票制换锚复审）。android 修复 P0 自锚缺陷：
  /// anchor==被审图时跳过该票（P0 len==2 时第二锚=自身，形同虚设）。
  static const int anchorReviewMax = 8;

  /// 文本池救援门（P0 2026-09-06）：doc 意图空 kept 时 OCR 池顶 3 张
  /// 双判救援；cos≥0.55 直接救。
  static const double textRescueCos = 0.55;

  /// OCR 文本通道模型（2026-09-27 flash→标准版 qwen3.7-text-embedding：
  /// 聚类区分度验证通过——难对同书跨页 cos 0.725→0.867、跨科目分离
  /// 0.292 保持、聚类形态 51→44 簇（新概念合一+数学题聚合）；同 MaaS
  /// 端点 1024 维，端点/key/批量协议不变。切换存量由 v21 清表 +
  /// ocrvec 前置全文补嵌步幂等重嵌）。
  static const String textEmbModel = 'qwen3.7-text-embedding';
  /// MAAS 专属端点（与 qwen3.7-flash 判官同实例同 key，限流/抖动优于
  /// 公共 DashScope——v18 T1 同款结论；实测接受 v3 与 qwen3.7 全系）。
  /// 默认值取 AppSecrets（2026-12-02 开源收口：私有端点不入库）。
  static const String textEmbUrl = AppSecrets.textEmbUrl;

  // ---- B5 无结果二次确认（src/m2_retrieval.py 2026-09-02 版）----
  // v2 rerank 链 2026-10-08 移除（B5 截断/扩窗/pHash 去重随 v2 死链清理）。
  /// B5 默认判官模型（NoResultJudge 未传 model 参数时使用）。
  /// v21 检索链显式指定：judgeIntent=qwen3.8-flash（意图+码类视觉），
  /// judgeMain=qwen3.5-flash（text1+常规v5e）。此常量为其他判官构造点默认值。
  static const String plusModel = 'qwen3.7-flash';
  /// 判官链路 MaaS 兼容模式端点（专属实例带宽/限流优于公共 DashScope）。
  /// 默认值取 AppSecrets（2026-12-02 开源收口：私有端点不入库）。
  static const String plusBaseUrl = AppSecrets.plusBaseUrl;
  static const int plusMaxTokens = 512;

  // ---- M6 agent（智谱 GLM，spec 2026-10-02 §3.1；2026-10-03 拍板）----
  /// 恒 glm-5.3-flash：flashx 是同能力的高速贵价档，禁用（spec §0）。
  static const String agentBaseUrl =
      'https://open.bigmodel.cn/api/paas/v4/chat/completions';
  static const String agentModel = 'glm-5.3-flash';

  /// 调试包测试 key 选择器（Q3）：debug 且测试 key 非空用测试 key，否则生产 key。
  /// 纯函数便于离线断言；getter 在 release 构建里 kDebugMode 常量折叠为 false。
  static String selectAgentApiKey({
    required bool debug,
    required String debugKey,
    required String prodKey,
  }) =>
      debug && debugKey.trim().isNotEmpty ? debugKey : prodKey;

  /// agent 大脑实际使用的 key：正式包恒生产 key；调试包填了测试 key 才替换。
  static String get agentApiKey => selectAgentApiKey(
        debug: kDebugMode,
        debugKey: AppSecrets.zhipuKeyDebug,
        prodKey: AppSecrets.zhipuKey,
      );
  static const int agentMaxTokens = 4096;

  // ---- M3 事件模型（2026-09-24 重构：簇内切分 → 活跃日段落）----
  /// 活跃日门槛：当天参与照片 ≥ 此值为活跃日；相邻活跃日连接成事件段，
  /// 段首尾 ≤1 天边界吸收，散拍退出时间线。
  /// 定参出处：双库扫参（25 段/均 12.5/青岛黄金窗零偏差），
  /// 见 docs/internal-notes/plans/2026-09-24-event-model-density-segments.md。
  static const int eventMinDayPhotos = 4;

  // ---- 云端向量（2026-09-19 换 MaaS：tongyi-embedding-vision-plus）----
  /// MaaS 多模态 embedding 端点（用户专属实例；图/文同端点同空间）。
  /// 2026-10-01 洗 key：端点与密钥收进 gitignored 的 app_secrets.dart。
  static const String tongyiUrl = AppSecrets.maasEmbeddingUrl;
  static const String tongyiKey = AppSecrets.maasKey;
  static const String tongyiModelName = 'tongyi-embedding-vision-plus';

  /// 向量空间标识（写 visual_vec.model / event_index idx_hash / 聚类指纹；
  /// 换名即 v17 迁移清理全部派生表，管线幂等重 derive）。
  static const String embeddingModel = 'TongyiPlus';
  static const int embeddingDim = 1152;

  /// 图/文单调用批量条数（2026-09-19 探针实测 16 图/调用稳定；
  /// 文本同额度）。批并发 2（MaaS 托管，2 批在途吞吐约 8 图/s）。
  static const int embedBatchN = 16;
  static const int embedBatchConcurrency = 2;
  static const int embedMaxRetries = 5;

  // ---- S3 检索省钱分级（开发规划 v1.6）----
  /// B4 OCR 文本支路召回数（视觉 top30 之外去重追加，P0 TEXT_TOPK=20）。
  static const int ocrTextTopK = 20;
  /// 每日图片预算（rerank+judge 合计口径）；超限降级仅向量模式。
  /// P0 全量 30/query × 30 query ≈ 900 张/评测轮；日常使用按 300 张/日
  /// （≈20 次全档搜索）设限，回放数据显示 tier-1 下均值 ~13 张/query。
  // v18 功能测试友好（2026-09-09）：预算总开关，false=关闭。
  // 关闭时 controller 不装载预算（budget=null），service 全部预算拦截/
  // 消耗点自然跳过，长跑测试不被 300 图/日闸住。要恢复改 true 即可。
  static const bool enableImageBudget = false;
  static const int dailyImageBudget = 300;

  /// B5 judge 默认 key（2026-09-02 端点切 DashScope 后与 PLUS_KEY
  /// 同源，见 m2_retrieval.py §常量；旧 bryic key 作废）。
  static const String defaultJudgeKey = AppSecrets.maasKey;

  /// DashScope text-embedding-v3 专用 key（v18 检索 OCR 文本通道）。
  /// 与豆包 ARK key 不同体系：v3 端点在 DashScope，ARK key 打过去 401
  /// （2026-09-13 真机实测 ocrvec 389 块全失败根因）。P0 侧与
  /// PLUS_KEY 同源（m2_retrieval.py:243 实测可用）。
  static const String defaultTextEmbKey = AppSecrets.maasKey;

  // ---- 事件 VLM 命名（V7 移植，2026-09-13）----
  /// 并发批大小（python 实测 MAAS 8 并发无限流，212 张/分；Dart 侧
  /// 后续实测调大至 32。Dart 无 Semaphore，用 Future.wait 一批的分批模式）。
  static const int eventVlmConcurrency = 32;
  /// 每事件代表图上限（首/中/尾去重后 ≤3；tag 多数派优先）。
  static const int eventVlmMaxReps = 3;

  /// OCR 批大小（2 实例池最优：批 4=池 2 + IO 重叠余量；
  /// 4 实例实测反慢——内存带宽饱和，矩阵结论见 paddle service 注释）。
  static const int ocrBatchN = 4;

  // ---- OCR 三引擎（2026-09-13）：paddle native 主力 / ML Kit fallback /
  // ---- 百度 AI Studio 云端疑难池（可选，默认关）----
  /// 百度 AI Studio PP-OCRv6 异步 job 端点（实测 2026-09-13：
  /// multipart 提交 0.3s → 轮询 2.4s 出结果；每日 2 万页免费）。
  static const String baiduOcrJobUrl =
      'https://paddleocr.aistudio-app.com/api/v2/ocr/jobs';
  static const String baiduOcrToken = AppSecrets.baiduOcrToken;
  /// OCR 主引擎：'paddle'（PP-OCRv6 small 端侧，主力）| 'mlkit'（旧链）。
  static const String ocrEngine = 'paddle';
  /// 云端疑难池开关（本地低置信 meanScore<0.6 或 0 文本 → 送云端复读）。
  /// 默认 false：隐私默认最保守，设置页可开。
  static const bool ocrCloudRetry = false;

  // ---- WeMM 打标（2026-09-17 替代 danbooru tagger FC，已退役）----
  /// 云端 tags 由聚合 FC 算（tag 矩阵在服务端）；legacy 本地降级只出
  /// main_tag（8 锚 argmax，assets/wemm/anchors.bin）。

  
  // ---- 聚合 enrich 服务（2026-09-17 改 FC：fc_enrich/album-enrich-fc）----
  /// 聚合 FC 端点（2026-09-17 已部署；**必须含完整路径**——EnrichClient
  /// 直接 POST 本 URL，health() 靠 '/api/v1/enrich'→'/healthz' 替换）。
  static const String enrichUrl = AppSecrets.enrichUrl;
  /// 聚合 FC 鉴权 token（网关触发器 + 服务端 ENRICH_TOKEN 同一把）。
  static const String enrichToken = AppSecrets.enrichToken;
  /// enrich 上传中图长边（2026-09-17）：P0 fc_ocr 既定口径「原图或 ≥1280
  /// 中图」（512 小字 9px 物理极限，1280 已验证可用）。原图 2-14MB ×并发
  /// 上传会撑爆端侧 Dart 堆且单张 14s+；1280 中图 ~300KB。
  static const int enrichUploadLongEdge = 1280;

  /// 长图 aspect 门槛（2026-11-16 长图 OCR 修复批 S3）：与服务端 OCR/视觉
  /// 切片域同锚 2:1（S1 plan_slices 的 `<=2.0` 边界）；>此值走大图上传通道。
  static const double enrichTallAspectGate = 2.0;
  /// 长图上传字节上限（6MiB）：放宽自非长图的 2MiB 硬护栏，服务端 OCR 切片
  /// 与视觉泳道均宽裕（F9 核过 MAX_BODY=64MiB/LANE_TIMEOUT=120s）。
  static const int enrichTallUploadCapBytes = 6 * 1024 * 1024;
  /// 长图像素预算（18M）：服务端 20M 像素闸留 10% 余量，客户端转码长边按
  /// 18M/短边封顶，避免 density 计算溢出。
  static const int enrichTallPixelBudget = 18_000_000;

  /// 源文件字节上限：超过则不走 compressWithFile/readAsBytes（插件 Kotlin 层
  /// readBytes 整文件进 ART Java 堆，growth limit 192MB——498MB 视频 2026-10-26
  /// 崩溃循环根因），改走缩略图兜底。
  static const int compressSourceCapBytes = 64 * 1024 * 1024;

  /// T4 峰值内存准入（R12c）：A 曲线（`.internal-notes/sdd/2026-11-08-first-open-fix-a/meminfo-A.csv`）
  /// 的 enrich 阶段 Native Heap 204,215→595,601 KB（09:26:38→09:30:42）、
  /// 48 worker 阶段 75 次 NativeAlloc GC；峰 641,827 KB（ocr）/1,120,836 KB
  /// （vectorize）。改的是字节/压缩准入，48 并发与 ramp 四值零改动（D1）。
  static const int enrichInFlightBudgetBytes = 32 * 1024 * 1024;
  /// 每请求响应对象预留（join 字符串 + jsonDecode Map + boxed 向量/faces）。
  static const int enrichResponseReserveBytes = 1 * 1024 * 1024;
  /// 单图硬护栏：超出即走既有 thumb 兜底，禁止 10-25MB 原图进 48 路 multipart。
  static const int enrichPerPhotoUploadCapBytes = 2 * 1024 * 1024;
  /// 原生压缩闸：插件线程池 8，A 曲线压缩期有 5 次 ExifInterface 整文件读；
  /// permit=4 + 源文件 64MiB 把活性解码位图封在可预算范围。
  static const int enrichNativeCompressPermits = 4;
  static const int enrichNativeSourceBudgetBytes = 64 * 1024 * 1024;

  /// enrich 并发数（A3 2026-10-23：ramp 8→48，FC 时间计费顶满上传）。
  /// 定值依据=限流栈分析+mock 矩阵实测（2026-10-24）：24/48 workers 均 ~6.1-6.3 张/s 平台、
  /// 0 失败，瓶颈在设备端管线；更高并发只换来 429 重试空转与内存压力。
  /// Ramp: 8 workers immediately, +8 every 15s until target.
  static const int enrichConcurrency = 48;
  static const int enrichRampStart = 8;
  static const int enrichRampStep = 8;
  static const int enrichRampIntervalSec = 15;
  /// enrich 单请求超时（秒）。WeMM 冷启动 FC hold 首请求——勿调短。
  static const int enrichTimeout = 120;

  // ---- fc_cluster 全量重聚算力外包（默认已配置：AppSecrets，2026-11-19；逃生口=secrets 留空串）----
  /// 默认值=AppSecrets.fcClusterUrl 硬编码（用户令 2026-11-19：杜绝构建忘带
  /// dart-define 令云端分支整段失活——真机本地重聚事故实罚）。
  /// `--dart-define=FC_CLUSTER_URL=...` 仅剩测试/探针覆盖通道；secrets 里留空串
  /// 仍可禁用云端分支（逃生口，本地模式另有 isLocal 硬门）。
  /// 激活后云端只回成员划分；派生量由端上唯一同源装配按规范化成员序重算；一致性由真实分区差分测试锁定（不再声称「零差异」）。
  static const String fcClusterUrl = String.fromEnvironment('FC_CLUSTER_URL',
      defaultValue: AppSecrets.fcClusterUrl);
  /// 云端分区只回成员划分；超时/失败/超限一律回落端上，不重试。
  /// 云端聚类整轮死线（秒）。服务端 CLUSTER_BUDGET_S 默认 90、10k+ 可调至 240，
  /// 客户端上限须更大；外层超时审计见 2026-11-23-cluster-chain-fix 报告。
  static const int fcClusterTimeoutSec = 300;
  /// gzip 后请求体上限（旧 full-vector 路兼容上限；server-pull 无请求体墙）。
  static const int fcClusterMaxBodyBytes = 32 * 1024 * 1024;
  /// server-pull（ids+sha 从服务端 enrich 缓存取向量）总门，默认开。
  /// 仅用于旧服务端兼容测试；新路遇 400 自动回退旧 full body 一次。
  static const bool fcClusterServerPull = true;

  /// 本机聚类内存预算：保守堆 320 MiB（工程估计，非官方实测）；
  /// 设备轮标定 OOM 边界后可改 256/384 MiB。
  static const int kLocalClusterBudgetBytes = 320 * 1024 * 1024;

  // ---- S4d VLM 命名（预算制）----
  /// 命名模型端点（MAAS qwen3.7-flash 多模态——2026-09-13 VLM 实测
  /// 命名质量高且 0.2元/Mtok）。
  /// 2026-10-03：agent 对话大脑走智谱 GLM-5.3-flash（用户拍板，
  /// 「生产只用 MaaS」对 agent 层豁免，见 M6 spec §0）；管线判官/
  /// 命名/SO 仍全线 flash 不变。
  /// 默认值取 AppSecrets（2026-12-02 开源收口：私有端点不入库）。
  static const String namingUrl = AppSecrets.namingUrl;
  static const String namingModel = 'qwen3.7-flash';

  /// naming_rules v6 反「以偏概全」（P0 naming_rules.py 原文，勿改）。
  static const String namingRules =
      '命名规则(必须遵守, 优先于其他提示):\n'
      '1. 类名必须落在『相册使用者可见的场景/来源』, 如: 街景随手拍/学校大门夜景/红砖老建筑随拍/校园生活/情侣逛街。\n'
      '2. OCR 专有名词(路名/店名/招牌/商户名/品牌名)只有在『覆盖簇内大多数成员 且 是该图的画面主体场景』时才能作为记忆点写入类名。\n'
      '3. 下列情况一律禁止把 OCR 专名写进类名: 仅部分图片出现的路牌/门牌、远处招牌、门外商户招牌、背景文字、画面边缘标语。\n'
      '4. 当某个 OCR 专名只属于部分成员时, 用上位场景词概括(例: 整组是街景、仅两张含\'鲁班路\'路牌 -> 类名用\'街景路牌随手拍\'而不是\'鲁班路\')。\n';

  // ---- SO 载体判定（2026-09-26 SO 载体分流，plan Task 2 / spec §2）----
  /// SystemOne 决策端点（MaaS 专属实例 compatible-mode，同 tongyiKey）。
  /// 载体判定（第 1 层）与目录名兜底（第 0.5 层）共用；input-only 计费
  /// ~150 tok/次，免费额度内（spec §4 成本模型）。
  /// 默认值取 AppSecrets（2026-12-02 开源收口：私有端点不入库）。
  static const String soUrl = AppSecrets.soUrl;
  static const String soModel = 'decision-model-preview';

  // ---- B9 事前合并层（2026-09-26 收紧：污染事故复盘）----
  /// stage1 像素级：dHash 汉明 ≤4 且 pHash ≤6 双哈希（M5 删除级同款
  /// 口径——同库验证零误判）。原 ≤8 单 dHash 的放宽前提"错了只是
  /// 少跑一次 OCR 无损"已被证伪：扫描件版面 dHash 高度一致，29 张
  /// 不同内容互判重复 → 向量/OCR 拷贝污染级联（36 张
  /// enrich_fc_copy，d0001 假簇）。收紧后对 36 张污染组零漏拦。
  static const int dedupDhashMax = 4;
  static const int dedupPhashMax = 6;
  /// stage2 语义级：视觉 cos ≥0.97（原 0.96——扫描件真 cos 峰值
  /// 0.965 须排除；同场景连拍 0.97+ 保留）。2026-09-28: scan 已整类退出 s2
  /// （dedup_pre），0.97 仅约束非 scan。
  static const double dedupCosMin = 0.97;

}
