/// 图片类型判定结果（细化 §4.1：启发式先于 OCR；text-heavy 是标志位非独立类型）。
enum MediaModality {
  photo,
  screenshot,
  document;

  String get label => switch (this) {
        photo => '照片',
        screenshot => '截图',
        document => '文档',
      };
}

/// EXIF 时间来源：exif=真实拍摄时间；fnTs=文件名恢复时间（机器盖章）；mtime=文件时间（下载/保存，无拍摄语义）。
///
/// P0 event_split_v8：仅 exif/fnTs 参与事件切分，mtime 标 noTime 豁免。
enum TimeSource { exif, fnTs, mtime, none }

/// 媒介（架构契约§二）：这张图**怎么来的**——与内容（text_dominant）、
/// 用途（锚 tag）正交。EXIF+目录判定，持久事实可重 derive。
enum MediaSource {
  /// 相机拍摄（EXIF 拍摄时间存在）——有真实拍摄时刻，参与时间线。
  camera,

  /// 系统截图（Screenshots 目录 / screenshot 文件名特征）。
  screenshot,

  /// 扫描 app 生成（CamScanner/扫描词）。
  scan,

  /// 其余保存图（微信/QQ/douyin/HeyBox 下载，无 EXIF 拍摄时间）。
  saved;
}

/// 图片元数据（细化 §8 photo_meta，字段按 P0 manifest.csv 口径对齐）。
class PhotoMeta {
  const PhotoMeta({
    required this.id,
    required this.path,
    required this.sha256,
    required this.modality,
    this.mediaSource = MediaSource.saved,
    this.textDominant = false,
    this.dirName,
    this.thumbPath,
    this.phash,
    this.dhash,
    this.exifTime,
    this.timeSource = TimeSource.none,
    this.gpsLat,
    this.gpsLng,
    this.width = 0,
    this.height = 0,
    this.orientation,
    this.visVecId,
    this.txtVecId,
    this.deleted = false,
    this.createdAt,
    this.fileName,
    this.groupSize = 1,
    this.carrier,
    this.carrierConf,
    this.carrierSrc,
    this.isFavorite = false,
    this.kind = 'image',
    this.durationMs,
  });

  final String id;
  final String path;

  /// 顶级目录名（对齐 P0 manifest.csv dir_name 口径：Camera/douyin/sdp…，
  /// 根目录散图为空字符串，无目录信息为 null）。
  final String? dirName;

  /// 缩略图本地路径（长边 512，亦是唯一允许上云的图像数据）。
  final String? thumbPath;
  final String sha256;

  /// 64 位感知哈希（M5 去重用）。
  final int? phash;

  /// 64 位 dHash（B9 事前合并层 stage1 用；与 pHash 同源缩略图计算）。
  final int? dhash;

  final DateTime? exifTime;
  final TimeSource timeSource;
  final double? gpsLat;
  final double? gpsLng;
  final int width;
  final int height;
  final int? orientation;
  final MediaModality modality;

  /// 媒介（架构契约§二，schema v18）。扫描入库先落默认值，管线
  /// recompute 全量 derive 精修。
  final MediaSource mediaSource;

  /// 内容域：OCR 文字是否主导（density≥τ 且块数≥护栏）。
  /// 检索文本语料池 / doc-vis 分流 / 细分路由的判据。
  final bool textDominant;

  /// 对齐 P0 manifest.csv exif_src 口径：exif=拍摄时间来自 EXIF；mtime=兜底。
  String get exifSrc => timeSource == TimeSource.exif ? 'exif' : 'mtime';

  /// 真实拍摄时间（架构契约§四，2026-09-24 修复，B5-1 fnTs 放行）：
  /// 仅 time_source=exif/fnTs 行有拍摄语义；mtime 行的 exifTime 是文件时间锚
  /// （B6 侧门用），**不得参与事件切分**——豁免退役后由本 getter 显式把关
  /// （此前靠文字类簇豁免间接挡，退役后 159 张保存图用 mtime 切进
  /// 时间线，真机 events=278 noTime=0 实证）。
  DateTime? get shootTime =>
      (timeSource == TimeSource.exif || timeSource == TimeSource.fnTs)
          ? exifTime
          : null;

  /// 真实文件名（B6 文件名时间戳层：截图类的微信/QQ 保存名携带
  /// 拍摄时间戳，如 微信图片_20260827211613.jpg）。
  final String? fileName;

  /// 视觉向量 id（visual_vec 表，全图）。
  final String? visVecId;

  /// 文本向量 id（仅文字密集图 d≥τ）。列保留，但 text_vec 表已随 schema v36
  /// （commit 14c74fa）退役，不再有对应的向量行。
  final String? txtVecId;

  /// 软删标记（细化 §0.2：不立即物理删向量）。
  final bool deleted;
  final DateTime? createdAt;

  /// 相似组合并展示计数（2026-09-09 相册合并功能）：keep 图附带的组员数+1。
  /// 非持久字段（不入库），仅内存态用于 UI 角标展示。默认 1（无合并）。
  final int groupSize;

  /// 载体分流结果（schema v20，SO 载体分流架构）：这张图**该进哪个域**。
  /// 'doc'|'screen'|'visual'|'lowconf'；null=未判。判定一次永不重算
  /// （重扫 upsert 不覆盖），仅 OCR 重跑（text 变化）时 clearCarrier 随附重判。
  final String? carrier;

  /// 判定置信度（SO noul/组合规则产出）。
  final double? carrierConf;

  /// 判定来源：'hard_scan'|'hard_screenshot'|'dir_so'|'so_v1'。
  final String? carrierSrc;

  /// 收藏标记（F1 收藏 MVP，schema v28）。用户显式收藏/取消收藏。
  final bool isFavorite;

  /// 资产类型（F3 视频入库，schema v29）。'image' | 'video'。
  final String kind;

  /// 视频时长毫秒（schema v30）。视频资产从 AssetEntity.videoDuration 提取；
  /// null 或零 Duration → 存 null；照片资产恒 null。
  final int? durationMs;

  /// 宽高比（h/w）。P0 难例口径：竖屏截图≈1.78、长截图≈2.22、超长图 22.56。
  double get aspectHOverW =>
      width > 0 ? height / width : 0;

  PhotoMeta copyWith({
    String? dirName,
    String? thumbPath,
    int? phash,
    int? dhash,
    DateTime? exifTime,
    TimeSource? timeSource,
    double? gpsLat,
    double? gpsLng,
    int? width,
    int? height,
    int? orientation,
    MediaModality? modality,
    MediaSource? mediaSource,
    bool? textDominant,
    String? visVecId,
    String? txtVecId,
    bool? deleted,
    int? groupSize,
    String? carrier,
    double? carrierConf,
    String? carrierSrc,
    bool? isFavorite,
    String? kind,
    int? durationMs,
  }) =>
      PhotoMeta(
        id: id,
        path: path,
        sha256: sha256,
        modality: modality ?? this.modality,
        mediaSource: mediaSource ?? this.mediaSource,
        textDominant: textDominant ?? this.textDominant,
        dirName: dirName ?? this.dirName,
        thumbPath: thumbPath ?? this.thumbPath,
        phash: phash ?? this.phash,
        dhash: dhash ?? this.dhash,
        exifTime: exifTime ?? this.exifTime,
        timeSource: timeSource ?? this.timeSource,
        gpsLat: gpsLat ?? this.gpsLat,
        gpsLng: gpsLng ?? this.gpsLng,
        width: width ?? this.width,
        height: height ?? this.height,
        orientation: orientation ?? this.orientation,
        visVecId: visVecId ?? this.visVecId,
        txtVecId: txtVecId ?? this.txtVecId,
        deleted: deleted ?? this.deleted,
        createdAt: createdAt,
        groupSize: groupSize ?? this.groupSize,
        carrier: carrier ?? this.carrier,
        carrierConf: carrierConf ?? this.carrierConf,
        carrierSrc: carrierSrc ?? this.carrierSrc,
        isFavorite: isFavorite ?? this.isFavorite,
        kind: kind ?? this.kind,
        durationMs: durationMs ?? this.durationMs,
      );
}
