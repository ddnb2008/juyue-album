/// 事件/簇 VLM 命名（V7 prompt 移植，2026-09-13）。纯数据层：组 prompt、
/// 调 MAAS qwen3.7-flash 看图、解析 JSON name。并发/落库由 controller 管。
///
/// 2026-11-08 折叠原 ClusterVlmNamer（132 行逐字平行类删）：分类页簇命名
/// 共用同一骨架，两域措辞差异全部收拢于 [VlmNamerKind] 两常量（调用方各传
/// 各的）；prompt 字节等价锚（折叠前后 buildPrompt diff=0）见
/// .internal-notes/sdd/2026-11-08-structure-convergence/task-T23-evidence.md。
///
/// V7 三件套（python prompt_v7_test.py 定稿，8/8 锚点事件验证）：
/// - ANCHOR 风格锚定：名词短语范例（两域逐字同）
/// - SINGLE_RULE 单一主体：禁「与/和」拼接，多数派主体独占命名（域内措辞）
/// - 规模词长：大 2-5 字 / 中 4-8 字 / 小 4-10 字
///
/// 实测：单事件 1-2s，8 并发无限流（212 张/分），单张 in≈216tok，
/// 184 事件全量 ≈0.15 元（qwen3.7-flash 0.2 元/Mtok 输入）。
library;

import 'dart:convert';

import 'package:dio/dio.dart';

import '../../core/config/app_config.dart';

/// 领域措辞常量：事件域/簇域。原两类 prompt 的全部措辞差异收拢于此——
/// 「相册X命名」头、「本X:」前缀、大/中等/小X 粒度词（subject 插值）+
/// singleRule 整句（簇域为短版：无错误示例、无分裂条款——簇名更短）。
/// anchor 两域逐字同，不随 kind 分叉。
class VlmNamerKind {
  const VlmNamerKind(this.subject, this.singleRule);

  /// 领域词（事件/分组）：拼进 prompt 头、本X 前缀与粒度措辞。
  final String subject;

  /// V7 单一主体原则整句（域内措辞，python SINGLE_RULE 逐字）。
  final String singleRule;

  /// 事件域（python pv7 正典；D 课堂教训措辞全量保留）。
  static const VlmNamerKind event = VlmNamerKind(
    '事件',
    '单一主体原则: 名字只描述「多数照片共通的拍摄主体/场景」，'
        '禁止用「与」「和」拼接两个不同主体（错误示例:「课堂与手机店」）。'
        '个别照片的独有内容（背景招牌/个别物体）一律不进名字；'
        '若成员主体分裂严重，按多数派命名即可。',
  );

  /// 簇域（2026-09-17 L4 复活：分类页簇名直接面向用户；无日期条款）。
  static const VlmNamerKind cluster = VlmNamerKind(
    '分组',
    '单一主体原则: 名字只描述「多数照片共通的拍摄主体/场景」，'
        '禁止用「与」「和」拼接两个不同主体。'
        '个别照片的独有内容（背景招牌/个别物体）一律不进名字。',
  );
}

class EventVlmNamer {
  EventVlmNamer({
    String? apiKey,
    Dio? dio,
    required this.kind,
  })  : _apiKey = apiKey ?? AppConfig.defaultTextEmbKey,
        _dio = dio ??
            Dio(BaseOptions(
              baseUrl: AppConfig.namingUrl,
              connectTimeout: const Duration(seconds: 30),
              receiveTimeout: const Duration(seconds: 90),
            ));

  /// 领域措辞（事件/簇两调用方各传各的，见 [VlmNamerKind]）。
  final VlmNamerKind kind;

  final String _apiKey;
  final Dio _dio;

  /// V7 风格锚定（python ANCHOR 逐字；两域共用）。
  static const String anchor =
      '参考好名字风格:「海滨城市风光」「生日切蛋糕」「千眼菩提原籽」'
      '「校园巷道夜景」——全是简短名词短语。';

  /// 规模词长指令（python pv7 的 lim 分支；措辞随 kind 域分叉）。
  String _granularityOf(int n) {
    if (n >= 10) return '大${kind.subject}: 2-5字概括词（如: 海滨风光/校园活动）';
    if (n >= 3) return '中等${kind.subject}: 4-8字场景名词（如: 夜间校园巷道/驱动板特写）';
    return '小${kind.subject}: 4-10字具体名词（如: 千眼菩提原籽/游戏订单界面截图）';
  }

  /// 组 V7 prompt（python pv7 对齐；簇域不传 dateLabel——簇无时间语义）。
  String buildPrompt({
    String? dateLabel,
    required int n,
    required String tagsLabel,
    required String ocrLabel,
  }) {
    return '相册${kind.subject}命名。\n$anchor\n${kind.singleRule}\n'
        '本${kind.subject}: ${dateLabel == null ? '' : '$dateLabel，'}$n张照片。'
        '${_granularityOf(n)}\n'
        '内容标签: $tagsLabel\n'
        'OCR摘录: ${ocrLabel.isEmpty ? '无' : ocrLabel}\n'
        '结合代表图（图为准）。只输出 JSON: {"name": "..."}';
  }

  /// 调用一次命名（事件传 dateLabel；簇域省略）。images 为缩略图 bytes
  /// （≤3 张）；返回解析出的 name，失败返回 null（调用方保留旧名）。
  Future<String?> nameEvent({
    required List<List<int>> repImages,
    String? dateLabel,
    required int n,
    required String tagsLabel,
    required String ocrLabel,
  }) async {
    final prompt = buildPrompt(
      dateLabel: dateLabel,
      n: n,
      tagsLabel: tagsLabel,
      ocrLabel: ocrLabel,
    );
    final content = <Object?>[
      for (final bytes in repImages)
        {
          'type': 'image_url',
          'image_url': {
            'url': 'data:image/jpeg;base64,${base64Encode(bytes)}',
          },
        },
      {'type': 'text', 'text': prompt},
    ];
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(Duration(seconds: 1 << attempt));
      }
      try {
        final resp = await _dio.post<Object>(
          '',
          options: Options(headers: {
            'Authorization': 'Bearer $_apiKey',
            'Content-Type': 'application/json',
          }),
          data: {
            'model': AppConfig.namingModel, // qwen3.7-flash（MAAS）
            'enable_thinking': false,
            'temperature': 0.2,
            'max_tokens': 120,
            'messages': [
              {'role': 'user', 'content': content}
            ],
          },
        );
        final choices = (resp.data as Map<String, Object?>)['choices'] as List;
        final msg =
            (choices.first as Map<String, Object?>)['message'] as Map<String, Object?>;
        final txt = ((msg['content'] ?? '') as String).trim();
        return _parseName(txt);
      } on DioException catch (e) {
        final status = e.response?.statusCode ?? 0;
        if (status >= 400 && status < 500 && status != 429) rethrow;
      } catch (_) {
        // 网络抖动等：退避后重试。
      }
    }
    // 3 次失败：返回 null（保留旧名），不抛——批量跑不中断。
    return null;
  }

  /// JSON 容错解析（python 同款：截 {..} 段；失败取首行 20 字）。
  String? _parseName(String txt) {
    final s = txt.indexOf('{');
    final e = txt.lastIndexOf('}');
    if (s >= 0 && e > s) {
      try {
        final m = (jsonDecode(txt.substring(s, e + 1)) as Map).cast<String, Object?>();
        final name = (m['name'] ?? '').toString().trim();
        if (name.isEmpty) return null;
        return name.length <= 20 ? name : name.substring(0, 20);
      } catch (_) {/* 落到兜底 */}
    }
    final firstLine = txt.split('\n').first.trim();
    if (firstLine.isEmpty || firstLine.startsWith('{')) return null;
    return firstLine.length <= 20 ? firstLine : firstLine.substring(0, 20);
  }
}
