part of 'ink_canvas.dart';

/// 选区命中、变换和橡皮擦处理。
///
/// 命中检测先用包围盒排除绝大多数无关笔迹，再做线段级精确计算；
/// 控制柄始终按屏幕像素计算，页面缩放不会让它变得难以点击。
extension InkControllerSelection on InkController {
  /// 倒序检查绘制列表，返回包含 [point] 的最上层文本框。
  InkStroke? textStrokeAt(InkPoint point) {
    final Offset target = Offset(point.x, point.y);
    for (final InkStroke stroke in strokes.reversed) {
      if (stroke.text == null || stroke.points.length < 4) continue;
      bool inside = false;
      for (
        int i = 0, j = stroke.points.length - 1;
        i < stroke.points.length;
        j = i++
      ) {
        final InkPoint a = stroke.points[i];
        final InkPoint b = stroke.points[j];
        final bool crosses =
            (a.y > target.dy) != (b.y > target.dy) &&
            target.dx < (b.x - a.x) * (target.dy - a.y) / (b.y - a.y) + a.x;
        if (crosses) inside = !inside;
      }
      if (inside) return stroke;
    }
    return null;
  }

  /// 返回点击位置最上层的文字或图片对象，供套索工具直接点选。
  InkStroke? objectStrokeAt(InkPoint point) {
    final Offset target = Offset(point.x, point.y);
    for (final InkStroke stroke in strokes.reversed) {
      if (!canSelectStroke(stroke)) continue;
      if ((stroke.text == null && stroke.kind != StrokeKind.image) ||
          stroke.points.length < 4) {
        continue;
      }
      bool inside = false;
      for (
        int i = 0, j = stroke.points.length - 1;
        i < stroke.points.length;
        j = i++
      ) {
        final InkPoint a = stroke.points[i];
        final InkPoint b = stroke.points[j];
        final bool crosses =
            (a.y > target.dy) != (b.y > target.dy) &&
            target.dx < (b.x - a.x) * (target.dy - a.y) / (b.y - a.y) + a.x;
        if (crosses) inside = !inside;
      }
      if (inside) return stroke;
    }
    return null;
  }

  /// 清空旧选择并仅选择指定对象，通知选区显示与工具栏。
  void selectOnly(InkStroke stroke) {
    if (!strokes.contains(stroke)) return;
    selectedStrokes
      ..clear()
      ..add(stroke);
    lassoPoints.clear();
    _selectionChanged();
  }

  /// 按页面逻辑尺寸、半径和橡皮模式命中并擦除；返回是否真正改变内容，连续事件由外层事务合并。
  bool eraseAt(InkPoint point, Size size, double radius, EraserMode mode) =>
      eraseBatch(<(InkPoint, Size, double, EraserMode)>[
        (point, size, radius, mode),
      ]);

  /// 批量处理同一显示帧内合并的多个橡皮采样点，只执行一次笔画列表更新、一次瓦片增量差分
  /// 与一次重绘通知，避免 120–240Hz 触笔事件在单帧内反复扫描整页与多次触发重绘。
  bool eraseBatch(List<(InkPoint, Size, double, EraserMode)> samples) {
    if (samples.isEmpty || strokes.isEmpty) return false;
    _eraserBounds.ensureIndexed(strokes);

    _InkHistorySnapshot? before;
    bool anyChanged = false;
    bool imagesChanged = false;
    // 记录本次批处理里原笔画到切分结果的映射（原始对象 -> 最终保留子段列表），
    // 供瓦片缓存原地增量更新，避免整页 3,000+ 笔画重建空间网格。
    final Map<InkStroke, List<InkStroke>> tileReplacements =
        <InkStroke, List<InkStroke>>{};
    final Set<InkStroke> removedAll = <InkStroke>{};

    for (final (InkPoint point, Size size, double radius, EraserMode mode)
        in samples) {
      final candidates = _eraserBounds.candidates(point, size, radius);
      if (candidates.isEmpty) continue;
      final double radiusSquared = radius * radius;

      bool isInside(InkPoint candidate) {
        final double dx = (candidate.x - point.x) * size.width;
        final double dy = (candidate.y - point.y) * size.height;
        return dx * dx + dy * dy <= radiusSquared;
      }

      bool segmentHits(InkPoint a, InkPoint b) {
        final double ax = a.x * size.width;
        final double ay = a.y * size.height;
        final double bx = b.x * size.width;
        final double by = b.y * size.height;
        final double px = point.x * size.width;
        final double py = point.y * size.height;
        final double vx = bx - ax;
        final double vy = by - ay;
        final double lengthSquared = vx * vx + vy * vy;
        final double t = lengthSquared == 0
            ? 0
            : (((px - ax) * vx + (py - ay) * vy) / lengthSquared).clamp(
                0.0,
                1.0,
              );
        final double dx = px - (ax + vx * t);
        final double dy = py - (ay + vy * t);
        return dx * dx + dy * dy <= radiusSquared;
      }

      bool strokeHits(InkStroke stroke) {
        if (stroke.points.any(isInside)) return true;
        for (int j = 1; j < stroke.points.length; j++) {
          if (segmentHits(stroke.points[j - 1], stroke.points[j])) return true;
        }
        return false;
      }

      final Map<InkStroke, List<InkStroke>> stepReplacements =
          <InkStroke, List<InkStroke>>{};
      for (final InkStroke stroke in candidates) {
        if (eraseHighlighterOnly && stroke.kind != StrokeKind.highlighter) {
          continue;
        }
        if (!_eraserBounds.canHit(stroke, point, size, radius)) continue;
        final bool usePointCut =
            mode == EraserMode.point &&
            stroke.text == null &&
            stroke.kind != StrokeKind.image;
        final List<InkStroke>? cuts = usePointCut
            ? cutInkStrokeOutsideCircle(stroke, point, size, radius)
            : null;
        if (usePointCut) {
          if (cuts == null) continue;
        } else if (!strokeHits(stroke)) {
          continue;
        }
        before ??= _historyTransactionStart ?? _captureHistory();
        anyChanged = true;
        if (stroke.kind == StrokeKind.image) imagesChanged = true;
        stepReplacements[stroke] = usePointCut ? cuts! : const <InkStroke>[];
      }

      if (stepReplacements.isEmpty) continue;

      // 单遍原地应用本次采样的全部删除/切分，避免多次 removeAt/insertAll 造成 O(K*N) 数组搬移。
      if (stepReplacements.length == 1) {
        final entry = stepReplacements.entries.single;
        final int idx = strokes.indexOf(entry.key);
        if (idx >= 0) {
          if (entry.value.isEmpty) {
            strokes.removeAt(idx);
          } else {
            strokes
              ..removeAt(idx)
              ..insertAll(idx, entry.value);
          }
        }
      } else {
        final List<InkStroke> next = <InkStroke>[];
        for (final InkStroke s in strokes) {
          final List<InkStroke>? rep = stepReplacements[s];
          if (rep == null) {
            next.add(s);
          } else if (rep.isNotEmpty) {
            next.addAll(rep);
          }
        }
        strokes
          ..clear()
          ..addAll(next);
      }

      for (final entry in stepReplacements.entries) {
        final oldStroke = entry.key;
        final cuts = entry.value;
        _eraserBounds.remove(oldStroke);
        _strokeJsonCache.remove(oldStroke);
        removedAll.add(oldStroke);
        for (final cut in cuts) {
          _eraserBounds.addIfIndexed(cut);
        }
        // 合并多采样链式切分：若本次擦除的 oldStroke 本身是本帧前一次采样切出来的临时片段，
        // 则更新其根原笔画的替换结果，保持 tileReplacements 键始终属于切分前已在瓦片里的对象。
        bool merged = false;
        for (final root in tileReplacements.entries) {
          final idx = root.value.indexOf(oldStroke);
          if (idx >= 0) {
            final updatedList = List<InkStroke>.of(root.value)
              ..removeAt(idx)
              ..insertAll(idx, cuts);
            tileReplacements[root.key] = updatedList;
            merged = true;
            break;
          }
        }
        if (!merged) {
          tileReplacements[oldStroke] = cuts;
        }
      }
    }

    if (anyChanged) {
      if (selectedStrokes.isNotEmpty) {
        selectedStrokes.removeWhere(removedAll.contains);
      }
      _commitHistoryChange(before!);
      final int nextRevision = _committedRevision.value + 1;
      final int nextStructureEpoch = _committedStructureEpoch + 1;
      // 先利用尚在缓存里的旧笔画包围盒完成瓦片局部差分，再淘汰被删笔画的 Picture/边界缓存。
      _tileCache.applyStrokeReplacements(
        tileReplacements,
        strokes,
        nextRevision,
        nextStructureEpoch,
        _committedRenderCache,
      );
      _committedRenderCache.evict(removedAll);
      _committedStructureEpoch = nextStructureEpoch;
      if (imagesChanged) _imageRevision.value++;
      if (_historyTransactionStart != null) {
        // 手势中只刷新笔迹层；状态栏和保存队列在松手时更新一次。
        _committedRevision.value = nextRevision;
        _selectionChanged(notifyToolbar: false);
      } else {
        finishTextRelocation();
        _committedRevision.value = nextRevision;
        _selectionChanged();
        onCommitted();
      }
    }
    return anyChanged;
  }

  /// 开始套索并保存首点，结束时才根据闭合区域更新选择。
  void beginLasso(InkPoint point) {
    _rectangularLasso = false;
    selectedStrokes.clear();
    lassoPoints
      ..clear()
      ..add(point);
    _selectionChanged();
  }

  /// 追加套索采样点，保留当前输入轨迹供选择预览。
  void appendLasso(InkPoint point) {
    if (lassoPoints.isEmpty) return;
    final InkPoint previous = lassoPoints.last;
    final double dx = point.x - previous.x;
    final double dy = point.y - previous.y;
    // 套索无需保存每个触摸采样，适度抽稀能降低命中计算和重绘负担。
    if (dx * dx + dy * dy < 0.000004) return;
    lassoPoints.add(point);
    _selectionChanged(notifyToolbar: false);
  }

  /// 由起止点重建矩形套索区域，和自由套索共享后续命中逻辑。
  void setRectangleLasso(InkPoint start, InkPoint end) {
    _rectangularLasso = true;
    final double left = math.min(start.x, end.x);
    final double top = math.min(start.y, end.y);
    final double right = math.max(start.x, end.x);
    final double bottom = math.max(start.y, end.y);
    lassoPoints
      ..clear()
      ..addAll(<InkPoint>[
        InkPoint(left, top, start.pressure),
        InkPoint(right, top, start.pressure),
        InkPoint(right, bottom, start.pressure),
        InkPoint(left, bottom, start.pressure),
        InkPoint(left, top, start.pressure),
      ]);
    _selectionChanged(notifyToolbar: false);
  }

  /// 结束套索采样，结合类型过滤与空间命中得到最终选中对象。
  void finishLasso() {
    if (lassoPoints.length >= 3) {
      double left = 1;
      double top = 1;
      double right = 0;
      double bottom = 0;
      for (final InkPoint point in lassoPoints) {
        left = math.min(left, point.x);
        top = math.min(top, point.y);
        right = math.max(right, point.x);
        bottom = math.max(bottom, point.y);
      }
      final Rect lassoBounds = Rect.fromLTRB(left, top, right, bottom);
      final polygon = _rectangularLasso ? null : _InkLassoIndex(lassoPoints);
      for (final InkStroke stroke in strokes) {
        if (stroke.points.isEmpty || !canSelectStroke(stroke)) continue;
        // 先比较包围盒，避免对完全不相邻的笔迹运行多边形检测。
        if (!lassoBounds.overlaps(
          _eraserBounds.bounds(stroke).inflate(0.000001),
        )) {
          continue;
        }
        final bool hits = _rectangularLasso
            ? stroke.points.any(
                    (InkPoint point) =>
                        lassoBounds.contains(Offset(point.x, point.y)),
                  ) ||
                  _strokeCrossesRectangle(stroke, lassoBounds)
            : stroke.points.any(polygon!.contains);
        if (hits) selectedStrokes.add(stroke);
      }
    }
    lassoPoints.clear();
    _rectangularLasso = false;
    _selectionChanged();
  }

  /// 检测笔画线段与矩形相交，解决穿过框但所有采样点都在框外的情况。
  bool _strokeCrossesRectangle(InkStroke stroke, Rect rectangle) {
    for (int index = 1; index < stroke.points.length; index++) {
      final InkPoint a = stroke.points[index - 1];
      final InkPoint b = stroke.points[index];
      final double dx = b.x - a.x;
      final double dy = b.y - a.y;
      final List<double> p = <double>[-dx, dx, -dy, dy];
      final List<double> q = <double>[
        a.x - rectangle.left,
        rectangle.right - a.x,
        a.y - rectangle.top,
        rectangle.bottom - a.y,
      ];
      double enter = 0;
      double exit = 1;
      bool outside = false;
      // 用 Liang–Barsky 裁剪检测穿过选区的线段，包括两端均在框外的情况。
      for (int edge = 0; edge < 4; edge++) {
        if (p[edge].abs() < 1e-12) {
          if (q[edge] < 0) outside = true;
          continue;
        }
        final double t = q[edge] / p[edge];
        if (p[edge] < 0) {
          enter = math.max(enter, t);
        } else {
          exit = math.min(exit, t);
        }
      }
      if (!outside && enter <= exit) return true;
    }
    return false;
  }

  /// 根据命中把手、边框与选区确定平移/缩放/旋转类型，保存起始几何；未命中时返回 null。
  SelectionTransform? beginSelectionTransform(
    InkPoint point,
    Size size, {
    double hitRadius = 64,
    bool includeInterior = true,
  }) {
    final Rect? bounds = selectionBounds;
    if (bounds == null) return null;
    // 控制柄使用固定屏幕尺寸，命中半径需换算为页面坐标。
    final double inverseScale = 1 / selectionViewScale;
    final double padding = _selectionPaddingScreen * inverseScale;
    final double handleX = bounds.right * size.width + padding;
    final double handleY = bounds.bottom * size.height + padding;
    final double dx = point.x * size.width - handleX;
    final double dy = point.y * size.height - handleY;
    final double scaleDistanceSquared = dx * dx + dy * dy;
    final bool singleImage =
        selectedStrokes.length == 1 &&
        selectedStrokes.single.kind == StrokeKind.image;
    // 小图的内部要留出移动区域，避免较大的控制柄热区盖住整张图。
    final bool insideImage =
        singleImage && bounds.contains(Offset(point.x, point.y));
    final double localHitRadius =
        (insideImage
            ? 0.0
            : singleImage
            ? math.min(18.0, hitRadius)
            : hitRadius) *
        inverseScale;
    final bool onScaleHandle =
        scaleDistanceSquared <= localHitRadius * localHitRadius;
    final double rotateX = bounds.center.dx * size.width;
    final double rotateY = math.max(
      _selectionHandleRadiusScreen * inverseScale,
      bounds.top * size.height -
          padding -
          _selectionRotateGapScreen * inverseScale,
    );
    final double rotateDx = point.x * size.width - rotateX;
    final double rotateDy = point.y * size.height - rotateY;
    final double rotateDistanceSquared =
        rotateDx * rotateDx + rotateDy * rotateDy;
    final bool onRotateHandle =
        rotateDistanceSquared <= localHitRadius * localHitRadius &&
        (!onScaleHandle || rotateDistanceSquared < scaleDistanceSquared);
    final double edgePadding = math.max(
      18 * inverseScale / size.width,
      18 * inverseScale / size.height,
    );
    final Rect expanded = bounds.inflate(edgePadding);
    final Offset localPoint = Offset(point.x, point.y);
    final bool hasInterior =
        bounds.width > edgePadding * 2 && bounds.height > edgePadding * 2;
    final bool insideMoveArea = includeInterior
        ? expanded.contains(localPoint)
        : hasInterior &&
              expanded.contains(localPoint) &&
              !bounds.deflate(edgePadding).contains(localPoint);
    if (!onRotateHandle && !onScaleHandle && !insideMoveArea) {
      return null;
    }
    // 旋转柄优先于缩放柄，内容很小时两个命中圆重叠也不会选错操作。
    _selectionTransform = onRotateHandle
        ? SelectionTransform.rotate
        : onScaleHandle
        ? SelectionTransform.scale
        : SelectionTransform.move;
    // 拖动开始时只保存一次原始点；后续帧始终从该快照计算，
    // 避免连续缩放和旋转积累浮点误差。
    beginHistoryTransaction(captureSelectedPoints: true);
    _transformStart = point;
    _transformBounds = bounds;
    _transformStartAngle = math.atan2(
      point.y * size.height - bounds.center.dy * size.height,
      point.x * size.width - bounds.center.dx * size.width,
    );
    _selectionChangedDuringDrag = false;
    _transformOrigin
      ..clear()
      ..addEntries(
        selectedStrokes.map(
          (InkStroke stroke) => MapEntry<InkStroke, List<InkPoint>>(
            stroke,
            List<InkPoint>.of(stroke.points),
          ),
        ),
      );
    return _selectionTransform;
  }
}
