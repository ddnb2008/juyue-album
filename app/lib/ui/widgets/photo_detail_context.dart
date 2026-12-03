/// 照片详情页滑动上下文——从 ImagesRow/确认卡打开时携带源列表，
/// 让左右滑动在该列表内循环，而非相册物理序。
class PhotoDetailContext {
  const PhotoDetailContext({
    required this.ids,
    this.initialIndex = 0,
  });

  final List<String> ids;
  final int initialIndex;
}