part of 'ink_canvas.dart';

/// 仅用于显示的容量受限缓存；PageInk 始终是可编辑的原始数据。
/// 新增笔迹复用旧缓存；修改、撤销或替换操作使相关缓存失效。
class _InkStrokeRenderCache {
  /// _limitBytes：静态 Picture 缓存的字节预算上限，超出时淘汰旧对象。
  static const int _limitBytes = 24 * 1024 * 1024;

  /// 按笔画、页面尺寸和显示墨色缓存，换纸不会回放旧墨色。
  final _pictures = <(InkStroke, Size, int), (ui.Picture, int)>{};

  /// _picturesByStroke：笔画到其所有 Picture 缓存键的反向索引，使擦除/变换时的 evict/invalidate 保持 O(1) 而非扫描整页数千条记录。
  final _picturesByStroke = <InkStroke, List<(InkStroke, Size, int)>>{};

  /// _bounds：按笔画身份和页面尺寸缓存的逻辑坐标边界。
  final _bounds = <(InkStroke, Size), Rect>{};

  /// _boundsByStroke：笔画到其所有边界缓存键的反向索引。
  final _boundsByStroke = <InkStroke, List<(InkStroke, Size)>>{};

  /// _boundsSizes：边界缓存中已出现的页面尺寸集合，用于控制尺寸切换后的缓存量。
  final _boundsSizes = <Size, bool>{};

  /// _lastBoundsSize：最近查询边界使用的页面尺寸，用于识别尺寸切换。
  Size? _lastBoundsSize;

  /// _versions：各笔画的渲染版本，内容改变后旧 Picture 与瓦片必须失效。
  final _versions = <InkStroke, int>{};

  /// epoch：渲染缓存的整体代次，清空或失效时用于区分旧布局。
  int epoch = 0;

  /// _bytes：当前缓存估算占用字节数，随创建、淘汰和清空同步更新。
  int _bytes = 0;

  /// 返回指定笔画当前显示版本，未出现过的对象按初始版本处理。
  int version(InkStroke stroke) => _versions[stroke] ?? 0;

  void _removePictureKey((InkStroke, Size, int) key) {
    final entry = _pictures.remove(key);
    if (entry == null) return;
    _bytes -= entry.$2;
    entry.$1.dispose();
    final list = _picturesByStroke[key.$1];
    if (list != null) {
      list.remove(key);
      if (list.isEmpty) _picturesByStroke.remove(key.$1);
    }
  }

  /// 按页面尺寸计算并缓存笔画的逻辑边界；文字需使用真实排版而非只看锚点。
  Rect bounds(InkStroke stroke, Size size) {
    if (_lastBoundsSize != size) {
      _boundsSizes.remove(size);
      _boundsSizes[size] = true;
      _lastBoundsSize = size;
      while (_boundsSizes.length > 2) {
        final oldest = _boundsSizes.keys.first;
        _boundsSizes.remove(oldest);
        final staleKeys = _bounds.keys.where((k) => k.$2 == oldest).toList();
        for (final key in staleKeys) {
          _bounds.remove(key);
          final list = _boundsByStroke[key.$1];
          if (list != null) {
            list.remove(key);
            if (list.isEmpty) _boundsByStroke.remove(key.$1);
          }
        }
      }
    }
    final boundKey = (stroke, size);
    final existing = _bounds[boundKey];
    if (existing != null) return existing;
    final Rect computed;
    if (stroke.points.isEmpty) {
      computed = Rect.zero;
    } else {
      var left = double.infinity, top = double.infinity;
      var right = double.negativeInfinity, bottom = double.negativeInfinity;
      for (final p in stroke.points) {
        left = math.min(left, p.x * size.width);
        right = math.max(right, p.x * size.width);
        top = math.min(top, p.y * size.height);
        bottom = math.max(bottom, p.y * size.height);
      }
      final padding = stroke.text != null
          ? math.max(2.0, stroke.textSize * size.height * .5)
          : math.max(2.0, inkPixelWidth(stroke.width, size) * 1.5);
      computed = Rect.fromLTRB(left, top, right, bottom).inflate(padding);
    }
    _bounds[boundKey] = computed;
    (_boundsByStroke[stroke] ??= <(InkStroke, Size)>[]).add(boundKey);
    return computed;
  }

  void _dropStrokeCaches(InkStroke stroke) {
    final picKeys = _picturesByStroke.remove(stroke);
    if (picKeys != null) {
      for (final key in picKeys) {
        final entry = _pictures.remove(key);
        if (entry != null) {
          _bytes -= entry.$2;
          entry.$1.dispose();
        }
      }
    }
    final bKeys = _boundsByStroke.remove(stroke);
    if (bKeys != null) {
      for (final key in bKeys) {
        _bounds.remove(key);
      }
    }
  }

  /// 递增目标笔画显示版本并按反向索引 O(1) 释放旧绘制记录，使空间瓦片能识别内容已变。
  void invalidate(Iterable<InkStroke> strokes) {
    for (final stroke in strokes) {
      _versions[stroke] = version(stroke) + 1;
      _dropStrokeCaches(stroke);
    }
  }

  /// 按反向索引 O(1) 彻底移除已删除笔画的绘制记录与边界缓存，避免高频局部擦除扫描整页缓存表。
  void evict(Iterable<InkStroke> removed) {
    for (final stroke in removed) {
      _versions.remove(stroke);
      _dropStrokeCaches(stroke);
    }
  }

  /// 优先回放已缓存的单笔绘制记录，缓存未命中时才建立 Picture 并纳入预算。
  void paint(Canvas canvas, Size size, InkStroke stroke, {bool? paperDark}) {
    if (stroke.kind == StrokeKind.image && stroke.text == null) return;
    final color = _displayStrokeColor(stroke, paperDark);
    final key = (stroke, size, color.toARGB32());
    var entry = _pictures.remove(key);
    final bool isNew = entry == null;
    if (entry == null) {
      final recorder = ui.PictureRecorder();
      _paintBatchedInkStroke(Canvas(recorder), size, stroke, color: color);
      final picture = recorder.endRecording();
      entry = (picture, math.max(512, picture.approximateBytesUsed));
      if (entry.$2 > _limitBytes) {
        canvas.drawPicture(picture);
        picture.dispose();
        return;
      }
      while (_pictures.isNotEmpty &&
          (_bytes + entry.$2 > _limitBytes || _pictures.length >= 8192)) {
        _removePictureKey(_pictures.keys.first);
      }
      _bytes += entry.$2;
    }
    _pictures[key] = entry;
    if (isNew) {
      (_picturesByStroke[stroke] ??= <(InkStroke, Size, int)>[]).add(key);
    }
    canvas.drawPicture(entry.$1);
  }

  /// 释放所有 Picture 和边界索引并更新整体代次，不删除原笔迹。
  void clear() {
    for (final entry in _pictures.values) {
      entry.$1.dispose();
    }
    _pictures.clear();
    _picturesByStroke.clear();
    _bounds.clear();
    _boundsByStroke.clear();
    _boundsSizes.clear();
    _lastBoundsSize = null;
    _versions.clear();
    epoch++;
    _bytes = 0;
  }
}

/// 将压力宽度相近的线段分桶批量绘制，减少逐段画笔与 Path 调用开销。
/// 铅笔和半透明普通笔画采用连续同宽分段（run-length）批绘，既保持精确叠放顺序又大幅减少绘制调用。
void _paintBatchedInkStroke(
  Canvas canvas,
  Size size,
  InkStroke stroke, {
  Color? color,
}) {
  // 保留文字、正片叠底荧光笔以及单点圆点绘制。
  if (stroke.text != null ||
      stroke.kind != StrokeKind.pen ||
      stroke.points.length < 2) {
    _paintInkStroke(canvas, size, stroke, color: color);
    return;
  }
  final Color baseColor = color ?? Color(stroke.color);
  final bool translucent =
      stroke.penStyle == PenStyle.pencil || baseColor.a < 1;
  final double width = inkPixelWidth(stroke.width, size);
  final paint = Paint()
    ..color = stroke.penStyle == PenStyle.pencil
        ? baseColor.withAlpha(205)
        : baseColor
    ..strokeCap = StrokeCap.round
    ..isAntiAlias = true;

  if (translucent) {
    // 半透明笔画不能跨段重排，只把相邻同宽线段合并为一次 drawRawPoints。
    int? activeBucket;
    final run = <double>[];
    void flush() {
      if (activeBucket == null || run.isEmpty) return;
      paint.strokeWidth = activeBucket / 8;
      canvas.drawRawPoints(
        ui.PointMode.lines,
        Float32List.fromList(run),
        paint,
      );
      run.clear();
    }

    for (var i = 1; i < stroke.points.length; i++) {
      final from = stroke.points[i - 1], to = stroke.points[i];
      final bucket =
          (math.max(.8, width * _pressureFactor(stroke, to.pressure)) * 8)
              .round();
      if (activeBucket != null && activeBucket != bucket) {
        flush();
      }
      activeBucket = bucket;
      run
        ..add(from.x * size.width)
        ..add(from.y * size.height)
        ..add(to.x * size.width)
        ..add(to.y * size.height);
    }
    flush();
    return;
  }

  final buckets = <int, List<double>>{};
  for (var i = 1; i < stroke.points.length; i++) {
    final from = stroke.points[i - 1], to = stroke.points[i];
    // 布局误差最多为 1/16 像素，并保留原始压力数据。
    final bucket =
        (math.max(.8, width * _pressureFactor(stroke, to.pressure)) * 8)
            .round();
    (buckets[bucket] ??= []).addAll([
      from.x * size.width,
      from.y * size.height,
      to.x * size.width,
      to.y * size.height,
    ]);
  }
  for (final bucket in buckets.entries) {
    paint.strokeWidth = bucket.key / 8;
    canvas.drawRawPoints(
      ui.PointMode.lines,
      Float32List.fromList(bucket.value),
      paint,
    );
  }
}
