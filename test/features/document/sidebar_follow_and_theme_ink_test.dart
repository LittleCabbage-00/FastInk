import 'dart:io';
import 'dart:ui' as ui;

import 'package:fastink_flutter/main.dart';
import 'package:fastink_flutter/src/core/app_settings.dart';
import 'package:fastink_flutter/src/engine/ink_canvas.dart';
import 'package:fastink_flutter/src/models/models.dart';
import 'package:fastink_flutter/src/platform/render_power_policy.dart';
import 'package:fastink_flutter/src/storage/note_repository.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as raster;

import 'window_usability_test.dart' show drainIO, waitForInk;

Future<void> _deleteTempDir(WidgetTester tester, Directory dir) async {
  await tester.runAsync(() async {
    for (int attempt = 0; attempt < 10; attempt++) {
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
        return;
      } on FileSystemException {
        if (attempt == 9) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });
}

void main() {
  testWidgets(
    'scrolling pages follows left thumbnail sidebar in normal and battery modes',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(
        () => RenderPowerMonitor.instance.value = const RenderPowerPolicy(),
      );

      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('fastink-sidebar-follow-'),
      ))!;
      final notes = NoteRepository(dataRoot: '${temp.path}/data');
      late NoteDocument doc;
      await tester.runAsync(() async {
        final files = <File>[];
        for (int i = 0; i < 12; i++) {
          final file = File('${temp.path}/page_${i.toString().padLeft(2, '0')}.png');
          final img = raster.Image(width: 200, height: 280);
          raster.fill(img, color: raster.ColorRgb8(255, 255, 255));
          await file.writeAsBytes(raster.encodePng(img));
          files.add(file);
        }
        doc = await notes.importImages(files, onProgress: (_) {});
        await tester.pumpWidget(
          FastInkApp(
            settings: AppSettings(
              dataRoot: notes.dataRoot,
              language: 'en',
              autoSaveEnabled: false,
              openSidebarByDefault: true,
              defaultPageFit: 'page',
            ),
            initialPath: doc.pages.first.path,
          ),
        );
      });
      await waitForInk(tester);

      final sidebarList = find.byType(ReorderableListView);
      expect(sidebarList, findsOneWidget);
      final sidebarController = tester
          .widget<ReorderableListView>(sidebarList)
          .scrollController!;
      expect(sidebarController.hasClients, isTrue);
      expect(sidebarController.offset, closeTo(0, 1));

      final surface = find.byWidgetPredicate(
        (w) => w is Listener && w.onPointerPanZoomUpdate != null,
      );
      final center = tester.getCenter(surface);

      // 普通模式下连续向下滑动多页，侧栏预览应同步跟随向下滚动。
      for (int step = 0; step < 12; step++) {
        tester.binding.handlePointerEvent(
          PointerScrollEvent(
            position: center,
            scrollDelta: const Offset(0, 320),
          ),
        );
        await tester.pump(const Duration(milliseconds: 24));
      }
      await tester.pump(const Duration(milliseconds: 250));
      await drainIO(tester);
      expect(
        sidebarController.offset,
        greaterThan(400),
        reason: 'Sidebar thumbnails must follow document scroll',
      );
      expect(tester.takeException(), isNull);

      // 电池/减少动画模式下（appMotionDuration 为 Duration.zero）继续滑动，
      // 侧栏预览必须直接 jumpTo 跟随且不能抛出 Duration.zero 断言错误。
      RenderPowerMonitor.instance.value = const RenderPowerPolicy(
        onBattery: true,
      );
      await tester.pump();
      final offsetBeforeBatteryScroll = sidebarController.offset;
      for (int step = 0; step < 10; step++) {
        tester.binding.handlePointerEvent(
          PointerScrollEvent(
            position: center,
            scrollDelta: const Offset(0, 320),
          ),
        );
        await tester.pump(const Duration(milliseconds: 24));
      }
      await tester.pump(const Duration(milliseconds: 200));
      await drainIO(tester);
      expect(
        sidebarController.offset,
        greaterThan(offsetBeforeBatteryScroll + 200),
        reason: 'Sidebar must also follow in battery / reduced-motion mode',
      );
      expect(tester.takeException(), isNull);

      // 滚回顶部后，侧栏也应跟随回到顶部。
      for (int step = 0; step < 26; step++) {
        tester.binding.handlePointerEvent(
          PointerScrollEvent(
            position: center,
            scrollDelta: const Offset(0, -350),
          ),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pump(const Duration(milliseconds: 200));
      await drainIO(tester);
      expect(sidebarController.offset, lessThan(80));
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await drainIO(tester);
      imageCache.clear();
      imageCache.clearLiveImages();
      await _deleteTempDir(tester, temp);
    },
  );

  testWidgets(
    'system brightness updates imported page ink contrast and top color preview between black and white',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 850);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);

      tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('fastink-system-theme-ink-'),
      ))!;
      final notes = NoteRepository(dataRoot: '${temp.path}/data');
      late NoteDocument doc;
      await tester.runAsync(() async {
        final file = File('${temp.path}/white.png');
        final img = raster.Image(width: 240, height: 340);
        raster.fill(img, color: raster.ColorRgb8(255, 255, 255));
        await file.writeAsBytes(raster.encodePng(img));
        doc = await notes.importImages([file], onProgress: (_) {});
        await tester.pumpWidget(
          RepaintBoundary(
            key: const ValueKey('theme-ink-preview'),
            child: FastInkApp(
              settings: AppSettings(
                dataRoot: notes.dataRoot,
                language: 'en',
                themeMode: ThemeMode.system,
                autoSaveEnabled: false,
                openSidebarByDefault: true,
                defaultPageFit: 'page',
              ),
              initialPath: doc.pages.first.path,
            ),
          ),
        );
      });
      await waitForInk(tester);

      final ink = tester
          .widget<InkLayer>(find.byType(InkLayer).first)
          .controller;
      // 放入一条深色中性墨迹和一条纯白中性墨迹，验证深色系统主题下都不会变成不可见。
      ink.pasteStrokes([
        InkStroke(
          color: 0xff202124,
          width: .022,
          points: const [InkPoint(.25, .35, .8), InkPoint(.75, .35, .8)],
        ),
        InkStroke(
          color: 0xffffffff,
          width: .022,
          points: const [InkPoint(.25, .55, .8), InkPoint(.75, .55, .8)],
        ),
      ]);
      ink.clearSelection();
      await drainIO(tester);

      Color toolbarNeutralColor() {
        final dot = tester.widget<Container>(
          find.byKey(const ValueKey('toolbar-color-0')),
        );
        return (dot.decoration! as BoxDecoration).color!;
      }

      Future<List<Color>> sampleCanvas() async {
        final canvas = tester.renderObject<RenderBox>(
          find.byType(InkLayer).first,
        );
        final points = [
          for (final y in [
            .18,
            ink.strokes[0].points.first.y,
            ink.strokes[1].points.first.y,
          ])
            canvas.localToGlobal(
              Offset(canvas.size.width * .5, canvas.size.height * y),
            ),
        ];
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey('theme-ink-preview')),
        );
        return (await tester.runAsync(() async {
          final image = await boundary.toImage();
          try {
            final rgba = (await image.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            ))!;
            return points.map((p) {
              final i = (p.dy.round() * image.width + p.dx.round()) * 4;
              return Color.fromARGB(
                255,
                rgba.getUint8(i),
                rgba.getUint8(i + 1),
                rgba.getUint8(i + 2),
              );
            }).toList();
          } finally {
            image.dispose();
          }
        }))!;
      }

      // 浅色系统主题：浅底、深色笔迹、上方颜色预览为黑色。
      expect(toolbarNeutralColor().computeLuminance(), lessThan(.1));
      final lightPixels = await sampleCanvas();
      expect(lightPixels[0].computeLuminance(), greaterThan(.85));
      expect(lightPixels[1].computeLuminance(), lessThan(.1));

      // 切换到深色系统主题：深底、笔迹随系统更新变浅（含原白墨也保持清晰可见），
      // 上方颜色预览切换为白色。
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      await tester.pumpAndSettle();
      await drainIO(tester);

      expect(toolbarNeutralColor().computeLuminance(), greaterThan(.9));
      final darkPixels = await sampleCanvas();
      expect(darkPixels[0].computeLuminance(), lessThan(.1));
      expect(darkPixels[1].computeLuminance(), greaterThan(.5));
      expect(darkPixels[2].computeLuminance(), greaterThan(.5));

      // 在深色模式下切换到蓝色再点回白色预览槽，底层存储仍保留深色以便切回浅色与导出可读。
      await tester.tap(find.byKey(const ValueKey('toolbar-color-1')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('toolbar-color-0')));
      await tester.pump();
      expect(
        tester.widget<InkLayer>(find.byType(InkLayer).first).color.toARGB32(),
        0xff202124,
      );
      expect(toolbarNeutralColor().computeLuminance(), greaterThan(.9));

      // 切回浅色系统主题：上方颜色预览恢复黑色，主画布恢复白底黑字。
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
      await tester.pumpAndSettle();
      await drainIO(tester);

      expect(toolbarNeutralColor().computeLuminance(), lessThan(.1));
      final backToLight = await sampleCanvas();
      expect(backToLight[0].computeLuminance(), greaterThan(.85));
      expect(backToLight[1].computeLuminance(), lessThan(.1));
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await drainIO(tester);
      imageCache.clear();
      imageCache.clearLiveImages();
      await _deleteTempDir(tester, temp);
    },
  );
}
