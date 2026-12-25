import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:dldm_desktop/diagnostics.dart';
import 'package:dldm_desktop/localization.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final en = lookupAppLocalizations(const Locale('en'));
  final zh = lookupAppLocalizations(const Locale('zh'));

  test(
    'native markers are loaded once, validated, bounded, and consumed',
    () async {
      final root = await Directory.systemTemp.createTemp('dldm-diag-');
      addTearDown(() => root.delete(recursive: true));
      final diagnostics = CrashDiagnostics(root);
      final worker = File('${root.path}/worker-crash.txt');
      final desktop = File('${root.path}/desktop-crash.txt');
      final tray = File('${root.path}/tray-crash.txt');
      final history = File('${root.path}/diagnostics.txt');
      await diagnostics.checkNative();
      expect(diagnostics.recent, isEmpty);
      expect(history.existsSync(), isFalse);
      await worker.writeAsString('1780000000|3221225477\r\n');
      await desktop.writeAsString('1780000001|0');
      await tray.writeAsString('1780000002|3221225725\n');
      await diagnostics.checkNative();
      expect(
        worker.existsSync() || desktop.existsSync() || tray.existsSync(),
        isFalse,
      );
      expect(diagnostics.recent.length, 3);
      expect(diagnostics.recent.first.name(zh), zh.diagTray);
      expect(diagnostics.recent.first.cause(zh), zh.diagStack);
      expect(diagnostics.recent[1].cause(en), en.diagUnknownExit);
      expect(diagnostics.recent.last.displayCode, '0xC0000005');
      expect(diagnostics.recent.last.advice(en), en.diagWorkerTip);
      final loaded = CrashDiagnostics(root);
      await loaded.checkNative();
      expect(loaded.recent.length, 3);
      for (final bad in [
        '1780000000|4294967296',
        '1780000000|0\nsig=private',
        '1' * 10000,
        '',
      ]) {
        await worker.writeAsString(bad);
        await loaded.checkNative();
        expect(loaded.recent.length, 3);
      }
      for (var i = 3; i < 10; i++) {
        await worker.writeAsString('${1780000000 + i}|0');
        await loaded.checkNative();
      }
      expect(loaded.recent.length, 5);
      expect(loaded.recent.first.time, 1780000009);
      expect(history.readAsLinesSync().length, 5);
      expect(history.readAsStringSync(), isNot(contains('private')));
    },
  );

  test(
    'handlers retain categories and app frames only, without raw messages',
    () async {
      final root = await Directory.systemTemp.createTemp('dldm-diag-');
      addTearDown(() => root.delete(recursive: true));
      final oldHandler = FlutterError.onError;
      final oldWidget = ErrorWidget.builder;
      final oldPlatform = PlatformDispatcher.instance.onError;
      final trace = StackTrace.fromString(
        'C:/PRIVATE/signed?token=SECRET\n'
        'package:dldm_desktop/secret.dart:456:9\n'
        '#1 test (package:dldm_desktop/home.dart:42:7)',
      );
      try {
        final a = CrashDiagnostics(root)..install();
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: const FormatException('socks5://username:password@host'),
            stack: trace,
          ),
        );
        await a.checkNative();
        expect(a.recent.single.cause(en), en.diagData);
        expect(a.recent.single.source, 'home.dart:42');
        final b = CrashDiagnostics(root)..install();
        expect(
          PlatformDispatcher.instance.onError!(
            const FileSystemException('SECRET', 'C:/PRIVATE'),
            trace,
          ),
          isTrue,
        );
        await b.checkNative();
        expect(b.recent.length, 2);
        final entry = b.recent.firstWhere(
          (e) => e.module == DiagnosticModule.runtime,
        );
        expect(entry.cause(zh), zh.diagFile);
        expect(entry.advice(zh), zh.diagFileTip);
        expect(entry.displayCode, 'DLDM-APP-003');
        final data = File('${root.path}/diagnostics.txt').readAsStringSync();
        expect(data, contains('home.dart:42'));
        for (final raw in [
          'PRIVATE',
          'SECRET',
          'username',
          'password',
          'secret.dart',
          'C:/',
        ]) {
          expect(data, isNot(contains(raw)));
        }
      } finally {
        FlutterError.onError = oldHandler;
        ErrorWidget.builder = oldWidget;
        PlatformDispatcher.instance.onError = oldPlatform;
      }
    },
  );

  testWidgets('a burst of errors opens only one localized recovery dialog', (
    tester,
  ) async {
    final diag = CrashDiagnostics(null);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        navigatorKey: diag.navigator,
        home: const Scaffold(),
      ),
    );
    await tester.pumpAndSettle();
    for (var i = 0; i < 15; i++) {
      diag.capture(StateError('PRIVATE'), StackTrace.current, framework: true);
    }
    await tester.pumpAndSettle();
    expect(find.text(en.diagTitle), findsOneWidget);
    expect(find.text(en.diagState), findsOneWidget);
    expect(find.text(en.diagUiTip), findsOneWidget);
    expect(find.textContaining('DLDM-UI-006'), findsOneWidget);
    expect(find.textContaining('PRIVATE'), findsNothing);
    await tester.tap(find.text(en.dialogClose));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(diag.recent.length, 1);
  });
}
