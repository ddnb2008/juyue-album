/// 安全批次 1/3：已核实防护的源码级回归锁（2026-12-01）。
///
/// 这些防护在审计时均已成立、但无测试；锁的目的不是「修 bug」，而是让
/// 后续改动无法悄悄放宽 manifest 导出面、网络安全配置、debug 闸、分享
/// 选择器、媒体删除面、日志路径脱敏与 URL 查询串凭证。
/// 允许清单写死是有意为之：新增合法删除点必须同步改 SEC-LOCK(6)。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _manifestPath = 'android/app/src/main/AndroidManifest.xml';
const _nscPath = 'android/app/src/main/res/xml/network_security_config.xml';
const _kotlinPath =
    'android/app/src/main/kotlin/com/ddnb2008/juyue/MainActivity.kt';
const _dartMainPath = 'lib/main.dart';

/// 首块 XML 元素正文：`<tag …>…</tag>`。
String _firstBlock(String src, String tag) {
  final m = RegExp('<$tag\\b.*?</$tag>', dotAll: true).firstMatch(src);
  expect(m, isNotNull, reason: '$_manifestPath 须有 <$tag> 块');
  return m!.group(0)!;
}

/// 方法头后的第一个非空行（跳过注释行）。
String _firstEffectiveLine(String src, String header) {
  final at = src.indexOf(header);
  expect(at, greaterThanOrEqualTo(0), reason: '源码须有 $header');
  // Kotlin 参数列表可能含 `Intent?` 之类花括号以外的符号；header 已含方法体的
  // 起始 `{`，直接从 header 末尾取行，避免误判参数列表中的 `{`（如 `let {`）。
  final lines = src.substring(at + header.length).split('\n');
  var i = 0;
  while (i < lines.length) {
    var t = lines[i].trim();
    if (t.isEmpty || t.startsWith('//')) {
      i++;
      continue;
    }
    // 注释块（/* … */）整体跳过，不把块内文字当首句。
    if (t.startsWith('/*')) {
      while (i < lines.length && !lines[i].contains('*/')) {
        i++;
      }
      i++;
      continue;
    }
    return t;
  }
  fail('$header 方法体为空');
}

void main() {
  late String manifest;
  late String nsc;
  late String kt;
  late String dartMain;

  setUpAll(() {
    for (final p in [_manifestPath, _nscPath, _kotlinPath, _dartMainPath]) {
      expect(File(p).existsSync(), isTrue,
          reason: '$p 不存在——测试须在 juyue_album/ 目录运行');
    }
    manifest = File(_manifestPath).readAsStringSync();
    nsc = File(_nscPath).readAsStringSync();
    kt = File(_kotlinPath).readAsStringSync();
    dartMain = File(_dartMainPath).readAsStringSync();
  });

  test(
      'SEC-LOCK(1) MainActivity：主 Activity 只有 MAIN/LAUNCHER 一个 intent-filter，无深链与 SEND 接收面',
      () {
    final activity = _firstBlock(manifest, 'activity');
    expect(activity, contains('android:name=".MainActivity"'),
        reason: '首个 activity 必须是 MainActivity');
    expect(activity, contains('android:exported="true"'),
        reason: '启动入口须显式 exported=true');
    final filters = RegExp('<intent-filter>').allMatches(activity).length;
    expect(filters, 1, reason: '主 Activity 只能有一个 intent-filter');
    expect(activity, contains('android.intent.action.MAIN'));
    expect(activity, contains('android.intent.category.LAUNCHER'));
    expect(RegExp('<data\\b', caseSensitive: false).hasMatch(activity), isFalse,
        reason: '无 <data> 即无深链/Android App Links 接收面');
  });

  test(
      'SEC-LOCK(2) FileProvider 与 DataSyncService exported=false，provider grantUriPermissions=true',
      () {
    final providers = RegExp('<provider\\b').allMatches(manifest).length;
    expect(providers, 1, reason: 'manifest 恰有一个 provider');
    final provider = _firstBlock(manifest, 'provider');
    expect(provider, contains('android:exported="false"'),
        reason: 'FileProvider 不得导出');
    expect(provider, contains('android:grantUriPermissions="true"'),
        reason: '分享需按单 URI 授权');
    final service = RegExp(r'<service\b.*?/>', dotAll: true)
        .firstMatch(manifest)?.group(0);
    expect(service, isNotNull, reason: '$_manifestPath 须有 <service> 元素');
    expect(service, contains('android:name=".DataSyncService"'));
    expect(service, contains('android:exported="false"'),
        reason: 'DataSyncService 不得导出');
  });

  test(
      'SEC-LOCK(3) 网络安全配置零豁免、manifest 无 usesCleartextTraffic',
      () {
    for (final token in [
      'cleartextTrafficPermitted',
      '<domain',
      '<debug-overrides',
      '<trust-anchors',
    ]) {
      expect(nsc, isNot(contains(token)), reason: 'NSC 不得含 $token');
    }
    expect(nsc, contains('<network-security-config>'));
    expect(nsc, contains('</network-security-config>'));
    expect(manifest, isNot(contains('usesCleartextTraffic="true"')));
  });

  test(
      'SEC-LOCK(4) debug 闸双早退：Kotlin readDebugExtras 首句 BuildConfig.DEBUG、Dart _bindDebugChannel 首句 kDebugMode',
      () {
    expect(_firstEffectiveLine(kt, 'private fun readDebugExtras(intent: Intent?) {'),
        'if (!BuildConfig.DEBUG) return');
    expect(_firstEffectiveLine(dartMain, 'void _bindDebugChannel() {'),
        'if (!kDebugMode) return;');
    final ktAt = kt.indexOf('if (!BuildConfig.DEBUG) return');
    expect(kt.indexOf('getStringExtra("debug_cmd")', ktAt),
        greaterThan(ktAt),
        reason: 'Kotlin debug_cmd 读取必须在 release 早退之后');
    final dartAt = dartMain.indexOf('if (!kDebugMode) return;');
    expect(dartMain.indexOf('setMethodCallHandler', dartAt),
        greaterThan(dartAt),
        reason: 'Dart debug channel 注册必须在 release 早退之后');
  });

  test(
      'SEC-LOCK(5) 分享两分支都经 Intent.createChooser，不指定目标包', () {
    for (final method in ['shareImages', 'shareImage']) {
      final at = kt.indexOf('call.method == "$method"');
      expect(at, greaterThanOrEqualTo(0), reason: '缺少 $method 分支');
      final next = kt.indexOf('call.method == "', at + 1);
      final body = kt.substring(at, next < 0 ? kt.length : next);
      expect(body, contains('Intent.createChooser('),
          reason: '$method 必须走系统选择器');
    }
    expect(kt, isNot(contains('setPackage(')),
        reason: '分享不得指定目标包');
  });

  test(
      'SEC-LOCK(6) 照片本体删不掉：lib 内 delete()/deleteSync() 只在允许清单文件，Kotlin 零文件删除',
      () {
    const allowed = <String>{
      'lib/data/model_store/model_download_store.dart',
      'lib/data/model_store/model_integrity.dart',
      'lib/data/model_store/model_asset_store.dart',
      'lib/data/model_store/model_scope_downloader.dart',
      'lib/data/face/face_ort_client.dart',
      'lib/data/media/tall_thumb_migration.dart',
      'lib/data/media/preprocessor.dart',
      'lib/features/pipeline/face_service.dart',
    };
    final pattern = RegExp(r'\.(delete|deleteSync)\(\s*\)');
    final found = <String>{};
    final libDir = Directory('lib');
    for (final entity in libDir.listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      if (entity.readAsStringSync().split('\n').any(pattern.hasMatch)) {
        found.add(entity.path.replaceAll(r'\', '/'));
      }
    }
    expect(found.difference(allowed), isEmpty,
        reason: '新增删除点须同步更新允许清单：$found');
    expect(allowed.difference(found), isEmpty,
        reason: '允许清单有过时条目（删除点已消失）：${allowed.difference(found)}');
    final kotlinDir =
        Directory('android/app/src/main/kotlin');
    final kotlinDeletes = <String>[];
    final kotlinPattern = RegExp(r'\.delete\(|deleteSync|Files\.delete');
    for (final entity in kotlinDir.listSync(recursive: true)) {
      if (entity is! File) continue;
      final lines = entity.readAsStringSync().split('\n');
      for (var i = 0; i < lines.length; i++) {
        if (kotlinPattern.hasMatch(lines[i])) {
          kotlinDeletes.add('${entity.path}:${i + 1}');
        }
      }
    }
    expect(kotlinDeletes, isEmpty,
        reason: 'Kotlin 目录不得有文件删除调用：$kotlinDeletes');
  });

  test('SEC-LOCK(7) Kotlin 日志不裸插 \$path/\$uri（一律 pathForLog）', () {
    final bare = RegExp(r'Log\.[vdiwe]\(TAG, "[^"]*\$\{?(path|uri)\b(?!ForLog)');
    final hits = <String>[];
    final lines = kt.split('\n');
    for (var i = 0; i < lines.length; i++) {
      if (bare.hasMatch(lines[i])) hits.add('${i + 1}: ${lines[i].trim()}');
    }
    expect(hits, isEmpty, reason: '日志裸插路径/URI：$hits');
  });

  test('SEC-LOCK(8) lib 与 Kotlin 源码无 URL 查询串携带 key/token', () {
    final pattern = RegExp(
        "https?://[^ \"']*[?&](key|token|api_key|apikey|access_token)=",
        caseSensitive: false);
    final hits = <String>[];
    for (final dir in [Directory('lib'), Directory('android/app/src/main/kotlin')]) {
      for (final entity in dir.listSync(recursive: true)) {
        if (entity is! File) continue;
        final lines = entity.readAsStringSync().split('\n');
        for (var i = 0; i < lines.length; i++) {
          if (pattern.hasMatch(lines[i])) {
            hits.add('${entity.path}:${i + 1}');
          }
        }
      }
    }
    expect(hits, isEmpty, reason: 'URL 查询串不得携带凭证：$hits');
  });
}
