import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:dldm_desktop/main.dart';
import 'package:dldm_desktop/localization.dart';
import 'package:dldm_desktop/desktop.dart';
import 'package:dldm_desktop/diagnostics.dart';
import 'package:dldm_desktop/engine.dart';
import 'package:dldm_desktop/queue_view.dart';
import 'package:dldm_desktop/tray.dart';

const preview = bool.fromEnvironment('PREVIEW');
const sample = [
  DownloadTask(
    id: 'a',
    name: 'Blender-4.5.3-windows-x64.zip',
    state: 'running',
    speed: 7241142,
    size: 410000000,
    done: 244000000,
    inFlight: 4,
    requested: 4,
    segments: 4,
    resumable: true,
    host: 'download.blender.org',
    proxy: 'socks5',
  ),
  DownloadTask(
    id: 'b',
    name: '城市夜景 · 4K 素材.mp4',
    state: 'running',
    speed: 3100111,
    size: 2800000000,
    done: 907010010,
    inFlight: 3,
    host: 'media.example.org',
  ),
  DownloadTask(
    id: 'c',
    name: '设计规范与组件手册.pdf',
    state: 'paused',
    size: 32000000,
    done: 26000000,
    host: 'files.example.org',
  ),
  DownloadTask(
    id: 'd',
    name: 'DLDM 参考资源.zip',
    path: r'E:\Downloads\DLDM 参考资源.zip',
    state: 'completed',
    size: 60222222,
    done: 60222222,
    host: 'files.example.org',
  ),
];

class _ProbeDiagnostics extends CrashDiagnostics {
  _ProbeDiagnostics() : super(null);
  int checks = 0;
  @override
  Future<void> checkNative() async {
    checks++;
  }
}

class FakeEngine implements DownloadEngine {
  final List<List<String>> sent = [];
  final List<Socks5Proxy> proxies = [];
  final List<DownloadTask> tasks;
  FakeEngine(this.tasks);
  final views = <QueueView>[];
  QueueSnapshot? repeatedReply;
  Completer<void>? wait;
  Completer<FailureMessage?>? verification;
  FailureMessage? failure;
  bool closed = false;
  int releases = 0;
  @override
  Future<void> releaseView({bool idle = false}) async {
    if (idle) {
      idleReleases++;
    } else {
      releases++;
    }
  }

  int idleReleases = 0;
  bool wakeIdle = true;
  @override
  Future<bool> idleChanged() async => wakeIdle;

  @override
  Future<FailureMessage?> relink(String id, String url) async {
    sent.add(['relink', id, url]);
    return verification?.future;
  }

  @override
  Future<void> close() async {
    closed = true;
  }

  @override
  Future<QueueSnapshot> refresh([
    List<List<String>> commands = const [],
    Socks5Proxy? proxy,
    QueueView view = const QueueView(),
  ]) async {
    for (final command in commands) {
      if (command.first == 'pause' || command.first == 'pause-all') {
        final affected = tasks.where(
          (t) =>
              t.unsafePause &&
              (command.first == 'pause-all' || command.last == t.id),
        );
        if (affected.isNotEmpty && !await view.confirmPause!(affected.length)) {
          continue;
        }
      }
      sent.add(command);
    }
    views.add(view);
    if (proxy != null) proxies.add(proxy);
    if (wait != null) await wait!.future;
    if (repeatedReply case final snapshot?) return snapshot;
    bool matches(DownloadTask t, String name) => switch (name) {
      'active' => t.isActive,
      'paused' => t.state == 'paused',
      'done' => t.state == 'completed',
      'issues' => t.state == 'failed' || t.state == 'canceled',
      _ => true,
    };
    final query = view.search.toLowerCase();
    final shown = tasks
        .where(
          (t) =>
              matches(t, view.group) &&
              (t.name.toLowerCase().contains(query) ||
                  t.host.toLowerCase().contains(query)),
        )
        .toList();
    final page = view.page.clamp(0, (shown.length - 1) ~/ QueueView.pageSize);
    return QueueSnapshot(
      failure: failure,
      tasks: shown
          .skip(page * QueueView.pageSize)
          .take(QueueView.pageSize)
          .toList(),
      directory: r'E:\Downloads',
      counts: [
        for (final g in ['all', 'active', 'paused', 'done', 'issues'])
          tasks.where((t) => matches(t, g)).length,
      ],
      page: page,
      matched: shown.length,
      nonResumable: tasks.where((t) => t.unsafePause).length,
      speed: tasks
          .where((t) => t.state == 'running')
          .fold(0, (s, t) => s + t.speed),
      focus: tasks.where((t) => t.id == view.focus).firstOrNull,
      focusId: view.focus,
    );
  }
}

const key = Key('frame');
Future<void> capture(WidgetTester tester, String name) async {
  if (!preview) return;
  await tester.runAsync(() async {
    final frame = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
    final image = await frame.toImage();
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    File('../../build/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
    image.dispose();
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    if (preview) {
      for (final entry in {
        'Microsoft YaHei UI': r'C:\Windows\Fonts\msyh.ttc',
        'Segoe UI': r'C:\Windows\Fonts\segoeui.ttf',
        'MaterialIcons':
            'build/unit_test_assets/fonts/MaterialIcons-Regular.otf',
      }.entries) {
        final loader = FontLoader(entry.key);
        loader.addFont(
          Future.value(
            ByteData.sublistView(File(entry.value).readAsBytesSync()),
          ),
        );
        await loader.load();
      }
    }
  });
  Future<FakeEngine> launch(
    WidgetTester tester,
    List<DownloadTask> tasks, {
    Size size = const Size(1160, 720),
    bool dark = false,
    Locale? initialLanguage = const Locale('zh'),
    ValueChanged<Locale?>? saveLanguage,
    ValueChanged<Map<Object?, Object?>>? labels,
    Future<String> Function(String path)? scan,
    TrayStarter trayStarter = startTray,
    CrashDiagnostics? diagnostics,
    VoidCallback? exit,
    VoidCallback? showClosePrompt,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    if (dark) {
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    }
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(windows, (call) async {
      if (call.method == 'setLabels') {
        labels?.call(call.arguments as Map<Object?, Object?>);
        return null;
      }
      if (call.method == 'showClosePrompt') {
        showClosePrompt?.call();
        return null;
      }
      if (call.method == 'exitApp' && exit != null) {
        exit();
        return null;
      }
      if (call.method == 'scanWithDefender' && scan != null) {
        return scan(call.arguments as String);
      }
      throw StateError('Unexpected native call: ${call.method}');
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(windows, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      tester.platformDispatcher.clearPlatformBrightnessTestValue();
    });
    final engine = FakeEngine(tasks);
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: DldmApp(
          engine: engine,
          diagnostics: diagnostics,
          initialLanguage: initialLanguage,
          saveLanguage: saveLanguage,
          trayStarter: trayStarter,
        ),
      ),
    );
    await tester.pumpAndSettle();
    return engine;
  }

  for (final dark in [false, true]) {
    final mode = dark ? 'dark' : 'light';
    testWidgets('amber actions and legible queue colors in $mode mode', (
      tester,
    ) async {
      await launch(tester, sample, dark: dark);
      final theme = Theme.of(tester.element(find.byType(Scaffold)));
      final colors = theme.colorScheme;
      expect(colors.brightness, dark ? Brightness.dark : Brightness.light);
      for (final color in [
        colors.primary,
        colors.primaryContainer,
        colors.secondaryContainer,
      ]) {
        expect(HSVColor.fromColor(color).hue, inInclusiveRange(24, 46));
      }
      void contrast(Color foreground, Color background, [double min = 4.5]) {
        final a = foreground.computeLuminance() + .05;
        final b = background.computeLuminance() + .05;
        expect(
          a > b ? a / b : b / a,
          greaterThanOrEqualTo(min),
          reason: '$foreground on $background',
        );
      }

      contrast(colors.onPrimary, colors.primary);
      contrast(colors.onPrimaryContainer, colors.primaryContainer);
      contrast(colors.onSecondaryContainer, colors.secondaryContainer);
      contrast(colors.primary, colors.surface);
      for (final color in [
        colors.primary,
        colors.tertiary,
        colors.error,
        colors.onSurfaceVariant,
      ]) {
        contrast(color, colors.surfaceContainerLow);
      }
      contrast(
        theme.progressIndicatorTheme.color!,
        colors.surfaceContainerHighest,
        3,
      );
      await capture(tester, 'DLDM-amber-$mode');
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets(
    'create validates URLs, expands advanced options and queues a request',
    (tester) async {
      final engine = await launch(tester, const []);
      await capture(tester, 'DLDM-light');
      await tester.tap(find.byKey(const Key('create')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('开始下载'));
      await tester.pumpAndSettle();
      expect(find.textContaining('有效的 HTTP'), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('url')),
        'https://files.example.org/test.zip',
      );
      await tester.tap(find.text('高级选项'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('8'));
      await tester.pumpAndSettle();
      await capture(tester, 'DLDM-add');
      await tester.tap(find.text('开始下载'));
      await tester.pumpAndSettle();
      expect(engine.sent.last, [
        'add',
        'https://files.example.org/test.zip',
        '--segments',
        '8',
        '--dir',
        r'E:\Downloads',
      ]);
      expect(engine.proxies, isEmpty);
      await tester.pumpWidget(const SizedBox());
    },
  );

  Future<void> openProxy(WidgetTester tester, String url) async {
    await tester.tap(find.byKey(const Key('create')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('url')), url);
    await tester.tap(find.text('高级选项'));
    await tester.pumpAndSettle();
    final button = find.byKey(const Key('download-proxy'));
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.textContaining('FlClash'), findsOneWidget);
    await tester.tap(find.text('SOCKS5'));
    await tester.pumpAndSettle();
  }

  testWidgets('SOCKS5 validates before sending a separate per-task secret', (
    tester,
  ) async {
    final engine = await launch(tester, const []);
    const url = 'http://files.example.org/guide.zip';
    await openProxy(tester, url);
    final host = find.byKey(const Key('proxy-host'));
    final port = find.byKey(const Key('proxy-port'));
    final user = find.byKey(const Key('proxy-username'));
    final password = find.byKey(const Key('proxy-password'));
    await tester.enterText(host, 'socks5://bad.example.org');
    await tester.enterText(port, '65536');
    await tester.enterText(user, 'guest');
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect(find.textContaining('请只填写 IP'), findsOneWidget);
    expect(find.text('范围 1–65535'), findsOneWidget);
    expect(find.textContaining('请同时填写用户名和密码'), findsOneWidget);
    await tester.enterText(host, '127.0.0.1');
    await tester.enterText(port, '1080');
    await tester.enterText(password, '文' * 86);
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect(find.textContaining('255 个 UTF-8 字节'), findsOneWidget);
    await tester.enterText(password, 'sA & 密码!');
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: password,
      matching: find.byType(TextField),
    );
    expect(tester.widget<TextField>(field).obscureText, isTrue);
    await capture(tester, 'DLDM-proxy');
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();
    expect(find.text('HTTP 下载未加密'), findsOneWidget);
    expect(engine.proxies, isEmpty);
    await tester.tap(find.widgetWithText(FilledButton, '取消'));
    await tester.pumpAndSettle();
    expect(engine.proxies, isEmpty);
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续下载'));
    await tester.pumpAndSettle();
    final proxy = engine.proxies.single;
    expect(proxy.host, '127.0.0.1');
    expect(proxy.port, 1080);
    expect(proxy.username, 'guest');
    expect(proxy.password, 'sA & 密码!');
    expect(engine.sent.last, [
      'add',
      url,
      '--segments',
      '4',
      '--dir',
      r'E:\Downloads',
    ]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('canceling proxy setup keeps system routing', (tester) async {
    final engine = await launch(tester, const []);
    await openProxy(tester, 'https://files.example.org/readme');
    await tester.enterText(find.byKey(const Key('proxy-host')), 'localhost');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();
    expect(engine.sent.last.first, 'add');
    expect(engine.proxies, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('SOCKS5 accepts unauthenticated IPv6 and resets on next task', (
    tester,
  ) async {
    final engine = await launch(tester, const []);
    await openProxy(tester, 'https://files.example.org/a');
    await tester.enterText(find.byKey(const Key('proxy-host')), '[::1]');
    await tester.enterText(find.byKey(const Key('proxy-port')), '7890');
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();
    final proxy = engine.proxies.single;
    expect(proxy.host, '::1');
    expect(proxy.port, 7890);
    expect(proxy.username, isEmpty);
    expect(proxy.password, isEmpty);
    await tester.tap(find.byKey(const Key('create')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('url')),
      'https://files.example.org/b',
    );
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();
    expect(engine.sent.where((cmd) => cmd.first == 'add'), hasLength(2));
    expect(engine.proxies, hasLength(1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('HTTP requires confirmation before queuing from a quick link', (
    tester,
  ) async {
    final engine = await launch(tester, const []);
    const link = 'HtTp://files.example.org/test.zip?token=private';
    final adds = engine.sent.where((args) => args.first == 'add');
    await tester.enterText(find.byKey(const Key('quick-link')), link);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();
    expect(adds, isEmpty);
    expect(find.text('HTTP 下载未加密'), findsOneWidget);
    final message = tester.widget<Text>(find.textContaining('篡改文件'));
    expect(message.data, contains('files.example.org'));
    expect(message.data, isNot(contains('private')));
    await capture(tester, 'DLDM-http');
    await tester.tap(find.widgetWithText(FilledButton, '取消'));
    await tester.pumpAndSettle();
    expect(adds, isEmpty);
    expect(find.byKey(const Key('url')), findsOneWidget);
    await tester.tap(find.byKey(const Key('url')));
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(adds, isEmpty);
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续下载'));
    await tester.pumpAndSettle();
    expect(adds.single[1], link);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'dark queue supports pause, task inspection, filters and search',
    (tester) async {
      final engine = await launch(tester, sample, dark: true);
      await capture(tester, 'DLDM-tasks');
      await tester.tap(find.byTooltip('暂停').first);
      await tester.pumpAndSettle();
      expect(engine.sent.last, ['pause', 'a']);
      await tester.tap(find.text(sample[0].name));
      await tester.pumpAndSettle();
      expect(find.text('任务详情'), findsOneWidget);
      expect(find.text('下载代理'), findsOneWidget);
      expect(find.text('SOCKS5'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('已暂停').first);
      await tester.pumpAndSettle();
      expect(find.text(sample[0].name), findsNothing);
      expect(find.text(sample[2].name), findsOneWidget);
      await tester.enterText(find.byKey(const Key('search')), 'missing');
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.text('没有找到匹配的任务'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets('clear a single record only after confirmation and keep files', (
    tester,
  ) async {
    const file = DownloadTask(
      id: 'done',
      name: 'report.pdf',
      canClear: true,
      state: 'completed',
    );
    final engine = await launch(tester, [file, sample[1]]);
    await tester.tapAt(
      tester.getCenter(find.text(file.name)),
      kind: ui.PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('清除记录'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已下载的文件会保留'), findsOneWidget);
    await tester.tap(find.text('返回'));
    await tester.pumpAndSettle();
    expect(engine.sent.length, 1);
    await tester.tap(find.byTooltip('更多操作').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('清除记录'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认清除'));
    await tester.pumpAndSettle();
    expect(engine.sent.last, ['clear', 'done']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'clear selection excludes partial tasks and never crosses pages',
    (tester) async {
      final engine = await launch(tester, [
        const DownloadTask(
          id: 'failed',
          name: 'missing.bin',
          state: 'failed',
          canClear: true,
        ),
        const DownloadTask(
          id: 'pending',
          name: 'pending.bin',
          state: 'canceled',
        ),
        for (var i = 2; i < 55; i++)
          DownloadTask(
            id: 'done-$i',
            name: 'archive-$i.zip',
            state: 'completed',
            canClear: true,
          ),
      ]);
      await tester.tap(find.byKey(const Key('manageRecords')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('record-pending')), findsNothing);
      await tester.tap(find.byKey(const Key('record-failed')));
      await tester.pumpAndSettle();
      expect(find.text('清除所选 (1)'), findsOneWidget);
      await tester.tap(find.byKey(const Key('selectRecordsPage')));
      await tester.pumpAndSettle();
      expect(find.text('清除所选 (49)'), findsOneWidget);
      await capture(tester, 'DLDM-records');
      await tester.tap(find.byKey(const Key('clearSelection')));
      await tester.pumpAndSettle();
      expect(find.textContaining('这 49 条记录'), findsOneWidget);
      expect(engine.sent.length, 1);
      await tester.tap(find.text('确认清除'));
      await tester.pumpAndSettle();
      expect(engine.sent.last, [
        'clear',
        'failed',
        for (var i = 2; i < 50; i++) 'done-$i',
      ]);
      await tester.tap(find.byTooltip('刷新列表  (F5)'));
      await tester.pumpAndSettle();
      expect(engine.views.last.force, isTrue);
      await tester.enterText(find.byKey(const Key('search')), 'missing');
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('manageRecords')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('clearAllRecords')));
      await tester.pumpAndSettle();
      expect(find.textContaining('所有页中'), findsOneWidget);
      expect(engine.sent.length, 2);
      await tester.tap(find.text('确认清除'));
      await tester.pumpAndSettle();
      expect(engine.sent.last, ['clear-all']);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('Defender runs once on explicit selection of a completed file', (
    tester,
  ) async {
    final calls = <String>[];
    final response = Completer<String>();
    final engine = await launch(
      tester,
      sample,
      scan: (path) {
        calls.add(path);
        return response.future;
      },
    );
    const label = '使用 Defender 扫描';
    Future<void> rightClick(DownloadTask task) async {
      await tester.tapAt(
        tester.getRect(find.text(task.name)).centerRight - const Offset(80, 0),
        kind: ui.PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
    }

    await rightClick(sample.first);
    expect(find.text(label), findsNothing);
    await tester.tap(find.byTooltip('更多操作').first);
    await tester.pumpAndSettle();
    expect(find.text('调整限速'), findsOneWidget);
    expect(find.text(label), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await rightClick(sample.last);
    expect(find.text(label), findsOneWidget);
    expect(calls, isEmpty);
    await capture(tester, 'DLDM-defender');
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
    expect(calls, [sample.last.path]);
    expect(find.text('Defender 扫描中'), findsOneWidget);
    await tester.tap(find.byTooltip('更多操作').last);
    await tester.pumpAndSettle();
    final disabled = find.widgetWithText(PopupMenuItem<String>, 'Defender 扫描中');
    expect(tester.widget<PopupMenuItem<String>>(disabled).enabled, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    response.complete('completed');
    await tester.pumpAndSettle();
    expect(find.textContaining('Defender 扫描完成'), findsOneWidget);
    expect(find.text('Defender 扫描中'), findsNothing);
    expect(calls, [sample.last.path]);
    expect(engine.sent, [
      ['start'],
    ]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'Defender unavailable and ambiguous results allow a later retry',
    (tester) async {
      final responses = ['unavailable', 'missing', 'canceled', 'attention'];
      final engine = await launch(
        tester,
        [sample.last],
        scan: (path) async {
          expect(path, sample.last.path);
          return responses.removeAt(0);
        },
      );
      for (final message in ['未运行或不可用', '找不到下载文件', '已取消', '扫描出错或存在待处理的威胁']) {
        await tester.tap(find.byTooltip('更多操作').last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('使用 Defender 扫描'));
        await tester.pumpAndSettle();
        expect(find.textContaining(message), findsOneWidget);
        expect(find.textContaining('未发现威胁'), findsNothing);
        expect(find.text('Defender 扫描中'), findsNothing);
      }
      expect(responses, isEmpty);
      expect(engine.sent, [
        ['start'],
      ]);
      await tester.pumpWidget(const SizedBox());
    },
  );

  List<DownloadTask> history() => [
    ...sample.skip(2),
    for (int i = 3; i <= 120; i++)
      DownloadTask(
        id: 'item-$i',
        name: '项目归档 $i.zip',
        state: 'completed',
        done: 100000,
        size: 100000,
        host: 'files.example.org',
      ),
    sample.first,
  ];

  testWidgets(
    'history spans pages, while speed and batch actions cover all tasks',
    (tester) async {
      final engine = await launch(tester, history());
      expect(find.text('1–50 / 121'), findsOneWidget);
      expect(find.text('6.9 MiB/s'), findsOneWidget);
      expect(find.text(sample.first.name), findsNothing);
      await capture(tester, 'DLDM-history');
      await tester.tap(find.text('全部暂停'));
      await tester.pumpAndSettle();
      expect(engine.sent.last, ['pause-all']);
      await tester.tap(find.byTooltip('下一页'));
      await tester.pumpAndSettle();
      expect(find.text('51–100 / 121'), findsOneWidget);
      expect(find.text('项目归档 51.zip'), findsOneWidget);
      await tester.tap(find.byTooltip('最后一页'));
      await tester.pumpAndSettle();
      expect(find.text('101–121 / 121'), findsOneWidget);
      final search = find.byKey(const Key('search'));
      final before = engine.views.length;
      await tester.enterText(search, 'blend');
      await tester.pump(const Duration(milliseconds: 80));
      await tester.enterText(search, 'BLENDER.ORG');
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      // A periodic progress poll can fall inside the debounce window.
      expect(
        engine.views
            .skip(before)
            .map((v) => v.search)
            .where((v) => v.isNotEmpty),
        ['BLENDER.ORG'],
      );
      expect(engine.views.last.page, 0);
      expect(find.text(sample.first.name), findsOneWidget);
      await tester.tap(find.byTooltip('清空'));
      await tester.pumpAndSettle();
      expect(find.text('1–50 / 121'), findsOneWidget);
      await tester.tap(find.byTooltip('刷新列表  (F5)'));
      await tester.pumpAndSettle();
      expect(engine.views.last.force, isTrue);
      await tester.pumpWidget(const SizedBox());
      expect(engine.closed, isTrue);
    },
  );

  testWidgets(
    'a busy query cannot swallow a newer filter, narrow pagination fits',
    (tester) async {
      final engine = await launch(
        tester,
        history(),
        size: const Size(524, 420),
      );
      final slow = engine.wait = Completer<void>();
      await tester.tap(find.byTooltip('下一页'));
      await tester.pump();
      expect(engine.views.last.page, 1);
      await tester.enterText(find.byKey(const Key('search')), '归档 37');
      await tester.pump(const Duration(milliseconds: 200));
      engine.wait = null;
      slow.complete();
      await tester.pumpAndSettle();
      expect(engine.views.last.search, '归档 37');
      expect(engine.views.last.page, 0);
      expect(find.text('项目归档 37.zip'), findsOneWidget);
      expect(find.byTooltip('下一页'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('progress does not rebuild static rows or the search header', (
    tester,
  ) async {
    final tasks = sample.toList();
    await launch(tester, tasks);
    Finder row(int i) => find.byKey(ValueKey(tasks[i].id));
    final before = tester.widget<TransferRow>(row(2));
    final list = find.ancestor(of: row(2), matching: find.byType(ListView));
    final beforeList = tester.widget<ListView>(list);
    final pauseAll = tester.widget(find.text('全部暂停'));
    final search = tester.widget(find.byKey(const Key('search')));
    tasks[0] = const DownloadTask(
      id: 'a',
      name: '进度.zip',
      state: 'running',
      size: 100,
      done: 1,
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(tester.widget<TransferRow>(row(2)), same(before));
    expect(tester.widget<ListView>(list), same(beforeList));
    expect(tester.widget(find.text('全部暂停')), same(pauseAll));
    expect(tester.widget(find.byKey(const Key('search'))), same(search));
    expect(find.text('进度.zip'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  void nativeEvent(String name, [Object? value]) {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    unawaited(
      messenger.handlePlatformMessage(
        windows.name,
        const StandardMethodCodec().encodeMethodCall(MethodCall(name, value)),
        (_) {},
      ),
    );
  }

  test('the fixed speed history wraps and stops repainting a flat line', () {
    final meter = SpeedHistory();
    var changes = 0;
    meter.addListener(() => changes++);
    for (var i = 1; i <= 2000; i++) {
      meter.add(i);
    }
    expect(meter[0], 2001 - SpeedHistory.capacity);
    expect(meter.latest, 2000);
    for (var i = 0; i < 2000; i++) {
      meter.add(2000);
    }
    expect(changes, 1999 + SpeedHistory.capacity);
    meter.clear();
    expect(meter.latest, 0);
    meter.dispose();
  });

  testWidgets(
    'idle reader exits once, stays asleep on stable metadata and wakes on external commands',
    (tester) async {
      final tasks = <DownloadTask>[];
      final engine = await launch(tester, tasks)
        ..wakeIdle = false;
      final calls = engine.views.length;
      await tester.pump(const Duration(seconds: 2));
      expect(engine.idleReleases, 1);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(seconds: 15));
      }
      expect(engine.views.length, calls);
      expect(engine.idleReleases, 1);
      tasks.add(sample.first);
      nativeEvent('queueChanged');
      await tester.pumpAndSettle();
      expect(find.text(sample.first.name), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(engine.views.length, greaterThan(calls + 1));
      expect(engine.idleReleases, 1);
      tasks.clear();
      nativeEvent('queueChanged');
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 2));
      expect(engine.idleReleases, 2);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('idle views wake on native changes and resync after hiding', (
    tester,
  ) async {
    final tasks = <DownloadTask>[];
    final engine = await launch(tester, tasks);
    final start = engine.views.length;
    await tester.pump(const Duration(seconds: 14));
    expect(engine.views.length, start);
    await tester.pump(const Duration(seconds: 1));
    expect(engine.views.length, start + 1);
    tasks.add(sample.last);
    nativeEvent('queueChanged');
    await tester.pumpAndSettle();
    expect(find.text(sample.last.name), findsOneWidget);
    final before = engine.views.length;
    nativeEvent('windowHidden', true);
    await tester.pump();
    tasks.clear();
    nativeEvent('queueChanged');
    await tester.pump(const Duration(seconds: 16));
    expect(engine.views.length, before);
    nativeEvent('windowHidden', false);
    await tester.pumpAndSettle();
    expect(find.text(sample.last.name), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'pausing non-resumable downloads asks before acting, even off-page',
    (tester) async {
      final tasks = [sample[1], ...history()];
      final engine = await launch(tester, tasks);
      await tester.tap(find.byTooltip('暂停').first);
      await tester.pumpAndSettle();
      expect(find.text('暂停后可能丢失进度'), findsOneWidget);
      await tester.tap(find.text('返回'));
      await tester.pumpAndSettle();
      expect(engine.sent.length, 1);
      await tester.tap(find.byTooltip('暂停').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('仍要暂停'));
      await tester.pumpAndSettle();
      expect(engine.sent.last, ['pause', 'b']);
      await tester.tap(find.byTooltip('下一页'));
      await tester.pumpAndSettle();
      expect(find.text(sample[1].name), findsNothing);
      await tester.tap(find.text('全部暂停'));
      await tester.pumpAndSettle();
      expect(find.textContaining('有 1 个正在下载的任务'), findsOneWidget);
      await tester.tap(find.text('返回'));
      await tester.pumpAndSettle();
      expect(engine.sent.length, 2);
      await tester.tap(find.text('全部暂停'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('仍要暂停'));
      await tester.pumpAndSettle();
      expect(engine.sent.last, ['pause-all']);
      await tester.pumpWidget(const SizedBox());
    },
  );

  DownloadTask rateTask(int rate, {String state = 'running'}) => DownloadTask(
    id: 'x',
    name: 'case.zip',
    state: state,
    size: 1000,
    done: state == 'completed' ? 1000 : 20,
    resumable: true,
    limit: rate * 1024,
  );

  testWidgets(
    'untouched rate tracks updates and clearing sends guarded unlimited',
    (tester) async {
      final tasks = [rateTask(10)];
      final engine = await launch(tester, tasks);
      await tester.tap(find.text('case.zip'));
      await tester.pumpAndSettle();
      final input = find.byKey(const Key('detailsRate'));
      expect(tester.widget<TextFormField>(input).controller!.text, '10');
      tasks[0] = rateTask(20);
      nativeEvent('queueChanged');
      await tester.pumpAndSettle();
      expect(tester.widget<TextFormField>(input).controller!.text, '20');
      await tester.enterText(input, '');
      await tester.tap(find.text('保存限速'));
      await tester.pumpAndSettle();
      expect(engine.sent.last, ['limit', 'x', '0', '--if-rate', '20']);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('a rate conflict preserves the draft until explicitly resolved', (
    tester,
  ) async {
    final tasks = [rateTask(10)];
    final engine = await launch(tester, tasks);
    await tester.tap(find.text('case.zip'));
    await tester.pumpAndSettle();
    final input = find.byKey(const Key('detailsRate'));
    await tester.enterText(input, '35');
    tasks[0] = rateTask(20);
    nativeEvent('queueChanged');
    await tester.pumpAndSettle();
    expect(tester.widget<TextFormField>(input).controller!.text, '35');
    expect(find.textContaining('其他窗口已将限速修改为 20'), findsOneWidget);
    await tester.tap(find.text('保存限速'));
    await tester.pumpAndSettle();
    expect(engine.sent.length, 1);
    await tester.ensureVisible(find.text('使用当前限速'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('使用当前限速'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextFormField>(input).controller!.text, '20');
    await tester.enterText(input, '48');
    tasks[0] = rateTask(30);
    nativeEvent('queueChanged');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('保留我的修改'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保留我的修改'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存限速'));
    await tester.pumpAndSettle();
    expect(engine.sent.last, ['limit', 'x', '48', '--if-rate', '30']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'details distinguish pending, failed, off-page, completed and removed',
    (tester) async {
      final tasks = [rateTask(10)];
      final engine = await launch(tester, tasks);
      final pending = engine.wait = Completer<void>();
      await tester.tap(find.text('case.zip'));
      await tester.pumpAndSettle();
      expect(find.text('正在加载下载详情…'), findsOneWidget);
      expect(find.text('保存限速'), findsNothing);
      engine.failure = (l) => l.errorReadQueue;
      pending.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('无法读取下载队列'), findsWidgets);
      expect(find.text('此下载记录已移除。'), findsNothing);
      expect(find.text('取消下载'), findsNothing);
      engine.failure = null;
      tasks.insertAll(
        0,
        List.generate(
          QueueView.pageSize,
          (i) => DownloadTask(id: 'job$i', name: 'file$i', state: 'completed'),
        ),
      );
      nativeEvent('queueChanged');
      await tester.pumpAndSettle();
      expect(find.text('保存限速'), findsOneWidget);
      expect(find.text('取消下载'), findsOneWidget);
      tasks.last = rateTask(10, state: 'completed');
      nativeEvent('queueChanged');
      await tester.pumpAndSettle();
      expect(find.text('保存限速'), findsNothing);
      expect(find.text('取消下载'), findsNothing);
      expect(find.text('此下载记录已移除。'), findsNothing);
      tasks.removeLast();
      nativeEvent('queueChanged');
      await tester.pumpAndSettle();
      expect(find.text('此下载记录已移除。'), findsOneWidget);
      expect(find.text('保存限速'), findsNothing);
      expect(find.text('取消下载'), findsNothing);
      expect(engine.sent, [
        ['start'],
      ]);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('reopened paused details wait for this dialog’s own read', (
    tester,
  ) async {
    final tasks = [rateTask(10, state: 'paused')];
    final engine = await launch(tester, tasks);
    await tester.tap(find.text('case.zip'));
    await tester.pumpAndSettle();
    expect(find.text('保存限速'), findsOneWidget);
    final old = engine.wait = Completer<void>();
    nativeEvent('queueChanged');
    await tester.pumpAndSettle();
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    final fresh = engine.wait = Completer<void>();
    await tester.tap(find.text('case.zip'));
    await tester.pumpAndSettle();
    void expectLoading() {
      expect(find.text('正在加载下载详情…'), findsOneWidget);
      expect(find.text('保存限速'), findsNothing);
      expect(find.text('取消下载'), findsNothing);
    }

    expectLoading();
    old.complete();
    await tester.pumpAndSettle();
    expectLoading();
    tasks.clear();
    fresh.complete();
    await tester.pumpAndSettle();
    expect(find.text('此下载记录已移除。'), findsOneWidget);
    expect(find.text('保存限速'), findsNothing);
    expect(find.text('取消下载'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a fresh same reply unlocks reopened details without a delta', (
    tester,
  ) async {
    final tasks = [rateTask(12, state: 'paused')];
    final engine = await launch(tester, tasks);
    engine.repeatedReply = QueueSnapshot(
      tasks: tasks,
      focus: tasks.single,
      focusId: tasks.single.id,
      matched: 1,
      counts: const [1, 0, 1, 0, 0],
    );
    await tester.tap(find.text('case.zip'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    final pending = engine.wait = Completer<void>();
    await tester.tap(find.text('case.zip'));
    await tester.pumpAndSettle();
    expect(find.text('正在加载下载详情…'), findsOneWidget);
    expect(find.text('保存限速'), findsNothing);
    pending.complete();
    await tester.pumpAndSettle();
    expect(find.text('保存限速'), findsOneWidget);
    expect(find.text('取消下载'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a publish conflict offers resume from both row and details', (
    tester,
  ) async {
    const task = DownloadTask(
      id: 'x',
      name: 'case.zip',
      state: 'failed',
      done: 100,
      size: 100,
      resumable: true,
      canRepublish: true,
    );
    final engine = await launch(tester, [task]);
    await tester.tap(find.byTooltip('重新发布已下载的文件'));
    await tester.pumpAndSettle();
    expect(engine.sent.last, ['resume', 'x']);
    await tester.tap(find.text(task.name));
    await tester.pumpAndSettle();
    expect(find.text('更换下载链接'), findsNothing);
    expect(find.text('从头重试'), findsOneWidget);
    await tester.ensureVisible(find.text('重新发布已下载的文件'));
    await tester.tap(find.text('重新发布已下载的文件'));
    await tester.pumpAndSettle();
    expect(engine.sent, [
      ['start'],
      ['resume', 'x'],
      ['resume', 'x'],
    ]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'pending pause rebuilds only the target row on submit and release',
    (tester) async {
      final tasks = List.generate(
        QueueView.pageSize,
        (i) => DownloadTask(
          id: 't$i',
          name: 'file-$i.zip',
          state: 'running',
          done: 1,
          size: 100,
          resumable: true,
        ),
      );
      final engine = await launch(tester, tasks, size: const Size(1160, 1100));
      final rows = find.byType(TransferRow);
      final mounted = rows.evaluate().length;
      expect(mounted, greaterThan(1));
      final batch = tester.widget(find.text('全部暂停'));
      final header = tester.widget(find.byKey(const Key('search')));
      final pending = engine.wait = Completer<void>();
      final built = <String>[];
      final previous = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (element, once) {
        previous?.call(element, once);
        final widget = element.widget;
        if (widget is TransferRow) built.add(widget.task.id);
      };
      try {
        TransferRow first() => tester.widget<TransferRow>(rows.first);
        first().onCommand('pause');
        await tester.pump(const Duration(milliseconds: 100));
        expect(first().actionPending, isTrue);
        final submitted = built.toList();
        built.clear();
        pending.complete();
        await tester.pumpAndSettle();
        expect(first().actionPending, isFalse);
        expect(engine.sent, [
          ['start'],
          ['pause', 't0'],
        ]);
        expect(
          [submitted, built],
          [
            ['t0'],
            ['t0'],
          ],
          reason: '$mounted mounted rows',
        );
        expect(tester.widget(find.text('全部暂停')), same(batch));
        expect(tester.widget(find.byKey(const Key('search'))), same(header));
      } finally {
        debugOnRebuildDirtyWidget = previous;
        if (!pending.isCompleted) pending.complete();
        await tester.pumpWidget(const SizedBox());
      }
    },
  );

  testWidgets(
    'ten pause taps submit once, and errors release the pending action',
    (tester) async {
      final engine = await launch(tester, [sample.first]);
      final pending = engine.wait = Completer<void>();
      final pause = tester.getCenter(find.byTooltip('暂停'));
      for (var i = 0; i < 10; i++) {
        await tester.tapAt(pause);
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('任务详情'), findsNothing);
      expect(engine.sent, [
        ['start'],
        ['pause', 'a'],
      ]);
      pending.completeError(StateError('temporary failure'));
      await tester.pumpAndSettle();
      engine.wait = null;
      expect(find.textContaining('无法读取下载队列'), findsOneWidget);
      await tester.tap(find.byTooltip('暂停'));
      await tester.pumpAndSettle();
      expect(engine.sent, [
        ['start'],
        ['pause', 'a'],
        ['pause', 'a'],
      ]);
      expect(find.textContaining('无法读取下载队列'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'pending controls preserve reversals and separate IDs and batches',
    (tester) async {
      final engine = await launch(tester, [sample.first, rateTask(1)]);
      final pending = engine.wait = Completer<void>();
      final a = tester.widget<TransferRow>(find.byKey(const ValueKey('a')));
      final x = tester.widget<TransferRow>(find.byKey(const ValueKey('x')));
      a.onCommand('pause');
      x.onCommand('pause');
      a.onCommand('pause');
      a.onCommand('resume');
      a.onCommand('pause');
      a.onCommand('pause');
      await tester.tap(find.text('全部暂停'));
      await tester.tap(find.text('全部暂停'));
      await tester.pump();
      pending.complete();
      await tester.pumpAndSettle();
      expect(engine.sent, [
        ['start'],
        ['pause', 'a'],
        ['pause', 'x'],
        ['resume', 'a'],
        ['pause', 'a'],
        ['pause-all'],
      ]);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('retry confirms progress gained while details were open', (
    tester,
  ) async {
    final tasks = [
      const DownloadTask(
        id: 'job',
        name: 'file.bin',
        state: 'running',
        size: 1000,
      ),
    ];
    final engine = await launch(tester, tasks);
    await tester.tap(find.text('file.bin'));
    await tester.pumpAndSettle();
    tasks[0] = const DownloadTask(
      id: 'job',
      name: 'file.bin',
      state: 'paused',
      size: 1000,
      done: 600,
      resumable: true,
    );
    nativeEvent('queueChanged');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('从头重试'));
    await tester.tap(find.text('从头重试'));
    await tester.pumpAndSettle();
    expect(find.text('从头重试？'), findsOneWidget);
    await tester.tap(find.text('返回'));
    await tester.pumpAndSettle();
    expect(engine.sent, [
      ['start'],
    ]);
    await tester.tap(find.byTooltip('继续'));
    await tester.pumpAndSettle();
    expect(engine.sent.last, ['resume', 'job']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('retry asks even at zero bytes and sends once on approval', (
    tester,
  ) async {
    final engine = await launch(tester, const [
      DownloadTask(id: 'job', name: 'file.bin', state: 'failed'),
    ]);
    await tester.tap(find.byTooltip('从头重试'));
    await tester.pumpAndSettle();
    expect(find.text('从头重试？'), findsOneWidget);
    expect(engine.sent, [
      ['start'],
    ]);
    await tester.tap(find.text('从头重试'));
    await tester.pumpAndSettle();
    expect(engine.sent, [
      ['start'],
      ['retry', 'job'],
    ]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('paused rows show the reason only when supplied', (tester) async {
    await launch(tester, [
      DownloadTask.fromJson({
        'id': 'full',
        'name': 'disk.bin',
        'state': 'paused',
        'error': 'Not enough disk space. Free space and resume.',
      }),
      const DownloadTask(id: 'manual', name: 'user.bin', state: 'paused'),
    ]);
    const reason = '磁盘空间不足，释放空间后可继续。';
    expect(find.text(reason), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('full')),
        matching: find.text(reason),
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('disk.bin'));
    await tester.pumpAndSettle();
    expect(find.text(reason), findsNWidgets(2));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'details fetch the focused byte map immediately and protect replacement links',
    (tester) async {
      const file = DownloadTask(
        id: 'paused',
        name: 'archive.zip',
        state: 'paused',
        host: 'example.org',
        path: r'E:\Downloads\archive.zip',
        size: 100000000,
        done: 61000000,
        resumable: true,
        requested: 8,
        segments: 8,
        peak: 4,
        requests: 11,
        splits: 3,
        ranges: [
          (start: 0, done: 24000000, end: 25000000),
          (start: 25000000, done: 43000000, end: 50000000),
          (start: 50000000, done: 59000000, end: 75000000),
          (start: 75000000, done: 85000000, end: 100000000),
        ],
      );
      final engine = await launch(tester, const [file]);
      await tester.tap(find.text(file.name));
      await tester.pumpAndSettle();
      expect(engine.views.last.focus, file.id);
      expect(find.byKey(const Key('segmentProgress')), findsOneWidget);
      expect(find.text('61%'), findsAtLeastNWidgets(1));
      await capture(tester, 'DLDM-segments');
      await tester.ensureVisible(find.text('更换下载链接'));
      await tester.tap(find.text('更换下载链接'));
      await tester.pumpAndSettle();
      final input = find.byKey(const Key('replacementLink'));
      await tester.enterText(
        input,
        'https://name:pass@example.org/archive.zip',
      );
      await tester.tap(find.text('验证并续传'));
      await tester.pumpAndSettle();
      expect(find.textContaining('有效的 HTTP'), findsOneWidget);
      await tester.enterText(input, 'http://example.org/archive.zip');
      await tester.tap(find.text('验证并续传'));
      await tester.pumpAndSettle();
      expect(find.text('HTTP 下载未加密'), findsOneWidget);
      await tester.tap(find.text('取消').last);
      await tester.pumpAndSettle();
      expect(engine.sent.length, 1);
      const url = 'https://example.org/archive.zip?sig=abc&token=2';
      final pending = engine.verification = Completer<FailureMessage?>();
      await tester.enterText(input, url);
      await tester.tap(find.text('验证并续传'));
      await tester.pumpAndSettle();
      expect(engine.sent.last, ['relink', file.id, url]);
      expect(find.text('正在验证新链接'), findsOneWidget);
      final before = engine.views.length;
      nativeEvent('queueChanged');
      await tester.pumpAndSettle();
      expect(engine.views.length, before + 1);
      await tester.tap(find.text(file.name));
      await tester.pumpAndSettle();
      expect(find.textContaining('验证遵循任务限速'), findsOneWidget);
      expect(find.text('从头重试'), findsNothing);
      expect(find.text('更换下载链接'), findsNothing);
      expect(find.text('取消下载'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('detailsRate')), '42');
      await tester.tap(find.text('保存限速'));
      await tester.pumpAndSettle();
      expect(engine.sent.last, ['limit', file.id, '42', '--if-rate', '0']);
      await tester.tap(find.text(file.name));
      await tester.pumpAndSettle();
      expect(find.textContaining('验证遵循任务限速'), findsOneWidget);
      pending.complete((AppLocalizations l) => l.replaceInvalid);
      await tester.pumpAndSettle();
      expect(find.textContaining('验证遵循任务限速'), findsNothing);
      expect(find.text('更换下载链接'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(find.textContaining('新链接与原文件不匹配'), findsOneWidget);
      expect(find.text('正在验证新链接'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  for (final hidden in [true, false]) {
    testWidgets(
      'close checks external jobs even without a wake (hidden=$hidden)',
      (tester) async {
        final tasks = <DownloadTask>[];
        int exits = 0, restored = 0;
        final engine = await launch(
          tester,
          tasks,
          exit: () => exits++,
          showClosePrompt: () => restored++,
        );
        if (hidden) nativeEvent('windowHidden', true);
        await tester.pump();
        final count = engine.views.length;
        tasks.add(sample.first);
        nativeEvent('requestClose');
        nativeEvent('requestClose');
        await tester.pumpAndSettle();
        expect(exits, 0);
        expect(restored, hidden ? 1 : 0);
        expect(engine.views.length, count + 1);
        expect(engine.views.last.force, isTrue);
        expect(find.text('最小化到托盘'), findsOneWidget);
        await tester.tapAt(const Offset(2, 2));
        await tester.pumpAndSettle();
        tasks.clear();
        nativeEvent('requestClose');
        await tester.pumpAndSettle();
        expect(exits, 1);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets('close waits for an in-flight read and checks the queue again', (
    tester,
  ) async {
    final tasks = <DownloadTask>[];
    var exits = 0;
    final engine = await launch(tester, tasks, exit: () => exits++);
    final wait = engine.wait = Completer<void>();
    nativeEvent('queueChanged');
    await tester.pump();
    final count = engine.views.length;
    nativeEvent('requestClose');
    await tester.pump();
    expect(exits, 0);
    tasks.add(sample.first);
    wait.complete();
    await tester.pumpAndSettle();
    expect(exits, 0);
    expect(engine.views.length, count + 1);
    expect(engine.views.last.force, isTrue);
    expect(find.text('最小化到托盘'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('unreadable queue requires confirmation before close', (
    tester,
  ) async {
    var exits = 0;
    final engine = await launch(tester, const [], exit: () => exits++);
    engine.failure = (l) => l.errorReadQueue;
    nativeEvent('requestClose');
    await tester.pumpAndSettle();
    expect(exits, 0);
    expect(find.textContaining('无法确认当前下载状态'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(exits, 1);
    await tester.pumpWidget(const SizedBox());
  });

  Future<void> chooseTray(WidgetTester tester) async {
    nativeEvent('requestClose');
    await tester.pumpAndSettle();
    await tester.tap(find.text('最小化到托盘'));
    await tester.pumpAndSettle();
  }

  test('tray state is bounded and malformed state is discarded', () {
    const state = TrayState(
      mode: ThemeMode.dark,
      view: QueueView(group: 'done', page: 5, search: '教程 🍀'),
    );
    final restored = TrayState.restore(['--from-tray', state.encode()]);
    expect(restored.mode, ThemeMode.dark);
    expect(restored.view.group, 'done');
    expect(restored.view.page, 5);
    expect(restored.view.search, '教程 🍀');
    final large = TrayState(view: QueueView(page: 4, search: 'a' * 2049));
    final fallback = TrayState.restore(['--from-tray', large.encode()]);
    expect(fallback.view.search, isEmpty);
    expect(fallback.view.page, 0);
    expect(TrayState.restore(['--from-tray', '{']).view.group, 'all');
  });

  testWidgets('handoff waits for registered icon before release and exit', (
    tester,
  ) async {
    final ready = Completer<VoidCallback>();
    final events = <String>[];
    final engine = await launch(
      tester,
      sample,
      trayStarter: (state, _) {
        events.add(state.view.search);
        return ready.future;
      },
      exit: () => events.add('exit'),
    );
    await tester.enterText(find.byKey(const Key('search')), 'Blender');
    await tester.pump(const Duration(milliseconds: 250));
    await chooseTray(tester);
    expect(events, ['Blender']);
    expect(engine.releases, 0);
    final count = engine.views.length;
    await tester.pump(const Duration(seconds: 4));
    expect(engine.views.length, count);
    ready.complete(() => events.add('cancel'));
    await tester.pumpAndSettle();
    expect(engine.releases, 1);
    expect(events, ['Blender', 'exit']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('tray denial keeps the window and resumes polling', (
    tester,
  ) async {
    final engine = await launch(
      tester,
      sample,
      trayStarter: (_, _) async {
        throw PlatformException(code: 'tray', message: '图标注册失败');
      },
    );
    await chooseTray(tester);
    expect(find.text('图标注册失败'), findsOneWidget);
    expect(engine.releases, 0);
    final count = engine.views.length;
    await tester.pump(const Duration(seconds: 2));
    expect(engine.views.length, greaterThan(count));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'handoff blocks controls and shortcuts, then resyncs after failure',
    (tester) async {
      final ready = Completer<VoidCallback>();
      final engine = await launch(tester, [
        sample.first,
      ], trayStarter: (_, _) => ready.future);
      await chooseTray(tester);
      final reads = engine.views.length;
      expect(find.text('正在转入系统托盘…'), findsOneWidget);
      expect(find.byTooltip('暂停').hitTestable(), findsNothing);
      await tester.tapAt(tester.getCenter(find.byTooltip('暂停')));
      await tester.sendKeyEvent(LogicalKeyboardKey.f5);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      nativeEvent('queueChanged');
      await tester.pumpAndSettle();
      expect(engine.sent, [
        ['start'],
      ]);
      expect(engine.views.length, reads);
      ready.completeError(
        PlatformException(code: 'tray', message: 'registration failed'),
      );
      await tester.pumpAndSettle();
      expect(find.text('正在转入系统托盘…'), findsNothing);
      expect(engine.views.length, reads + 1);
      expect(engine.views.last.force, isTrue);
      await tester.tap(find.byTooltip('暂停'));
      await tester.pumpAndSettle();
      expect(engine.sent.last, ['pause', 'a']);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('failed exit cancels handoff and reopens the reader', (
    tester,
  ) async {
    var canceled = false;
    final engine = await launch(
      tester,
      sample,
      trayStarter: (_, _) async => () {
        canceled = true;
      },
      exit: () => throw PlatformException(code: 'exit', message: '窗口关闭失败'),
    );
    await chooseTray(tester);
    expect(engine.releases, 1);
    expect(canceled, isTrue);
    final count = engine.views.length;
    await tester.pump(const Duration(seconds: 2));
    expect(engine.views.length, greaterThan(count));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'native minimize during a query drains it before releasing once',
    (tester) async {
      final engine = await launch(tester, sample);
      engine.wait = Completer<void>();
      await tester.pump(const Duration(seconds: 2));
      final count = engine.views.length;
      nativeEvent('windowHidden', true);
      await tester.pump();
      expect(engine.releases, 0);
      engine.wait!.complete();
      await tester.pump();
      nativeEvent('windowHidden', true);
      await tester.pump(const Duration(seconds: 4));
      expect(engine.releases, 1);
      expect(engine.views.length, count);
      nativeEvent('windowHidden', false);
      await tester.pumpAndSettle();
      expect(engine.views.length, greaterThan(count));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('minimizing during search defers it until restore', (
    tester,
  ) async {
    final engine = await launch(tester, history());
    final count = engine.views.length;
    await tester.enterText(find.byKey(const Key('search')), '归档 37');
    nativeEvent('windowHidden', true);
    await tester.pump();
    await tester.pump(const Duration(minutes: 6));
    expect(engine.views.length, count);
    expect(engine.releases, 1);
    nativeEvent('windowHidden', false);
    await tester.pumpAndSettle();
    expect(engine.views.length, count + 1);
    expect(engine.views.last.search, '归档 37');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a rapid restore resyncs even during an earlier read', (
    tester,
  ) async {
    final engine = await launch(tester, const []);
    final slow = engine.wait = Completer<void>();
    nativeEvent('queueChanged');
    await tester.pump();
    final before = engine.views.length;
    nativeEvent('windowHidden', true);
    await tester.pump();
    nativeEvent('queueChanged');
    nativeEvent('windowHidden', false);
    await tester.pump();
    slow.complete();
    await tester.pumpAndSettle();
    expect(engine.views.length, before + 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('late session diagnostics do not refresh the queue', (
    tester,
  ) async {
    final diagnostics = _ProbeDiagnostics();
    final engine = await launch(tester, const [], diagnostics: diagnostics);
    final before = diagnostics.checks;
    final views = engine.views.length;
    nativeEvent('diagnosticsChanged');
    await tester.pumpAndSettle();
    expect(diagnostics.checks, before + 1);
    expect(engine.views.length, views);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('external bursts coalesce diagnostic file probes with reads', (
    tester,
  ) async {
    final diagnostics = _ProbeDiagnostics();
    final engine = await launch(tester, const [], diagnostics: diagnostics);
    final slow = engine.wait = Completer<void>();
    nativeEvent('queueChanged');
    await tester.pump();
    final before = diagnostics.checks;
    final views = engine.views.length;
    for (var i = 0; i < 100; i++) {
      nativeEvent('queueChanged');
    }
    await tester.pump();
    slow.complete();
    await tester.pumpAndSettle();
    expect(diagnostics.checks, before + 1);
    expect(engine.views.length, views + 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('queue errors release idle readers but still retry', (
    tester,
  ) async {
    final engine = await launch(tester, const []);
    engine.failure = (l) => l.errorReadQueue;
    nativeEvent('queueChanged');
    await tester.pumpAndSettle();
    final before = engine.views.length;
    await tester.pump(const Duration(seconds: 2));
    expect(engine.releases, 1);
    engine.failure = null;
    engine.wakeIdle = false;
    await tester.pump(const Duration(seconds: 13));
    expect(engine.views.length, before + 1);
    await tester.pump(const Duration(seconds: 2));
    expect(engine.idleReleases, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('refresh bursts coalesce without losing commands or search', (
    tester,
  ) async {
    final engine = await launch(tester, history());
    final slow = engine.wait = Completer<void>();
    await tester.tap(find.byTooltip('下一页'));
    await tester.pump();
    final before = engine.views.length;
    for (var i = 0; i < 20; i++) {
      await tester.tap(find.byTooltip('刷新列表  (F5)'));
    }
    await tester.tap(find.text('全部暂停'));
    await tester.tap(find.byTooltip('刷新列表  (F5)'));
    await tester.enterText(find.byKey(const Key('search')), '归档 37');
    await tester.pump(const Duration(milliseconds: 200));
    slow.complete();
    await tester.pumpAndSettle();
    expect(engine.views.skip(before).map((view) => view.force), [
      true,
      false,
      true,
    ]);
    expect(engine.views.last.search, '归档 37');
    expect(engine.sent.last, ['pause-all']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('system locale, settings and native labels change together', (
    tester,
  ) async {
    final dispatcher = tester.platformDispatcher;
    dispatcher.localesTestValue = const [Locale('zh', 'CN')];
    addTearDown(dispatcher.clearLocalesTestValue);
    final saved = <Locale?>[];
    final native = <Map<Object?, Object?>>[];
    final engine = await launch(
      tester,
      sample,
      initialLanguage: null,
      saveLanguage: saved.add,
      labels: native.add,
    );
    expect(find.byTooltip('设置'), findsOneWidget);
    expect(native.single['nativeChooseFolder'], '选择下载目录');
    await tester.enterText(find.byKey(const Key('search')), 'Blender');
    await tester.pump(const Duration(milliseconds: 240));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings')));
    await tester.pumpAndSettle();
    expect(find.text('界面语言'), findsOneWidget);
    await tester.tap(find.byKey(const Key('language-en')));
    await tester.pumpAndSettle();
    expect(find.text('Language'), findsOneWidget);
    expect(native.last['nativeChooseFolder'], 'Choose a download folder');
    expect(native.last.keys.toSet(), native.first.keys.toSet());
    await capture(tester, 'DLDM-settings-en');
    await tester.tap(find.byKey(const Key('settings-done')));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Settings'), findsOneWidget);
    expect(find.text('Blender'), findsOneWidget);
    expect(find.textContaining('4 connections'), findsOneWidget);
    expect(engine.sent, [
      ['start'],
    ]);
    dispatcher.localesTestValue = const [Locale('zh', 'TW')];
    await tester.pumpAndSettle();
    expect(find.byTooltip('Settings'), findsOneWidget);
    await tester.tap(find.byKey(const Key('settings')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('language-system')));
    await tester.pumpAndSettle();
    expect(saved, [const Locale('en'), null]);
    expect(find.text('界面语言'), findsOneWidget);
    await tester.tap(find.byKey(const Key('settings-done')));
    await tester.pumpAndSettle();
    dispatcher.localesTestValue = const [Locale('en', 'GB')];
    await tester.pumpAndSettle();
    expect(find.byTooltip('Settings'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('English dialogs, HTTP warning and small-window settings', (
    tester,
  ) async {
    final engine = await launch(
      tester,
      const [],
      initialLanguage: const Locale('en'),
    );
    expect(find.text('Start your first download'), findsOneWidget);
    await tester.tap(find.byKey(const Key('create')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('url')),
      'http://archive.example.org/a.bin',
    );
    await tester.tap(find.text('Advanced options'));
    await tester.pumpAndSettle();
    await capture(tester, 'DLDM-new-en');
    await tester.tap(find.text('Start download'));
    await tester.pumpAndSettle();
    expect(find.text('Unencrypted HTTP download'), findsOneWidget);
    expect(
      find.textContaining('When you download from archive.example.org'),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.sent, [
      ['start'],
    ]);
    tester.view.physicalSize = const Size(524, 420);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('language-zh')), findsOneWidget);
    await tester.tap(find.byKey(const Key('settings-done')));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Browser integration'));
    await tester.pumpAndSettle();
    expect(find.text('Open extension folder'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'translation of cached errors, ETA, and tray survives a live switch',
    (tester) async {
      final failed = DownloadTask.fromJson({
        'id': 'f',
        'name': 'test.bin',
        'state': 'failed',
        'error': 'Unexpected HTTP status 403',
      });
      String? trayLocale;
      final engine = await launch(
        tester,
        [failed, ...sample],
        trayStarter: (state, strings) async {
          trayLocale = strings.localeName;
          return () {};
        },
        exit: () {},
      );
      expect(find.textContaining('服务器返回 HTTP 403'), findsOneWidget);
      await tester.tap(find.byKey(const Key('settings')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('language-en')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings-done')));
      await tester.pumpAndSettle();
      expect(find.textContaining('server returned HTTP 403'), findsOneWidget);
      expect(find.textContaining('sec left'), findsWidgets);
      await capture(tester, 'DLDM-home-en');
      nativeEvent('requestClose');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Minimize to tray'));
      await tester.pumpAndSettle();
      expect(trayLocale, 'en');
      expect(engine.releases, 1);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('a failed save leaves the language unchanged', (tester) async {
    await launch(
      tester,
      sample,
      saveLanguage: (locale) => throw const FileSystemException('read-only'),
    );
    await tester.tap(find.byKey(const Key('settings')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('language-en')));
    await tester.pumpAndSettle();
    expect(find.textContaining('无法保存语言设置'), findsOneWidget);
    expect(find.text('界面语言'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  test('language choices survive relaunch and corrupt preferences safely follow the system', () {
    final temp = Directory.systemTemp.createTempSync('dldm-language-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final file = File.fromUri(temp.uri.resolve('DLDM/language.txt'));
    final store = LanguageStore(file);
    expect(store.load(), isNull);
    for (final locale in AppLocalizations.supportedLocales) {
      store.save(locale);
      expect(LanguageStore(file).load(), locale);
      expect(lookupAppLocalizations(locale).languageName, isNotEmpty);
    }
    store.save(null);
    expect(LanguageStore(file).load(), isNull);
    file.writeAsStringSync('unknown');
    expect(store.load(), isNull);
    file.writeAsBytesSync([255, 254, 255]);
    expect(store.load(), isNull);
    expect(
      resolveLanguage(const [Locale('xx')], AppLocalizations.supportedLocales),
      const Locale('en'),
    );
  });

  testWidgets('hidden windows stop polling and resync on restore', (
    tester,
  ) async {
    final engine = await launch(tester, sample);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    final before = engine.views.length;
    await tester.pump(const Duration(seconds: 10));
    expect(engine.releases, 1);
    await tester.pump(const Duration(seconds: 21));
    expect(engine.releases, 1);
    expect(engine.views.length, before);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(engine.views.length, greaterThan(before));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('compact navigation and browser info do not register hosts', (
    tester,
  ) async {
    await launch(tester, sample, size: const Size(524, 420));
    expect(find.byType(NavigationRail), findsOneWidget);
    await capture(tester, 'DLDM-small');
    await tester.tap(find.byTooltip('浏览器集成'));
    await tester.pumpAndSettle();
    expect(find.text('Google Chrome'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
