import 'dart:convert';
import 'dart:io';
import 'tokenizer_assets.dart';

/// HuggingFace-compatible BPE tokenizer
class HfTokenizer {
  final TokenizerConfig config;
  final Map<String, int> _vocab;
  final Map<int, String> _vocabReverse;
  final Map<String, int> _addedTokens;
  final Map<int, String> _addedTokensReverse;
  final Map<String, int> _mergeRanks;

  // Byte-to-unicode mapping for GPT-2 style byte-level BPE
  static final Map<int, int> _byteToUnicode = _buildByteToUnicode();
  static final Map<int, int> _unicodeToByte = _buildUnicodeToByte();

  HfTokenizer._(this.config)
      : _vocab = config.vocab,
        _vocabReverse = {for (final e in config.vocab.entries) e.value: e.key},
        _addedTokens = {for (final t in config.addedTokens) t.content: t.id},
        _addedTokensReverse = {
          for (final t in config.addedTokens) t.id: t.content
        },
        _mergeRanks = _buildMergeRanks(config.merges);

  /// 词表大小（egg=262144 / LFM=64400——身份判别用）。
  int get vocabSize => _vocab.length;

  static Map<String, int> _buildMergeRanks(List<Merge> merges) {
    final ranks = <String, int>{};
    for (var i = 0; i < merges.length; i++) {
      final m = merges[i];
      // #387（重复 merge 对）：HuggingFace 语义是「先出现者优先」——rank 即
      // 合并优先级，重复对后写会覆盖前者的低 rank，把先定义（更高优先）的
      // 合并在 BPE 贪心时挤后。用 putIfAbsent 保留首见，与参考实现一致。
      ranks.putIfAbsent('${m.first} ${m.second}', () => i);
    }
    return ranks;
  }

  static Map<int, int> _buildByteToUnicode() {
    // GPT-2 byte-to-unicode mapping
    // Printable ASCII (33-126), extended ASCII (161-172, 174-255) map to themselves
    // All other bytes (0-32, 127-160, 173) map to 256+ in order
    final result = <int, int>{};
    final bs = <int>[];

    // Add printable ranges
    for (var i = 33; i <= 126; i++) {
      bs.add(i);
    }
    for (var i = 161; i <= 172; i++) {
      bs.add(i);
    }
    for (var i = 174; i <= 255; i++) {
      bs.add(i);
    }

    // These map to themselves
    for (final b in bs) {
      result[b] = b;
    }

    // Remaining bytes map to 256+
    var n = 0;
    for (var b = 0; b < 256; b++) {
      if (!bs.contains(b)) {
        result[b] = 256 + n;
        n++;
      }
    }

    return result;
  }

  static Map<int, int> _buildUnicodeToByte() {
    return {for (final e in _byteToUnicode.entries) e.value: e.key};
  }

  /// Load tokenizer from assets for a given model space
  static Future<HfTokenizer> fromAssets(String space) async {
    final jsonStr = await TokenizerAssets.loadTokenizerJson(space);
    final config = TokenizerAssets.parseTokenizerJson(jsonStr);
    return HfTokenizer._(config);
  }

  /// Load tokenizer from a file path (for device-local models)
  static Future<HfTokenizer> fromFile(String path) async {
    final jsonStr = await File(path).readAsString();
    final config = TokenizerAssets.parseTokenizerJson(jsonStr);
    return HfTokenizer._(config);
  }

  /// Create tokenizer from config (for testing)
  factory HfTokenizer.fromConfig(TokenizerConfig config) {
    return HfTokenizer._(config);
  }

  /// Encode text to token IDs
  List<int> encode(String text) {
    // Apply normalizer if present
    var normalized = text;
    if (config.normalizer != null) {
      normalized = _applyNormalizer(normalized, config.normalizer!);
    }

    // First, extract and separate special tokens
    final segments = _extractSpecialTokens(normalized);

    // Process each segment
    final allTokens = <String>[];
    for (final segment in segments) {
      if (segment.isSpecial) {
        // Special token - add directly
        allTokens.add(segment.text);
      } else {
        // Regular text - pre-tokenize and encode
        final preTokens = _preTokenize(segment.text);
        for (final pt in preTokens) {
          final tokens = _bpeEncode(pt);
          allTokens.addAll(tokens);
        }
      }
    }

    // Apply post-processor (adds BOS/EOS)
    final processedTokens = _applyPostProcessor(allTokens);

    // Convert tokens to IDs
    final ids = <int>[];
    for (final token in processedTokens) {
      if (_addedTokens.containsKey(token)) {
        ids.add(_addedTokens[token]!);
      } else if (_vocab.containsKey(token)) {
        ids.add(_vocab[token]!);
      } else if (config.byteFallback) {
        // Byte-fallback: encode unknown tokens as UTF-8 bytes
        final bytes = utf8.encode(token);
        var allBytesMapped = true;
        for (final b in bytes) {
          final byteToken = '<0x${b.toRadixString(16).padLeft(2, '0').toUpperCase()}>';
          final id = _vocab[byteToken];
          if (id != null) {
            ids.add(id);
          } else {
            allBytesMapped = false;
          }
        }
        // #88（OOV 部分映射）：byte 表单不齐时上面的循环只落了部分 id，
        // 半截 UTF-8 会被下游按另一段文本解码。补 unk 兜底使丢失可见。
        if (!allBytesMapped) _appendUnk(ids);
      } else {
        // #88（OOV 静默丢弃）：旧代码只查 `_vocab[unkToken]`，而 unk 常以
        // added token 形式存在（不在 vocab 里），于是每个 OOV token 都无痕
        // 消失、id 流与原文脱钩。此处改走 _appendUnk 双查找兜底。
        _appendUnk(ids);
      }
    }

    return ids;
  }

  /// 追加 unk id 兜底（#88）：先查 vocab、再查 added token——unk 常以后者
  /// 形式声明。两者都没有时无从兜底，保持原行为（不发明 id）。
  void _appendUnk(List<int> ids) {
    final unk = config.unkToken;
    if (unk == null) return;
    final id = _vocab[unk] ?? _addedTokens[unk];
    if (id != null) ids.add(id);
  }

  /// Extract special tokens from text, returning segments marked as special or regular
  List<_TextSegment> _extractSpecialTokens(String text) {
    final segments = <_TextSegment>[];
    var remaining = text;

    while (remaining.isNotEmpty) {
      // Find the earliest special token
      _SpecialTokenMatch? earliest;
      for (final token in _addedTokens.keys) {
        final idx = remaining.indexOf(token);
        if (idx != -1 && (earliest == null || idx < earliest.position)) {
          earliest = _SpecialTokenMatch(token, idx);
        }
      }

      if (earliest == null) {
        // No more special tokens, add the rest as regular text
        segments.add(_TextSegment(remaining, false));
        break;
      }

      // Add text before the special token
      if (earliest.position > 0) {
        segments.add(_TextSegment(remaining.substring(0, earliest.position), false));
      }

      // Add the special token
      segments.add(_TextSegment(earliest.token, true));

      // Continue with text after the special token
      remaining = remaining.substring(earliest.position + earliest.token.length);
    }

    return segments;
  }

  /// Decode token IDs to text
  String decode(List<int> ids) {
    // Skip BOS/EOS added by post-processor
    var startIdx = 0;
    var endIdx = ids.length;

    // #388（按内容修剪）：旧实现只看首/末 token 的字面量是不是 '<bos>'/
    // '<|startoftext|>'/'<eos>'，而用户输入里同样会出现这些字面量
    // （_extractSpecialTokens 会把 added token 原样当特殊段编码）。
    // 后处理器没插 EOS 的配置（LFM）下，用户文本结尾的 <eos> 会被当成
    // 结构标记剥掉，decode(encode(t)) 与 t 不再一致。此处改为只在
    // 后处理器**确实会插入**该特殊 token 时才修剪。
    final structural = _postProcessorSpecialTokens();

    if (ids.isNotEmpty) {
      // Check if first token is BOS/startoftext
      final firstId = ids.first;
      if (_addedTokensReverse.containsKey(firstId)) {
        final firstToken = _addedTokensReverse[firstId]!;
        // Skip BOS tokens added by post-processor
        if (structural.contains(firstToken)) {
          startIdx = 1;
        }
      }

      // Check if last token is EOS (only for tokenizers that add EOS)
      // Egg adds <eos> at end, LFM does not
      if (ids.length > startIdx) {
        final lastId = ids.last;
        if (_addedTokensReverse.containsKey(lastId)) {
          final lastToken = _addedTokensReverse[lastId]!;
          // Only skip if it's exactly <eos> (not endoftext which is user input)
          if (lastToken == '<eos>' && structural.contains(lastToken)) {
            endIdx = ids.length - 1;
          }
        }
      }
    }

    final tokens = <String>[];
    for (var i = startIdx; i < endIdx; i++) {
      final id = ids[i];
      if (_addedTokensReverse.containsKey(id)) {
        tokens.add(_addedTokensReverse[id]!);
      } else if (_vocabReverse.containsKey(id)) {
        tokens.add(_vocabReverse[id]!);
      }
    }

    // Handle byte-fallback tokens before joining
    final processedTokens = _handleByteFallbackTokens(tokens);
    var text = processedTokens.join('');

    // Apply decoder if present
    if (config.decoder != null) {
      text = _applyDecoder(text, config.decoder!);
    }

    return text;
  }

  /// Handle consecutive byte-fallback tokens (<0xNN>) by decoding them as UTF-8
  List<String> _handleByteFallbackTokens(List<String> tokens) {
    if (!config.byteFallback) return tokens;

    final result = <String>[];
    final byteBuffer = <int>[];

    for (final token in tokens) {
      // Check if this is a byte-fallback token <0xNN>
      final byteMatch = _parseByteToken(token);
      if (byteMatch != null) {
        // Accumulate byte
        byteBuffer.add(byteMatch);
      } else {
        // Not a byte token - flush accumulated bytes first
        if (byteBuffer.isNotEmpty) {
          result.add(utf8.decode(byteBuffer, allowMalformed: true));
          byteBuffer.clear();
        }
        result.add(token);
      }
    }

    // Flush any remaining bytes
    if (byteBuffer.isNotEmpty) {
      result.add(utf8.decode(byteBuffer, allowMalformed: true));
    }

    return result;
  }

  /// Parse a byte-fallback token <0xNN> and return the byte value, or null if not a byte token
  int? _parseByteToken(String token) {
    if (token.length == 6 && token.startsWith('<0x') && token.endsWith('>')) {
      final hexStr = token.substring(3, 5);
      return int.tryParse(hexStr, radix: 16);
    }
    return null;
  }

  String _applyNormalizer(String text, Normalizer norm) {
    if (norm.type == 'Replace') {
      if (norm.pattern != null && norm.content != null) {
        return text.replaceAll(norm.pattern!, norm.content!);
      }
    }
    return text;
  }

  List<String> _preTokenize(String text) {
    if (config.preTokenizer == null) {
      return [text];
    }

    return _applyPreTokenizer(text, config.preTokenizer!);
  }

  List<String> _applyPreTokenizer(String text, PreTokenizer pt) {
    if (pt.type == 'Sequence' && pt.pretokenizers != null) {
      var tokens = [text];
      for (final sub in pt.pretokenizers!) {
        tokens = tokens.expand((t) => _applyPreTokenizer(t, sub)).toList();
      }
      return tokens;
    }

    if (pt.type == 'Split') {
      return _splitPreTokenize(text, pt);
    }

    return [text];
  }

  List<String> _splitPreTokenize(String text, PreTokenizer pt) {
    // For EmbeddingGemma: Split on spaces, MergedWithPrevious
    if (pt.pattern != null && pt.pattern!['String'] == ' ') {
      final parts = text.split(' ');
      final result = <String>[];
      for (var i = 0; i < parts.length; i++) {
        if (i > 0) result.add(' ');
        if (parts[i].isNotEmpty) result.add(parts[i]);
      }
      return result.where((s) => s.isNotEmpty).toList();
    }
    return [text];
  }

  List<String> _bpeEncode(String token) {
    // Check if we should use byte-level encoding by looking for ByteLevel in pre-tokenizer
    final useByteLevel = _hasByteLevelPreTokenizer();

    List<String> symbols;

    if (useByteLevel) {
      // LFM: byte-level encoding
      // 每个字节映射到单个 BMP code unit（33..323），split('') 安全。
      symbols = _toByteLevel(token).split('');
    } else {
      // EmbeddingGemma: use characters directly
      // #222：旧代码 `token.split('')` 按 UTF-16 code unit 切分，非 BMP
      // 字符（emoji、CJK 扩展 B 区）被拆成两个孤立代理项，各自查词表
      // 必然 miss，byteFallback 下再各自编码成 U+FFFD——一个字符变两次
      // 替换符。按 Unicode 标量（runes）切分才与参考实现一致。
      symbols = [for (final r in token.runes) String.fromCharCode(r)];
    }

    if (symbols.isEmpty) return [];

    // Apply BPE merges
    while (symbols.length >= 2) {
      // Find the pair with the lowest rank
      var minRank = -1;
      var minIdx = -1;

      for (var i = 0; i < symbols.length - 1; i++) {
        final pair = '${symbols[i]} ${symbols[i + 1]}';
        final rank = _mergeRanks[pair];
        if (rank != null && (minRank == -1 || rank < minRank)) {
          minRank = rank;
          minIdx = i;
        }
      }

      if (minIdx == -1) break; // No more merges possible

      // Merge the pair
      final merged = '${symbols[minIdx]}${symbols[minIdx + 1]}';
      symbols = [
        ...symbols.sublist(0, minIdx),
        merged,
        ...symbols.sublist(minIdx + 2),
      ];
    }

    return symbols;
  }

  bool _hasByteLevelPreTokenizer() {
    if (config.preTokenizer == null) return false;

    bool checkPreTokenizer(PreTokenizer pt) {
      if (pt.type == 'ByteLevel') return true;
      if (pt.type == 'Sequence' && pt.pretokenizers != null) {
        return pt.pretokenizers!.any(checkPreTokenizer);
      }
      return false;
    }

    return checkPreTokenizer(config.preTokenizer!);
  }

  String _toByteLevel(String text) {
    // Convert UTF-8 string to byte-level representation
    final bytes = utf8.encode(text);
    final result = StringBuffer();
    for (final b in bytes) {
      result.writeCharCode(_byteToUnicode[b]!);
    }
    return result.toString();
  }

  List<String> _applyPostProcessor(List<String> tokens) {
    if (config.postProcessor == null) return tokens;

    final pp = config.postProcessor!;

    if (pp.type == 'TemplateProcessing') {
      return _expandTemplateProcessing(tokens, pp);
    }

    if (pp.type == 'Sequence' && pp.processors != null) {
      var result = tokens;
      for (final sub in pp.processors!) {
        result = _applyPostProcessorToSingle(result, sub);
      }
      return result;
    }

    return tokens;
  }

  List<String> _applyPostProcessorToSingle(
      List<String> tokens, PostProcessor pp) {
    if (pp.type == 'TemplateProcessing') {
      return _expandTemplateProcessing(tokens, pp);
    }

    if (pp.type == 'ByteLevel') {
      // ByteLevel post-processor handles offset trimming for special tokens
      // It doesn't add space prefixes to regular tokens
      // The add_prefix_space parameter here is different from the pre-tokenizer
      return tokens;
    }

    return tokens;
  }

  /// TemplateProcessing 展开：SpecialToken 项插入字面 token，Sequence 项
  /// 原样展开 tokens；无 single 模板时原样返回（与旧内联分支等价）。
  List<String> _expandTemplateProcessing(List<String> tokens, PostProcessor pp) {
    final single = pp.single;
    if (single == null) return tokens;
    final result = <String>[];
    for (final item in single) {
      if (item['SpecialToken'] != null) {
        final token = (item['SpecialToken'] as Map<String, dynamic>)['id'] as String;
        result.add(token);
      } else if (item['Sequence'] != null) {
        result.addAll(tokens);
      }
    }
    return result;
  }

  /// 后处理器会插入的结构性特殊 token 字面量集合（#388）。
  ///
  /// 只收集 `TemplateProcessing` 的 `SpecialToken` 项——`Sequence` 处理器
  /// 递归展开；其他类型（ByteLevel 等）不插特殊 token，自然为空集。
  /// 空集意味着「不修剪」：宁可把结构 token 留在文本里，也不剥用户内容。
  Set<String> _postProcessorSpecialTokens() {
    final out = <String>{};
    void walk(PostProcessor pp) {
      final single = pp.single;
      if (single != null) {
        for (final item in single) {
          final st = item['SpecialToken'];
          if (st is Map && st['id'] is String) {
            out.add(st['id'] as String);
          }
        }
      }
      final subs = pp.processors;
      if (subs != null) {
        for (final sub in subs) {
          walk(sub);
        }
      }
    }

    final pp = config.postProcessor;
    if (pp != null) walk(pp);
    return out;
  }

  String _applyDecoder(String text, Decoder decoder) {
    if (decoder.type == 'Sequence' && decoder.decoders != null) {
      var result = text;
      for (final sub in decoder.decoders!) {
        result = _applyDecoder(result, sub);
      }
      return result;
    }

    if (decoder.type == 'Replace') {
      // For EmbeddingGemma: replace ▁ with space
      return text.replaceAll('▁', ' ');
    }

    if (decoder.type == 'ByteLevel') {
      // For LFM: convert byte-level back to UTF-8
      return _fromByteLevel(text);
    }

    return text;
  }

  String _fromByteLevel(String text) {
    // Convert byte-level representation back to UTF-8
    final bytes = <int>[];
    for (var i = 0; i < text.length; i++) {
      final codeUnit = text.codeUnitAt(i);
      if (_unicodeToByte.containsKey(codeUnit)) {
        bytes.add(_unicodeToByte[codeUnit]!);
      }
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

}

class _TextSegment {
  final String text;
  final bool isSpecial;

  _TextSegment(this.text, this.isSpecial);
}

class _SpecialTokenMatch {
  final String token;
  final int position;

  _SpecialTokenMatch(this.token, this.position);
}
