import 'dart:io';

import 'package:dldm_desktop/accent.dart';
import 'package:dldm_desktop/desktop.dart';
import 'package:dldm_desktop/main.dart';
import 'package:dldm_desktop/preferences.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'home_test.dart' show FakeEngine, sample, capture, key, preview;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    if (!preview) return;
    for (final item in {
      'Microsoft YaHei UI': r'C:\Windows\Fonts\msyh.ttc',
      'Segoe UI': r'C:\Windows\Fonts\segoeui.ttf',
      'MaterialIcons': 'build/unit_test_assets/fonts/MaterialIcons-Regular.otf',
    }.entries) {
      final loader = FontLoader(item.key);
      loader.addFont(
        Future.value(ByteData.sublistView(File(item.value).readAsBytesSync())),
      );
      await loader.load();
    }
  });

  for (final accent in Accent.values) {
    for (final brightness in Brightness.values) {
      test('contrast ${accent.name} ${brightness.name}', () {
        final c = accent.scheme(brightness);
        void check(Color a, Color b, [double minimum = 4.5]) {
          final x = a.computeLuminance() + .05;
          final y = b.computeLuminance() + .05;
          expect(
            x > y ? x / y : y / x,
            greaterThanOrEqualTo(minimum),
            reason: '$a on $b',
          );
        }

        check(c.primary, c.onPrimary);
        check(c.primaryContainer, c.onPrimaryContainer);
        check(c.secondaryContainer, c.onSecondaryContainer);
        for (final surface in [
          c.surface,
          c.surfaceContainerLow,
          c.surfaceContainerLowest,
          c.surfaceContainerHigh,
        ]) {
          for (final foreground in [
            c.primary,
            c.tertiary,
            c.error,
            c.onSurface,
            c.onSurfaceVariant,
          ]) {
            check(foreground, surface);
          }
        }
        check(accent.progress(brightness), c.surfaceContainerHighest, 3);
      });
    }
  }
  test('theme color defaults to amber and survives restart', () {
    final dir = Directory.systemTemp.createTempSync('dldm-accent-');
    addTearDown(() => dir.deleteSync(recursive: true));
    expect(PreferenceStore(dir).loadAccent(), Accent.amber);
    for (final accent in Accent.values) {
      PreferenceStore(dir).saveAccent(accent);
      expect(PreferenceStore(dir).loadAccent(), accent);
    }
    File('${dir.path}/accent.txt').writeAsStringSync('unknown');
    expect(PreferenceStore(dir).loadAccent(), Accent.amber);
  });

  for (final night in [false, true]) {
    testWidgets('switch 16 themes live, dark $night', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1160, 720);
      tester.platformDispatcher.platformBrightnessTestValue = night
          ? Brightness.dark
          : Brightness.light;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(windows, (call) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(windows, null);
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.platformDispatcher.clearPlatformBrightnessTestValue();
      });
      await tester.pumpWidget(
        RepaintBoundary(
          key: key,
          child: DldmApp(
            engine: FakeEngine(night ? sample : const []),
            initialLanguage: night ? const Locale('en') : const Locale('zh'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings')));
      await tester.pumpAndSettle();
      final mode = night ? 'dark' : 'light';
      final target = night ? Accent.teal : Accent.sky;
      expect(Accent.values, hasLength(16));
      for (final accent in [...Accent.values, target]) {
        final option = find.byKey(Key('accent-${accent.name}'));
        await tester.ensureVisible(option);
        await tester.tap(option);
        await tester.pumpAndSettle();
        final c = Theme.of(tester.element(find.byType(AlertDialog)))
            .colorScheme;
        expect(c.primaryContainer, night ? accent.dark : accent.light);
        expect(tester.getSemantics(option).label, isNotEmpty);
      }
      await capture(tester, 'DLDM-colors-$mode');
      await tester.tap(find.byKey(const Key('settings-done')));
      await tester.pumpAndSettle();
      await capture(tester, 'DLDM-theme-$mode');
      await tester.pumpWidget(const SizedBox());
    });
  }
}
