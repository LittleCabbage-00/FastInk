import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:fastink_flutter/src/engine/ink_canvas.dart';
import 'package:fastink_flutter/src/models/models.dart';
import 'package:fastink_flutter/src/storage/note_repository.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ink_render_cache_test.dart' show surface;

void main() {
  testWidgets(
    'writing repeatedly in one tile evicts superseded revisions and keeps pixels accurate',
    (tester) async {
      tester.view.physicalSize = const Size(400, 400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final controller = InkController(onCommitted: () {})
        ..replace([
          for (var i = 0; i < 40; i++)
            InkStroke(
              color: 0xff202124,
              width: .004,
              penStyle: PenStyle.ball,
              points: [
                InkPoint(.05 + (i % 8) * .11, .05 + (i ~/ 8) * .18, .5),
                InkPoint(.12 + (i % 8) * .11, .08 + (i ~/ 8) * .18, .5),
              ],
            ),
        ]);
      controller.updateView(
        visibleRect: const Rect.fromLTWH(0, 0, 400, 400),
        scale: 1,
      );

      final captureKey = GlobalKey();
      Future<void> mount(bool retained) => tester.pumpWidget(
        RepaintBoundary(
          key: captureKey,
          child: surface(controller, retained: retained),
        ),
      );
      Future<Uint8List> capture() async {
        final boundary =
            captureKey.currentContext!.findRenderObject()
                as RenderRepaintBoundary;
        return (await tester.runAsync(() async {
          final image = await boundary.toImage();
          try {
            return (await image.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            ))!.buffer.asUint8List();
          } finally {
            image.dispose();
          }
        }))!;
      }

      await mount(true);
      for (var i = 0; i < 40 && controller.debugRasterTileCount < 16; i++) {
        await tester.pump(const Duration(milliseconds: 30));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
        await tester.pump();
      }
      final initialCount = controller.debugRasterTileCount;
      expect(initialCount, greaterThan(0));

      // 在同一块瓦片内连续写 12 笔并等待增量烘培：旧修订位图必须被及时淘汰，不能堆积死缓存。
      for (var s = 0; s < 12; s++) {
        controller.begin(
          InkPoint(.08 + s * .005, .08 + s * .004, .5),
          const Color(0xff2f80ed),
          .006,
          StrokeKind.pen,
          PenStyle.ball,
        );
        controller.append(InkPoint(.14 + s * .005, .10 + s * .004, .5));
        controller.finish();
        await tester.pump(const Duration(milliseconds: 140));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      expect(
        controller.debugRasterTileCount,
        lessThanOrEqualTo(initialCount),
        reason: 'Superseded tile revisions must be evicted immediately',
      );

      final cachedPixels = await capture();
      await mount(false);
      final vectorPixels = await capture();
      var diff = 0;
      for (var i = 0; i < cachedPixels.length; i++) {
        diff += (cachedPixels[i] - vectorPixels[i]).abs();
      }
      expect(diff / cachedPixels.length, lessThan(0.5));

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    },
  );

  testWidgets(
    'dense tile with highlighter still rasterizes pen runs and preserves multiply compositing',
    (tester) async {
      tester.view.physicalSize = const Size(200, 200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final controller = InkController(onCommitted: () {})
        ..replace([
          for (var i = 0; i < 12; i++)
            InkStroke(
              color: 0xff101010,
              width: .012,
              penStyle: PenStyle.ball,
              points: [
                InkPoint(.1, .1 + i * .06, .5),
                InkPoint(.9, .1 + i * .06, .5),
              ],
            ),
          InkStroke(
            color: 0xffffff00,
            width: .08,
            kind: StrokeKind.highlighter,
            points: const [InkPoint(.5, .1, .5), InkPoint(.5, .9, .5)],
          ),
          for (var i = 0; i < 10; i++)
            InkStroke(
              color: 0xffd32f2f,
              width: .01,
              penStyle: PenStyle.ball,
              points: [
                InkPoint(.2 + i * .06, .15, .5),
                InkPoint(.2 + i * .06, .85, .5),
              ],
            ),
        ]);

      final captureKey = GlobalKey();
      Future<void> mount(bool retained) => tester.pumpWidget(
        RepaintBoundary(
          key: captureKey,
          child: ColoredBox(
            color: Colors.white,
            child: surface(controller, retained: retained),
          ),
        ),
      );
      Future<Uint8List> capture() async {
        final boundary =
            captureKey.currentContext!.findRenderObject()
                as RenderRepaintBoundary;
        return (await tester.runAsync(() async {
          final image = await boundary.toImage();
          try {
            return (await image.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            ))!.buffer.asUint8List();
          } finally {
            image.dispose();
          }
        }))!;
      }

      await mount(false);
      final vectorPixels = await capture();
      await mount(true);
      for (var i = 0; i < 30 && controller.debugRasterTileCount == 0; i++) {
        await tester.pump(const Duration(milliseconds: 30));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(
        controller.debugRasterTileCount,
        greaterThan(0),
        reason: 'Dense pen runs in highlighter tiles should still rasterize',
      );
      final cachedPixels = await capture();
      var diff = 0;
      for (var i = 0; i < cachedPixels.length; i++) {
        diff += (cachedPixels[i] - vectorPixels[i]).abs();
      }
      expect(diff / cachedPixels.length, lessThan(0.5));

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    },
  );

  test(
    'incremental save payload reuses cached stroke json and invalidates transformed strokes',
    () async {
      final dir = await Directory.systemTemp.createTemp('fastink_inc_save_');
      try {
        final repo = NoteRepository(dataRoot: dir.path);
        final doc = NoteDocument(
          id: 'doc-inc',
          title: 'inc',
          directory: dir.path,
          pages: [
            NotePage(
              index: 0,
              originalPage: 1,
              path: '${dir.path}/000001.png',
              name: '000001.png',
            ),
          ],
          initialIndex: 0,
        );
        final controller = InkController(onCommitted: () {})
          ..replace([
            for (var i = 0; i < 20; i++)
              InkStroke(
                color: 0xff202124,
                width: .003,
                penStyle: PenStyle.pencil,
                points: [
                  InkPoint(.1, .04 * i + .02, .4),
                  InkPoint(.6, .04 * i + .03, .7),
                ],
              ),
          ]);

        // 首次保存：批量未缓存笔画交给后台隔离线程编码并回填缓存。
        final (payload1, adopt1) = controller.buildSavePayload();
        expect(payload1.uncachedStrokes.length, 20);
        final encoded1 = await repo.savePageInkPayload(
          doc,
          doc.pages.first,
          payload1,
        );
        expect(encoded1.length, 20);
        adopt1(encoded1);

        // 追加 1 笔后再次保存：历史 20 笔直接复用缓存片段，不向后台发送对象副本。
        controller.begin(
          const InkPoint(.2, .9, .5),
          Colors.blue,
          .004,
          StrokeKind.pen,
        );
        controller.append(const InkPoint(.8, .9, .8));
        controller.finish();
        final (payload2, adopt2) = controller.buildSavePayload();
        expect(payload2.cachedJson.length, 21);
        expect(payload2.uncachedStrokes, isEmpty);
        adopt2(await repo.savePageInkPayload(doc, doc.pages.first, payload2));

        final loadedAfterAppend = await repo.loadPageInk(doc, doc.pages.first);
        expect(loadedAfterAppend.strokes.length, 21);
        expect(loadedAfterAppend.strokes.last.points.last.x, closeTo(.8, 1e-6));

        // 原位变换第一笔后保存：对应笔画的 JSON 缓存必须失效并写出新坐标。
        final target = controller.strokes.first;
        final oldX = target.points.first.x;
        controller.selectOnly(target);
        controller.beginSelectionTransform(
          const InkPoint(.3, .025, .5),
          const Size(400, 400),
          hitRadius: 24,
        );
        controller.updateSelectionTransform(
          const InkPoint(.4, .025, .5),
          const Size(400, 400),
        );
        controller.finishSelectionTransform();

        final (payload3, adopt3) = controller.buildSavePayload();
        adopt3(await repo.savePageInkPayload(doc, doc.pages.first, payload3));

        final loadedAfterMove = await repo.loadPageInk(doc, doc.pages.first);
        expect(
          loadedAfterMove.strokes.first.points.first.x,
          greaterThan(oldX + .05),
        );
        controller.dispose();
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );

  testWidgets(
    'sidebar live thumbnail stays isolated from main tile cache and updates on append/undo',
    (tester) async {
      tester.view.physicalSize = const Size(300, 400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final controller = InkController(onCommitted: () {})
        ..replace([
          InkStroke(
            color: 0xff202124,
            width: .01,
            penStyle: PenStyle.ball,
            points: const [InkPoint(.1, .2, .5), InkPoint(.9, .2, .5)],
          ),
        ]);

      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 180,
              height: 240,
              child: InkPreview(
                sourceSize: const Size(600, 800),
                strokes: controller.strokes,
                repaint: controller.committedRepaint,
                live: controller,
                child: const ColoredBox(color: Colors.white),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 260));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();

      // 侧栏实时缩略图使用独立单张位图，不占用主画布瓦片缓存。
      expect(controller.debugRasterTileCount, 0);

      controller.begin(
        const InkPoint(.1, .7, .5),
        Colors.red,
        .01,
        StrokeKind.pen,
      );
      controller.append(const InkPoint(.9, .7, .5));
      controller.finish();
      await tester.pump(const Duration(milliseconds: 260));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
      expect(controller.debugRasterTileCount, 0);

      controller.undo();
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    },
  );

  testWidgets(
    'batched spatial point and stroke erasing updates only touched tiles and stays undoable',
    (tester) async {
      tester.view.physicalSize = const Size(400, 400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final controller = InkController(onCommitted: () {})
        ..replace([
          for (var row = 0; row < 12; row++)
            for (var col = 0; col < 12; col++)
              InkStroke(
                color: 0xff202124,
                width: .004,
                penStyle: PenStyle.ball,
                points: [
                  InkPoint(.04 + col * .078, .04 + row * .078, .5),
                  InkPoint(.09 + col * .078, .06 + row * .078, .5),
                ],
              ),
        ]);
      final originalCount = controller.strokes.length;
      controller.updateView(
        visibleRect: const Rect.fromLTWH(0, 0, 400, 400),
        scale: 1,
      );
      await tester.pumpWidget(surface(controller, retained: true));
      await tester.pump();

      final paintsBefore = controller.debugCommittedPaintCount;
      controller.beginHistoryTransaction(deferSnapshot: true);
      final changed = controller.eraseBatch([
        (const InkPoint(.06, .05, .5), const Size(400, 400), 12, EraserMode.point),
        (const InkPoint(.07, .055, .5), const Size(400, 400), 12, EraserMode.point),
        (const InkPoint(.08, .06, .5), const Size(400, 400), 12, EraserMode.stroke),
      ]);
      expect(changed, isTrue);
      await tester.pump();
      final repaintedTiles = controller.debugCommittedPaintCount - paintsBefore;
      expect(
        repaintedTiles,
        lessThanOrEqualTo(4),
        reason: 'Local erase must only repaint touched tiles via incremental delta',
      );
      controller.finishEraseGesture();
      expect(controller.canUndo, isTrue);

      controller.undo();
      await tester.pump();
      expect(controller.strokes.length, originalCount);

      // 撤销恢复后空间索引也应同步，后续再次在同位置擦除仍能准确命中。
      expect(
        controller.eraseAt(
          const InkPoint(.06, .05, .5),
          const Size(400, 400),
          14,
          EraserMode.stroke,
        ),
        isTrue,
      );
      expect(controller.strokes.length, lessThan(originalCount));

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    },
  );
}
