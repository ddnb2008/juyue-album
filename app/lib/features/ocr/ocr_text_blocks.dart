/// OCR 文本块规划（S4b，P0 build_ocr_vec 同口径）。
library;

const int ocrChunkChars = 500;
const int ocrMaxChunks = 8;

class TextBlock {
  const TextBlock({required this.blockId, required this.photoId, required this.text});

  final String blockId;
  final String photoId;
  final String text;
}

bool _hasCjk(String s) {
  for (final c in s.codeUnits) {
    if (c >= 0x4E00 && c <= 0x9FFF) return true;
  }
  return false;
}

/// FNV-1a 32 位内容 hash（纯算术，跨进程/平台稳定——Dart String.hashCode
/// 不保证跨运行稳定，不能用于落库 id）。
int _fnv1a32(String s) {
  var h = 0x811C9DC5;
  for (final cu in s.codeUnits) {
    h ^= cu;
    h = (h * 0x01000193) & 0xFFFFFFFF;
  }
  return h;
}

String _hash8(String s) => _fnv1a32(s).toRadixString(16).padLeft(8, '0');

/// [text] 需空白折叠后传入（这里再折一次防御）。块序固定（断点续跑对齐
/// 依赖 blockId = photoId#b序号#内容hash8。2026-11-10 T23：id 拼入块
/// 文本 FNV-1a hash——OCR 重 derive 后文本变化 → id 变化 → 重嵌；旧
/// 纯序号 id 会让新文本被 doneBlockIds 误判已完成，向量与文本永久脱钩）。
List<TextBlock> planBlocks({
  required String photoId,
  required String text,
  required String dirName,
  required String fileName,
}) {
  final t = text.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).join(' ');
  final out = <TextBlock>[];
  var bi = 0;
  if (t.isNotEmpty) {
    final n = t.length <= ocrChunkChars
        ? 1
        : ((t.length / ocrChunkChars).ceil()).clamp(1, ocrMaxChunks);
    for (var i = 0; i < n; i++) {
      final start = i * ocrChunkChars;
      final end = (start + ocrChunkChars) > t.length ? t.length : start + ocrChunkChars;
      final seg = t.length <= ocrChunkChars ? t : t.substring(start, end);
      out.add(TextBlock(
          blockId: '$photoId#b${bi++}#${_hash8(seg)}',
          photoId: photoId,
          text: seg));
    }
  }
  // 文件名块（P0 动机：扫描件类型信号在文件名/目录名）。
  final stem = fileName.isNotEmpty ? fileName : dirName.split('/').last;
  if (stem.isNotEmpty && _hasCjk(stem)) {
    final nameText = '$dirName/$stem';
    out.add(TextBlock(
        blockId: '$photoId#name#${_hash8(nameText)}',
        photoId: photoId,
        text: nameText));
  }
  return out;
}
