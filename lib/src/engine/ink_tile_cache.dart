part of 'ink_canvas.dart';

/// 页面尺寸、瓦片区域、内容代次、栅格密度、模板纸色策略与分段编号（-1 表示整块瓦片）。
typedef _InkRasterKey = (Size, Rect, int, double, bool?, int);

/// 不含内容代次的瓦片槽位键，用于在同位置新版本生成后立即淘汰过期位图并支持增量追加。
typedef _InkRasterSlotKey = (Size, Rect, double, bool?, int);

/// 不含内容代次与密度的瓦片表面键，用于缩放跨越密度阈值时先回退复用已有密度位图。
typedef _InkRasterSurfaceKey = (Size, Rect, bool?, int);

// 相邻缓存块预留两圈物理像素，避免非整数缩放时滤镜采到透明边缘而露白缝。
/// _inkRasterGutter：瓦片光栅化时额外保留的物理像素边缘，避免分数缩放时采样出接缝。
const double _inkRasterGutter = 2;

/// 含荧光笔瓦片中连续普通笔画达到该数量时单独栅格化，避免少量荧光笔拖垮整块瓦片缓存。
const int _inkHighlighterRunRasterThreshold = 8;

/// 将原始显示密度量化并限制，减少细小缩放变化引发整批瓦片重建。
double _inkRasterDensity(double raw) => math
    .pow(2, (math.log(math.max(.125, raw)) / math.ln2 * 2).ceil() / 2)
    .toDouble();

/// 根据栅格密度计算逻辑瓦片边长；经济模式合并小瓦片，减少组件与合成批次。
double _inkTileExtent(double density, {bool economical = false}) =>
    (economical ? 256 : 128) /
    math.pow(
      2,
      math.max(0, (math.log(math.max(1, density / 8)) / math.ln2).ceil()),
    );

/// 以固定折叠顺序计算笔画列表的修订哈希，使全量构建与增量追加产生完全一致的修订号。
int _foldTileRevision(
  int seed,
  Iterable<InkStroke> strokes,
  _InkStrokeRenderCache cache,
) {
  var hash = seed;
  for (final stroke in strokes) {
    hash = Object.hash(hash, stroke, cache.version(stroke));
  }
  return hash;
}

/// 含荧光笔瓦片拆分出的连续分段；普通段可离屏栅格化，荧光笔段保持正片叠底顺序直接绘制。
class _InkTileRun {
  /// 记录分段类型、笔画列表、独立修订号与分段编号。
  const _InkTileRun({
    required this.index,
    required this.isHighlighter,
    required this.strokes,
    required this.revision,
  });

  /// index：该分段在当前瓦片中的顺序编号，用于隔离同瓦片不同普通段的栅格槽位。
  final int index;

  /// isHighlighter：是否为需要正片叠底的荧光笔分段。
  final bool isHighlighter;

  /// strokes：当前分段包含的笔画集合，保持原始叠放顺序。
  final List<InkStroke> strokes;

  /// revision：该分段的独立内容修订号，混入分段编号避免与整块瓦片修订碰撞。
  final int revision;

  /// 只有足够密集的非荧光笔分段才值得分配离屏位图。
  bool get shouldRasterize =>
      !isHighlighter && strokes.length >= _inkHighlighterRunRasterThreshold;
}

class _InkTileData {
  /// 建立空间瓦片描述，收集相关笔画并结合其显示版本形成可增量复现的修订标识。
  _InkTileData(
    this.cell,
    this.rect,
    this.strokes,
    _InkStrokeRenderCache cache, {
    int? revision,
    bool? hasHighlighter,
  }) : revision =
           revision ?? _foldTileRevision(cache.epoch, strokes, cache),
       hasHighlighter =
           hasHighlighter ??
           strokes.any((s) => s.kind == StrokeKind.highlighter);

  /// 仅对追加的尾部笔画更新瓦片数据，避免每落一笔重算整块瓦片的修订哈希。
  factory _InkTileData.appended(
    _InkTileData previous,
    List<InkStroke> added,
    _InkStrokeRenderCache cache,
  ) {
    final nextStrokes = List<InkStroke>.of(previous.strokes)..addAll(added);
    return _InkTileData(
      previous.cell,
      previous.rect,
      nextStrokes,
      cache,
      revision: _foldTileRevision(previous.revision, added, cache),
      hasHighlighter:
          previous.hasHighlighter ||
          added.any((s) => s.kind == StrokeKind.highlighter),
    );
  }

  /// cell：瓦片在固定空间网格中的列、行编号。
  final (int, int) cell;

  /// rect：瓦片覆盖的页面逻辑矩形，绘制与命中必须使用同一坐标系。
  final Rect rect;

  /// strokes：当前对象持有的笔画集合，元素坐标和宽度遵循 InkStroke 数据约定。
  final List<InkStroke> strokes;

  /// revision：该显示数据的修订编号，内容变化后旧缓存键失效。
  final int revision;

  /// hasHighlighter：瓦片是否包含透明荧光笔，影响合成与重绘路径。
  final bool hasHighlighter;

  /// _runs：惰性拆分的荧光笔/普通笔画分段，仅在包含荧光笔的瓦片中创建。
  List<_InkTileRun>? _runs;

  /// 按原始绘制顺序把含荧光笔的瓦片拆成若干连续段，使密集普通笔画仍可离屏缓存而不破坏正片叠底。
  List<_InkTileRun> runs(_InkStrokeRenderCache cache) {
    final existing = _runs;
    if (existing != null) return existing;
    final result = <_InkTileRun>[];
    var runIndex = 0;
    var start = 0;
    while (start < strokes.length) {
      final isHl = strokes[start].kind == StrokeKind.highlighter;
      var end = start + 1;
      while (end < strokes.length &&
          (strokes[end].kind == StrokeKind.highlighter) == isHl) {
        end++;
      }
      final slice = strokes.sublist(start, end);
      final rev = isHl
          ? 0
          : Object.hash(
              0x52554e,
              runIndex,
              _foldTileRevision(cache.epoch, slice, cache),
            );
      result.add(
        _InkTileRun(
          index: runIndex,
          isHighlighter: isHl,
          strokes: slice,
          revision: rev,
        ),
      );
      runIndex++;
      start = end;
    }
    return _runs = result;
  }
}

/// 单张已缓存瓦片位图及其来源元数据，支持同槽位淘汰、增量追加和跨密度缩放回退。
class _InkRasterEntry {
  const _InkRasterEntry({
    required this.key,
    required this.image,
    required this.bytes,
    required this.strokeCount,
    required this.lastStroke,
    required this.structureEpoch,
    required this.cacheEpoch,
  });

  /// key：完整的栅格身份键。
  final _InkRasterKey key;

  /// image：GPU 栅格位图，由 _InkTileCache 拥有并在淘汰或清空时 dispose。
  final ui.Image image;

  /// bytes：估算占用的 RGBA 显存字节数。
  final int bytes;

  /// strokeCount：生成本位图时该瓦片（或分段）包含的笔画数。
  final int strokeCount;

  /// lastStroke：生成本位图时最后一条笔画对象，用于增量追加时的前缀校验。
  final InkStroke? lastStroke;

  /// structureEpoch：生成本位图时控制器的非追加结构代次，结构变更后禁止增量叠加。
  final int structureEpoch;

  /// cacheEpoch：生成本位图时的渲染缓存整体代次。
  final int cacheEpoch;

  /// revision：对应的内容修订号。
  int get revision => key.$3;

  /// density：本位图生成时使用的栅格密度。
  double get density => key.$4;
}

/// 某个 (页面尺寸, 瓦片网格) 下的空间索引快照，支持 O(1) 尾部追加更新。
class _InkTileLayoutState {
  _InkTileLayoutState({
    required this.revision,
    required this.structureEpoch,
    required this.cacheEpoch,
    required this.strokesRef,
    required this.strokeCount,
    required this.lastStroke,
    required this.cellSlot,
    required this.tiles,
  });

  /// revision：对应的 _committedRevision 值。
  int revision;

  /// structureEpoch：对应的非追加结构代次。
  int structureEpoch;

  /// cacheEpoch：对应的 _InkStrokeRenderCache.epoch。
  int cacheEpoch;

  /// strokesRef：布局建立时引用的笔画列表实例。
  List<InkStroke> strokesRef;

  /// strokeCount：已纳入空间网格的笔画数量。
  int strokeCount;

  /// lastStroke：已纳入的最后一条笔画，用于二次确认前缀未被替换。
  InkStroke? lastStroke;

  /// cellSlot：网格坐标到 tiles 列表下标的映射，增量更新时只改受影响的几个单元。
  final Map<(int, int), int> cellSlot;

  /// tiles：当前所有非空瓦片数据列表。
  final List<_InkTileData> tiles;
}

class _InkTileCache {
  /// limitBytes：瓦片图像缓存的字节上限，预算调整后立即尝试淘汰。
  int limitBytes = 48 * 1024 * 1024;

  static _InkRasterSlotKey _slotKey(_InkRasterKey key) =>
      (key.$1, key.$2, key.$4, key.$5, key.$6);

  static _InkRasterSurfaceKey _surfaceKey(_InkRasterKey key) =>
      (key.$1, key.$2, key.$5, key.$6);

  /// 把 MB 预算换算为字节并立即淘汰超预算图像，原笔迹集合不受影响。
  void setBudget(int megabytes) {
    limitBytes = megabytes.clamp(8, 96) * 1024 * 1024;
    _trim(0);
  }

  /// 释放单条缓存并同步清理槽位与跨密度索引，确保不存在悬空已释放图像引用。
  void _evictEntry(_InkRasterKey key) {
    final old = _images.remove(key);
    if (old == null) return;
    _bytes -= old.bytes;
    final slot = _slotKey(key);
    if (identical(_slotLatest[slot], old)) {
      _slotLatest.remove(slot);
    }
    final surface = _surfaceKey(key);
    final list = _surfaceLatest[surface];
    if (list != null) {
      list.removeWhere((entry) => identical(entry, old));
      if (list.isEmpty) _surfaceLatest.remove(surface);
    }
    old.image.dispose();
  }

  /// 为 incoming 字节的新图像腾出空间，淘汰时显式释放旧 GPU 图像。
  void _trim(int incoming) {
    while (_images.isNotEmpty && _bytes + incoming > limitBytes) {
      // 淘汰条目后必须 dispose 图像，仅从映射移除不会释放底层图形资源。
      _evictEntry(_images.keys.first);
    }
  }

  /// _images：栅格缓存键到条目（含 GPU 图像）的 LRU 映射，移除条目时必须 dispose 图像。
  final _images = <_InkRasterKey, _InkRasterEntry>{};

  /// _slotLatest：同一瓦片位置与密度的最新条目，用于立即淘汰过期修订和增量追加。
  final _slotLatest = <_InkRasterSlotKey, _InkRasterEntry>{};

  /// _surfaceLatest：同一瓦片位置跨密度的条目集合，缩放跨越密度阈值时提供临时回退位图。
  final _surfaceLatest = <_InkRasterSurfaceKey, List<_InkRasterEntry>>{};

  /// _layouts：根据尺寸与网格参数缓存的可增量更新瓦片布局。
  final _layouts = <(Size, double), _InkTileLayoutState>{};

  /// _pending：已经排队但尚未完成的任务，按键合并，避免重复创建同一结果。
  final _pending = <_InkRasterKey, Future<bool>>{};

  /// _queue：串行任务链，前一次失败通过调用方捕获后不阻塞后续任务。
  Future<void> _queue = Future.value();

  /// _bytes：当前缓存估算占用字节数，随创建、淘汰和清空同步更新；_generation：任务代次；异步结果必须与当前代次一致才能提交，作废缓存时递增。
  int _bytes = 0, _generation = 0;

  /// _disposed：所属缓存是否已释放，异步任务返回后不能再提交资源。
  bool _disposed = false;

  /// preparedCount：测试记录的已完成光栅准备次数，不影响业务判定。
  int preparedCount = 0;

  /// 按页面尺寸、笔画修订和空间网格生成可复用瓦片布局。
  /// 原先每次落笔都从头遍历整页全部笔画重建网格（O(N)）；当仅为尾部追加且结构代次未变时，
  /// 只索引新增笔画并原地替换受影响的 1–4 个瓦片，将落笔布局开销降为 O(1)。
  List<_InkTileData> layout(
    Size size,
    List<InkStroke> strokes,
    int revision,
    int structureEpoch,
    _InkStrokeRenderCache cache,
    double extent,
  ) {
    final key = (size, extent);
    final old = _layouts.remove(key);
    if (old != null &&
        old.revision == revision &&
        old.structureEpoch == structureEpoch &&
        old.cacheEpoch == cache.epoch &&
        identical(old.strokesRef, strokes)) {
      _layouts[key] = old;
      return old.tiles;
    }

    final bool canAppend =
        old != null &&
        old.structureEpoch == structureEpoch &&
        old.cacheEpoch == cache.epoch &&
        identical(old.strokesRef, strokes) &&
        strokes.length > old.strokeCount &&
        (old.strokeCount == 0 ||
            identical(strokes[old.strokeCount - 1], old.lastStroke));

    if (canAppend) {
      // 仅收集新增笔画触及的网格单元，其余未改动瓦片直接复用原对象与原修订号。
      final touched = <(int, int), List<InkStroke>>{};
      for (var i = old.strokeCount; i < strokes.length; i++) {
        final stroke = strokes[i];
        if (stroke.kind == StrokeKind.image && stroke.text == null) continue;
        final rect = cache.bounds(stroke, size).intersect(Offset.zero & size);
        if (rect.isEmpty) continue;
        for (
          var y = (rect.top / extent).floor();
          y <= (rect.bottom / extent).floor();
          y++
        ) {
          for (
            var x = (rect.left / extent).floor();
            x <= (rect.right / extent).floor();
            x++
          ) {
            (touched[(x, y)] ??= []).add(stroke);
          }
        }
      }
      for (final entry in touched.entries) {
        final existingSlot = old.cellSlot[entry.key];
        if (existingSlot != null) {
          old.tiles[existingSlot] = _InkTileData.appended(
            old.tiles[existingSlot],
            entry.value,
            cache,
          );
        } else {
          final tile = _InkTileData(
            entry.key,
            Rect.fromLTWH(
              entry.key.$1 * extent,
              entry.key.$2 * extent,
              extent,
              extent,
            ).intersect(Offset.zero & size),
            entry.value,
            cache,
          );
          old.cellSlot[entry.key] = old.tiles.length;
          old.tiles.add(tile);
        }
      }
      old
        ..revision = revision
        ..strokeCount = strokes.length
        ..lastStroke = strokes.isEmpty ? null : strokes.last;
      _layouts[key] = old;
      return old.tiles;
    }

    // 结构性变更（擦除、撤销、变换、换页）执行完整网格重建。
    final cells = <(int, int), List<InkStroke>>{};
    for (final stroke in strokes) {
      if (stroke.kind == StrokeKind.image && stroke.text == null) continue;
      final rect = cache.bounds(stroke, size).intersect(Offset.zero & size);
      if (rect.isEmpty) continue;
      for (
        var y = (rect.top / extent).floor();
        y <= (rect.bottom / extent).floor();
        y++
      ) {
        for (
          var x = (rect.left / extent).floor();
          x <= (rect.right / extent).floor();
          x++
        ) {
          (cells[(x, y)] ??= []).add(stroke);
        }
      }
    }
    final cellSlot = <(int, int), int>{};
    final result = <_InkTileData>[];
    for (final entry in cells.entries) {
      cellSlot[entry.key] = result.length;
      result.add(
        _InkTileData(
          entry.key,
          Rect.fromLTWH(
            entry.key.$1 * extent,
            entry.key.$2 * extent,
            extent,
            extent,
          ).intersect(Offset.zero & size),
          entry.value,
          cache,
        ),
      );
    }
    _layouts[key] = _InkTileLayoutState(
      revision: revision,
      structureEpoch: structureEpoch,
      cacheEpoch: cache.epoch,
      strokesRef: strokes,
      strokeCount: strokes.length,
      lastStroke: strokes.isEmpty ? null : strokes.last,
      cellSlot: cellSlot,
      tiles: result,
    );
    while (_layouts.length > 2) {
      _layouts.remove(_layouts.keys.first);
    }
    return result;
  }

  /// 橡皮整笔删除或局部切分时，仅原地更新被改动笔画触及的 1–4 个空间瓦片。
  /// 原先每次擦除推进 structureEpoch 后，下一帧 layout() 都会遍历整页全部 3,000+ 笔画重建网格；
  /// 由于切分后的子片段包围盒必然被原笔画包围盒包含，只需在原笔画所在格内按原顺序替换为子片段，
  /// 其余未受影响瓦片直接复用对象与光栅缓存，保持完全一致的叠放顺序与修订号。
  void applyStrokeReplacements(
    Map<InkStroke, List<InkStroke>> replacements,
    List<InkStroke> strokes,
    int nextRevision,
    int nextStructureEpoch,
    _InkStrokeRenderCache cache,
  ) {
    if (replacements.isEmpty || _layouts.isEmpty) return;
    for (final entry in _layouts.entries) {
      final (size, extent) = entry.key;
      final state = entry.value;
      if (!identical(state.strokesRef, strokes) ||
          state.cacheEpoch != cache.epoch) {
        continue;
      }
      final affectedCells = <(int, int)>{};
      for (final oldStroke in replacements.keys) {
        if (oldStroke.kind == StrokeKind.image && oldStroke.text == null) {
          continue;
        }
        final rect = cache.bounds(oldStroke, size).intersect(Offset.zero & size);
        if (rect.isEmpty) continue;
        for (
          var y = (rect.top / extent).floor();
          y <= (rect.bottom / extent).floor();
          y++
        ) {
          for (
            var x = (rect.left / extent).floor();
            x <= (rect.right / extent).floor();
            x++
          ) {
            affectedCells.add((x, y));
          }
        }
      }
      bool removedAnyTile = false;
      for (final cell in affectedCells) {
        final slot = state.cellSlot[cell];
        if (slot == null) continue;
        final tile = state.tiles[slot];
        final updated = <InkStroke>[];
        bool cellChanged = false;
        for (final s in tile.strokes) {
          final cuts = replacements[s];
          if (cuts == null) {
            updated.add(s);
          } else {
            cellChanged = true;
            for (final cut in cuts) {
              if (cut.kind == StrokeKind.image && cut.text == null) continue;
              final cutRect = cache
                  .bounds(cut, size)
                  .intersect(Offset.zero & size);
              if (!cutRect.isEmpty && cutRect.overlaps(tile.rect)) {
                updated.add(cut);
              }
            }
          }
        }
        if (!cellChanged) continue;
        if (updated.isEmpty) {
          // 该瓦片已清空，先标记移除，稍后紧凑化 cellSlot 映射。
          state.cellSlot.remove(cell);
          state.tiles[slot] = _InkTileData(
            cell,
            Rect.zero,
            const <InkStroke>[],
            cache,
            revision: 0,
            hasHighlighter: false,
          );
          removedAnyTile = true;
        } else {
          state.tiles[slot] = _InkTileData(cell, tile.rect, updated, cache);
        }
      }
      if (removedAnyTile) {
        final compacted = <_InkTileData>[];
        state.cellSlot.clear();
        for (final tile in state.tiles) {
          if (tile.strokes.isEmpty) continue;
          state.cellSlot[tile.cell] = compacted.length;
          compacted.add(tile);
        }
        state.tiles
          ..clear()
          ..addAll(compacted);
      }
      state
        ..revision = nextRevision
        ..structureEpoch = nextStructureEpoch
        ..strokeCount = strokes.length
        ..lastStroke = strokes.isEmpty ? null : strokes.last;
    }
  }

  /// 查询精确匹配的可用栅格图并维护最近使用次序；未命中返回 null。
  ui.Image? image(_InkRasterKey key) {
    final result = _images.remove(key);
    if (result != null) _images[key] = result;
    return result?.image;
  }

  /// 查找可用于增量叠加的同槽位前缀位图：结构代次与缓存代次未变、前缀笔画一致且无荧光笔时，
  /// 绘制与后台光栅化只需先贴底图再画尾部新增的几笔，避免重画整块瓦片的数百条历史笔画。
  _InkRasterEntry? incrementalBase(
    _InkRasterKey key,
    List<InkStroke> strokes, {
    required bool hasHighlighter,
    required int structureEpoch,
    required int cacheEpoch,
  }) {
    if (hasHighlighter) return null;
    final entry = _slotLatest[_slotKey(key)];
    if (entry == null || entry.revision == key.$3) return null;
    if (entry.structureEpoch != structureEpoch ||
        entry.cacheEpoch != cacheEpoch ||
        entry.strokeCount <= 0 ||
        entry.strokeCount >= strokes.length) {
      return null;
    }
    if (!identical(strokes[entry.strokeCount - 1], entry.lastStroke)) {
      return null;
    }
    // 命中前缀位图时推进其 LRU 顺序，防止连续书写期间被误淘汰。
    final refreshed = _images.remove(entry.key);
    if (refreshed != null) _images[entry.key] = refreshed;
    return entry;
  }

  /// 查找同内容修订、不同密度的已缓存位图，供缩放跨越密度档位时先用 GPU 平滑缩放显示，
  /// 避免整页瓦片同时退回矢量重绘造成缩放卡顿。
  _InkRasterEntry? fallbackImage(_InkRasterKey key) {
    final candidates = _surfaceLatest[_surfaceKey(key)];
    if (candidates == null || candidates.isEmpty) return null;
    final targetRevision = key.$3;
    final targetDensity = key.$4;
    _InkRasterEntry? bestHigher;
    _InkRasterEntry? bestLower;
    for (final entry in candidates) {
      if (entry.revision != targetRevision) continue;
      if (entry.density >= targetDensity) {
        if (bestHigher == null || entry.density < bestHigher.density) {
          bestHigher = entry;
        }
      } else {
        if (bestLower == null || entry.density > bestLower.density) {
          bestLower = entry;
        }
      }
    }
    final chosen = bestHigher ?? bestLower;
    if (chosen != null) {
      final refreshed = _images.remove(chosen.key);
      if (refreshed != null) _images[chosen.key] = refreshed;
    }
    return chosen;
  }

  /// 合并同键的异步光栅任务并串行生成图像；提交前检查代次和释放状态，过期图像必须 dispose。
  /// 若提供 [resolveBase] 且命中同槽位前缀位图，先 1:1 复制旧位图再仅绘制新增尾部笔画；
  /// 新位图提交后立即淘汰同槽位的旧修订位图，防止连续书写堆积死缓存把页面其他瓦片挤出显存。
  Future<bool> prepare(
    _InkRasterKey key,
    Rect rect,
    bool Function() isCurrent,
    void Function(Canvas canvas, _InkRasterEntry? base) draw, {
    _InkRasterEntry? Function()? resolveBase,
    required int strokeCount,
    required InkStroke? lastStroke,
    required int structureEpoch,
    required int cacheEpoch,
    Future<bool> Function()? waitForTurn,
  }) {
    if (_disposed || !isCurrent()) return Future.value(false);
    if (_images.containsKey(key)) return Future.value(true);
    // 同一个栅格身份已有任务时共享 Future，避免重复排队与纹理上传。
    final pending = _pending[key];
    if (pending != null) return pending;
    // 捕获本次代次；清空、换页或释放后，任务即使完成也不能提交。
    final generation = _generation;
    // 输出宽度按显示密度和 gutter 计算，gutter 防止分数缩放采样出现接缝。
    final width = math.max(
      1,
      (rect.width * key.$4 + _inkRasterGutter * 2).ceil(),
    );
    // 输出高度同样包含额外采样边缘，最终显示仍裁到真实瓦片矩形。
    final height = math.max(
      1,
      (rect.height * key.$4 + _inkRasterGutter * 2).ceil(),
    );
    if (width > 2048 || height > 2048) return Future.value(false);
    final result = _queue
        .then((_) async {
          if (_disposed || generation != _generation || !isCurrent()) {
            return false;
          }
          if (_images.containsKey(key)) return true;
          if (waitForTurn != null && !await waitForTurn()) return false;
          if (_disposed || generation != _generation || !isCurrent()) {
            return false;
          }
          if (_images.containsKey(key)) return true;
          final base = resolveBase?.call();
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder);
          if (base != null &&
              base.image.width == width &&
              base.image.height == height) {
            // 1:1 像素复制已有前缀位图，再仅补绘新增笔画，保持与整块重绘一致的像素对齐。
            canvas.drawImage(
              base.image,
              Offset.zero,
              Paint()..filterQuality = FilterQuality.none,
            );
          }
          canvas
            ..scale(key.$4)
            ..translate(_inkRasterGutter / key.$4, _inkRasterGutter / key.$4);
          draw(
            canvas,
            base != null &&
                    base.image.width == width &&
                    base.image.height == height
                ? base
                : null,
          );
          // Picture 只用于生成当前图像；转换完成或失败后都应释放。
          final picture = recorder.endRecording();
          ui.Image image;
          try {
            image = await picture.toImage(width, height);
          } finally {
            picture.dispose();
          }
          if (_disposed || generation != _generation || !isCurrent()) {
            image.dispose();
            return false;
          }
          // 同槽位的旧修订位图已不可达，立即释放避免挤占其他活跃瓦片的显存预算。
          final slot = _slotKey(key);
          final superseded = _slotLatest[slot];
          if (superseded != null && superseded.key != key) {
            _evictEntry(superseded.key);
          }
          // RGBA 显示位图按每像素 4 字节估算预算，和原始笔迹点数分开。
          final bytes = width * height * 4;
          _trim(bytes);
          final entry = _InkRasterEntry(
            key: key,
            image: image,
            bytes: bytes,
            strokeCount: strokeCount,
            lastStroke: lastStroke,
            structureEpoch: structureEpoch,
            cacheEpoch: cacheEpoch,
          );
          _images[key] = entry;
          _slotLatest[slot] = entry;
          (_surfaceLatest[_surfaceKey(key)] ??= []).add(entry);
          _bytes += bytes;
          preparedCount++;
          return true;
        })
        .catchError((Object _) => false);
    _pending[key] = result;
    _queue = result.then((_) {
      _pending.remove(key);
    });
    return result;
  }

  /// 作废排队结果并释放全部瓦片图像与布局缓存，避免旧任务完成后重新占用内存。
  void clear() {
    _generation++;
    for (final entry in _images.values) {
      entry.image.dispose();
    }
    _images.clear();
    _slotLatest.clear();
    _surfaceLatest.clear();
    _layouts.clear();
    _pending.clear();
    _bytes = 0;
  }

  /// 标记缓存不可用并执行清理，后续异步任务不得再提交图像。
  void dispose() {
    _disposed = true;
    clear();
  }
}
