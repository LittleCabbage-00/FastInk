part of 'ink_canvas.dart';

/// 每次套索手势只按纵向分带建立一次索引，再计算精确射线交点。
class _InkLassoIndex {
  /// 将套索线段按纵向条带建立索引，加速多笔画逐点包含检测。
  _InkLassoIndex(List<InkPoint> points) {
    for (var i = 0, j = points.length - 1; i < points.length; j = i++) {
      final a = points[i], b = points[j];
      if (a.y == b.y) continue;
      final first = (math.min(a.y, b.y) * 128).floor().clamp(0, 127);
      final last = (math.max(a.y, b.y) * 128).floor().clamp(0, 127);
      for (var band = first; band <= last; band++) {
        _bands[band].add((a, b));
      }
    }
  }

  /// _bands：按纵向分成 128 桶的套索边索引，命中点只需查询所在条带。
  final _bands = List.generate(128, (_) => <(InkPoint, InkPoint)>[]);

  /// 只查询点所在条带的边并执行射线交点计数，返回是否在套索内。
  bool contains(InkPoint point) {
    var inside = false;
    for (final (a, b) in _bands[(point.y * 128).floor().clamp(0, 127)]) {
      if ((a.y > point.y) != (b.y > point.y) &&
          point.x < (b.x - a.x) * (point.y - a.y) / (b.y - a.y) + a.x) {
        inside = !inside;
      }
    }
    return inside;
  }
}

class _InkStrokeBoundsCache {
  /// _gridDim：橡皮命中的归一化空间网格边长（16×16=256 格），把 O(N) 全页扫描降到局部几格。
  static const int _gridDim = 16;

  /// _bounds：按笔画对象缓存的归一化几何边界，先排除不可能命中的笔画。
  final Map<InkStroke, Rect> _bounds = <InkStroke, Rect>{};

  /// _grid：归一化 [0, 1]² 页面上的 16×16 空间桶，按需懒建并随新增/擦除增量维护。
  final List<List<InkStroke>> _grid = List<List<InkStroke>>.generate(
    _gridDim * _gridDim,
    (_) => <InkStroke>[],
    growable: false,
  );

  /// _strokeCells：记录每条已入网笔画所在的桶范围 (minX, minY, maxX, maxY)，删除时只清理对应桶。
  final Map<InkStroke, (int, int, int, int)> _strokeCells =
      <InkStroke, (int, int, int, int)>{};

  /// _indexed：当前空间网格是否与控制器笔画集合同步。
  bool _indexed = false;

  /// _queryStamp / _seen：用于多格查询去重而不必每次分配 HashSet。
  int _queryStamp = 0;
  final Map<InkStroke, int> _seen = <InkStroke, int>{};

  /// 是否已建立空间网格索引，供新增笔画决定是否同步增量插入。
  bool get isIndexed => _indexed;

  /// 清空笔画边界缓存与空间网格，结构大幅变化后不得继续用旧边界排除命中。
  void clear() {
    _bounds.clear();
    if (_indexed) {
      for (final bucket in _grid) {
        bucket.clear();
      }
      _strokeCells.clear();
      _seen.clear();
      _indexed = false;
    }
  }

  /// 懒建 16×16 空间网格，只在首次擦除或网格失效后执行一次 O(N) 建表。
  void ensureIndexed(List<InkStroke> strokes) {
    if (_indexed) return;
    _indexed = true;
    for (final stroke in strokes) {
      _insertIntoGrid(stroke);
    }
  }

  /// 向已建立的空间网格增量追加单条笔画（O(1)），未建网时不做多余工作。
  void addIfIndexed(InkStroke stroke) {
    if (!_indexed) return;
    _insertIntoGrid(stroke);
  }

  /// 仅移除指定笔画的旧边界缓存与对应空间桶条目，避免擦除每笔都重建整页索引。
  void remove(InkStroke stroke) {
    _bounds.remove(stroke);
    _seen.remove(stroke);
    final range = _strokeCells.remove(stroke);
    if (range == null) return;
    for (var y = range.$2; y <= range.$4; y++) {
      final row = y * _gridDim;
      for (var x = range.$1; x <= range.$3; x++) {
        _grid[row + x].remove(stroke);
      }
    }
  }

  void _insertIntoGrid(InkStroke stroke) {
    if (stroke.points.isEmpty || _strokeCells.containsKey(stroke)) return;
    final box = bounds(stroke);
    final minX = (box.left * _gridDim).floor().clamp(0, _gridDim - 1);
    final maxX = (box.right * _gridDim).floor().clamp(0, _gridDim - 1);
    final minY = (box.top * _gridDim).floor().clamp(0, _gridDim - 1);
    final maxY = (box.bottom * _gridDim).floor().clamp(0, _gridDim - 1);
    _strokeCells[stroke] = (minX, minY, maxX, maxY);
    for (var y = minY; y <= maxY; y++) {
      final row = y * _gridDim;
      for (var x = minX; x <= maxX; x++) {
        _grid[row + x].add(stroke);
      }
    }
  }

  /// 返回与橡皮圆包围盒相交的空间桶内候选笔画（已去重），密集页上只检查局部几十笔而非整页数千笔。
  List<InkStroke> candidates(InkPoint point, Size size, double radius) {
    final double rx = radius / size.width;
    final double ry = radius / size.height;
    final int minX = ((point.x - rx) * _gridDim).floor().clamp(0, _gridDim - 1);
    final int maxX = ((point.x + rx) * _gridDim).floor().clamp(0, _gridDim - 1);
    final int minY = ((point.y - ry) * _gridDim).floor().clamp(0, _gridDim - 1);
    final int maxY = ((point.y + ry) * _gridDim).floor().clamp(0, _gridDim - 1);
    final result = <InkStroke>[];
    final stamp = ++_queryStamp;
    for (var y = minY; y <= maxY; y++) {
      final row = y * _gridDim;
      for (var x = minX; x <= maxX; x++) {
        for (final stroke in _grid[row + x]) {
          if (_seen[stroke] == stamp) continue;
          _seen[stroke] = stamp;
          result.add(stroke);
        }
      }
    }
    return result;
  }

  /// 返回或计算笔画的归一化边界，缓存只对未修改的对象有效。
  Rect bounds(InkStroke stroke) => _bounds.putIfAbsent(stroke, () {
    if (stroke.points.isEmpty) return Rect.zero;
    double left = double.infinity, top = double.infinity;
    double right = double.negativeInfinity, bottom = double.negativeInfinity;
    for (final point in stroke.points) {
      left = math.min(left, point.x);
      top = math.min(top, point.y);
      right = math.max(right, point.x);
      bottom = math.max(bottom, point.y);
    }
    return Rect.fromLTRB(left, top, right, bottom);
  });

  /// 把笔画边界与按页面尺寸换算的橡皮范围比较，快速排除不相交对象。
  bool canHit(InkStroke stroke, InkPoint point, Size size, double radius) {
    if (stroke.points.isEmpty) return false;
    final Rect box = bounds(stroke);
    // 边界只在当前橡皮手势内复用；页面切换和选区变换不会留下旧坐标。
    final double horizontalRadius = radius / size.width;
    final double verticalRadius = radius / size.height;
    return point.x >= box.left - horizontalRadius &&
        point.x <= box.right + horizontalRadius &&
        point.y >= box.top - verticalRadius &&
        point.y <= box.bottom + verticalRadius;
  }
}
