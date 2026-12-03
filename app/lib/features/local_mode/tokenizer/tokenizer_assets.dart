import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../local_model_paths.dart';

/// Loads tokenizer.json files from device storage.
///
/// 本地模式专用，文件位于 `files/models/egg2/tokenizer.json`。
class TokenizerAssets {
  /// Load tokenizer.json for the active space from device storage.
  static Future<String> loadTokenizerJson(String space) async {
    final dir = await getApplicationSupportDirectory();
    final tokenizerFile = File('${dir.path}/models/$space/tokenizer.json');

    if (!tokenizerFile.existsSync()) {
      requireLocalModelFiles(
          const ['tokenizer.json'], dirPath: dir.path, space: space);
    }

    return await tokenizerFile.readAsString();
  }

  /// Parse tokenizer.json into structured data
  static TokenizerConfig parseTokenizerJson(String jsonStr) {
    final json = jsonDecode(jsonStr) as Map<String, dynamic>;

    final model = json['model'] as Map<String, dynamic>;
    final vocab = (model['vocab'] as Map<String, dynamic>).map(
      (k, v) => MapEntry(k, v as int),
    );

    final mergesList = model['merges'] as List<dynamic>;
    final merges = mergesList
        .map((m) => (m as List<dynamic>).cast<String>())
        .map((pair) => Merge(pair[0], pair[1]))
        .toList();

    final addedTokens = (json['added_tokens'] as List<dynamic>?)
            ?.map((t) => AddedToken.fromJson(t as Map<String, dynamic>))
            .toList() ??
        [];

    final normalizer = json['normalizer'] != null
        ? Normalizer.fromJson(json['normalizer'] as Map<String, dynamic>)
        : null;

    final preTokenizer = json['pre_tokenizer'] != null
        ? PreTokenizer.fromJson(json['pre_tokenizer'] as Map<String, dynamic>)
        : null;

    final decoder = json['decoder'] != null
        ? Decoder.fromJson(json['decoder'] as Map<String, dynamic>)
        : null;

    final postProcessor = json['post_processor'] != null
        ? PostProcessor.fromJson(json['post_processor'] as Map<String, dynamic>)
        : null;

    return TokenizerConfig(
      type: model['type'] as String,
      vocab: vocab,
      merges: merges,
      addedTokens: addedTokens,
      unkToken: model['unk_token'] as String?,
      fuseUnk: model['fuse_unk'] as bool? ?? false,
      byteFallback: model['byte_fallback'] as bool? ?? false,
      normalizer: normalizer,
      preTokenizer: preTokenizer,
      decoder: decoder,
      postProcessor: postProcessor,
    );
  }
}

class TokenizerConfig {
  final String type;
  final Map<String, int> vocab;
  final List<Merge> merges;
  final List<AddedToken> addedTokens;
  final String? unkToken;
  final bool fuseUnk;
  final bool byteFallback;
  final Normalizer? normalizer;
  final PreTokenizer? preTokenizer;
  final Decoder? decoder;
  final PostProcessor? postProcessor;

  TokenizerConfig({
    required this.type,
    required this.vocab,
    required this.merges,
    required this.addedTokens,
    this.unkToken,
    required this.fuseUnk,
    required this.byteFallback,
    this.normalizer,
    this.preTokenizer,
    this.decoder,
    this.postProcessor,
  });
}

class Merge {
  final String first;
  final String second;
  Merge(this.first, this.second);
}

class AddedToken {
  final int id;
  final String content;
  final bool special;

  AddedToken({required this.id, required this.content, required this.special});

  factory AddedToken.fromJson(Map<String, dynamic> json) {
    return AddedToken(
      id: json['id'] as int,
      content: json['content'] as String,
      special: json['special'] as bool? ?? false,
    );
  }
}

class Normalizer {
  final String type;
  final String? pattern;
  final String? content;

  Normalizer({required this.type, this.pattern, this.content});

  factory Normalizer.fromJson(Map<String, dynamic> json) {
    return Normalizer(
      type: json['type'] as String,
      pattern: (json['pattern'] as Map<String, dynamic>?)?['String'] as String?,
      content: json['content'] as String?,
    );
  }
}

class PreTokenizer {
  final String type;
  final List<PreTokenizer>? pretokenizers;
  final Map<String, dynamic>? pattern;
  final String? behavior;

  PreTokenizer({
    required this.type,
    this.pretokenizers,
    this.pattern,
    this.behavior,
  });

  factory PreTokenizer.fromJson(Map<String, dynamic> json) {
    final pretokenizers = json['pretokenizers'] as List<dynamic>?;
    return PreTokenizer(
      type: json['type'] as String,
      pretokenizers: pretokenizers
          ?.map((p) => PreTokenizer.fromJson(p as Map<String, dynamic>))
          .toList(),
      pattern: json['pattern'] as Map<String, dynamic>?,
      behavior: json['behavior'] as String?,
    );
  }
}

class Decoder {
  final String type;
  final List<Decoder>? decoders;
  final bool? addPrefixSpace;
  final bool? trimOffsets;
  final bool? useRegex;

  Decoder({
    required this.type,
    this.decoders,
    this.addPrefixSpace,
    this.trimOffsets,
    this.useRegex,
  });

  factory Decoder.fromJson(Map<String, dynamic> json) {
    final decoders = json['decoders'] as List<dynamic>?;
    return Decoder(
      type: json['type'] as String,
      decoders: decoders
          ?.map((d) => Decoder.fromJson(d as Map<String, dynamic>))
          .toList(),
      addPrefixSpace: json['add_prefix_space'] as bool?,
      trimOffsets: json['trim_offsets'] as bool?,
      useRegex: json['use_regex'] as bool?,
    );
  }
}

class PostProcessor {
  final String type;
  final List<Map<String, dynamic>>? single;
  final List<Map<String, dynamic>>? pair;
  final List<PostProcessor>? processors;
  final bool? addPrefixSpace;

  PostProcessor({
    required this.type,
    this.single,
    this.pair,
    this.processors,
    this.addPrefixSpace,
  });

  factory PostProcessor.fromJson(Map<String, dynamic> json) {
    final processors = json['processors'] as List<dynamic>?;
    return PostProcessor(
      type: json['type'] as String,
      single: (json['single'] as List<dynamic>?)
          ?.map((s) => Map<String, dynamic>.from(s as Map))
          .toList(),
      pair: (json['pair'] as List<dynamic>?)
          ?.map((p) => Map<String, dynamic>.from(p as Map))
          .toList(),
      processors: processors
          ?.map((p) => PostProcessor.fromJson(p as Map<String, dynamic>))
          .toList(),
      addPrefixSpace: json['add_prefix_space'] as bool?,
    );
  }
}
