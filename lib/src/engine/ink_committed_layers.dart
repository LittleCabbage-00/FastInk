part of 'ink_canvas.dart';

/// 删除、拆分或重排笔迹时，空间瓦片的位置保持固定。
/// 只更新与改动相交的瓦片；拖动页面时合成尺寸受限的图像瓦片。
class _CommittedInkLayers extends StatelessWidget {
  /// 接收可见区域、墨色对比、显示滤镜和渲染档位，组织已提交笔迹的瓦片。
  /// controller：该组件或绘制层使用的控制器，由构造方传入，具体内容遵循声明类型。
  /// strokes：当前对象持有的笔画集合，元素坐标和宽度遵循 InkStroke 数据约定。
  /// displayFilter：深色阅读滤镜；传入瓦片层后直接附着在图像绘制 Paint 上，避免整页离屏 saveLayer。
  const _CommittedInkLayers({
    required this.controller,
    required this.strokes,
    this.paperDark,
    this.displayFilter,
  });

  /// controller：该组件或绘制层使用的控制器，由构造方传入，具体内容遵循声明类型。
  final InkController controller;

  /// strokes：当前对象持有的笔画集合，元素坐标和宽度遵循 InkStroke 数据约定。
  final List<InkStroke> strokes;

  /// 模板纸色策略也参与栅格缓存键，换纸后立即用正确颜色回退绘制。
  final bool? paperDark;

  /// 深色阅读显示滤镜，为空时不附加滤镜。
  final ColorFilter? displayFilter;

  /// 按静态笔迹和可见区域建立瓦片组件，只绘制覆盖当前可见矩形的瓦片，已有子图像尽量复用。
  /// LayoutBuilder 放在 AnimatedBuilder 外层，避免每次落笔或视口更新都在布局阶段触发子树重建。
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = constraints.biggest;
      return AnimatedBuilder(
        animation: Listenable.merge([
          controller.committedRepaint,
          controller._viewRevision,
        ]),
        builder: (context, _) {
          final density = controller._rasterViewScale;
          // 低密度下合并小瓦片，减少组件、裁切、纹理上传和合成批次。
          final extent = controller._tileExtent;
          final tiles = controller._tileCache.layout(
            size,
            identical(strokes, controller.strokes)
                ? controller._displayStrokes
                : strokes,
            controller._committedRevision.value,
            controller._committedStructureEpoch,
            controller._committedRenderCache,
            extent,
          );
          final visible = controller._visiblePageRect ?? (Offset.zero & size);
          return Stack(
            fit: StackFit.expand,
            children: [
              for (final tile in tiles)
                if (!tile.rect.isEmpty && tile.rect.overlaps(visible))
                  Positioned.fromRect(
                    key: ValueKey(('ink-tile', extent, tile.cell)),
                    rect: tile.rect,
                    child: _InkTile(
                      controller: controller,
                      tile: tile,
                      sourceSize: size,
                      density: density,
                      paperDark: paperDark,
                      displayFilter: displayFilter,
                    ),
                  ),
            ],
          );
        },
      );
    },
  );
}

class _InkTile extends StatefulWidget {
  /// 接收瓦片坐标、像素密度和缓存刷新所需的渲染状态。
  /// controller：该组件或绘制层使用的控制器，由构造方传入，具体内容遵循声明类型。
  /// tile：当前组件显示的空间瓦片数据，包含几何范围、笔画与修订号。
  /// sourceSize：原页面的逻辑尺寸，缩略图绘制需先按此尺寸解释坐标。
  /// density：每个页面逻辑像素对应的缓存像素数，控制显示精度与内存量。
  const _InkTile({
    required this.controller,
    required this.tile,
    required this.sourceSize,
    required this.density,
    required this.paperDark,
    this.displayFilter,
  });

  /// controller：该组件或绘制层使用的控制器，由构造方传入，具体内容遵循声明类型。
  final InkController controller;

  /// tile：当前组件显示的空间瓦片数据，包含几何范围、笔画与修订号。
  final _InkTileData tile;

  /// sourceSize：原页面的逻辑尺寸，缩略图绘制需先按此尺寸解释坐标。
  final Size sourceSize;

  /// density：每个页面逻辑像素对应的缓存像素数，控制显示精度与内存量。
  final double density;

  /// 本瓦片的模板纸色明暗，为空时使用原始墨色。
  final bool? paperDark;

  /// 深色阅读滤镜；优先附着在瓦片图像绘制 Paint 上，避免整页离屏渲染。
  final ColorFilter? displayFilter;

  /// 调度当前瓦片的光栅生成和过期检查。
  @override
  State<_InkTile> createState() => _InkTileState();
}

class _InkTileState extends State<_InkTile> {
  /// _timer：尚未执行的延迟任务，更新或释放所属对象时需取消。
  Timer? _timer;

  /// _generation：任务代次；异步结果必须与当前代次一致才能提交，作废缓存时递增。
  int _generation = 0;

  /// 组合原页面尺寸、瓦片矩形、内容修订、显示密度、纸色和整块标志形成栅格身份。
  _InkRasterKey get _key => (
    widget.sourceSize,
    widget.tile.rect,
    widget.tile.revision,
    widget.density,
    widget.paperDark,
    -1,
  );

  /// 为含荧光笔瓦片中的单个普通笔画分段生成独立栅格身份。
  _InkRasterKey _runKey(_InkTileRun run) => (
    widget.sourceSize,
    widget.tile.rect,
    run.revision,
    widget.density,
    widget.paperDark,
    run.index,
  );

  /// 首次挂载瓦片时安排受预算约束的光栅准备；未完成期间保留可用增量或回退显示。
  @override
  void initState() {
    super.initState();
    _schedule();
  }

  /// 瓦片内容、几何或密度变化时使旧生成请求失效并安排新任务。
  @override
  void didUpdateWidget(covariant _InkTile old) {
    super.didUpdateWidget(old);
    if (old.tile.revision != widget.tile.revision ||
        old.sourceSize != widget.sourceSize ||
        old.density != widget.density ||
        old.paperDark != widget.paperDark ||
        old.controller != widget.controller) {
      _schedule();
    }
  }

  /// 合并延迟生成请求：已有前缀位图可增量显示时放宽防抖以合并快速连笔，
  /// 首次冷瓦片保持 60ms 响应；提交前核对代次与缓存生命周期。
  void _schedule() {
    _timer?.cancel();
    final generation = ++_generation;
    final controller = widget.controller;
    final tile = widget.tile;
    if (tile.hasHighlighter) {
      final runs = tile.runs(controller._committedRenderCache);
      final rasterRuns = [
        for (final run in runs)
          if (run.shouldRasterize) run,
      ];
      if (rasterRuns.isEmpty) return;
      _timer = Timer(const Duration(milliseconds: 60), () async {
        var anyPrepared = false;
        final sourceSize = widget.sourceSize;
        final structureEpoch = controller._committedStructureEpoch;
        final cacheEpoch = controller._committedRenderCache.epoch;
        for (final run in rasterRuns) {
          if (!mounted || generation != _generation) return;
          final key = _runKey(run);
          final prepared = await controller._tileCache.prepare(
            key,
            tile.rect,
            () => mounted && generation == _generation,
            (canvas, base) {
              canvas.translate(-tile.rect.left, -tile.rect.top);
              final start = base?.strokeCount ?? 0;
              for (var i = start; i < run.strokes.length; i++) {
                controller._committedRenderCache.paint(
                  canvas,
                  sourceSize,
                  run.strokes[i],
                  paperDark: key.$5,
                );
              }
            },
            resolveBase: () => controller._tileCache.incrementalBase(
              key,
              run.strokes,
              hasHighlighter: false,
              structureEpoch: structureEpoch,
              cacheEpoch: cacheEpoch,
            ),
            strokeCount: run.strokes.length,
            lastStroke: run.strokes.isEmpty ? null : run.strokes.last,
            structureEpoch: structureEpoch,
            cacheEpoch: cacheEpoch,
            waitForTurn: () => controller._waitForRasterTurn(
              () => mounted && generation == _generation,
            ),
          );
          if (prepared) anyPrepared = true;
        }
        if (anyPrepared && mounted && generation == _generation) {
          setState(() {});
        }
      });
      return;
    }

    final hasBase =
        controller._tileCache.incrementalBase(
          _key,
          tile.strokes,
          hasHighlighter: false,
          structureEpoch: controller._committedStructureEpoch,
          cacheEpoch: controller._committedRenderCache.epoch,
        ) !=
        null;
    // 已有前缀底图时绘制只需 O(1) 贴图加尾部新笔，放宽防抖把汉字连笔合并成一次纹理烘培。
    final delay = Duration(milliseconds: hasBase ? 120 : 60);
    _timer = Timer(delay, () async {
      final key = _key;
      final sourceSize = widget.sourceSize;
      final structureEpoch = controller._committedStructureEpoch;
      final cacheEpoch = controller._committedRenderCache.epoch;
      final prepared = await controller._tileCache.prepare(
        key,
        tile.rect,
        () => mounted && generation == _generation,
        (canvas, base) {
          canvas.translate(-tile.rect.left, -tile.rect.top);
          final start = base?.strokeCount ?? 0;
          for (var i = start; i < tile.strokes.length; i++) {
            controller._committedRenderCache.paint(
              canvas,
              sourceSize,
              tile.strokes[i],
              paperDark: key.$5,
            );
          }
        },
        resolveBase: () => controller._tileCache.incrementalBase(
          key,
          tile.strokes,
          hasHighlighter: false,
          structureEpoch: structureEpoch,
          cacheEpoch: cacheEpoch,
        ),
        strokeCount: tile.strokes.length,
        lastStroke: tile.strokes.isEmpty ? null : tile.strokes.last,
        structureEpoch: structureEpoch,
        cacheEpoch: cacheEpoch,
        waitForTurn: () => controller._waitForRasterTurn(
          () => mounted && generation == _generation,
        ),
      );
      if (prepared && mounted && generation == _generation) setState(() {});
    });
  }

  /// 统计当前瓦片（或荧光笔瓦片各普通分段）的精确光栅就绪状态，驱动 CustomPainter 准确刷新。
  int _rasterReadySignature() {
    final cache = widget.controller._tileCache;
    if (!widget.tile.hasHighlighter) {
      return cache.image(_key) != null ? 1 : 0;
    }
    var mask = 0;
    for (final run in widget.tile.runs(
      widget.controller._committedRenderCache,
    )) {
      if (run.shouldRasterize && cache.image(_runKey(run)) != null) {
        mask = Object.hash(mask, run.index, run.revision);
      }
    }
    return mask;
  }

  /// 递增瓦片代次并取消定时器，忽略仍在生成的旧瓦片。
  @override
  void dispose() {
    _generation++;
    _timer?.cancel();
    super.dispose();
  }

  /// 按静态笔迹和可见区域建立瓦片组件，只绘制覆盖当前可见矩形的瓦片，已有子图像尽量复用。
  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: CustomPaint(
      isComplex: true,
      painter: _InkTilePainter(
        widget.controller,
        widget.tile,
        widget.sourceSize,
        _key,
        _rasterReadySignature(),
        widget.controller._economicalRendering,
        widget.displayFilter,
      ),
    ),
  );
}

class _InkTilePainter extends CustomPainter {
  /// 绑定单块数据和缓存键，是否已栅格化决定本帧绘制路径，原笔画保留以供回退。
  _InkTilePainter(
    this.controller,
    this.tile,
    this.sourceSize,
    this.key,
    this.rasterSignature,
    this.economical,
    this.displayFilter,
  );

  /// controller：该组件或绘制层使用的控制器，由构造方传入，具体内容遵循声明类型。
  final InkController controller;

  /// tile：当前组件显示的空间瓦片数据，包含几何范围、笔画与修订号。
  final _InkTileData tile;

  /// sourceSize：原页面的逻辑尺寸，缩略图绘制需先按此尺寸解释坐标。
  final Size sourceSize;

  /// key：缓存或组件身份键；键的各部分共同决定能否复用当前结果。
  final _InkRasterKey key;

  /// rasterSignature：精确光栅缓存就绪签名，后台光栅完成后触发瓦片重绘。
  final int rasterSignature;

  /// economical：是否使用经济显示策略，仅影响缓存和显示路径。
  final bool economical;

  /// displayFilter：深色阅读显示滤镜，直接附着到图像或局部绘制上，避免整页离屏 saveLayer。
  final ColorFilter? displayFilter;

  /// 绘制单张含 gutter 的缓存瓦片位图，支持按实际缓存密度映射到瓦片逻辑矩形。
  void _drawTileImage(
    Canvas canvas,
    Size size,
    ui.Image image,
    double density, {
    ColorFilter? colorFilter,
  }) {
    final paint = Paint()
      ..filterQuality = economical ? FilterQuality.low : FilterQuality.medium;
    if (colorFilter != null) paint.colorFilter = colorFilter;
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(
        0,
        0,
        size.width * density + _inkRasterGutter * 2,
        size.height * density + _inkRasterGutter * 2,
      ),
      (Offset.zero & size).inflate(_inkRasterGutter / density),
      paint,
    );
  }

  /// 绘制一段矢量笔画；存在深色阅读滤镜时仅对当前小瓦片应用局部 saveLayer，不波及整页。
  void _drawVectorStrokes(
    Canvas canvas,
    Size size,
    List<InkStroke> strokes, {
    int start = 0,
    bool applyDisplayFilter = true,
  }) {
    if (start >= strokes.length) return;
    final filter = applyDisplayFilter ? displayFilter : null;
    if (filter != null) {
      canvas.saveLayer(Offset.zero & size, Paint()..colorFilter = filter);
    }
    canvas.save();
    canvas.translate(-tile.rect.left, -tile.rect.top);
    for (var i = start; i < strokes.length; i++) {
      controller._committedRenderCache.paint(
        canvas,
        sourceSize,
        strokes[i],
        paperDark: key.$5,
      );
    }
    canvas.restore();
    if (filter != null) {
      canvas.restore();
    }
  }

  /// 命中精确栅格、增量前缀位图或跨密度回退位图时低成本回放，未命中时再按同坐标绘制矢量。
  @override
  void paint(Canvas canvas, Size size) {
    assert(() {
      controller._debugCommittedPaintCount++;
      return true;
    }());
    canvas.save();
    // 分块的公共边界不能各自做半透明抗锯齿，否则文字会被接缝切出白线。
    canvas.clipRect(Offset.zero & size, doAntiAlias: false);

    if (tile.hasHighlighter) {
      final filter = displayFilter;
      if (filter != null) {
        canvas.saveLayer(Offset.zero & size, Paint()..colorFilter = filter);
      }
      final runs = tile.runs(controller._committedRenderCache);
      final structureEpoch = controller._committedStructureEpoch;
      final cacheEpoch = controller._committedRenderCache.epoch;
      for (final run in runs) {
        if (run.shouldRasterize) {
          final runKey = (
            sourceSize,
            tile.rect,
            run.revision,
            key.$4,
            key.$5,
            run.index,
          );
          final exact = controller._tileCache.image(runKey);
          if (exact != null) {
            _drawTileImage(canvas, size, exact, runKey.$4);
            continue;
          }
          final base = controller._tileCache.incrementalBase(
            runKey,
            run.strokes,
            hasHighlighter: false,
            structureEpoch: structureEpoch,
            cacheEpoch: cacheEpoch,
          );
          if (base != null) {
            _drawTileImage(canvas, size, base.image, base.density);
            _drawVectorStrokes(
              canvas,
              size,
              run.strokes,
              start: base.strokeCount,
              applyDisplayFilter: false,
            );
            continue;
          }
          final fallback = controller._tileCache.fallbackImage(runKey);
          if (fallback != null) {
            _drawTileImage(canvas, size, fallback.image, fallback.density);
            continue;
          }
        }
        _drawVectorStrokes(
          canvas,
          size,
          run.strokes,
          applyDisplayFilter: false,
        );
      }
      if (filter != null) {
        canvas.restore();
      }
      canvas.restore();
      return;
    }

    final image = controller._tileCache.image(key);
    if (image != null) {
      _drawTileImage(canvas, size, image, key.$4, colorFilter: displayFilter);
    } else {
      final base = controller._tileCache.incrementalBase(
        key,
        tile.strokes,
        hasHighlighter: false,
        structureEpoch: controller._committedStructureEpoch,
        cacheEpoch: controller._committedRenderCache.epoch,
      );
      if (base != null) {
        _drawTileImage(
          canvas,
          size,
          base.image,
          base.density,
          colorFilter: displayFilter,
        );
        _drawVectorStrokes(canvas, size, tile.strokes, start: base.strokeCount);
      } else {
        final fallback = controller._tileCache.fallbackImage(key);
        if (fallback != null) {
          _drawTileImage(
            canvas,
            size,
            fallback.image,
            fallback.density,
            colorFilter: displayFilter,
          );
        } else {
          _drawVectorStrokes(canvas, size, tile.strokes);
        }
      }
    }
    canvas.restore();
  }

  /// 瓦片键、光栅就绪状态、显示滤镜或省电档位变化后重绘。
  @override
  bool shouldRepaint(covariant _InkTilePainter old) =>
      old.controller != controller ||
      old.key != key ||
      old.economical != economical ||
      old.rasterSignature != rasterSignature ||
      old.displayFilter != displayFilter;
}
