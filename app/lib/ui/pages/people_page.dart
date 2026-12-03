// lib/ui/pages/people_page.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/scan/ingest_controller.dart'
    show appDatabaseProvider, libraryVersionProvider;
import '../widgets/empty_state.dart';
import '../widgets/member_grid_sheet.dart';
import '../widgets/rename_person_dialog.dart';
import '../../features/agent/tool_impl_people.dart' show personLabel;
import '../../features/classify/classify_data.dart'
    show PersonCardData, loadPersonCards;
import 'classify_page.dart' show peopleProvider;

/// 全部人物页——命名优先（规模降序），未命名在后（规模降序）。
class PeoplePage extends ConsumerWidget {
  const PeoplePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(libraryVersionProvider);
    final asyncPeople = ref.watch(allPeopleProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('全部人物')),
      body: asyncPeople.when(
        skipLoadingOnReload: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) {
          // B5 U3（CRACK-b9empty）：裸异常不上屏，异常转 debugPrint 日志通道。
          debugPrint('[people] 读取失败: $e');
          return Center(
            child: EmptyState(
              icon: Icons.error_outline,
              title: '读取失败',
              body: '数据暂时读不出来，请重试。',
              actionLabel: '重试',
              onAction: () => ref.invalidate(allPeopleProvider),
            ),
          );
        },
        data: (people) {
          if (people.isEmpty) {
            return const Center(child: Text('暂无多次出现的人物'));
          }
          return GridView.builder(
            padding: const EdgeInsets.all(16),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              mainAxisSpacing: 16,
              crossAxisSpacing: 12,
              mainAxisExtent: 128,
            ),
            itemCount: people.length,
            itemBuilder: (context, i) => _PersonGridTile(person: people[i]),
          );
        },
      ),
    );
  }
}

/// 全量人物 provider（不 cap 12，命名优先+规模降序）。
/// 排序由 listPersons SQL 保证（Task 1），这里只做展示过滤。
/// 展示过滤=livePersons+size>=2（单例不入栏）；加载 walk 共享于
/// classify_data.loadPersonCards（不传 limit=不 cap）。
final allPeopleProvider =
    FutureProvider.autoDispose<List<PersonCardData>>((ref) async {
  ref.watch(libraryVersionProvider);
  final db = await ref.watch(appDatabaseProvider.future);
  return loadPersonCards(db);
});

class _PersonGridTile extends ConsumerWidget {
  const _PersonGridTile({required this.person});
  final PersonCardData person;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final label = personLabel(person.id, person.name); // K2：未命名=「人物N」，与助手称呼一致
    return GestureDetector(
      onTap: () => showMemberSheet(
        context,
        title: label,
        subtitle: '${person.photoIds.length} 张照片',
        photoIds: person.photoIds,
        personId: person.id,
        personName: person.name,
        onRefresh: () {
          ref.invalidate(peopleProvider);
          ref.invalidate(allPeopleProvider);
        },
      ),
      onLongPress: () => showRenamePersonDialog(
          context, ref, person.id, person.name, onRenamed: () {
        ref.invalidate(peopleProvider);
        ref.invalidate(allPeopleProvider);
      }),
      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        ClipOval(
          child: SizedBox(
            width: 72,
            height: 72,
            child: (person.coverPath != null &&
                    File(person.coverPath!).existsSync())
                ? Image.file(File(person.coverPath!),
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => const _Placeholder()) // ignore: unnecessary_underscores
                : const _Placeholder(),
          ),
        ),
        const SizedBox(height: 4),
        Text(label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall),
        const SizedBox(height: 2),
        Text('${person.photoIds.length} 张',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant)),
      ]),
    );
  }
}

class _Placeholder extends StatelessWidget {
  const _Placeholder();
  @override
  Widget build(BuildContext context) => Container(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        child: const Icon(Icons.person, size: 32),
      );
}
