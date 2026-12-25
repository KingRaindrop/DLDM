// Run explicitly on Windows with --dart-define=README_SHOTS=true.
// Only a deterministic in-memory queue is painted. No desktop or profile input.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dldm_desktop/desktop.dart';
import 'package:dldm_desktop/engine.dart';
import 'package:dldm_desktop/main.dart';
import 'package:dldm_desktop/queue_view.dart';
import 'package:dldm_desktop/tray.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'home_test.dart' show FakeEngine;

const mib = 1024 * 1024;

List<DownloadTask> demo(bool zh) {
  const amounts = [256, 211, 147, 233, 191, 129, 237, 96];
  const total = 1500;
  assert(amounts.reduce((a, b) => a + b) == total);
  final video = zh ? '极光之夜 · 4K 延时摄影.mp4' : 'Aurora Nights · 4K Timelapse.mp4';
  return [
    DownloadTask(
      id: '1',
      name: video,
      host: 'media.example.org',
      path: 'D:\\Media\\$video',
      state: 'running',
      speed: 19 * mib,
      size: 2048 * mib,
      done: total * mib,
      inFlight: 8,
      requested: 8,
      target: 8,
      peak: 8,
      segments: 8,
      requests: 21,
      splits: 7,
      growths: 3,
      resumable: true,
      ranges: [
        for (var i = 0; i < amounts.length; i++)
          (
            start: i * 256 * mib,
            done: (i * 256 + amounts[i]) * mib,
            end: (i + 1) * 256 * mib,
          ),
      ],
    ),
    DownloadTask(
      id: '2',
      name: zh ? '冰岛旅行 · 原片合集.zip' : 'Iceland · Photo Collection.zip',
      host: 'photos.example.org',
      state: 'running',
      speed: 7 * mib,
      size: 860 * mib,
      done: 317 * mib,
      inFlight: 4,
      requested: 4,
      target: 4,
      peak: 4,
      segments: 4,
      resumable: true,
    ),
    DownloadTask(
      id: '3',
      name: zh ? '星空摄影手册.pdf' : 'Night Sky Photography Guide.pdf',
      host: 'books.example.org',
      state: 'paused',
      size: 56 * mib,
      done: 32 * mib,
      requested: 4,
      resumable: true,
    ),
    DownloadTask(
      id: '4',
      name: zh ? '海岸线 · 环境录音.flac' : 'Coastline · Field Recording.flac',
      state: 'completed',
      size: 82 * mib,
      done: 82 * mib,
      host: 'audio.example.org',
    ),
    DownloadTask(
      id: '5',
      name: zh ? '蓝色时刻 · 壁纸.png' : 'Blue Hour · Wallpaper.png',
      state: 'completed',
      size: 12 * mib,
      done: 12 * mib,
      host: 'photos.example.org',
    ),
  ];
}

void main() {
  if (!const bool.fromEnvironment('README_SHOTS')) return;
  TestWidgetsFlutterBinding.ensureInitialized();
  final out = Directory('../../build/readme-shots');
  setUpAll(() async {
    out.createSync(recursive: true);
    final fonts = Platform.environment['WINDIR']!;
    for (final e in {
      'Microsoft YaHei UI': [
        '$fonts/Fonts/msyh.ttc',
        '$fonts/Fonts/msyhbd.ttc',
      ],
      'Segoe UI': [
        '$fonts/Fonts/segoeui.ttf',
        '$fonts/Fonts/seguisb.ttf',
        '$fonts/Fonts/segoeuib.ttf',
      ],
      'MaterialIcons': [
        'build/unit_test_assets/fonts/MaterialIcons-Regular.otf',
      ],
    }.entries) {
      final loader = FontLoader(e.key);
      for (final path in e.value) {
        loader.addFont(
          Future.value(ByteData.sublistView(File(path).readAsBytesSync())),
        );
      }
      await loader.load();
    }
  });

  for (final lang in ['zh', 'en']) {
    for (final dark in [false, true]) {
      final mode = dark ? 'dark' : 'light';
      testWidgets('README $lang $mode', (tester) async {
        final zh = lang == 'zh';
        final tasks = demo(zh);
        final channel =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        channel.setMockMethodCallHandler(windows, (call) async {
          if (call.method != 'setLabels') {
            throw StateError('No native access during previews');
          }
          return null;
        });
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          channel.setMockMethodCallHandler(windows, null);
        });
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1140, 704);
        const frame = Key('readme');
        await tester.pumpWidget(
          RepaintBoundary(
            key: frame,
            child: DldmApp(
              engine: FakeEngine(tasks),
              initialLanguage: Locale(lang),
              initial: TrayState(mode: dark ? ThemeMode.dark : ThemeMode.light),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final history = tester
            .widget<SpeedMeter>(find.byType(SpeedMeter))
            .history;
        for (final value in [
          5,
          8,
          9,
          12,
          16,
          13,
          13,
          15,
          19,
          20,
          22,
          20,
          19,
          16,
          19,
          20,
          24,
          27,
          29,
          26,
          24,
          25,
          28,
          26,
          25,
          22,
          23,
          20,
          22,
          19,
          21,
          23,
          27,
          29,
          27,
          24,
          25,
          26,
        ]) {
          history.add(value * mib);
        }
        Future<void> shot(String name) async {
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          await tester.runAsync(() async {
            final boundary = tester.renderObject<RenderRepaintBoundary>(
              find.byKey(frame),
            );
            final image = await boundary.toImage(pixelRatio: 1.5);
            final bytes = await image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            await File('${out.path}/$name-$lang-$mode.png')
                .writeAsBytes(bytes!.buffer.asUint8List());
            image.dispose();
          });
        }

        await shot('queue');
        tester.view.physicalSize = const Size(1040, 786);
        await tester.pumpAndSettle();
        await tester.tap(find.text(tasks.first.name));
        await shot('segments');
        Navigator.of(tester.element(find.byType(AlertDialog).last)).pop();
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('settings')));
        await shot('colors');
        await tester.tap(find.byKey(const Key('settings-done')));
        await tester.pumpAndSettle();
        await tester.tap(find.byIcon(Icons.extension_outlined));
        await shot('browser');
        await tester.pumpWidget(const SizedBox());
      });
    }
  }
}
