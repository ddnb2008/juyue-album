/// 本地档 carrier 仲裁（B5-3）：routeHard（零成本、444/444 实证）
/// + td→screen 缺省（src='local_v1'，非硬集 0.59 一致/screen 召回
/// 0.92——文本统计量分不开 doc/screen，SO 内容理解本地无平替）。
/// 不确定的留 null→视觉域（与云 fail-open 同向，且日后可升级重判）。
/// 云档走 CarrierService（SO 三层链），本类不接管。
library;

import 'package:flutter/foundation.dart';
import '../../core/db/app_database.dart';
import 'carrier_router.dart';

class LocalCarrierService {
  int classifyAll(AppDatabase db) {
    final metas = db.photoMeta.listAll();
    var n = 0;
    for (final m in metas) {
      if (m.carrier != null || !m.textDominant) continue;
      final hard = routeHard(m.mediaSource.name);
      final c = hard.isNotEmpty ? hard : 'screen';
      final src = hard.isNotEmpty ? 'hard_${m.mediaSource.name}' : 'local_v1';
      db.photoMeta.updateCarrier(m.id, carrier: c, conf: hard.isNotEmpty ? 1.0 : 0.6, src: src);
      n++;
    }
    if (n > 0) {
      debugPrint('[album-carrier] local 新判 $n 张（hard+td 缺省）');
    }
    return n;
  }
}