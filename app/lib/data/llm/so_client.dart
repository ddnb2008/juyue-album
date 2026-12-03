/// SO（SystemOne）决策客户端——载体判定两岗位
/// （2026-09-26 SO 载体分流，plan Task 2 / spec §2；2026-09-27 终验收
/// 按真机实测修正请求/应答双层格式）。
///
/// - [askQuestions]：多题封装。questions 由子题构成（qid → {type,
///   instructions, criteria}），choice 题 criteria 是 **Map**（选项名→
///   判据），noul 题 criteria/instructions 可选；应答顶层 `answers` 分题
///   嵌套，按 qid 取 [SoAnswer]。
/// - [classifyCarrier]：第 1 层文本载体判定（carrier choice + is_doc
///   noul 双题一次请求）。
/// - [classifyDir]：第 0.5 层目录名来源判定（camera/scan/screenshot/
///   saved/other）。
///
/// 失败语义 fail-open（spec §5/§6）：网络异常/应答不可解析 3 次退避重试
/// 后返回 null，调用方路由回 VISUAL。
library;

import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../core/config/app_config.dart';

/// SO 单题答案。choice 类题：choice 命中 + confidence；noul 类题：noul
/// 数值概率 [0,1]（此时 choice 空/confidence 0）。
class SoAnswer {
  const SoAnswer({
    required this.choice,
    required this.confidence,
    required this.noul,
  });

  /// 选项命中（小写归一，如 'paper'/'scan'）；noul 类题为空串。
  final String choice;

  /// choice 置信 [0,1]；应答缺失按 0（自然落入 lowconf 门）。
  final double confidence;

  /// noul 数值题答案 [0,1]；choice 类题为 0。
  final double noul;
}

class SoClient {
  SoClient({String? apiKey, Dio? dio})
      : _apiKey = apiKey ?? AppConfig.tongyiKey,
        _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 10),
              receiveTimeout: const Duration(seconds: 30),
            ));

  final String _apiKey;
  final Dio _dio;

  /// 调一次 SO（多题）。请求体 `{model, state, questions}`；应答
  /// `answers.{qid}` 分题取答案，无有效答案的 qid 缺席于返回 Map
  /// （消费方按缺失 fail-open）。3 次退避重试后 null；4xx 非 429
  /// （key/参数级错误）不重试直接 null。
  Future<Map<String, SoAnswer>?> askQuestions({
    required Map<String, Object?> state,
    required Map<String, Object?> questions,
  }) async {
    var retried = 0;
    while (true) {
      try {
        final resp = await _dio.post<Object>(
          AppConfig.soUrl,
          options: Options(headers: {
            'Authorization': 'Bearer $_apiKey',
            'Content-Type': 'application/json',
          }),
          data: {
            'model': AppConfig.soModel,
            'state': state,
            'questions': questions,
          },
        );
        final answers = _parse(resp.data, questions.keys);
        if (answers != null) return answers;
        // 解析失败，重试
        if (retried >= 2) return null;
        retried++;
        await Future<void>.delayed(
            Duration(milliseconds: 400 << (retried - 1)));
      } on DioException catch (e) {
        final status = e.response?.statusCode ?? 0;
        if (status >= 400 && status < 500 && status != 429) {
          // 4xx 非 429 不重试
          return null;
        }
        // 5xx / 429 / 网络错误：重试
        if (retried >= 2) return null;
        retried++;
        await Future<void>.delayed(
            Duration(milliseconds: 400 << (retried - 1)));
      } catch (e) {
        debugPrint('[so_client] askQuestions failed: $e; returning null (fail-open)');
        if (retried >= 2) return null;
        retried++;
        await Future<void>.delayed(
            Duration(milliseconds: 400 << (retried - 1)));
      }
    }
  }

  /// 第 1 层：文本载体判定（spec §2 文案）。OCR 前 200 字作 state；
  /// carrier choice（criteria=Map 四选项）+ is_doc noul 双题一次请求。
  /// ocrText 空 → null；任一题答案缺失 → null（fail-open）。
  Future<({String carrier, double conf, double isDoc})?> classifyCarrier(
      String ocrText) async {
    final t = ocrText.trim();
    if (t.isEmpty) return null;
    final answers = await askQuestions(
      state: {'ocr_text': t.substring(0, math.min(200, t.length))},
      questions: {
        'carrier': {
          'type': 'choice',
          'instructions': '判断照片文字所在的物理载体，逐项对照判据选择。',
          'criteria': {
            'paper': '纸质：试卷/单据/书页/合同，文字印在纸上',
            'object': '实物物件：文字印在物体上，如商品标签/包装/杯身/文具',
            'screen': '屏幕：手机/电脑屏幕，如App界面/聊天记录/播放画面',
            'signage': '标识牌：路牌/门牌/招牌/展签',
          },
        },
        'is_doc': {
          'type': 'noul',
          'instructions': '文字内容构成一份成篇文档(试卷/合同/表格/说明/单据)的概率',
        },
      },
    );
    final c = answers?['carrier'];
    final doc = answers?['is_doc'];
    if (c == null || doc == null) return null;
    return (carrier: c.choice, conf: c.confidence, isDoc: doc.noul);
  }

  /// 第 0.5 层：目录名来源判定（spec §2 第 0.5 层五选项）。dirName 空
  /// 或答案缺失 → null。
  Future<({String route, double conf})?> classifyDir(String dirName) async {
    final d = dirName.trim();
    if (d.isEmpty) return null;
    final answers = await askQuestions(
      state: {'dir_name': d},
      questions: {
        'dir': {
          'type': 'choice',
          'instructions': '判断相册目录名的照片来源，逐项对照判据选择。',
          'criteria': {
            'camera': '系统相机拍摄',
            'scan': '扫描类应用产出（证件/文档扫描）',
            'screenshot': '系统截图',
            'saved': '聊天/网络保存的图片',
            'other': '其他（专有名词/应用名）',
          },
        },
      },
    );
    final ans = answers?['dir'];
    if (ans == null) return null;
    return (route: ans.choice, conf: ans.confidence);
  }

  // ---- 解析 ----

  /// 真实应答形态（2026-09-27 真机实测）：顶层 `answers` 分题嵌套——
  /// choice 类 {type, choice, confidence, probabilities}，noul 类
  /// {type, noul}。按请求 qids 取，无有效答案的 qid 缺席。
  Map<String, SoAnswer>? _parse(Object? body, Iterable<String> qids) {
    if (body is! Map) return null;
    final answers = body['answers'];
    if (answers is Map) {
      final out = <String, SoAnswer>{};
      for (final q in qids) {
        final a = answers[q];
        if (a is Map) {
          final sa = _ofQ(a.cast<String, Object?>());
          if (sa != null) out[q] = sa;
        }
      }
      return out;
    }
    return null;
  }

  /// 单题答案：choice 类取 choice（小写归一）+confidence（缺省 0）；
  /// noul 类取 noul。两类字段全缺 → null（该题无答案）。
  SoAnswer? _ofQ(Map<String, Object?> m) {
    final choice = (m['choice'] ?? '').toString().trim().toLowerCase();
    final noul = _num(m['noul']);
    if (choice.isEmpty && noul == null) return null;
    return SoAnswer(
      choice: choice,
      confidence: _num(m['confidence']) ?? 0,
      noul: noul ?? 0,
    );
  }

  static double? _num(Object? v) =>
      v is num ? v.toDouble() : v is String ? double.tryParse(v) : null;
}
