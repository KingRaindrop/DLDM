import 'package:dldm_desktop/desktop.dart';
import 'package:dldm_desktop/engine.dart';
import 'package:dldm_desktop/main.dart';
import 'package:dldm_desktop/queue_view.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'home_test.dart' show FakeEngine;

class _IdleEngine extends FakeEngine {
  _IdleEngine(super.tasks);
  int probes = 0;

  @override
  Future<bool> idleChanged() async {
    probes++;
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> launch(
    WidgetTester tester,
    List<DownloadTask> tasks, {
    FakeEngine? engine,
    bool? listening,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1160, 720);
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      windows,
      (call) async => call.method == 'setLabels' ? listening : null,
    );
    addTearDown(() {
      messenger.setMockMethodCallHandler(windows, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      tester.platformDispatcher.clearPlatformBrightnessTestValue();
    });
    await tester.pumpWidget(
      DldmApp(
        engine: engine ?? FakeEngine(tasks),
        initialLanguage: const Locale('en'),
      ),
    );
    await tester.pumpAndSettle();
  }

  for (final listening in [false, true]) {
    testWidgets('idle resync with native events enabled = $listening', (
      tester,
    ) async {
      final tasks = <DownloadTask>[];
      final engine = _IdleEngine(tasks);
      await launch(tester, tasks, engine: engine, listening: listening);
      final views = engine.views.length;
      for (var tick = 0; tick < 19; tick++) {
        await tester.pump(const Duration(seconds: 15));
      }
      expect(engine.probes, listening ? 5 : 19);
      expect(engine.views.length, views);
      expect(engine.idleReleases, 1);
      await tester.pump(const Duration(seconds: 15));
      expect(engine.views.length, views + 1);
      expect(engine.views.last.force, isTrue);
      await tester.pump(const Duration(seconds: 15));
      tasks.add(
        const DownloadTask(id: '1', name: 'woke.zip', state: 'completed'),
      );
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            windows.name,
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('queueChanged'),
            ),
            (_) {},
          );
      await tester.pumpAndSettle();
      expect(find.text('woke.zip'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('unknown-size rows animate only while probing or running', (
    tester,
  ) async {
    final tasks = <DownloadTask>[];
    await launch(tester, tasks);
    tester.view.physicalSize = const Size(1160, 1100);
    final frames = <String, int>{};
    for (final state in ['paused', 'queued', 'probing', 'running']) {
      tasks
        ..clear()
        ..addAll([
          for (var i = 0; i < 6; i++)
            DownloadTask(id: '$i', name: '$i.bin', state: state),
        ]);
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            windows.name,
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('queueChanged'),
            ),
            (_) {},
          );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(TransferRow), findsNWidgets(6));
      var scheduled = 0;
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        if (tester.binding.hasScheduledFrame) scheduled++;
      }
      frames[state] = scheduled;
    }
    await tester.pumpWidget(const SizedBox());
    expect(frames, {'paused': 0, 'queued': 0, 'probing': 30, 'running': 30});
  });

  testWidgets('idle, active and hidden raster budgets', (tester) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final budgets = <int>[];
    messenger.setMockMethodCallHandler(SystemChannels.skia, (call) async {
      if (call.method == 'Skia.setResourceCacheMaxBytes') {
        budgets.add(call.arguments as int);
      }
      return true;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.skia, null),
    );
    setRasterBudget(hidden: false);
    final tasks = [const DownloadTask(id: '1', name: 'file.bin', size: 100)];
    await launch(tester, tasks);
    await tester.pump(const Duration(seconds: 1));
    tasks.clear();
    await tester.pump(const Duration(seconds: 1));
    setRasterBudget(hidden: true, active: true);
    expect(budgets, [4 << 20, 8 << 20, 4 << 20, 2 << 20]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('system brightness updates the open queue without a restart', (
    tester,
  ) async {
    await launch(tester, const [
      DownloadTask(id: '1', name: 'active.bin', state: 'completed'),
    ]);
    final row = find.text('active.bin');
    final element = tester.element(row);
    for (final brightness in [
      Brightness.light,
      Brightness.dark,
      Brightness.light,
    ]) {
      tester.platformDispatcher.platformBrightnessTestValue = brightness;
      await tester.pumpAndSettle();
      expect(tester.element(row), same(element));
      expect(Theme.of(element).brightness, brightness);
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('offscreen updates survive scrolling and a shrinking page', (
    tester,
  ) async {
    final tasks = List.generate(
      QueueView.pageSize,
      (i) => DownloadTask(id: '$i', name: '$i.zip', state: 'completed'),
    );
    tasks.last = const DownloadTask(id: 'active', name: 'old.bin');
    await launch(tester, tasks);
    final first = tester.widget<TransferRow>(find.byType(TransferRow).first);
    expect(find.byType(TransferRow).evaluate().length, lessThan(12));
    tasks.last = const DownloadTask(id: 'active', name: 'new.bin');
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(tester.widget(find.byType(TransferRow).first), same(first));
    final list = find.ancestor(
      of: find.byType(TransferRow).first,
      matching: find.byType(ListView),
    );
    final scrollable = find.descendant(
      of: list,
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(
      find.text('new.bin'),
      480,
      scrollable: scrollable,
    );
    expect(find.text('new.bin'), findsOneWidget);
    tasks.removeRange(1, tasks.length);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.byType(TransferRow), findsOneWidget);
    expect(find.text('0.zip'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
