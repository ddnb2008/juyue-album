import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/data/llm/agent_client.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';

void main() {
  test('五类条目 round-trip（T23）', () {
    final list = <ChatEntry>[
      UserBubble('有几张照片'),
      AssistantBubble('库里有 2 张'),
      StatusPill('完成'),
      ImagesRow(['p1', 'p2']),
      ConfirmCard(
          CleanupProposal(['p1', 'p2'], '近重复', id: 'abc-2'),
          CardPhase.executed),
    ];
    final j = jsonEncode([for (final e in list) e.toJson()]);
    final back = [
      for (final raw in jsonDecode(j) as List)
        chatEntryFromJson(raw as Map<String, dynamic>)
    ];
    expect(back, hasLength(5));
    expect(back[0], isA<UserBubble>());
    expect((back[0]! as UserBubble).text, '有几张照片');
    expect((back[1]! as AssistantBubble).text, '库里有 2 张');
    expect((back[2]! as StatusPill).label, '完成');
    expect((back[3]! as ImagesRow).photoIds, ['p1', 'p2']);
    final card = back[4]! as ConfirmCard;
    expect(card.proposal.id, 'abc-2');
    expect(card.proposal.photoIds, ['p1', 'p2']);
    expect(card.proposal.reason, '近重复');
    expect(card.phase, CardPhase.executed);
  });

  test('B2-2：UserBubble refNonce 的 rn 往返 + 旧 blob 无键→null', () {
    final bubble = UserBubble('有几张照片', refNonce: 'SYNTH-REF-n1');
    final j = jsonDecode(jsonEncode(bubble.toJson())) as Map<String, dynamic>;
    expect(j['rn'], 'SYNTH-REF-n1');
    final back = chatEntryFromJson(j)! as UserBubble;
    expect(back.text, '有几张照片');
    expect(back.refNonce, 'SYNTH-REF-n1');
    final old = chatEntryFromJson({'t': 'u', 'text': '有几张照片'})! as UserBubble;
    expect(old.refNonce, isNull);
  });

  test('未知类型/残缺条目返回 null 不炸（前向兼容）', () {
    expect(chatEntryFromJson({'t': 'future_thing'}), isNull);
    expect(chatEntryFromJson({'t': 'c'}), isNull); // 缺 proposal 字段
    expect(chatEntryFromJson({'t': 'c', 'proposal': null}), isNull);
  });

  test('相位 round-trip', () {
    for (final ph in CardPhase.values) {
      final e = ConfirmCard(CleanupProposal(['p1'], 'r'), ph);
      final back =
          chatEntryFromJson(e.toJson())! as ConfirmCard;
      expect(back.phase, ph);
    }
    // A2-2：failed 相位显式往返（含选中子集，故障卡不丢用户勾选）。
    final failed = ConfirmCard(
        CleanupProposal(['p1', 'p2'], 'r', id: 'failed-card'),
        CardPhase.failed,
        selIds: ['p1']);
    final back = chatEntryFromJson(
        jsonDecode(jsonEncode(failed.toJson())) as Map<String, dynamic>)!
        as ConfirmCard;
    expect(back.phase, CardPhase.failed);
    expect(back.selIds, ['p1']);
    // A3-4：closed 相位显式往返（含 ex，恢复态撤销入口消失但集合不丢）。
    final closed = ConfirmCard(
        CleanupProposal(['p1', 'p2'], 'r', id: 'closed-card'),
        CardPhase.closed,
        executedIds: ['p2']);
    final backClosed = chatEntryFromJson(
        jsonDecode(jsonEncode(closed.toJson())) as Map<String, dynamic>)!
        as ConfirmCard;
    expect(backClosed.phase, CardPhase.closed);
    expect(backClosed.executedIds, ['p2']);
  });

  test('ConfirmCard sel/ex 前向兼容 roundtrip', () {
    final card = ConfirmCard(
        CleanupProposal(['p1', 'p2'], '重复', id: 'c1'), CardPhase.executed,
        selIds: ['p1'], executedIds: ['p1']);
    final back = chatEntryFromJson(
        jsonDecode(jsonEncode(card.toJson())) as Map<String, dynamic>);
    expect(back, isA<ConfirmCard>());
    final c = back as ConfirmCard;
    expect(c.selIds, ['p1']);
    expect(c.executedIds, ['p1']);
    expect(c.phase, CardPhase.executed);
  });

  test('A3-1：executed 卡的 ex 经 jsonEncode/解码仍保留（撤销集合同源）', () {
    final card = ConfirmCard(
        CleanupProposal(['p1', 'p2'], '重复', id: 'ex-source'),
        CardPhase.executed,
        executedIds: ['p1']);
    final json = jsonDecode(jsonEncode(card.toJson())) as Map<String, dynamic>;
    expect(json['ex'], ['p1']);
    final back = chatEntryFromJson(json) as ConfirmCard;
    expect(back.phase, CardPhase.executed);
    expect(back.executedIds, ['p1']);
  });

  test('D6-F2：ignored 卡已缩 selIds 经 toJson/fromJson 往返保留', () {
    final card = ConfirmCard(
        CleanupProposal(['SYNTH-X', 'SYNTH-Y', 'SYNTH-Z'], 'synthetic',
            id: 'synth-codec'),
        CardPhase.ignored,
        selIds: ['SYNTH-X']);
    final json = jsonDecode(jsonEncode(card.toJson())) as Map<String, dynamic>;
    expect(json['sel'], ['SYNTH-X']);
    final back = chatEntryFromJson(json) as ConfirmCard;
    expect(back.phase, CardPhase.ignored);
    expect(back.selIds, ['SYNTH-X']);
  });

  test('D6-F2：无 sel 的卡往返后仍为 null（回归）', () {
    final card = ConfirmCard(
        CleanupProposal(['SYNTH-X'], 'synthetic', id: 'synth-codec-null'),
        CardPhase.ignored);
    final back = chatEntryFromJson(
        jsonDecode(jsonEncode(card.toJson())) as Map<String, dynamic>)
        as ConfirmCard;
    expect(back.selIds, isNull);
  });

  test('旧 blob 无 sel/ex 键 → 两字段 null（前向兼容）', () {
    final j = {
      't': 'c',
      'proposal': {
        'id': 'c1',
        'photo_ids': ['p1'],
        'reason': '重复'
      },
      'phase': 'pending',
    };
    final c = chatEntryFromJson(j) as ConfirmCard;
    expect(c.selIds, isNull);
    expect(c.executedIds, isNull);
  });

  test('StatusPill st/el roundtrip + 旧 blob 无键→null', () {
    final p = StatusPill('正在筛选…', step: 2, elapsedSec: 12);
    final back = chatEntryFromJson(
        jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
    expect((back as StatusPill).step, 2);
    expect(back.elapsedSec, 12);
    final old = chatEntryFromJson({'t': 's', 'label': '完成'}) as StatusPill;
    expect(old.step, isNull);
    expect(old.elapsedSec, isNull);
  });

  test('ShareCard sh roundtrip + 残缺 sh 不炸（B3 U1）', () {
    final card = ShareCard(
        ShareProposal(id: 's1', photoIds: ['p1', 'p2'], mode: 'original'),
        CardPhase.executed,
        thumbFallback: 1,
        skipped: 2);
    final back = chatEntryFromJson(
        jsonDecode(jsonEncode(card.toJson())) as Map<String, dynamic>);
    expect(back, isA<ShareCard>());
    final c = back as ShareCard;
    expect(c.proposal.id, 's1');
    expect(c.proposal.photoIds, ['p1', 'p2']);
    expect(c.proposal.mode, 'original');
    expect(c.thumbFallback, 1);
    expect(c.skipped, 2);
    expect(c.phase, CardPhase.executed);
    // 旧 blob 前向兼容：残缺/未知相位不炸
    expect(chatEntryFromJson({'t': 'sh'}), isNull);
    expect(chatEntryFromJson({'t': 'sh', 'ids': ['p1'], 'ph': 'future'}), isNull);
  });

  test('OrganizeCard o roundtrip + 旧 blob 无 o 类型不炸', () {
    final card = OrganizeCard(
        OrganizeProposal(
            id: 'o1', action: 'merge', summary: '将把「赶海」合并入「海边」',
            targetCid: 'c1', targetName: '海边',
            sources: [('c2', '赶海')]),
        CardPhase.pending);
    final back = chatEntryFromJson(
        jsonDecode(jsonEncode(card.toJson())) as Map<String, dynamic>);
    final c = back as OrganizeCard;
    expect(c.proposal.action, 'merge');
    expect(c.proposal.sources.first.$1, 'c2');
    expect(c.phase, CardPhase.pending);
    // 旧 blob（无 o）正常解析既有类型
    expect(chatEntryFromJson({'t': 's', 'label': '完成'}), isA<StatusPill>());
  });

  test('OrganizeCard rename 撤销快照 roundtrip', () {
    final card = OrganizeCard(
        OrganizeProposal(
            id: 'o2', action: 'rename', summary: '改名',
            targetCid: 'c1', oldName: '海边', newName: '青岛海边'),
        CardPhase.executed);
    final back = chatEntryFromJson(
        jsonDecode(jsonEncode(card.toJson())) as Map<String, dynamic>) as OrganizeCard;
    expect(back.proposal.oldName, '海边');
  });

  test('B3-5：OrganizeCard osrc 往返 + 旧 blob 缺键 → null', () {
    final card = OrganizeCard(
        OrganizeProposal(
            id: 'o-src', action: 'rename', summary: '改名',
            targetCid: 'c1', oldName: '海边', newName: '青岛海边',
            oldNameSrc: 'user'),
        CardPhase.executed);
    final json = jsonDecode(jsonEncode(card.toJson())) as Map<String, dynamic>;
    expect(json['osrc'], 'user');
    final back = chatEntryFromJson(json)! as OrganizeCard;
    expect(back.proposal.oldNameSrc, 'user');
    // 旧 blob 缺 osrc 键：保持 null，撤销按 auto 处理。
    final legacy = Map<String, dynamic>.from(json)..remove('osrc');
    expect((chatEntryFromJson(legacy)! as OrganizeCard).proposal.oldNameSrc,
        isNull);
    // 新卡未带来源时不写键。
    final noSrc = OrganizeCard(
        OrganizeProposal(id: 'o-no-src', action: 'rename', summary: '改名'),
        CardPhase.pending);
    expect(noSrc.toJson().containsKey('osrc'), isFalse);
  });

  test('S5 OrganizeCard aid 往返 + 旧 blob 缺键 → null', () {
    final card = OrganizeCard(
        OrganizeProposal(
            id: 'o-aid', action: 'delete_album', summary: '删册',
            targetName: 'A', splitPhotoIds: ['p1'], albumId: 'al-1'),
        CardPhase.pending);
    final json = jsonDecode(jsonEncode(card.toJson())) as Map<String, dynamic>;
    expect(json['aid'], 'al-1');
    final back = chatEntryFromJson(json)! as OrganizeCard;
    expect(back.proposal.albumId, 'al-1');
    // 旧 blob 缺 aid 键：null=旧卡（执行时转 ignored 提示重新生成）。
    final legacy = Map<String, dynamic>.from(json)..remove('aid');
    expect((chatEntryFromJson(legacy)! as OrganizeCard).proposal.albumId, isNull);
    // 其它动作未钉相册时不写键。
    final noAid = OrganizeCard(
        OrganizeProposal(id: 'o-no-aid', action: 'rename', summary: '改名'),
        CardPhase.pending);
    expect(noAid.toJson().containsKey('aid'), isFalse);
  });

  test('OrganizeCard merge_persons roundtrip with new fields', () {
    final card = OrganizeCard(
        OrganizeProposal(
            id: 'o3', action: 'merge_persons', summary: '合并人物',
            targetCid: null, targetName: '妈妈',
            targetPersonId: 'p0001',
            sources: [('p0002', '未命名')]),
        CardPhase.pending);
    final back = chatEntryFromJson(
        jsonDecode(jsonEncode(card.toJson())) as Map<String, dynamic>) as OrganizeCard;
    expect(back.proposal.action, 'merge_persons');
    expect(back.proposal.targetPersonId, 'p0001');
    expect(back.proposal.targetCid, isNull);
    expect(back.proposal.sources.first.$1, 'p0002');
  });

  test('OrganizeCard split_person roundtrip with splitPhotoIds', () {
    final card = OrganizeCard(
        OrganizeProposal(
            id: 'o4', action: 'split_person', summary: '拆分',
            targetCid: null, targetName: '妈妈',
            targetPersonId: 'p0001',
            splitPhotoIds: ['pA', 'pB']),
        CardPhase.pending);
    final back = chatEntryFromJson(
        jsonDecode(jsonEncode(card.toJson())) as Map<String, dynamic>) as OrganizeCard;
    expect(back.proposal.action, 'split_person');
    expect(back.proposal.targetPersonId, 'p0001');
    expect(back.proposal.splitPhotoIds, ['pA', 'pB']);
  });

  test('旧 OrganizeCard blob 无 tpid/spids 键 → null（前向兼容）', () {
    // Simulate an old blob that was persisted before targetPersonId/splitPhotoIds existed
    final oldJson = {
      't': 'o',
      'a': 'merge',
      'id': 'o-old',
      'summary': '将把「赶海」合并入「海边」',
      'cid': 'c1',
      'tn': '海边',
      'srcs': [['c2', '赶海']],
      'ph': 'pending',
    };
    final back = chatEntryFromJson(oldJson) as OrganizeCard;
    expect(back.proposal.action, 'merge');
    expect(back.proposal.targetCid, 'c1');
    expect(back.proposal.targetPersonId, isNull);
    expect(back.proposal.splitPhotoIds, isNull);
    expect(back.phase, CardPhase.pending);
  });

  test('ConfirmCard 保留建议三字段 roundtrip + 旧 blob 缺键→空（T7）', () {
    // 1. Roundtrip with all three fields populated
    final card = ConfirmCard(
        CleanupProposal(
          ['p1', 'p2', 'p3'], '近重复',
          id: 'c-keep',
          keepIds: ['p2'],
          keepReasons: {'p2': '收藏照片'},
          metadataPreview: '保留建议仅基于本机元数据；本批不迁移相册、收藏或标签',
        ),
        CardPhase.pending,
        selIds: ['p1', 'p3']);
    final back = chatEntryFromJson(
        jsonDecode(jsonEncode(card.toJson())) as Map<String, dynamic>) as ConfirmCard;
    expect(back.proposal.keepIds, ['p2']);
    expect(back.proposal.keepReasons, {'p2': '收藏照片'});
    expect(back.proposal.metadataPreview,
        '保留建议仅基于本机元数据；本批不迁移相册、收藏或标签');
    // selIds must survive roundtrip (user override wins)
    expect(back.selIds, ['p1', 'p3']);
    expect(back.phase, CardPhase.pending);

    // 2. Old blob without the three new keys → empty fields + phase/selection unchanged
    final oldBlob = {
      't': 'c',
      'proposal': {
        'id': 'c-old',
        'photo_ids': ['p1', 'p2'],
        'reason': '重复',
      },
      'phase': 'executed',
      'sel': ['p1'],
      'ex': ['p1'],
    };
    final old = chatEntryFromJson(oldBlob) as ConfirmCard;
    expect(old.proposal.keepIds, isEmpty);
    expect(old.proposal.keepReasons, isEmpty);
    expect(old.proposal.metadataPreview, isEmpty);
    expect(old.selIds, ['p1']);
    expect(old.executedIds, ['p1']);
    expect(old.phase, CardPhase.executed);

    // 3. Type mismatch → treated as empty (no throw)
    final badTypes = {
      't': 'c',
      'proposal': {
        'id': 'c-bad',
        'photo_ids': ['p1'],
        'reason': '重复',
        'keep_ids': 'not-a-list',
        'keep_reasons': ['not-a-map'],
        'meta_preview': 42,
      },
      'phase': 'pending',
    };
    final bad = chatEntryFromJson(badTypes) as ConfirmCard;
    expect(bad.proposal.keepIds, isEmpty);
    expect(bad.proposal.keepReasons, isEmpty);
    expect(bad.proposal.metadataPreview, isEmpty);

    // 4. 999-id synthetic fixture: blob size < 64KB
    final bigIds = [for (var i = 0; i < 999; i++) 'synth-$i'];
    final bigCard = ConfirmCard(
        CleanupProposal(
          bigIds, '近重复',
          id: 'c-big',
          keepIds: bigIds.take(100).toList(),
          keepReasons: {for (var i = 0; i < 100; i++) 'synth-$i': '理由$i'},
          metadataPreview: '保留建议仅基于本机元数据；本批不迁移相册、收藏或标签',
        ),
        CardPhase.pending,
        selIds: bigIds.skip(100).toList());
    final blob = jsonEncode(bigCard.toJson());
    expect(blob.length, lessThan(64 * 1024));
  });
  test('S13：查重固定句 blob 往返逐字一致，value/preview 零真实 id', () {
    const reason = '查重判定保留（内容重复度更高）';
    const preview = '保留建议仅基于本机元数据；本批不迁移相册、收藏或标签；'
        '查重与元数据建议不同；默认按查重结果执行';
    final card = ConfirmCard(
        CleanupProposal(
          ['c-m1', 'c-k1'], '近重复',
          id: 'c-dedup',
          keepIds: ['c-k1'],
          keepReasons: {'c-k1': reason},
          metadataPreview: preview,
        ),
        CardPhase.pending,
        selIds: ['c-m1']);
    final back = chatEntryFromJson(
        jsonDecode(jsonEncode(card.toJson())) as Map<String, dynamic>) as ConfirmCard;
    expect(back.proposal.keepIds, ['c-k1']); // key 是内部索引
    expect(back.proposal.keepReasons.values.single, reason);
    expect(back.proposal.metadataPreview, preview);
    expect(back.proposal.keepReasons.values.every((v) => !v.contains('c-')), isTrue);
    expect(back.proposal.metadataPreview, isNot(contains('c-')));
    expect(back.selIds, ['c-m1']);
  });

  test('T-B2：DisambigCard dq roundtrip + 残缺/未知相位容错', () {
    final card = DisambigCard([
      ['SYNTH-A', 'SYNTH-B'],
      ['SYNTH-C'],
    ], CardPhase.pending);
    final json = jsonDecode(jsonEncode(card.toJson())) as Map<String, dynamic>;
    expect(json['t'], 'dq');
    final back = chatEntryFromJson(json)! as DisambigCard;
    expect(back.groups, [
      ['SYNTH-A', 'SYNTH-B'],
      ['SYNTH-C'],
    ]);
    expect(back.phase, CardPhase.pending);
    expect(chatEntryFromJson({'t': 'dq'}), isNull);
    expect(chatEntryFromJson({'t': 'dq', 'g': ['SYNTH-A'], 'ph': 'future'}), isNull);
    expect(chatEntryFromJson({'t': 'dq', 'g': 'bad', 'ph': 'pending'}), isNull);
  });

  test('T-B2：nonce 精确剔除——真实同文消息存活，两不同 nonce 互不牵连', () {
    const n1 = 'SYNTH-DQ-00000001-1000000000000001';
    const n2 = 'SYNTH-DQ-00000002-1000000000000002';
    final fact1 = disambigFactText(1, ['SYNTH-A'], n1);
    final fact2 = disambigFactText(2, ['SYNTH-B'], n2);
    final plain = '用户从候选中选择了第 1 组，照片 SYNTH-A'; // 同文无 nonce
    final h = [
      userText(plain),
      userText(fact1),
      userText('别的问题'),
      userText(fact2),
      assistantMsg('回复', const []),
    ];
    final stripped = stripDisambigFact(h, n1);
    expect(stripped.map((m) => m['content']), [
      plain, '别的问题', fact2, '回复',
    ]);
  });

}
