// c2f-tokenizer-main（2026-11-13）：行 #88/#222/#387/#388 的行为锁。
//
// 四行都在 BPE 分词器的边界语义上，且都只在「装配不完美」的配置里显形
// （重复 merge 对、非 BMP 字符、unk 不在 vocab、用户文本含特殊 token 字面量）。
// 用最小合成配置构造，不依赖真实 32MB 词表。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/features/local_mode/tokenizer/hf_tokenizer.dart';
import 'package:juyue_album/features/local_mode/tokenizer/tokenizer_assets.dart';

/// 造一个最小 BPE 配置：vocab 可自定义，addedTokens 走 [added]。
TokenizerConfig _cfg({
  required Map<String, int> vocab,
  List<AddedToken> added = const [],
  List<Merge> merges = const [],
  String? unkToken,
  bool byteFallback = false,
  PostProcessor? postProcessor,
  PreTokenizer? preTokenizer,
}) {
  return TokenizerConfig(
    type: 'BPE',
    vocab: vocab,
    merges: merges,
    addedTokens: added,
    unkToken: unkToken,
    fuseUnk: false,
    byteFallback: byteFallback,
    postProcessor: postProcessor,
    preTokenizer: preTokenizer,
  );
}

PostProcessor _template(List<String> specialIds) {
  return PostProcessor(
    type: 'TemplateProcessing',
    single: [
      for (final id in specialIds) {'SpecialToken': {'id': id, 'type_id': 0}},
      {'Sequence': {'id': 'A', 'type_id': 0}},
    ],
  );
}

void main() {
  group('#387 重复 merge 对保留首见 rank', () {
    // 同一对出现两次：首见 rank=0，重复项若覆盖会变成 rank=1。
    // 另有一对 rank=1 的竞争者——只有保住 rank=0 时才会优先合并 "ab"。
    final tok = HfTokenizer.fromConfig(_cfg(
      vocab: {'a': 0, 'b': 1, 'c': 2, 'ab': 3, 'bc': 4},
      merges: [
        Merge('a', 'b'), // rank 0（权威）
        Merge('b', 'c'), // rank 1
        Merge('a', 'b'), // rank 2（重复项，旧实现会覆盖成 rank 2）
      ],
    ));

    test('重复对被覆盖时 "abc" 会先合并 bc；修正后先合并 ab', () {
      // rank0="a b" 优先 → "ab" 落地，剩 ["ab","c"]，无 "ab c" merge → 停在 ab。
      // 若重复项把 "a b" 挤到 rank2，则 "b c"(rank1) 先合 → ["a","bc"]。
      expect(tok.encode('abc'), equals([3, 2]),
          reason: '重复 merge 对不得篡改首见 rank');
    });
  });

  group('#222 非 BMP 字符按 Unicode 标量切分', () {
    final vocab = <String, int>{
      '<0x00>': 0,
      '<0x9F>': 1,
      '<0x98>': 2,
      '<0x80>': 3,
    };
    // 补齐全部 byte token，避免 byteFallback 分支因缺项引入干扰。
    for (var b = 0; b < 256; b++) {
      vocab.putIfAbsent(
          '<0x${b.toRadixString(16).padLeft(2, '0').toUpperCase()}>', () => 100 + b);
    }
    final tok = HfTokenizer.fromConfig(
        _cfg(vocab: vocab, unkToken: '<unk>', byteFallback: true));

    test('emoji（代理对）编码出的 UTF-8 字节完整且可逆', () {
      const emoji = '😀'; // U+1F600，UTF-16 是两个代理项
      final ids = tok.encode(emoji);
      // 期望恰好 4 个 byte token（F0 9F 98 80），不是拆成两个代理项各走一遍。
      final decoded = tok.decode(ids);
      expect(decoded, equals(emoji),
          reason: '非 BMP 字符必须整体往返，不得被拆成两个替换符');
    });

    test('BMP 字符不受影响（回归）', () {
      const cjk = '中';
      expect(tok.decode(tok.encode(cjk)), equals(cjk));
    });
  });

  group('#88 OOV 不再无痕消失', () {
    test('unk 声明在 addedTokens（不在 vocab）时仍能兜底', () {
      // 旧代码只查 _vocab[unkToken]，于是这类配置下每个 OOV token 都被丢弃。
      final tok = HfTokenizer.fromConfig(_cfg(
        vocab: {'a': 0},
        added: [AddedToken(id: 7, content: '<unk>', special: true)],
        unkToken: '<unk>',
      ));
      // byteFallback 关闭时 _bpeEncode 按 Unicode 标量切分，"zz" 产生两个
      // OOV symbol，各自落一次 unk（不是整段一个 token）。
      expect(tok.encode('zz'), equals([7, 7]),
          reason: 'OOV token 必须落 unk id，不得静默丢弃成空列表');
    });

    test('无 unk 可用时保持原行为（不发明 id）', () {
      final tok = HfTokenizer.fromConfig(_cfg(vocab: {'a': 0}));
      expect(tok.encode('zz'), isEmpty,
          reason: '没有 unk 就无从兜底，此时不应凭空产出 id');
    });

    test('byteFallback 缺部分 byte 表单时补 unk', () {
      // 只给 0x61（'a'）一个 byte token，其余缺失。
      final tok = HfTokenizer.fromConfig(_cfg(
        vocab: {'<0x61>': 5, '<unk>': 9},
        unkToken: '<unk>',
        byteFallback: true,
      ));
      // "a" 全命中；"中" 的 3 个字节全缺 → 应补一个 unk。
      expect(tok.encode('中'), equals([9]),
          reason: 'byte 表不齐时必须留 unk 痕迹');
    });
  });

  group('#388 BOS/EOS 只在后处理器确实插入时修剪', () {
    // 正文 'x' 必须在词表里，否则 encode 出的中段是无 id 的 OOV，
    // decode 只能还原结构标记被剥后的空串。
    final bosEosVocab = {'<bos>': 0, '<eos>': 1, 'x': 2};
    final added = [
      AddedToken(id: 0, content: '<bos>', special: true),
      AddedToken(id: 1, content: '<eos>', special: true),
    ];

    test('后处理器不插 EOS 时，用户文本里的 <eos> 不被剥掉', () {
      // 只插 BOS 的模板：EOS 不在结构集合里。
      final tok = HfTokenizer.fromConfig(_cfg(
        vocab: bosEosVocab,
        added: added,
        postProcessor: _template(['<bos>']),
      ));
      final ids = tok.encode('<bos>x<eos>');
      // 结构 BOS 被剥，但用户文本里的 <eos> 必须留着 → decode 末尾是 <eos>。
      expect(tok.decode(ids), endsWith('<eos>'),
          reason: '用户文本中的 <eos> 字面量不得被当成结构标记剥掉');
    });

    test('后处理器确实插 EOS 时仍正常修剪（回归）', () {
      final tok = HfTokenizer.fromConfig(_cfg(
        vocab: bosEosVocab,
        added: added,
        postProcessor: PostProcessor(
          type: 'TemplateProcessing',
          single: [
            {'SpecialToken': {'id': '<bos>', 'type_id': 0}},
            {'Sequence': {'id': 'A', 'type_id': 0}},
            {'SpecialToken': {'id': '<eos>', 'type_id': 0}},
          ],
        ),
      ));
      final ids = tok.encode('x');
      expect(ids.first, equals(0), reason: 'BOS 应被插入');
      expect(ids.last, equals(1), reason: 'EOS 应被插入');
      expect(tok.decode(ids), equals('x'),
          reason: '结构 BOS/EOS 必须被剥，只留正文');
    });
  });
}
