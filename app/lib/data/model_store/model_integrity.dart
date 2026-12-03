import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'model_manifest.dart';

/// 模型文件消费前完整性闸（2026-11-10 T13 / 波 1 T4 自愈）。
///
/// 下载路径恒做全量 sha256（model_scope_downloader），消费路径此前只比
/// lengthSync——同尺寸损坏件会被直读成 Float32List/ORT 权重，产出并落库
/// 错误标签。本类补齐消费侧校验：尺寸不符或 sha 不符一律删件并抛错，
/// 让磁盘态回到 missing，既有「重新下载」入口才能真的重取（否则按尺寸
/// 判 ready 的下载器会跳过，本地模式永久砖死）。
///
/// 性能约束（实测 51MB/s，模型全集 301MB）：**校验通过的文件每进程只哈希
/// 一次**，结果按 (路径, 大小, 修改时间, 期望 sha) 正向记忆化；失败不缓存
/// （坏件删掉后可能以相同 size/mtime 放回正确件），绝不可放进 build()/
/// per-frame 路径。主 isolate 流式哈希（openRead 分块，不整读入内存）：
/// 14MB 矩阵约 270ms，仅管线/推理路径一次性付出。
class ModelIntegrity {
  ModelIntegrity._();

  // 只记「校验通过」的键；失败不缓存，坏件删掉后可能以相同 size/mtime
  // 放回正确件，负缓存会把正确件再次判死并删除（自愈退化成删除循环）。
  static final Set<String> _memo = {};

  /// 校验 [file] 的 sha256 是否等于 [expectedSha256]（小写 hex）。
  /// 记忆化键含 size+mtime+期望 sha：文件被替换/改时间、或同一文件换了
  /// 期望值（清单修订 / shaOverride 测试缝）都会重新校验。只缓存成功结果，
  /// 失败不缓存——坏件删掉后可能以相同 size/mtime 放回正确件。
  /// 返回 false 时调用方应视该资产为 not-ready 并提示重新下载。
  static Future<bool> verifyFile(File file, String expectedSha256) async {
    if (!file.existsSync()) return false;
    final expected = expectedSha256.toLowerCase();
    final stat = file.statSync();
    final key =
        '${file.path}|${stat.size}|${stat.modified.millisecondsSinceEpoch}|$expected';
    if (_memo.contains(key)) return true;

    final digest = await sha256.bind(file.openRead()).first;
    final ok = digest.toString() == expected;
    if (ok) _memo.add(key);
    return ok;
  }

  /// 清单闸：把 [file] 与清单条目 [asset] 对账（尺寸不符或 sha256 不符 →
  /// 隔离为 .bad 并抛，使磁盘态回到 missing，既有「重新下载」才会真的重取）。
  /// 文件缺失返回 false，由调用方走既有缺件 ritual——消费侧不在本闸扩权
  /// 把「未下载」当坏件处理。
  ///
  /// 单点实现（原 local_model_paths._verifyManifestSha 私有逻辑下沉）：
  /// egg2 与 paddle 共用同一套判据，避免第二份逐渐漂移。
  /// 消费面清单（8 件）：paddle OCR 三件（det/rec/字典
  /// ppocr_keys_v6_small_utf8.txt）+ local_model_paths 五件 egg2（两塔头件
  /// 与各自 .onnx_data 伴件、tokenizer.json）。
  /// 本清单外的三件由各自消费点自行对账：egg_vocab_matrix.bin 与
  /// egg_vocab_list.json 经 VocabAssets 调 [verifyFile]（返回 false 由调用方
  /// 拒收）、egg_anchors.bin 经 local_enrich_runner.verifyAnchorsIntegrity 调
  /// [verifyFile] 后再读 Float32List。它们不经过
  /// [verifyAsset] 的隔离支路，磁盘态按尺寸判据由 model_asset_store 决定。
  ///
  /// 行 64-83：读路径发现坏件时隔离（复制为 .bad 后删除原件）而非直接删除——
  /// 用户手动 adb push 的模型或截断传输留下的件不能被静默销毁，隔离后用户
  /// 可手动恢复或让下载流覆盖。.bad 文件在下一次下载 sweepOrphanTemps 时
  /// 不清理（只扫 .tmp），需用户或调试命令手动清。
  static Future<bool> verifyAsset(File file, ModelAsset asset,
      {String? shaOverride}) async {
    if (!file.existsSync()) return false;
    if (file.lengthSync() != asset.sizeBytes) {
      var quarantined = true;
      try {
        file.copySync('${file.path}.bad');
        file.deleteSync();
      } catch (_) {
        quarantined = false; // 隔离失败也照样拒绝加载，不让坏件返回给调用方
      }
      throw StateError('模型文件不完整：${asset.fileName} 大小与清单不符，'
          '${quarantined ? '已隔离为 .bad' : '隔离失败但仍拒绝加载'}，请在设置中重新下载');
    }
    if (!await verifyFile(file, shaOverride ?? asset.sha256)) {
      var quarantined = true;
      try {
        file.copySync('${file.path}.bad');
        file.deleteSync();
      } catch (_) {
        quarantined = false; // 隔离失败也照样拒绝加载，不让坏件返回给调用方
      }
      throw StateError('模型文件校验失败：${asset.fileName} 内容与清单不一致，'
          '${quarantined ? '已隔离为 .bad' : '隔离失败但仍拒绝加载'}，请在设置中重新下载');
    }
    return true;
  }

  /// 测试用：清空记忆化。
  @visibleForTesting
  static void resetMemo() => _memo.clear();
}
