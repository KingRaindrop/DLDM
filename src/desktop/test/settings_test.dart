import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dldm_desktop/desktop.dart';
import 'package:dldm_desktop/engine.dart';
import 'package:dldm_desktop/main.dart';
import 'package:dldm_desktop/preferences.dart';
import 'package:dldm_desktop/proxy_check.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'home_test.dart' show FakeEngine, key;

class _Store extends PreferenceStore {
  _Store() : super(null);
  DownloadDefaults current = const DownloadDefaults();
  int saves = 0;
  bool broken = false;

  @override
  Future<DownloadDefaults> load() async {
    if (broken) throw const FormatException();
    return current;
  }

  @override
  Future<void> save(DownloadDefaults defaults) async {
    current = defaults;
    broken = false;
    saves++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('theme and download defaults survive restart, with only protected bytes on disk', () async {
    final root = Directory.systemTemp.createTempSync('dldm-test-defaults-');
    addTearDown(() => root.deleteSync(recursive: true));
    final pref = PreferenceStore(root);
    expect(pref.loadTheme(), ThemeMode.system);
    pref.saveTheme(ThemeMode.dark);
    expect(PreferenceStore(root).loadTheme(), ThemeMode.dark);
    final ownership = File('${root.path}/theme.txt:DLDM.Profile.1');
    if (Platform.isWindows) {
      expect(
        ownership.readAsStringSync(),
        'e6bb5689beec52c4672bd4df92c3613d128d30cdc2b704f76953fe43d89c4ae8',
      );
    }
    pref.saveTheme(ThemeMode.light);
    expect(PreferenceStore(root).loadTheme(), ThemeMode.light);
    if (Platform.isWindows) {
      expect(
        ownership.readAsStringSync(),
        '99a7026172d42714d0293e5598ec1c8e8260d7d0c4b8582ad002c1883494e216',
      );
    }
    expect((await pref.load()).segments, 4);
    final channel =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => channel.setMockMethodCallHandler(windows, null));
    final protected = Uint8List.fromList([4, 0, 2, 10]);
    Uint8List? payload;
    channel.setMockMethodCallHandler(windows, (call) async {
      if (call.method == 'protectDownloadDefaults') {
        payload = Uint8List.fromList(call.arguments);
        return protected;
      }
      if (call.method == 'unprotectDownloadDefaults' &&
          call.arguments is Uint8List) {
        if (!listEquals(call.arguments as Uint8List, protected)) {
          throw PlatformException(code: 'invalid');
        }
        return payload;
      }
      throw StateError(call.method);
    });
    const prefs = DownloadDefaults(
      directory: r'D:\保存',
      segments: 16,
      proxy: Socks5Proxy(
        host: '::1',
        port: 1080,
        username: 'test',
        password: 's e c r e t',
      ),
    );
    await pref.save(prefs);
    final data = File('${root.path}/downloads.dat');
    expect(data.readAsBytesSync(), protected);
    if (Platform.isWindows) {
      expect(
        File('${data.path}:DLDM.Profile.1').readAsStringSync(),
        'f89e5df199afc0a463056abf0b056f4b6c9cfa1138641f25f0abc1a72c61c604',
      );
    }
    expect((await PreferenceStore(root).load()).toJson(), prefs.toJson());
    expect(root.listSync(), hasLength(2));
    data.writeAsBytesSync([0, 1, 2]);
    await expectLater(pref.load(), throwsA(isA<PlatformException>()));
    data.writeAsBytesSync(List.filled(16385, 0));
    await expectLater(pref.load(), throwsFormatException);
    await pref.save(const DownloadDefaults());
    expect((await pref.load()).proxy, isNull);
    expect(root.listSync(), hasLength(2));
  });

  test('missing proxy configuration is invalid rather than a direct route', () {
    for (final value in [
      '{"directory":"","segments":4,"version":1}',
      '{"directory":"","segments":4,"version":1,"proxy":{}}',
      '{"directory":"","segments":17,"version":1,"proxy":null}',
    ]) {
      expect(
        () => DownloadDefaults.decode(utf8.encode(value)),
        throwsFormatException,
      );
    }
  });

  Future<FakeEngine> launch(
    WidgetTester tester,
    _Store prefs, {
    String? downloadHere,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1120, 720);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(windows, (call) async => null);
    addTearDown(() {
      messenger.setMockMethodCallHandler(windows, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    final engine = FakeEngine(const []);
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: DldmApp(
          engine: engine,
          preferences: prefs,
          downloadHere: downloadHere,
          initialLanguage: const Locale('en'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return engine;
  }

  Future<void> tap(WidgetTester tester, String name) async {
    final finder = find.byKey(Key(name));
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  test('Explorer command accepts only local absolute directory arguments', () {
    const token = '--download-here';
    expect(downloadHereFolder([token, r'D:\素材 A']), r'D:\素材 A');
    expect(downloadHereFolder([token, 'D:\\']), 'D:\\');
    for (final args in <List<String>>[
      [],
      [token],
      ['--from-tray', r'D:\Downloads'],
      [token, r'C:\A', 'extra'],
      [token, r'C:relative'],
      [token, r'\\server\share'],
      [token, 'http://example.org'],
      [token, r'D:\A\..\B'],
      [token, 'D:\\A\nB'],
    ]) {
      expect(downloadHereFolder(args), isNull);
    }
  });

  testWidgets(
    'Explorer directory applies once and never submits a link automatically',
    (tester) async {
      final store = _Store()
        ..current = const DownloadDefaults(
          directory: r'D:\Saved',
          segments: 8,
          proxy: Socks5Proxy(host: '127.0.0.1', port: 1080),
        );
      const selected = r'E:\素材 clips';
      final engine = await launch(tester, store, downloadHere: selected);
      expect(find.byKey(const Key('url')), findsOneWidget);
      expect(find.text(selected), findsOneWidget);
      expect(engine.sent, [
        ['start'],
      ]);
      await tester.enterText(
        find.byKey(const Key('url')),
        'https://example.org/a',
      );
      await tester.tap(find.text('Start download'));
      await tester.pumpAndSettle();
      expect(engine.sent.last, [
        'add',
        'https://example.org/a',
        '--segments',
        '8',
        '--dir',
        selected,
      ]);
      expect(engine.proxies.single, store.current.proxy);
      expect(store.saves, 0);
      await tap(tester, 'create');
      expect(find.text(store.current.directory), findsOneWidget);
      expect(find.text(selected), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'global proxy and concurrency apply to new tasks without credentials in argv',
    (tester) async {
      final store = _Store();
      final engine = await launch(tester, store);
      await tap(tester, 'settings');
      await tap(tester, 'download-defaults');
      await tester.tap(find.text('16'));
      await tester.pumpAndSettle();
      await tap(tester, 'download-proxy');
      await tester.tap(find.text('SOCKS5'));
      await tester.pumpAndSettle();
      for (final e in {
        'host': '127.0.0.1',
        'port': '7890',
        'username': 'local',
        'password': 'pw',
      }.entries) {
        await tester.enterText(find.byKey(Key('proxy-${e.key}')), e.value);
      }
      expect(find.byKey(const Key('test-proxy')), findsOneWidget);
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      await tap(tester, 'save-defaults');
      expect(store.current.proxy?.host, '127.0.0.1');
      expect(store.current.segments, 16);
      await tap(tester, 'download-defaults');
      await tap(tester, 'download-proxy');
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      await tap(tester, 'save-defaults');
      expect(store.saves, 1);
      await tap(tester, 'download-defaults');
      await tap(tester, 'download-proxy');
      await tester.enterText(find.byKey(const Key('proxy-host')), 'localhost');
      await tester.pumpAndSettle();
      for (final name in ['proxy-username', 'proxy-password']) {
        final field = find.descendant(
          of: find.byKey(Key(name)),
          matching: find.byType(TextField),
        );
        expect(tester.widget<TextField>(field).controller?.text, isEmpty);
      }
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel').last);
      await tester.pumpAndSettle();
      await tap(tester, 'download-defaults');
      await tap(tester, 'download-proxy');
      await tester.enterText(find.byKey(const Key('proxy-username')), 'other');
      await tester.enterText(find.byKey(const Key('proxy-port')), '1080');
      await tester.pumpAndSettle();
      final savedPassword = find.descendant(
        of: find.byKey(const Key('proxy-password')),
        matching: find.byType(TextField),
      );
      expect(tester.widget<TextField>(savedPassword).controller?.text, isEmpty);
      expect(find.text('other'), findsOneWidget);
      for (int i = 0; i < 2; i++) {
        await tester.tap(find.text('Cancel').last);
        await tester.pumpAndSettle();
      }
      await tap(tester, 'settings-done');
      await tap(tester, 'create');
      await tester.enterText(
        find.byKey(const Key('url')),
        'https://example.org/a',
      );
      await tester.tap(find.text('Start download'));
      await tester.pumpAndSettle();
      expect(engine.sent.last, [
        'add',
        'https://example.org/a',
        '--segments',
        '16',
        '--dir',
        r'E:\Downloads',
      ]);
      expect(engine.proxies.single.password, 'pw');
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('cannot silently bypass an unreadable global proxy', (
    tester,
  ) async {
    final store = _Store()..broken = true;
    final engine = await launch(tester, store);
    await tap(tester, 'create');
    expect(find.byKey(const Key('url')), findsNothing);
    expect(find.textContaining('could not be read'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await tap(tester, 'settings');
    await tap(tester, 'download-defaults');
    expect(find.textContaining('previous settings'), findsOneWidget);
    await tap(tester, 'save-defaults');
    expect(store.broken, isFalse);
    expect(engine.sent, [
      ['start'],
    ]);
    await tester.pumpWidget(const SizedBox());
  });

  for (final expected in ProxyResult.values) {
    test('SOCKS5 connection test - ${expected.name}', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final auth =
          expected == ProxyResult.authenticated ||
          expected == ProxyResult.rejected;
      final user = utf8.encode('proxy-user');
      final pass = utf8.encode('密码');
      final handshake = auth ? [5, 1, 2] : [5, 1, 0];
      final login = [1, user.length, ...user, pass.length, ...pass];
      final bytes = <int>[];
      final done = Completer<void>();
      final listener = server.listen((socket) async {
        try {
          bool greeted = false;
          await for (final chunk in socket) {
            bytes.addAll(chunk);
            if (!greeted && bytes.length >= 3) {
              greeted = true;
              if (expected == ProxyResult.timeout) continue;
              if (expected == ProxyResult.unavailable) break;
              socket.add([5]);
              await socket.flush();
              socket.add([
                expected == ProxyResult.method ? 255 : handshake.last,
              ]);
              await socket.flush();
            } else if (auth && bytes.length >= 3 + login.length) {
              socket.add([1, expected == ProxyResult.authenticated ? 0 : 1]);
              await socket.flush();
            }
          }
        } finally {
          socket.destroy();
          done.complete();
        }
      });
      try {
        final proxy = Socks5Proxy(
          host: '127.0.0.1',
          port: server.port,
          username: auth ? 'proxy-user' : '',
          password: auth ? '密码' : '',
        );
        final result = await ProxyTest().run(
          proxy,
          timeout: Duration(
            milliseconds: expected == ProxyResult.timeout ? 300 : 3000,
          ),
        );
        expect(result, expected);
        await done.future.timeout(const Duration(seconds: 3));
        expect(bytes, [...handshake, if (auth) ...login]);
      } finally {
        await listener.cancel();
        await server.close();
      }
    });
  }
}
