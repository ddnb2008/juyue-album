import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';

import '../../core/platform/share_channel.dart';
import '../../core/platform/video_player_client.dart';
import '../../domain/photo_meta.dart';
import '../../features/agent/assistant_controller.dart';
import '../../features/scan/ingest_controller.dart';
import '../motion.dart';
import '../tokens.dart';
import '../widgets/photo_detail_context.dart';
import 'album_page.dart' show clearAlbumSelection;

/// 照片查看器（UI 改版 2026-09-02）：黑底全屏沉浸。
///
/// - 点按切换 Chrome（AppBar 渐隐/渐显，250ms）
/// - PageView 左右滑动切换上/下一张（相册序：exif 新→旧）
/// - 单页 InteractiveViewer 双指缩放（maxScale 8；未缩放时手势
///   让给 PageView 翻页）
/// - 原图经 photo_manager 反查；thumb 常驻底层 + 原图渐入，
///   消除「点开闪一下」
/// - 元数据/诊断字段收进 BottomSheet（info 入口；验收对账
///   sha256/pHash/时间来源/GPS 用）
class PhotoDetailPage extends ConsumerStatefulWidget {
  const PhotoDetailPage({
    super.key,
    required this.photoId,
    this.context,
    this.originBytesLoader,
  });

  final String photoId;
  final PhotoDetailContext? context;

  /// 测试接缝：桌面宿主 photo_manager 拒绝读原图，注入字节走同一查看器。
  final Future<Uint8List?> Function()? originBytesLoader;

  @override
  ConsumerState<PhotoDetailPage> createState() => _PhotoDetailPageState();
}

class _PhotoDetailPageState extends ConsumerState<PhotoDetailPage> {
  bool _chromeVisible = true;
  bool _slideshowMode = false;
  Timer? _slideshowTimer;
  PageController? _pageController;
  List<PhotoMeta> _neighbors = const [];
  int _page = 0;
  Offset _downPos = Offset.zero;
  DateTime _downTime = DateTime.now();
  // 下滑关闭（T8）：共享 scaleState 控制器，放大态守卫用。
  final PhotoViewScaleStateController _scaleStateCtrl =
      PhotoViewScaleStateController();

  /// 竖直下甩关闭阈值（px/s）。
  static const double _dismissFlingVelocity = 700;

  /// 下滑关闭查看器：未放大（非 zoomedIn）+ 竖直下甩（速度 >700 且
  /// |dy|>|dx|）→ pop。放大态平移/双指缩放不受影响。
  void _onViewerScaleEnd(BuildContext context, ScaleEndDetails details,
      PhotoViewControllerValue value) {
    final v = details.velocity.pixelsPerSecond;
    if (_scaleStateCtrl.scaleState == PhotoViewScaleState.zoomedIn) return;
    // 长图宽度铺满后仍可上下平移：不在顶边时下甩=往上翻看，不关页（到顶才关）。
    if (value.position.dy < -0.5) return;
    if (v.dy > _dismissFlingVelocity && v.dy.abs() > v.dx.abs()) {
      context.pop();
    }
  }

  void _toggleChrome() => setState(() => _chromeVisible = !_chromeVisible);

  /// 长图（S12）：高宽比大于视口 → 打开即宽度铺满、顶对齐，不再缩成细带；
  /// 尺寸未知（0）不动。两处画廊（上下文列表/相册序）共用。
  static bool _isTall(PhotoMeta m, Size viewport) =>
      m.width > 0 &&
      m.height > 0 &&
      m.height / m.width > viewport.height / viewport.width;

  PhotoViewGalleryPageOptions _pageOptions(PhotoMeta m, Size viewport) {
    final size = Size(m.width.toDouble(), m.height.toDouble());
    final tall = _isTall(m, viewport);
    return PhotoViewGalleryPageOptions.customChild(
      child: _Viewer(meta: m, originBytesLoader: widget.originBytesLoader),
      // childSize=原图真实尺寸：customChild 不传时 PhotoView 把内容当视口同大
      // （contained==covered==1.0），双击缩放倍率恒为 1 → 「双击没用」。
      childSize: size,
      initialScale: tall ? viewport.width / size.width : PhotoViewComputedScale.contained,
      minScale: PhotoViewComputedScale.contained,
      maxScale: PhotoViewComputedScale.covered * 4,
      basePosition: tall ? Alignment.topCenter : Alignment.center,
      heroAttributes: PhotoViewHeroAttributes(tag: 'photo-${m.id}'),
      scaleStateController: _scaleStateCtrl,
      onScaleEnd: _onViewerScaleEnd,
    );
  }

  int? _currentContextListLength() {
    final ctx = widget.context;
    if (ctx != null && ctx.ids.isNotEmpty) {
      return ctx.ids.length;
    }
    if (_neighbors.isNotEmpty) {
      return _neighbors.length;
    }
    return null;
  }

  /// 幻灯计时器重启（toggle 开/onPageChanged 两站共享）：先 cancel 旧表
  /// 再起 3s 周期翻页；末页自停回幻灯态。
  void _restartSlideshowTimer() {
    _slideshowTimer?.cancel();
    _slideshowTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      final maxPage = (_currentContextListLength() ?? 1) - 1;
      if (_page < maxPage) {
        _pageController?.nextPage(
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeInOut,
        );
      } else {
        // At the end, stop slideshow
        _slideshowTimer?.cancel();
        setState(() => _slideshowMode = false);
      }
    });
  }

  void _toggleSlideshow() {
    setState(() => _slideshowMode = !_slideshowMode);
    if (_slideshowMode) {
      _restartSlideshowTimer();
    } else {
      _slideshowTimer?.cancel();
    }
  }

  Future<void> _share() async {
    final meta = await ref.read(photoDetailProvider(widget.photoId).future);
    if (meta == null) return;
    // PhotoMeta.path 存 relativePath 非文件路径——原图须经 photo_manager 解析。
    String? path;
    try {
      final asset = await AssetEntity.fromId(widget.photoId);
      final file = await asset?.file;
      path = file?.path;
    } catch (_) {/* 测试环境/媒体已删 → 走缩略图回退 */}
    if (path == null && meta.thumbPath != null) {
      final ok = await shareImage(meta.thumbPath!);
      if (mounted && ok) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('原图不可用，已分享缩略图')));
      }
      return;
    }
    if (path != null) await shareImage(path);
  }

  @override
  void dispose() {
    _slideshowTimer?.cancel();
    _scaleStateCtrl.dispose();
    _pageController?.dispose();
    super.dispose();
  }

  /// 相册序：exif 新→旧，无时间排尾。
  List<PhotoMeta> _albumOrder(List<PhotoMeta> list) {
    final sorted = [...list]..sort((a, b) {
        final ta = a.exifTime, tb = b.exifTime;
        if (ta == null && tb == null) return a.id.compareTo(b.id);
        if (ta == null) return 1;
        if (tb == null) return -1;
        return tb.compareTo(ta);
      });
    return sorted;
  }

  @override
  Widget build(BuildContext context) {
    // Watch both the database and the current page position
    final db = ref.watch(appDatabaseProvider).valueOrNull;
    final currentId = _getCurrentPhotoId();
    final meta = currentId != null ? db?.photoMeta.findById(currentId) : null;

    // Compute slideshow availability from library provider or context
    final library = ref.watch(libraryProvider);
    final int? photoCount = widget.context?.ids.length ?? library.valueOrNull?.length;

    // When page changes during slideshow, restart timer
    void onPageChanged(int i) {
      setState(() => _page = i);
      if (_slideshowMode) {
        _restartSlideshowTimer();
      }
    }

    // 画廊主体（原两处冗余 Consumer 内联：ConsumerState 自有 ref）。
    Widget gallery() {
      // 如果提供了上下文列表，使用它作为滑动列表
      final ctx = widget.context;
      if (ctx != null && ctx.ids.isNotEmpty) {
        var idx = ctx.ids.indexOf(widget.photoId);
        if (idx < 0) idx = ctx.initialIndex.clamp(0, ctx.ids.length - 1);
        _pageController ??= () {
          _page = idx;
          return PageController(initialPage: idx, keepPage: true);
        }();
        // 上下文列表只存 id，需从库中补 meta
        return db == null
            ? const Center(
                child: CircularProgressIndicator(color: Colors.white70))
            : LayoutBuilder(
                builder: (context, constraints) => PhotoViewGallery.builder(
                  pageController: _pageController,
                  itemCount: ctx.ids.length,
                  onPageChanged: onPageChanged,
                  builder: (context, i) {
                    final m = db.photoMeta.findById(ctx.ids[i]);
                    if (m == null) {
                      return PhotoViewGalleryPageOptions.customChild(
                        child: const Center(
                          child: Text('照片不存在',
                              style: TextStyle(color: Colors.white70)),
                        ),
                      );
                    }
                    return _pageOptions(m, constraints.biggest);
                  },
                  backgroundDecoration: const BoxDecoration(color: Colors.black),
                ),
              );
      }
      // 回退：相册序（原有逻辑）
      return library.when(
        loading: () => const Center(
            child: CircularProgressIndicator(color: Colors.white70)),
        error: (e, _) => Center(
            child: Text('读取失败：$e',
                style: const TextStyle(color: Colors.white70))),
        data: (list) {
          final ordered = _albumOrder(list);
          if (ordered.isEmpty) {
            return const Center(
                child: Text('库为空',
                    style: TextStyle(color: Colors.white70)));
          }
          var idx = ordered.indexWhere((m) => m.id == widget.photoId);
          if (idx < 0) idx = 0;
          // PageController 只初始化一次（保留滑动位置）。
          _pageController ??= () {
            _page = idx; // 仅首次进入时同步初始页。
            return PageController(initialPage: idx, keepPage: true);
          }();
          _neighbors = ordered;
          // PhotoViewGallery：页内 PhotoView 提供双击缩放 +
          // 放大平移边界联动（到边界继续滑 → 翻页）。
          return LayoutBuilder(
            builder: (context, constraints) => PhotoViewGallery.builder(
              pageController: _pageController,
              itemCount: ordered.length,
              onPageChanged: onPageChanged,
              builder: (context, i) => _pageOptions(ordered[i], constraints.biggest),
              backgroundDecoration: const BoxDecoration(color: Colors.black),
            ),
          );
        },
      );
    }

    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      // Chrome 常驻占位 + 透明度切换：隐藏时不挡手势（此前三元硬切）。
      appBar: _ChromeBar(
        visible: _chromeVisible,
        title: meta == null ? '…' : _baseName(meta),
        onInfo: () => _showInfoSheet(context),
        onShare: _share,
        onCorrectClass: _correctClassification,
        onFindSimilar: _findSimilar,
        onToggleFavorite: _toggleFavorite,
        isFavorite: meta?.isFavorite ?? false,
        onToggleSlideshow: _toggleSlideshow,
        isSlideshow: _slideshowMode,
        slideshowAvailable: (photoCount ?? 0) > 1,
      ),
      body: Listener(
        // 用 Listener 原始指针自判「点按」：不参与手势竞技场，
        // 避免压制 PhotoView 的双击识别（双击放大会被 onTap 抢走）。
        onPointerDown: (e) {
          _downPos = e.position;
          _downTime = DateTime.now();
        },
        onPointerUp: (e) {
          final dt = DateTime.now().difference(_downTime);
          final dist = (e.position - _downPos).distance;
          // Tap during slideshow → pause (not toggle chrome)
          if (dt.inMilliseconds < 250 && dist < 18 && _slideshowMode) {
            _toggleSlideshow();
            return;
          }
          if (dt.inMilliseconds < 250 && dist < 18) _toggleChrome();
        },
        child: gallery(),
      ),
    );
  }

  String? _getCurrentPhotoId() {
    // 上下文模式
    final ctx = widget.context;
    if (ctx != null && ctx.ids.isNotEmpty && _page >= 0 && _page < ctx.ids.length) {
      return ctx.ids[_page];
    }
    // 回退：相册序
    if (_page >= 0 && _page < _neighbors.length) {
      return _neighbors[_page].id;
    }
    // Final fallback
    return widget.photoId;
  }

  PhotoMeta? _currentMeta() {
    // 三分支 id 解析与 _getCurrentPhotoId() 同源（上下文模式→相册序→photoId），
    // 收缩复用：这里只差 DB 点查一层。
    return ref.read(appDatabaseProvider).valueOrNull?.photoMeta.findById(
        _getCurrentPhotoId()!);
  }

  void _showInfoSheet(BuildContext context) {
    // meta 判空早退（B1 批）：DB 加载窗内点 info 或照片行缺失时
    // _currentMeta()==null，此前强解包直接崩溃——与
    // _correctClassification/_toggleFavorite 同款守卫。
    final meta = _currentMeta();
    if (meta == null) return;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetCtx) => _InfoSheet(meta: meta),
    );
  }

  void _correctClassification() {
    final meta = _currentMeta();
    if (meta == null) return;
    final db = ref.read(appDatabaseProvider).valueOrNull;
    final cid = db?.clusterDao.clusterOf(meta.id);
    final clusterName = cid == null ? '（未分类）' : (db?.clusterDao.nameOf(cid) ?? '（无名）');
    // 预填文本：零 id 配对，仅簇名
    final prompt = '帮我把这张照片挪到合适的簇，当前在「$clusterName」';
    ref.read(prefilledPromptProvider.notifier).state = prompt;
    // T6 fix：纠正分类从详情页直跳助手，绕开底栏 _go——在此共享出口清选择态，
    // 防止回相册后“已选 N 张”残留把点图变成勾选（仅此跨分支出口清，详情 push/pop 不清）。
    clearAlbumSelection(ref);
    // 跨 tab 带参照 id：助手页首轮 send 从 provider 取走，走 injected-facts
    // 通道让模型知道「这张」指当前照片（零冻结 prompt 改动）。
    ref.read(pendingPhotoReferenceProvider.notifier).state = (
      sessionId: ref.read(assistantControllerProvider).activeSessionId,
      photoId: meta.id,
    );
    // 跳助手 tab（go_router：router.dart:99 path: '/assistant', name: 'assistant'）
    context.go('/assistant');
  }

  /// 找相似：直接跳助手并预填「找相似的」+ 带当前参照 id。
  void _findSimilar() {
    final id = _getCurrentPhotoId();
    if (id == null) return;
    clearAlbumSelection(ref);
    ref.read(prefilledPromptProvider.notifier).state = '找和这张相似的照片';
    ref.read(pendingPhotoReferenceProvider.notifier).state = (
      sessionId: ref.read(assistantControllerProvider).activeSessionId,
      photoId: id,
    );
    context.go('/assistant');
  }

  void _toggleFavorite() {
    final meta = _currentMeta();
    if (meta == null) return;
    final db = ref.read(appDatabaseProvider).valueOrNull;
    if (db == null) return;
    db.photoMeta.setFavorite(meta.id, !meta.isFavorite);
    // Bump library version to invalidate favorites count
    ref.read(libraryVersionProvider.notifier).bump();
    // Refresh the page to show updated icon
    ref.invalidate(photoDetailProvider(meta.id));
    setState(() {});
  }

  static String _baseName(PhotoMeta m) {
    final p = m.fileName ?? m.path;
    return p.split('/').where((s) => s.isNotEmpty).last;
  }
}

/// 顶部 Chrome：透明度切换（隐藏时不挡手势、不留状态栏占位空洞——
/// extendBodyBehindAppBar 下照片本来铺满全屏）。
class _ChromeBar extends StatelessWidget implements PreferredSizeWidget {
  const _ChromeBar({
    required this.visible,
    required this.title,
    required this.onInfo,
    this.onShare,
    this.onCorrectClass,
    this.onFindSimilar,
    this.onToggleFavorite,
    this.isFavorite = false,
    this.onToggleSlideshow,
    this.isSlideshow = false,
    this.slideshowAvailable = false,
  });

  final bool visible;
  final String title;
  final VoidCallback onInfo;
  final VoidCallback? onShare;
  final VoidCallback? onCorrectClass;
  final VoidCallback? onFindSimilar;
  final VoidCallback? onToggleFavorite;
  final bool isFavorite;
  final VoidCallback? onToggleSlideshow;
  final bool isSlideshow;
  final bool slideshowAvailable;

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !visible,
      child: AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: kMotionStandard,
        curve: Curves.easeOut,
        child: AppBar(
          backgroundColor: Colors.black.withValues(alpha: 0.4),
          foregroundColor: Colors.white,
          surfaceTintColor: Colors.transparent,
          title: Text(title),
          actions: [
            if (slideshowAvailable)
              IconButton(
                icon: Icon(isSlideshow ? Icons.pause : Icons.play_arrow),
                tooltip: isSlideshow ? '暂停' : '幻灯片',
                onPressed: onToggleSlideshow,
              ),
            IconButton(
              icon: Icon(isFavorite ? Icons.favorite : Icons.favorite_border),
              tooltip: '收藏',
              onPressed: onToggleFavorite,
            ),
            IconButton(
              icon: const Icon(Icons.drive_file_move_outline),
              tooltip: '移动到其他分类',
              onPressed: onCorrectClass,
            ),
            if (onFindSimilar != null)
              IconButton(
                icon: const Icon(Icons.photo_library_outlined),
                tooltip: '找相似照片',
                onPressed: onFindSimilar,
              ),
            IconButton(
              icon: const Icon(Icons.share),
              tooltip: '分享',
              onPressed: onShare,
            ),
            IconButton(
              tooltip: '详细信息',
              icon: const Icon(Icons.info_outline),
              onPressed: onInfo,
            ),
          ],
        ),
      ),
    );
  }
}

/// 查看器：原图加载（photo_manager 按 id 反查），thumb 先占位。
///
/// PhotoMeta.path 存的是 relativePath（目录）而非文件路径，不能
/// 直接 File() 打开；极长截图（如 673x15185）的 thumb 缩到
/// 23x518，查看器里只是一条竖线——用户反馈「加载不出」即此。
/// 原图经 ResizeImage 限宽 2048 控内存；HEIC 等解码失败回退 thumb。
class _Viewer extends StatefulWidget {
  const _Viewer({required this.meta, this.originBytesLoader});

  final PhotoMeta meta;
  final Future<Uint8List?> Function()? originBytesLoader;

  @override
  State<_Viewer> createState() => _ViewerState();
}

class _ViewerState extends State<_Viewer> {
  Future<MemoryImage?>? _origin;

  @override
  void initState() {
    super.initState();
    _origin = _loadOrigin();
  }

  Future<MemoryImage?> _loadOrigin() async {
    try {
      // 测试接缝优先：桌面宿主 photo_manager 平台通道不可用。
      if (widget.originBytesLoader != null) {
        final bytes = await widget.originBytesLoader!();
        // ponytail: MemoryImage key is object identity; a new instance per build re-decodes 11MB.
        return bytes == null ? null : MemoryImage(bytes);
      }
      final asset = await AssetEntity.fromId(widget.meta.id);
      if (asset == null) return null;
      // 限宽 2048 控内存：原图超大（如 48MP ≈ 180MB）时 originBytes 会 OOM。
      // thumbnailDataWithSize 走系统解码器，内存安全。
      const maxW = 2048;
      Uint8List? bytes;
      if (widget.meta.width > maxW) {
        final scale = maxW / widget.meta.width;
        final h = (widget.meta.height * scale).toInt();
        bytes = await asset.thumbnailDataWithSize(
            ThumbnailSize(maxW, h));
      } else {
        bytes = await asset.originBytes;
      }
      // ponytail: MemoryImage key is object identity; a new instance per build re-decodes 11MB.
      return bytes == null ? null : MemoryImage(bytes);
    } catch (_) {
      return null;
    }
  }

  Widget _thumb() {
    final tp = widget.meta.thumbPath;
    if (tp != null && File(tp).existsSync()) {
      return Image.file(File(tp),
          fit: BoxFit.contain, cacheWidth: 1080,
          errorBuilder: (_, _, _) => const SizedBox.expand());
    }
    return const SizedBox.expand();
  }

  Future<void> _playVideo() async {
    if (widget.meta.kind != 'video') return;
    try {
      final asset = await AssetEntity.fromId(widget.meta.id);
      final file = await asset?.file;
      if (file == null || !mounted) return;
      await VideoPlayerClient.playVideo(file.path);
    } catch (_) {
      // 系统播放器失败/文件不存在：静默失败不崩溃
    }
  }

  @override
  Widget build(BuildContext context) {
    // 缩放/平移/双击交给外层 PhotoView（customChild 模式）；
    // 本组件只负责 thumb 常驻底层 + 原图渐入（消闪）。
    return Stack(
      fit: StackFit.expand,
      children: [
        // thumb 常驻底层：原图加载/解码期间始终有内容（消闪）。
        _thumb(),
        FutureBuilder<MemoryImage?>(
          future: _origin,
          builder: (context, snap) {
            final origin = snap.data;
            if (origin == null) {
              return const SizedBox.expand(); // 反查失败：留 thumb
            }
            return Image(
              // 限宽 1440（全屏物理宽封顶）：解码 ~18MB/张 → ~10MB，缓存
              // 容量内可多驻留几张；>1440 源放大查看锐度略降（接受，已知代价）。
              image: ResizeImage(origin, width: 1440),
              fit: BoxFit.contain,
              // 首帧就绪后 150ms 渐入，避免与 thumb 硬切闪烁。
              frameBuilder: (context, child, frame, wasSync) {
                if (wasSync || frame != null) {
                  return AnimatedOpacity(
                    opacity: 1,
                    duration: const Duration(milliseconds: 150),
                    child: child,
                  );
                }
                return Opacity(opacity: 0, child: child);
              },
              errorBuilder: (_, _, _) => const SizedBox.expand(),
            );
          },
        ),
        // 视频播放按钮（kind='video' 时）
        if (widget.meta.kind == 'video')
          Positioned.fill(
            child: Center(
              child: IconButton(
                icon: const Icon(Icons.play_circle_fill, size: 64, color: Colors.white70),
                onPressed: _playVideo,
              ),
            ),
          ),
      ],
    );
  }
}

/// 元数据面板（BottomSheet 版，内容沿用 S1 诊断口径）。
class _InfoSheet extends ConsumerWidget {
  const _InfoSheet({required this.meta});

  final PhotoMeta meta;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        children: [
          Wrap(
            spacing: 8,
            children: [
              _chip(context, meta.modality.label, scheme.primary),
              _chip(
                context,
                meta.timeSource == TimeSource.exif ? '拍摄时间' : '保存时间',
                scheme.tertiary,
              ),
            ],
          ),
          const SizedBox(height: 12),
          ..._rows(context, [
            ('路径', meta.path),
            ('目录', meta.dirName ?? '（未知）'),
            ('拍摄/保存时间', _fmtTime(meta)),
            ('尺寸', '${meta.width} × ${meta.height}'
                '（长宽比 ${meta.aspectHOverW.toStringAsFixed(2)}）'),
            ('方向', '${meta.orientation ?? 0}°'),
            ('GPS',
                meta.gpsLat == null || meta.gpsLng == null
                    ? '无'
                    : '${meta.gpsLat!.toStringAsFixed(6)}, ${meta.gpsLng!.toStringAsFixed(6)}'),
            ('内容指纹\n（用于查重）', meta.sha256),
            ('图像特征码', meta.phash == null ? '无' : _hex64(meta.phash!)),
            ('照片编号', meta.id),
          ]),
          ref.watch(ocrTextProvider(meta.id)).maybeWhen(
                data: (row) => (row == null || !row.hasText)
                    ? const SizedBox.shrink()
                    : _OcrSection(text: row.text),
                orElse: () => const SizedBox.shrink(),
              ),
        ],
      ),
    );
  }

  static List<Widget> _rows(BuildContext context, List<(String, String)> rows) {
    final textTheme = Theme.of(context).textTheme;
    return [
      for (final (label, value) in rows)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 104,
                child: Text(label,
                    style: textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant)),
              ),
              Expanded(
                child: Text(value, style: textTheme.bodyMedium),
              ),
            ],
          ),
        ),
    ];
  }

  static String _fmtTime(PhotoMeta m) => m.exifTime == null
      ? '无'
      : m.exifTime!.toLocal().toString().substring(0, 19);

  static String _hex64(int v) =>
      v.toRadixString(16).padLeft(16, '0').toUpperCase();

  static Widget _chip(BuildContext context, String text, Color color) =>
      Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(AppRadius.s),
        ),
        child: Text(text,
            style: TextStyle(
                fontSize: 12, color: color, fontWeight: FontWeight.w600)),
      );
}

/// OCR 全文区（P7）：默认 8 行截断可展开；一键复制。
class _OcrSection extends StatefulWidget {
  const _OcrSection({required this.text});
  final String text;
  @override
  State<_OcrSection> createState() => _OcrSectionState();
}

class _OcrSectionState extends State<_OcrSection> {
  var _expanded = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Text('OCR 文本',
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant)),
            const Spacer(),
            IconButton(
              tooltip: '复制 OCR 文本',
              icon: const Icon(Icons.copy_outlined, size: 18),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: widget.text));
                ScaffoldMessenger.of(context)
                    .showSnackBar(const SnackBar(content: Text('已复制')));
              },
            ),
          ]),
          SelectableText(
            widget.text,
            maxLines: _expanded ? null : 8,
          ),
          TextButton(
            onPressed: () => setState(() => _expanded = !_expanded),
            child: Text(_expanded ? '收起' : '展开全部'),
          ),
        ],
      ),
    );
  }
}
