// 波2 T17（结构收敛批 2026-11-08）：ui/scan 测试基建单点化——共享 PNG 常量、
// 权限 fake 与 scan 容器脚手架归一。用例零删、断言零弱化。
// 采纳清单：.internal-notes/sdd/2026-11-08-structure-convergence/task-T17-report.md

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, mediaScannerFactoryProvider, thumbsDirProvider;
import 'package:juyue_album/features/scan/permission_controller.dart';

/// 1x1 透明 PNG（68 字节，标准最小图）——缩略图组件只在文件存在时渲染。
const kTinyPng = <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x62, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
];

/// 权限 fake 单点：默认 granted（album 页 9 文件形态）；scan 侧 denied 形态
/// 传 `FakePermissionController(PermissionState.denied)`（或经 scanContainer
/// 默认值）。grant() 承接 ingest_auto_sync 的 denied→granted 升档竞态路径。
class FakePermissionController extends PermissionController {
  FakePermissionController([this.initialState = PermissionState.granted]);
  final PermissionState initialState;
  @override
  PermissionState build() => initialState;
  void grant() => state = PermissionState.granted;
}

/// scan 三文件（ingest_auto_sync/ingest_cancel/ingest_revive）4-override
/// makeContainer 收敛点。默认 denied（auto_sync/cancel 形态），revive 传
/// `permission: PermissionState.granted`。
ProviderContainer scanContainer(
  AppDatabase db,
  Directory thumbs,
  MediaScanner scanner, {
  PermissionState permission = PermissionState.denied,
}) =>
    ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      thumbsDirProvider.overrideWith((ref) async => thumbs),
      permissionControllerProvider
          .overrideWith(() => FakePermissionController(permission)),
      mediaScannerFactoryProvider.overrideWithValue((db, thumbs) => scanner),
    ]);
