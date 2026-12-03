/// 照片分享通道（P5）：Dart 侧薄封装，成败二值化。
/// 原生侧=MainActivity 的 app/share channel（FileProvider+ACTION_SEND）。
/// B3 U1 增 shareImages（多图 ACTION_SEND_MULTIPLE，逐 URI ClipData+GRANT）。
library;

import 'package:flutter/services.dart';

Future<bool> shareImage(String path) async {
  try {
    final ok = await const MethodChannel('app/share')
        .invokeMethod<bool>('shareImage', path);
    return ok == true;
  } on PlatformException {
    return false;
  } on MissingPluginException {
    return false;
  }
}

/// 多图分享：一次调起系统面板（顺序 N 次单图=N 个面板=不可用）。
Future<bool> shareImages(List<String> paths) async {
  try {
    final ok = await const MethodChannel('app/share')
        .invokeMethod<bool>('shareImages', paths);
    return ok == true;
  } on PlatformException {
    return false;
  } on MissingPluginException {
    return false;
  }
}
