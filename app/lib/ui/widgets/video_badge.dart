import 'package:flutter/material.dart';
import 'package:juyue_album/ui/tokens.dart';

/// 视频时长格式化：null/<=0 → ''；<1h → 'M:ss'；>=1h → 'H:mm:ss'。
/// 从 album_page.dart 提取的共享函数。
String formatDurationMs(int? ms) {
  if (ms == null || ms <= 0) return '';
  final totalSec = ms ~/ 1000;
  final h = totalSec ~/ 3600;
  final m = (totalSec % 3600) ~/ 60;
  final s = totalSec % 60;
  if (h > 0) return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  return '$m:${s.toString().padLeft(2, '0')}';
}

/// 视频瓦片叠加层：中央播放钮 + 左下角时长药丸。
/// 相册页和聊天图行共用同一实现。
class VideoBadge extends StatelessWidget {
  const VideoBadge({
    super.key,
    required this.kind,
    this.durationMs,
  });

  final String kind;
  final int? durationMs;

  @override
  Widget build(BuildContext context) {
    if (kind != 'video') return const SizedBox.shrink();

    return Stack(
      children: [
        // 中央半透明播放钮
        Positioned.fill(
          child: IgnorePointer(
            child: Center(
              child: Icon(
                Icons.play_circle_fill,
                color: Colors.white70,
                size: 34,
              ),
            ),
          ),
        ),
        // 左下角时长药丸（durationMs null/<=0 不显示）
        if (formatDurationMs(durationMs).isNotEmpty)
          Positioned(
            left: 4,
            bottom: 4,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(AppRadius.xs),
              ),
              child: Text(
                formatDurationMs(durationMs),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
      ],
    );
  }
}
