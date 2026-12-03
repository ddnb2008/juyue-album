/// 月分块模型：相册页/时间流视图共用。
library;

/// 月分块：ym = 'YYYY年MM月' 或 '未知时间'。
class MonthSection<T> {
  const MonthSection(this.ym, this.items);

  final String ym;
  final List<T> items;
}

