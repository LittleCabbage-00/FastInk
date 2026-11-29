part of 'ink_canvas.dart';

/// 对屏幕笔迹层应用纸面主题，复用原笔迹绘制与缓存。
Widget _displayInk(Widget child, ColorFilter? filter) =>
    filter == null ? child : ColorFiltered(colorFilter: filter, child: child);

/// 只读的笔迹预览层：在 [child]（页面图像）之上叠加某一页的笔迹和图片。
///
/// 笔迹点和粗细都按页面归一化（见 [InkStroke.width]），整层先在
/// [sourceSize] 的尺度下绘制、再由画布矩阵缩到缩略图，所以任何缩略图尺寸
/// 下粗细都自动正确。[sourceSize] 只需要和页面同比例——它同时决定页面在
/// 预览框里的摆放矩形。为 null 表示布局尚未建立，此时原样返回 [child]。
///
/// [strokes] 的来源按页而定：当前页直接用 [InkController.strokes] 并传
/// [repaint] 实时刷新；其他页传侧栏缓存里的快照，那时不需要 repaint。
/// 正在书写的那一笔只有当前页有，通过 [live] 传入。
///
/// 已提交笔迹和活动笔迹分成两层绘制，且各自套 RepaintBoundary：否则每来
/// 一个采样点都要把整张缩略图和全部已提交笔迹重新光栅化一遍。主画布
/// [InkLayer] 同样是每层一个边界。
///
/// 用 [StackFit.passthrough] 而不是 expand，是让 Stack 跟着 [child] 的
/// 尺寸走。缩略图的外框要贴着页面图像，如果反过来让 Stack 撑满可用宽度，
/// 图像会被 letterbox，外框两侧多出一条空白。
class InkPreview extends StatelessWidget {
  /// 创建按原页面尺寸解释笔迹的只读缩略层，可复用渲染缓存和实时提交信号，不接收页面编辑输入。
  const InkPreview({
    super.key,
    required this.child,
    required this.sourceSize,
    required this.strokes,
    this.repaint,
    this.live,
    this.imagesBuilder,
    this.displayFilter,
    this.paperDark,
  });

  /// child：由当前组件包裹的子组件，布局、绘制或交互能力在外层补充。
  final Widget child;

  /// 预览笔迹的显示滤镜，底图和嵌入图片由调用方独立处理。
  final ColorFilter? displayFilter;

  /// 模板纸色明暗，为空时使用原墨色。
  final bool? paperDark;

  /// 笔迹绘制所参照的页面尺寸：决定页面在预览框里的摆放矩形，
  /// 必须和页面同比例（主画布用的那份布局尺寸即可）。
  final Size? sourceSize;

  /// 这一页已提交的笔迹。
  final List<InkStroke> strokes;

  /// 笔迹变化时通知重绘；静态快照传 null。
  final Listenable? repaint;

  /// 仅当前页：正在书写的那一笔从这里实时取。
  final InkController? live;

  /// 嵌入图片的图层构造器。
  ///
  /// 交给调用方是因为渲染图片要访问文件系统（dart:io），引擎层不该依赖它。
  /// 回调拿到的是页面在缩略图里的实际摆放矩形，按这个尺寸布局就能和笔迹对齐。
  final Widget Function(Rect pageRect)? imagesBuilder;

  /// 将静态笔迹、当前活动笔迹与图片对齐到同一预览矩形，避免底图等比缩放后笔迹仍按整个卡片拉伸。
  @override
  Widget build(BuildContext context) {
    final Size? source = sourceSize;
    if (source == null) return child;
    final InkController? liveController = live;
    final Widget Function(Rect)? images = imagesBuilder;
    return Stack(
      fit: StackFit.passthrough,
      children: <Widget>[
        child,
        if (images != null)
          Positioned.fill(child: IgnorePointer(child: _images(source, images))),
        // 覆盖层只负责显示，不参与命中测试，避免挡住缩略图的点击翻页。
        // 当前页缩略图改用单张受限位图 + 增量追加缓存（_LiveInkThumbnail），
        // 不再在侧栏挂载几十块主画布瓦片 RepaintBoundary 并争抢主瓦片缓存队列。
        if (liveController != null)
          Positioned.fill(
            child: IgnorePointer(
              child: _images(
                source,
                (rect) => _LiveInkThumbnail(
                  controller: liveController,
                  strokes: strokes,
                  sourceSize: source,
                  previewSize: rect.size,
                  paperDark: paperDark,
                  displayFilter: displayFilter,
                ),
              ),
            ),
          )
        else
          Positioned.fill(
            child: IgnorePointer(
              child: _displayInk(
                RepaintBoundary(
                  child: CustomPaint(
                    painter: _InkPreviewStrokesPainter(
                      strokes,
                      source,
                      repaint,
                      cache: liveController?._committedRenderCache,
                      paperDark: paperDark,
                    ),
                    isComplex: true,
                  ),
                ),
                displayFilter,
              ),
            ),
          ),
        if (liveController != null)
          Positioned.fill(
            child: IgnorePointer(
              child: _displayInk(
                RepaintBoundary(
                  child: CustomPaint(
                    painter: _InkPreviewActivePainter(
                      liveController,
                      source,
                      paperDark,
                    ),
                  ),
                ),
                displayFilter,
              ),
            ),
          ),
      ],
    );
  }

  /// 按原页面尺寸布局预览图片，再由显示矩形统一缩放，避免嵌入图片与笔迹错位。
  Widget _images(Size source, Widget Function(Rect) builder) => LayoutBuilder(
    builder: (BuildContext context, BoxConstraints constraints) {
      final Rect rect = _previewPageRect(constraints.biggest, source);
      if (rect.isEmpty) return const SizedBox.shrink();
      return Stack(
        children: <Widget>[
          Positioned(
            left: rect.left,
            top: rect.top,
            width: rect.width,
            height: rect.height,
            child: builder(rect),
          ),
        ],
      );
    },
  );
}

/// 当前页在侧栏中的轻量实时缩略层。
/// 原先侧栏复用主画布 _CommittedInkLayers，为一张 200px 缩略图挂载 35–63 块 RepaintBoundary 瓦片
/// 并共用主瓦片队列；改为单张受限位图 + 增量追加缓存后，主画布拖动/缩放零重建，连续书写仅 O(1) 补绘尾部新笔。
class _LiveInkThumbnail extends StatefulWidget {
  const _LiveInkThumbnail({
    required this.controller,
    required this.strokes,
    required this.sourceSize,
    required this.previewSize,
    required this.paperDark,
    required this.displayFilter,
  });

  /// controller：当前页笔迹控制器，订阅 committedRepaint 并复用其单笔 Picture 缓存。
  final InkController controller;

  /// strokes：当前页已提交笔画列表。
  final List<InkStroke> strokes;

  /// sourceSize：原页面逻辑尺寸，笔画归一化坐标按此尺寸解释。
  final Size sourceSize;

  /// previewSize：缩略图在侧栏里的实际逻辑尺寸。
  final Size previewSize;

  /// paperDark：模板纸色明暗策略。
  final bool? paperDark;

  /// displayFilter：深色阅读滤镜，直接附着在缩略图位图绘制 Paint 上。
  final ColorFilter? displayFilter;

  @override
  State<_LiveInkThumbnail> createState() => _LiveInkThumbnailState();
}

class _LiveInkThumbnailState extends State<_LiveInkThumbnail> {
  /// _image：单张缩略图 GPU 位图，由本 State 拥有并在替换或 dispose 时释放。
  ui.Image? _image;

  /// _timer：延迟烘培缩略图位图的防抖定时器，避免连笔期间频繁离屏光栅化。
  Timer? _timer;

  /// _generation：烘培任务代次，异步结果必须与当前代次一致才能提交。
  int _generation = 0;

  /// _baked*：记录 _image 对应的内容与尺寸身份，用于精确命中和增量追加校验。
  int _bakedRevision = -1;
  int _bakedStructureEpoch = -1;
  int _bakedCacheEpoch = -1;
  int _bakedStrokeCount = 0;
  InkStroke? _bakedLastStroke;
  (int, int) _bakedPixels = (0, 0);
  Size _bakedSourceSize = Size.zero;
  bool? _bakedPaperDark;

  /// _hl*：按修订号与结构代次增量缓存“是否含荧光笔”，避免每次 build 扫描数千条笔画。
  int _hlCheckedRevision = -1;
  int _hlCheckedStructureEpoch = -1;
  int _hlCheckedCount = 0;
  bool _hlCachedResult = false;

  bool _hasHighlighter(List<InkStroke> strokes) {
    final rev = widget.controller._committedRevision.value;
    final epoch = widget.controller._committedStructureEpoch;
    if (_hlCheckedRevision == rev && _hlCheckedStructureEpoch == epoch) {
      return _hlCachedResult;
    }
    if (_hlCheckedStructureEpoch == epoch && _hlCheckedCount <= strokes.length) {
      if (!_hlCachedResult) {
        for (var i = _hlCheckedCount; i < strokes.length; i++) {
          if (strokes[i].kind == StrokeKind.highlighter) {
            _hlCachedResult = true;
            break;
          }
        }
      }
    } else {
      _hlCachedResult = strokes.any((s) => s.kind == StrokeKind.highlighter);
    }
    _hlCheckedRevision = rev;
    _hlCheckedStructureEpoch = epoch;
    _hlCheckedCount = strokes.length;
    return _hlCachedResult;
  }

  List<InkStroke> get _displayStrokes =>
      identical(widget.strokes, widget.controller.strokes)
      ? widget.controller._displayStrokes
      : widget.strokes;

  (int, int) _targetPixels(double dpr) => (
    (widget.previewSize.width * dpr).ceil().clamp(1, 720),
    (widget.previewSize.height * dpr).ceil().clamp(1, 1024),
  );

  bool _canUseIncremental(
    List<InkStroke> strokes,
    (int, int) pixels,
    bool hasHighlighter,
  ) =>
      !hasHighlighter &&
      _image != null &&
      _bakedPixels == pixels &&
      _bakedSourceSize == widget.sourceSize &&
      _bakedPaperDark == widget.paperDark &&
      _bakedStructureEpoch == widget.controller._committedStructureEpoch &&
      _bakedCacheEpoch == widget.controller._committedRenderCache.epoch &&
      _bakedStrokeCount > 0 &&
      _bakedStrokeCount < strokes.length &&
      identical(strokes[_bakedStrokeCount - 1], _bakedLastStroke);

  bool _isExactMatch((int, int) pixels) =>
      _image != null &&
      _bakedPixels == pixels &&
      _bakedSourceSize == widget.sourceSize &&
      _bakedPaperDark == widget.paperDark &&
      _bakedRevision == widget.controller._committedRevision.value &&
      _bakedStructureEpoch == widget.controller._committedStructureEpoch &&
      _bakedCacheEpoch == widget.controller._committedRenderCache.epoch;

  void _disposeImage() {
    _image?.dispose();
    _image = null;
    _bakedRevision = -1;
    _bakedStrokeCount = 0;
    _bakedLastStroke = null;
  }

  /// 密集页（> 60 笔）在擦除、选区拖动或结构变更后的后台重烘培期间保留已有单张缩略位图，
  /// 避免侧栏每帧退回全页数千笔矢量重绘拖垮主画布交互。
  static const int _denseDeferThreshold = 60;

  void _onCommittedChanged() {
    if (!mounted) return;
    _scheduleBake();
    final strokes = _displayStrokes;
    final bool deferDenseDuringInteraction =
        _image != null &&
        strokes.length > _denseDeferThreshold &&
        widget.controller.isInteracting;
    if (deferDenseDuringInteraction) return;
    setState(() {});
  }

  void _onControllerChanged() {
    if (!mounted) return;
    // 手势结束（如抬起橡皮或结束选区变换）且当前缩略图仍停留在旧修订时，补发一次后台重烘培。
    if (!widget.controller.isInteracting &&
        _bakedRevision != widget.controller._committedRevision.value) {
      _scheduleBake();
    }
  }

  void _scheduleBake() {
    _timer?.cancel();
    final generation = ++_generation;
    final strokes = _displayStrokes;
    if (strokes.isEmpty) {
      _disposeImage();
      return;
    }
    if (_hasHighlighter(strokes)) {
      _disposeImage();
      return;
    }
    // 侧栏缩略图属于次要预览，放宽 220ms 防抖并避让主画布书写和拖动。
    _timer = Timer(const Duration(milliseconds: 220), () async {
      if (!mounted || generation != _generation) return;
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final pixels = _targetPixels(dpr);
      if (_isExactMatch(pixels)) return;
      final allowed = await widget.controller._waitForRasterTurn(
        () => mounted && generation == _generation,
      );
      if (!allowed || !mounted || generation != _generation) return;
      final currentStrokes = _displayStrokes;
      if (currentStrokes.isEmpty || _hasHighlighter(currentStrokes)) {
        return;
      }
      final source = widget.sourceSize;
      if (source.isEmpty) return;
      final bool incremental = _canUseIncremental(
        currentStrokes,
        pixels,
        false,
      );
      final int start = incremental ? _bakedStrokeCount : 0;
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      if (incremental && _image != null) {
        canvas.drawImage(
          _image!,
          Offset.zero,
          Paint()..filterQuality = FilterQuality.none,
        );
      }
      canvas.scale(pixels.$1 / source.width, pixels.$2 / source.height);
      for (var i = start; i < currentStrokes.length; i++) {
        widget.controller._committedRenderCache.paint(
          canvas,
          source,
          currentStrokes[i],
          paperDark: widget.paperDark,
        );
      }
      final picture = recorder.endRecording();
      ui.Image nextImage;
      try {
        nextImage = await picture.toImage(pixels.$1, pixels.$2);
      } catch (_) {
        return;
      } finally {
        picture.dispose();
      }
      if (!mounted || generation != _generation) {
        nextImage.dispose();
        return;
      }
      final previous = _image;
      _image = nextImage;
      _bakedRevision = widget.controller._committedRevision.value;
      _bakedStructureEpoch = widget.controller._committedStructureEpoch;
      _bakedCacheEpoch = widget.controller._committedRenderCache.epoch;
      _bakedStrokeCount = currentStrokes.length;
      _bakedLastStroke = currentStrokes.last;
      _bakedPixels = pixels;
      _bakedSourceSize = source;
      _bakedPaperDark = widget.paperDark;
      previous?.dispose();
      setState(() {});
    });
  }

  @override
  void initState() {
    super.initState();
    widget.controller.committedRepaint.addListener(_onCommittedChanged);
    widget.controller.addListener(_onControllerChanged);
    _scheduleBake();
  }

  @override
  void didUpdateWidget(covariant _LiveInkThumbnail old) {
    super.didUpdateWidget(old);
    if (!identical(old.controller, widget.controller)) {
      old.controller.committedRepaint.removeListener(_onCommittedChanged);
      old.controller.removeListener(_onControllerChanged);
      widget.controller.committedRepaint.addListener(_onCommittedChanged);
      widget.controller.addListener(_onControllerChanged);
      _disposeImage();
      _scheduleBake();
      return;
    }
    if (old.sourceSize != widget.sourceSize ||
        old.previewSize != widget.previewSize ||
        old.paperDark != widget.paperDark) {
      _scheduleBake();
    }
  }

  @override
  void dispose() {
    _generation++;
    _timer?.cancel();
    widget.controller.committedRepaint.removeListener(_onCommittedChanged);
    widget.controller.removeListener(_onControllerChanged);
    _disposeImage();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final pixels = _targetPixels(dpr);
    final strokes = _displayStrokes;
    final hasHighlighter = _hasHighlighter(strokes);
    final exact = !hasHighlighter && _isExactMatch(pixels);
    final incremental =
        !exact && _canUseIncremental(strokes, pixels, hasHighlighter);
    // 密集页发生非追加结构改动（如橡皮擦除、撤销、选区拖动）时，后台重烘培完成前先沿用已有缩略位图，
    // 避免 200px 侧栏在主画布 60Hz 擦除期间逐帧重画数千条矢量笔画。
    final keepStaleDenseImage =
        !exact &&
        !incremental &&
        !hasHighlighter &&
        _image != null &&
        strokes.length > _denseDeferThreshold &&
        _bakedSourceSize == widget.sourceSize &&
        _bakedPaperDark == widget.paperDark;
    return RepaintBoundary(
      child: CustomPaint(
        isComplex: true,
        painter: _LiveInkThumbnailPainter(
          controller: widget.controller,
          strokes: strokes,
          sourceSize: widget.sourceSize,
          paperDark: widget.paperDark,
          displayFilter: widget.displayFilter,
          cachedImage: (exact || incremental || keepStaleDenseImage)
              ? _image
              : null,
          cachedStrokeCount: (exact || keepStaleDenseImage)
              ? strokes.length
              : incremental
              ? _bakedStrokeCount
              : 0,
          revision: keepStaleDenseImage
              ? _bakedRevision
              : widget.controller._committedRevision.value,
          bakedRevision: _bakedRevision,
        ),
      ),
    );
  }
}

class _LiveInkThumbnailPainter extends CustomPainter {
  _LiveInkThumbnailPainter({
    required this.controller,
    required this.strokes,
    required this.sourceSize,
    required this.paperDark,
    required this.displayFilter,
    required this.cachedImage,
    required this.cachedStrokeCount,
    required this.revision,
    required this.bakedRevision,
  });

  final InkController controller;
  final List<InkStroke> strokes;
  final Size sourceSize;
  final bool? paperDark;
  final ColorFilter? displayFilter;
  final ui.Image? cachedImage;
  final int cachedStrokeCount;
  final int revision;
  final int bakedRevision;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || sourceSize.isEmpty) return;
    final image = cachedImage;
    if (image != null) {
      final paint = Paint()..filterQuality = FilterQuality.low;
      if (displayFilter != null) paint.colorFilter = displayFilter;
      canvas.drawImageRect(
        image,
        Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
        Offset.zero & size,
        paint,
      );
      if (cachedStrokeCount >= strokes.length) return;
    }
    if (strokes.isEmpty) return;
    if (displayFilter != null) {
      canvas.saveLayer(
        Offset.zero & size,
        Paint()..colorFilter = displayFilter,
      );
    }
    canvas
      ..save()
      ..scale(size.width / sourceSize.width, size.height / sourceSize.height);
    final start = image != null ? cachedStrokeCount : 0;
    for (var i = start; i < strokes.length; i++) {
      controller._committedRenderCache.paint(
        canvas,
        sourceSize,
        strokes[i],
        paperDark: paperDark,
      );
    }
    canvas.restore();
    if (displayFilter != null) canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _LiveInkThumbnailPainter old) =>
      old.controller != controller ||
      old.revision != revision ||
      old.bakedRevision != bakedRevision ||
      !identical(old.cachedImage, cachedImage) ||
      old.cachedStrokeCount != cachedStrokeCount ||
      old.sourceSize != sourceSize ||
      old.paperDark != paperDark ||
      old.displayFilter != displayFilter;
}

/// 页面在预览框里的实际摆放矩形，与 [BoxFit.contain] 一致。
///
/// 缩略图外框的比例和页面比例可能有细微出入，直接按宽度缩放会让笔迹相对
/// 纸面偏移，所以等比缩放后居中，和底层 [Image] 的摆放对齐。笔迹层和图片
/// 层都走这一个函数，保证两者不会错位。
Rect _previewPageRect(Size box, Size sourceSize) {
  if (box.isEmpty || sourceSize.isEmpty) return Rect.zero;
  final double scale = math.min(
    box.width / sourceSize.width,
    box.height / sourceSize.height,
  );
  if (!scale.isFinite || scale <= 0) return Rect.zero;
  final double width = sourceSize.width * scale;
  final double height = sourceSize.height * scale;
  return Rect.fromLTWH(
    (box.width - width) / 2,
    (box.height - height) / 2,
    width,
    height,
  );
}

/// 把画布变换到页面坐标系。返回 false 表示尺寸无效，调用方应跳过绘制。
bool _beginPreviewTransform(Canvas canvas, Size size, Size sourceSize) {
  final Rect rect = _previewPageRect(size, sourceSize);
  if (rect.isEmpty) return false;
  canvas
    ..save()
    ..translate(rect.left, rect.top)
    ..scale(rect.width / sourceSize.width);
  return true;
}

class _InkPreviewStrokesPainter extends CustomPainter {
  /// 建立静态缩略笔迹绘制代理，保存原页面尺寸与可选 Picture 缓存。
  _InkPreviewStrokesPainter(
    this.strokes,
    this.sourceSize,
    Listenable? repaint, {
    this.cache,
    this.paperDark,
  }) : super(repaint: repaint);

  /// strokes：当前对象持有的笔画集合，元素坐标和宽度遵循 InkStroke 数据约定。
  final List<InkStroke> strokes;

  /// sourceSize：原页面的逻辑尺寸，缩略图绘制需先按此尺寸解释坐标。
  final Size sourceSize;

  /// cache：可选的笔画渲染缓存，用于复用静态图形而非重复排版。
  final _InkStrokeRenderCache? cache;

  /// 静态缩略图使用的模板纸色明暗。
  final bool? paperDark;

  /// 按原页面尺寸解释归一化笔画，再映射到预览区域；静态与活动层使用各自更新信号。
  @override
  void paint(Canvas canvas, Size size) {
    if (!_beginPreviewTransform(canvas, size, sourceSize)) return;
    for (final InkStroke stroke in strokes) {
      final cached = cache;
      if (cached == null) {
        _paintBatchedInkStroke(
          canvas,
          sourceSize,
          stroke,
          color: _displayStrokeColor(stroke, paperDark),
        );
      } else {
        cached.paint(canvas, sourceSize, stroke, paperDark: paperDark);
      }
    }
    canvas.restore();
  }

  /// 笔迹快照、页面尺寸或纸色变化时重绘静态缩略图。
  @override
  bool shouldRepaint(covariant _InkPreviewStrokesPainter oldDelegate) =>
      !identical(oldDelegate.strokes, strokes) ||
      oldDelegate.sourceSize != sourceSize ||
      oldDelegate.paperDark != paperDark;
}

class _InkPreviewActivePainter extends CustomPainter {
  /// 订阅活动笔迹重绘，只预览未提交的当前笔画，不重建静态缩略内容。
  _InkPreviewActivePainter(this.controller, this.sourceSize, this.paperDark)
    : super(repaint: controller.activeRepaint);

  /// controller：该组件或绘制层使用的控制器，由构造方传入，具体内容遵循声明类型。
  final InkController controller;

  /// sourceSize：原页面的逻辑尺寸，缩略图绘制需先按此尺寸解释坐标。
  final Size sourceSize;

  /// 当前页活动笔迹的模板纸色明暗。
  final bool? paperDark;

  /// 按原页面尺寸解释归一化笔画，再映射到预览区域；静态与活动层使用各自更新信号。
  @override
  void paint(Canvas canvas, Size size) {
    final InkStroke? active = controller.activeStroke;
    if (active == null && !controller.isTextRelocating) return;
    if (!_beginPreviewTransform(canvas, size, sourceSize)) return;
    _paintTextRelocation(canvas, sourceSize, controller, paperDark);
    if (active != null && controller._activePathSize == sourceSize) {
      _paintActiveInkStroke(canvas, sourceSize, controller, active, paperDark);
    } else if (active != null) {
      _paintInkStroke(
        canvas,
        sourceSize,
        active,
        color: _displayStrokeColor(active, paperDark),
      );
    }
    canvas.restore();
  }

  /// 活动笔迹由监听信号刷新。切换控制器、尺寸或纸色时重新绘制。
  @override
  bool shouldRepaint(covariant _InkPreviewActivePainter oldDelegate) =>
      !identical(oldDelegate.controller, controller) ||
      oldDelegate.sourceSize != sourceSize ||
      oldDelegate.paperDark != paperDark;
}

class InkLayer extends StatefulWidget {
  /// 接收本页工具、输入策略和控制器，实例本身不持久保存文稿；采样与手势由对应 State 负责。
  const InkLayer({
    super.key,
    required this.controller,
    required this.tool,
    this.lassoShape = LassoShape.freehand,
    required this.color,
    required this.width,
    this.penStyle = PenStyle.fountain,
    this.shapeType = ShapeType.line,
    required this.eraserMode,
    required this.eraserSize,
    required this.momentaryTool,
    required this.enabled,
    required this.onDrawingChanged,
    required this.onPenButtonChanged,
    required this.onTextRequested,
    this.pressureEnabled = true,
    this.pressureSensitivity = 1.0,
    this.pressureCurve = PressureCurve.linear,
    this.stylusOnly = false,
    this.pressureForEvent,
    this.selectionHitRadius = 64,
    this.selectionPriority = true,
    this.retainCommittedLayers = true,
    this.primaryButtonTool = InkTool.lasso,
    this.secondaryButtonTool = InkTool.eraser,
    this.primaryButtonEraserMode,
    this.secondaryButtonEraserMode,
    this.laserMode = LaserMode.trail,
    this.laserColor = const Color(0xffff3b30),
    this.laserWidth = 7,
    this.laserFadeMs = 800,
    this.displayFilter,
    this.claimImageTouch,
    this.paperDark,
  });

  /// controller：该组件或绘制层使用的控制器，由构造方传入，具体内容遵循声明类型。
  final InkController controller;

  /// 纸面主题用于已提交和活动笔迹，选择控制柄仍使用自己的配色。
  final ColorFilter? displayFilter;

  /// 模板纸色明暗，决定已有中性笔迹的显示对比。
  final bool? paperDark;

  /// 请求宿主把已选图片上的手指交给对象变换，返回 false 时继续页面导航。
  final bool Function(int pointer)? claimImageTouch;

  /// tool：当前画布输入工具；与临时侧键工具共同决定本次手势的行为。
  final InkTool tool;

  /// lassoShape：自由套索或矩形套索的名称。
  final LassoShape lassoShape;

  /// 绘制颜色。
  final Color color;

  /// width：当前书写工具基准宽度，输入时与页面尺寸统一转换。
  final double width;

  /// penStyle：当前笔型枚举，决定有效压力对应的笔宽变化，不再次应用用户输入曲线。
  final PenStyle penStyle;

  /// shapeType：形状工具当前几何类型，影响拖动时生成的点列。
  final ShapeType shapeType;

  /// eraserMode：整笔擦除或局部擦除的名称。
  final EraserMode eraserMode;

  /// eraserSize：橡皮范围的逻辑像素半径，显示与命中使用同一参数。
  final double eraserSize;

  /// momentaryTool：按住侧键期间覆盖的临时工具，松开后不改动用户默认工具。
  final InkTool? momentaryTool;

  /// enabled：是否允许该组件接受当前操作；禁用不等于删除其显示内容。
  final bool enabled;

  /// onDrawingChanged：书写开始/结束状态变化通知，用于宿主协调交互。
  final ValueChanged<bool> onDrawingChanged;

  /// onPenButtonChanged：侧键状态回调，参数分别表示物理键编号与是否按下。
  final void Function(int button, bool pressed) onPenButtonChanged;

  /// onTextRequested：请求在页面归一化点位创建/编辑文字，并携带当前页面逻辑尺寸。
  final void Function(InkPoint point, Size size) onTextRequested;

  /// pressureEnabled：是否将触笔压力用于笔宽；鼠标输入不能污染该开关。
  final bool pressureEnabled;

  /// pressureSensitivity：输入时的压感响应倍率；形成有效压力点，修改偏好不追溯改写旧笔迹。
  final double pressureSensitivity;

  /// pressureCurve：压力映射曲线名称，用于笔迹宽度计算。
  final PressureCurve pressureCurve;

  /// stylusOnly：是否只接受触笔书写；鼠标选择等非书写操作仍按输入规则处理。
  final bool stylusOnly;

  /// 为旧版 Windows 启动器提供可选的原生笔压采样。
  final double? Function(PointerEvent event)? pressureForEvent;

  /// 旋转与缩放控制点的命中半径，单位为屏幕像素。
  final double selectionHitRadius;

  /// 选区控制柄是否优先于画笔接收指针事件。
  final bool selectionPriority;

  /// retainCommittedLayers：是否保留分块静态显示层，避免当前落笔迫使整页反复绘制。
  final bool retainCommittedLayers;

  /// 两个侧键位掩码对应的工具；由父组件传入，用于首个指针事件。
  final InkTool? primaryButtonTool;

  /// secondaryButtonTool：物理二键映射的临时工具，为空时不覆盖当前工具。
  final InkTool? secondaryButtonTool;

  /// primaryButtonEraserMode：物理一键临时橡皮模式；为空时沿用当前橡皮设置。
  final EraserMode? primaryButtonEraserMode;

  /// secondaryButtonEraserMode：物理二键临时橡皮模式；为空时沿用当前橡皮设置。
  final EraserMode? secondaryButtonEraserMode;

  /// laserMode：激光点或尾迹模式名称，激光不写入持久笔迹。
  final LaserMode laserMode;

  /// laserColor：激光显示颜色，使用 32 位 ARGB 保存。
  final Color laserColor;

  /// laserWidth：激光显示宽度，单位逻辑像素。
  final double laserWidth;

  /// laserFadeMs：激光尾迹保留时长，单位毫秒。
  final int laserFadeMs;

  /// 跟踪触笔采样、选择手势及激光尾迹。
  @override
  State<InkLayer> createState() => _InkLayerState();
}
