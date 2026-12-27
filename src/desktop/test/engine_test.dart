import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dldm_desktop/engine.dart';
import 'package:dldm_desktop/localization.dart';

import 'dart:ui' show Locale;

import 'package:dldm_desktop/view_pipe.dart';
import 'package:flutter_test/flutter_test.dart';

ProcessResult reply(Map<String, Object> json, {int code = 0}) =>
    ProcessResult(1, code, utf8.encode('${jsonEncode(json)}\r\n'), <int>[]);

class FakePipe implements ViewPipe {
  FakePipe(this._send);
  final Future<Map<String, dynamic>> Function(Map<String, Object>) _send;
  @override
  Future<Map<String, dynamic>> request(Map<String, Object> query) =>
      _send(query);
  @override
  Duration get timeout => const Duration(seconds: 1);
  @override
  Future<void> release() async {}
  @override
  Future<void> close() async {}
}

CliEngine mockEngine({
  String executable = 'dldm.exe',
  required CommandRunner run,
}) {
  return CliEngine(
    executable: executable,
    run: run,
    pipe: FakePipe((query) async {
      final reply = await run(executable, ['view'], null);
      final data = jsonDecode(
        utf8.decode(reply.stdout as List<int>),
      ) as Map<String, dynamic>;
      final count = (data['tasks'] as List?)?.length ?? 0;
      return {
        'counts': [count, 0, 0, 0, 0],
        'speed': 0,
        'page': 0,
        'matched': count,
        ...data,
      };
    }),
  );
}

void main() {
  final zh = lookupAppLocalizations(const Locale('zh'));
  test('verification is distinct from saved progress and only shown while probing', () {
    final en = lookupAppLocalizations(const Locale('en'));
    const data = {
      'id': 'a',
      'name': 'sample',
      'state': 'probing',
      'size': 32768,
      'done': 8192,
      'checked': 2048,
      'checkTotal': 8192,
    };
    final task = DownloadTask.fromJson(data);
    expect(task.localizedStatus(zh), '核验中 25%');
    expect(task.localizedStatus(en), 'Verifying 25%');
    expect(task.verificationProgress, 0.25);
    expect(task.done, 8192);
    expect(task.speed, 0);
    expect(task.action, 'pause');
    final waiting = DownloadTask.fromJson({...data, 'checkTotal': 0});
    expect(waiting.localizedStatus(en), en.statusConnecting);
    final paused = DownloadTask.fromJson({...data, 'state': 'paused'});
    expect(paused.verifying, isFalse);
    expect(paused.localizedStatus(zh), zh.statusPaused);
  });

  test('waiting for a download slot is an active status', () {
    final en = lookupAppLocalizations(const Locale('en'));
    for (final state in ['probing', 'running']) {
      final task = DownloadTask.fromJson({
        'id': 'waiting',
        'name': 'sample',
        'state': state,
        'checkTotal': 1024,
        'error': 'Waiting for a download slot',
      });
      expect(task.localizedStatus(zh), '等待下载名额');
      expect(task.localizedStatus(en), 'Waiting for a download slot');
      expect(task.failure, isNull);
      expect(task.action, 'pause');
    }
  });

  test('a partial history cleanup reports the committed count', () async {
    final engine = mockEngine(
      run: (_, args, _) async {
        if (args.first == 'view') return reply({'ok': true, 'tasks': []});
        return reply({'ok': false, 'error': 'I/O failure', 'changed': 4096}, code: 1);
      },
    );
    final state = await engine.refresh([
      ['clear-all'],
    ]);
    expect(state.localizedError(zh), contains('4096'));
    expect(state.localizedError(lookupAppLocalizations(const Locale('en'))),
        contains('Cleared 4096 records'));
  });
  test(
    'guarded pause reconfirms replacements even if the count is unchanged',
    () async {
      final calls = <String>[];
      final engine = mockEngine(
        run: (_, args, _) async {
          calls.add(args.join(' '));
          if (args.first == 'view') return reply({'ok': true, 'tasks': []});
          return reply({
            'ok': true,
            'confirmPause': [args.length == 2 ? 'first' : 'different'],
          });
        },
      );
      var prompts = 0;
      final snapshot = await engine.refresh(
        [
          ['pause-all'],
        ],
        null,
        QueueView(
          confirmPause: (count) async {
            expect(count, 1);
            return ++prompts == 1;
          },
        ),
      );
      expect(prompts, 2);
      expect(calls, [
        'pause-all --guarded',
        'pause-all --guarded first',
        'view',
      ]);
      expect(snapshot.failure, isNull);
    },
  );
  test('idle metadata check notices external WAL and database changes without re-opening SQLite', () async {
    final root = await Directory.systemTemp.createTemp('dldm-idle-');
    addTearDown(() => root.delete(recursive: true));
    final database = File('${root.path}/DLDM/queue.db');
    await database.create(recursive: true);
    final engine = CliEngine(
      environment: {'DLDM_HOME': root.path},
      pipe: FakePipe((_) async => throw StateError('unexpected pipe request')),
    );
    await engine.releaseView(idle: true);
    for (var i = 0; i < 19; i++) {
      expect(await engine.idleChanged(), isFalse);
    }
    expect(await engine.idleChanged(), isTrue);
    await engine.releaseView(idle: true);
    final wal = File('${database.path}-wal');
    await wal.writeAsBytes([1, 2, 3]);
    expect(await engine.idleChanged(), isTrue);
    await engine.releaseView(idle: true);
    expect(await engine.idleChanged(), isFalse);
    await database.writeAsBytes([1, 2]);
    expect(await engine.idleChanged(), isTrue);
    await engine.releaseView(idle: true);
    await wal.delete();
    expect(await engine.idleChanged(), isTrue);
    await engine.close();
  });
  test('checkpoint eligibility and byte maps are supplied by the engine', () {
    const task = {
      'id': 'abc',
      'name': 'archive.zip',
      'state': 'failed',
      'size': 200,
      'done': 120,
      'resumable': true,
      'hasCheckpoint': true,
      'ranges': [
        [0, 70, 100],
        [100, 150, 200],
      ],
    };
    final download = DownloadTask.fromJson(task);
    expect(download.canReplaceLink, isTrue);
    expect(download.ranges.last, (start: 100, done: 150, end: 200));
    final noCheckpoint = DownloadTask.fromJson({
      ...task,
      'hasCheckpoint': false,
    });
    expect(noCheckpoint.canReplaceLink, isFalse);
    expect(noCheckpoint.action, 'retry');
    final conflict = DownloadTask.fromJson({
      ...task,
      'done': 200,
      'hasCheckpoint': false,
      'canRepublish': true,
    });
    expect(conflict.canRepublish, isTrue);
    expect(conflict.canReplaceLink, isFalse);
    expect(conflict.action, 'resume');
    expect(noCheckpoint.canRepublish, isFalse);
    for (final bad in [
      [
        [0, -1, 200],
      ],
      [
        [0, 201, 200],
      ],
      [
        [0, 100, 201],
      ],
      [
        [0, 70, 100],
        [95, 120, 200],
      ],
      [
        [0, 12],
      ],
      List.filled(257, [0, 20, 200]),
    ]) {
      expect(DownloadTask.fromJson({...task, 'ranges': bad}).ranges, isEmpty);
    }
  });

  test(
    'conditional limit failures are localized after reloading the queue',
    () async {
      final engine = mockEngine(
        run: (_, args, _) async {
          if (args.first == 'view') return reply({'ok': true, 'tasks': []});
          expect(args, ['limit', 'x', '24', '--if-rate', '12']);
          return reply({
            'ok': false,
            'error': 'Rate changed. Refresh and try again.',
          }, code: 1);
        },
      );
      final snapshot = await engine.refresh([
        ['limit', 'x', '24', '--if-rate', '12'],
      ]);
      expect(snapshot.localizedError(zh), zh.errorRateChanged);
      final en = lookupAppLocalizations(const Locale('en'));
      expect(snapshot.localizedError(en), en.errorRateChanged);
    },
  );

  testWidgets(
    'long link checks and batched cleanup have dedicated time budgets',
    (tester) async {
      final engine = mockEngine(
        run: (_, args, _) async {
          if (args.first == 'view') return reply({'ok': true, 'tasks': []});
          await Future<void>.delayed(
            args.first == 'relink'
                ? const Duration(seconds: 4100)
                : const Duration(minutes: 4),
          );
          return reply({'ok': true});
        },
      );
      final relink = engine.relink('x', 'https://example.org/renewed');
      final clear = engine.refresh([
        ['clear-all'],
      ]);
      await tester.pump(const Duration(minutes: 4));
      expect((await clear).failure, isNull);
      await tester.pump(const Duration(seconds: 4100));
      expect(await relink, isNull);
    },
  );

  test(
    'replacement links use stdin and errors expose no credentials',
    () async {
      const url = 'https://example.org/归档.zip?token=private&sig=abc';
      final engine = mockEngine(
        run: (executable, args, input) async {
          if (args.first == 'view') {
            return reply({'ok': true, 'tasks': [], 'nonResumable': 1});
          }
          expect(args, ['relink', 'abc', '--url-stdin']);
          expect(utf8.decode(input!), '$url\n');
          return reply({
            'ok': false,
            'error': 'Replacement link does not match the original file',
          }, code: 1);
        },
      );
      final result = await engine.refresh([
        ['relink', 'abc', url],
      ]);
      expect(result.nonResumable, 1);
      expect(result.localizedError(zh), zh.replaceInvalid);
      final failure = await engine.relink('abc', url);
      expect(failure!(zh), zh.replaceInvalid);
      expect((await engine.relink('abc', '$url\nmore'))!(zh), zh.errorUrl);
      await engine.close();
    },
  );
  test('idle frames reuse the snapshot, deltas replace only changed rows, bad deltas resync', () async {
    const a = {'id': 'a', 'state': 'running', 'name': 'a.bin', 'done': 2};
    const b = {'id': 'b', 'state': 'completed', 'name': 'b.bin'};
    const info = {
      'ok': true,
      'counts': [52, 1, 0, 51, 0],
      'page': 1,
      'matched': 52,
      'speed': 42,
    };
    const full = {
      ...info,
      'tasks': [a, b],
      'chrome': true,
      'directory': 'Downloads',
    };
    final replies = <Map<String, dynamic>>[
      full,
      {'ok': true, 'same': true},
      {
        ...info,
        'updates': [
          {...a, 'done': 3},
        ],
      },
      {...info, 'updates': [], 'speed': 87, 'focus': b},
      {
        ...info,
        'updates': [
          {...a, 'id': 'unknown'},
        ],
      },
      full,
    ];
    final calls = <Map<String, Object>>[];
    final engine = CliEngine(
      pipe: FakePipe((request) async {
        calls.add(request);
        return replies.removeAt(0);
      }),
    );
    Future<QueueSnapshot> read() =>
        engine.refresh([], null, const QueueView(page: 1));
    final first = await read();
    expect(first.localizedError(zh), isEmpty);
    expect(await read(), same(first));
    final updated = await read();
    expect(updated.tasks[0].done, 3);
    expect(updated.tasks[1], same(first.tasks[1]));
    expect(updated.directory, first.directory);
    final stats = await read();
    expect(stats.tasks, same(updated.tasks));
    expect(stats.focus?.id, 'b');
    expect(stats.speed, 87);
    final error = await read();
    expect(error.localizedError(zh), isNotEmpty);
    expect(error.tasks, same(stats.tasks));
    expect(error.counts, stats.counts);
    expect(error.page, 1);
    expect((await read()).localizedError(zh), isEmpty);
    expect(calls.map((q) => q['force']), [
      true,
      false,
      false,
      false,
      false,
      true,
    ]);
  });

  test('invalid large command replies are bounded and the child exits', () async {
    final child = await Process.start(
      '${Platform.environment['SystemRoot']}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe',
      [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        "[Console]::Write('x' * 100000)",
      ],
    );
    await expectLater(
      CliEngine.collectCommand(child, null),
      throwsA(isA<FormatException>()),
    );
    await child.exitCode.timeout(const Duration(seconds: 2));
  }, skip: !Platform.isWindows);

  test(
    'hung CLI commands are reaped with and without a stdin payload',
    () async {
      final systemRoot = Platform.environment['SystemRoot']!;
      final powershell =
          '$systemRoot\\System32\\WindowsPowerShell\\v1.0\\powershell.exe';
      for (final input in <List<int>?>[null, utf8.encode('{}\n')]) {
        // The helper sleeps in its own process. No worker, downloads, user
        // profile or proxy settings are involved.
        final child = await Process.start(powershell, [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          '[Threading.Thread]::Sleep(15000)',
        ]);
        try {
          await expectLater(
            CliEngine.collectCommand(
              child,
              input,
              timeout: const Duration(milliseconds: 250),
            ),
            throwsA(isA<TimeoutException>()),
          );
          // A Future timeout alone would leave this process alive for 15s.
          await child.exitCode.timeout(const Duration(seconds: 2));
        } finally {
          child.kill();
        }
      }
    },
    skip: !Platform.isWindows,
  );

  test(
    'add pipes the signed link, preserves options and parses UTF-8 metrics',
    () async {
      const exe = r'E:\下载工具\dldm.exe';
      const args = [
        'add',
        'https://example.org/文件?token=test&a=1',
        '--dir',
        'E:\\文 件\\',
        '--name',
        '笔记 & 资料.zip',
      ];
      final calls = <List<String>>[];
      final engine = mockEngine(
        executable: exe,
        run: (path, argv, input) async {
          expect(path, exe);
          if (argv.first == 'add') {
            expect(utf8.decode(input!), '${args[1]}\n');
          } else {
            expect(input, isNull);
          }
          calls.add(argv);
          if (argv.first == 'add') return reply({'ok': true, 'id': '1'});
          return reply({
            'ok': true,
            'chrome': true,
            'edge': false,
            'directory': r'E:\文 件',
            'tasks': [
              {
                'id': '1',
                'name': '笔记 & 资料.zip',
                'host': 'example.org',
                'path': r'E:\文 件\笔记 & 资料.zip',
                'state': 'running',
                'size': 8589934592,
                'done': 4294967296,
                'speed': 1073741824,
                'resumable': true,
                'limit': 0,
                'requested': 16,
                'segments': 6,
                'target': 4,
                'active': 3,
                'peak': 5,
                'requests': 11,
                'splits': 8,
                'steals': 2,
                'growths': 4,
                'backoffs': 1,
              },
            ],
          });
        },
      );
      final data = await engine.refresh([args]);
      expect(calls, [
        ['add', '--url-stdin', ...args.skip(2)],
        ['view'],
      ]);
      expect(data.localizedError(zh), isEmpty);
      expect(data.chrome, isTrue);
      expect(data.edge, isFalse);
      expect(data.directory, r'E:\文 件');
      final task = data.tasks.single;
      expect(task.name, '笔记 & 资料.zip');
      expect(task.path, r'E:\文 件\笔记 & 资料.zip');
      expect(task.host, 'example.org');
      expect(task.proxy, 'system');
      expect(task.hasCheckpoint, isTrue);
      expect(task.localizedEta(zh), '4 秒');
      expect(formatBytes(task.done, zh), '4.0 GiB');
      expect(
        [task.requested, task.segments, task.inFlight, task.target, task.peak],
        [16, 6, 3, 4, 5],
      );
      expect(
        [task.requests, task.splits, task.steals, task.growths, task.backoffs],
        [11, 8, 2, 4, 1],
      );
    },
  );

  test('invalid add links cannot insert a second line on stdin', () async {
    final calls = <List<String>>[];
    final engine = mockEngine(
      run: (_, args, _) async {
        calls.add(args);
        return reply({'ok': true, 'tasks': []});
      },
    );
    for (final link in ['', 'a\n{}', 'a\rb', 'a\x00b']) {
      final snapshot = await engine.refresh([
        ['add', link],
      ]);
      expect(snapshot.localizedError(zh), zh.errorUrl);
    }
    expect(calls, List.filled(4, ['view']));
  });

  test(
    'SOCKS5 JSON follows the link on stdin only for the selected add',
    () async {
      const settings = Socks5Proxy(
        host: 'proxy.example.org',
        port: 1080,
        username: '示例 & 用户',
        password: '私密 "abc" & 123',
      );
      const url = 'https://files.example.org/a.bin?token=private';
      const add = ['add', url, '--segments', '4'];
      final args = <List<String>>[];
      final inputs = <List<int>?>[];
      final engine = mockEngine(
        run: (exe, argv, input) async {
          args.add(argv);
          inputs.add(input);
          return reply({
            'ok': true,
            'tasks': [
              {
                'id': '1',
                'name': 'a.bin',
                'state': 'running',
                'proxy': 'socks5',
              },
            ],
          });
        },
      );
      final result = await engine.refresh([add], settings);
      expect(result.localizedError(zh), isEmpty);
      expect(result.tasks.single.proxy, 'socks5');
      await engine.refresh([
        ['resume', '1'],
      ]);
      await engine.refresh([add]);
      expect(args, [
        ['add', '--url-stdin', '--segments', '4', '--socks5-stdin'],
        ['view'],
        ['resume', '1'],
        ['view'],
        ['add', '--url-stdin', '--segments', '4'],
        ['view'],
      ]);
      final lines = utf8.decode(inputs.first!).split('\n');
      expect(lines, [url, isNotEmpty, '']);
      expect(jsonDecode(lines[1]), {
        'host': settings.host,
        'port': settings.port,
        'username': settings.username,
        'password': settings.password,
      });
      expect(utf8.decode(inputs[4]!), '$url\n');
      expect([
        inputs[1],
        inputs[2],
        inputs[3],
        inputs[5],
      ], everyElement(isNull));
      expect(
        (await engine.refresh([add, add], settings)).localizedError(zh),
        isNotEmpty,
      );
      expect(
        (await engine.refresh([
          ['pause', '1'],
        ], settings)).localizedError(zh),
        isNotEmpty,
      );
      expect(args, hasLength(6));
    },
  );

  test('unexpected SOCKS5 errors cannot expose proxy credentials', () async {
    const password = 'do-not-show-this';
    const settings = Socks5Proxy(
      host: 'localhost',
      port: 1080,
      username: 'account',
      password: password,
    );
    final engine = mockEngine(
      run: (_, args, _) async {
        if (args.first == 'add') {
          return reply({
            'ok': false,
            'error': 'Proxy error $password',
          }, code: 1);
        }
        return reply({
          'ok': true,
          'tasks': [
            {
              'id': '1',
              'name': 'a.bin',
              'state': 'failed',
              'error': 'Unexpected $password',
              'proxy': 'socks5://account:$password@localhost',
            },
          ],
        });
      },
    );
    final result = await engine.refresh([
      ['add', 'https://files.example.org/a'],
    ], settings);
    expect(result.localizedError(zh), isNotEmpty);
    expect(result.localizedError(zh), isNot(contains(password)));
    expect(result.tasks.single.localizedError(zh), isNot(contains(password)));
    expect(result.tasks.single.proxy, isNot(contains(password)));
  });

  test('task details localize SOCKS5 failures', () {
    for (final text in [
      'Invalid SOCKS5 proxy settings',
      'Cannot read saved SOCKS5 proxy settings',
      'SOCKS5 authentication failed',
      'SOCKS5 connection failed',
      'SOCKS5 TLS verification failed',
      'SOCKS5 request failed',
    ]) {
      final task = DownloadTask.fromJson({
        'id': 'a',
        'state': 'failed',
        'name': 'test',
        'error': text,
      });
      expect(task.localizedError(zh), contains('SOCKS5'));
      expect(task.localizedError(zh), isNot(text));
    }
  });

  test(
    'a rejected command still allows the remaining batch and refresh',
    () async {
      final calls = <String>[];
      final engine = mockEngine(
        run: (_, args, _) async {
          calls.add(args.join(' '));
          if (args.last == 'old') {
            return reply({
              'ok': false,
              'error':
                  'Task not found or action unavailable in its current state',
            }, code: 1);
          }
          return reply({
            'ok': true,
            'tasks': [
              {'id': 'new', 'name': '文件.bin', 'state': 'paused'},
            ],
          });
        },
      );
      final result = await engine.refresh([
        ['pause', 'old'],
        ['pause', 'new'],
      ]);
      expect(calls, ['pause old', 'pause new', 'view']);
      expect(result.localizedError(zh), contains('任务状态'));
      expect(result.tasks.single.size, -1);
      expect(result.tasks.single.action, 'resume');
      expect((await engine.refresh()).localizedError(zh), isEmpty);
    },
  );

  test('transport and malformed replies preserve last snapshot without leaking URLs', () async {
    const secret = 'https://example.org/file?token=secret';
    var call = 0;
    final engine = mockEngine(
      run: (_, args, _) async => switch (call++) {
        0 => reply({
          'ok': true,
          'edge': true,
          'tasks': [
            {'id': '1', 'name': 'a', 'state': 'failed', 'error': secret},
          ],
        }),
        1 => throw ProcessException('dldm.exe', [secret]),
        2 => throw TimeoutException(secret),
        3 => ProcessResult(1, 1, utf8.encode(secret), null),
        4 => reply({
          'ok': true,
          'tasks': [secret],
        }),
        _ => reply({'ok': false, 'error': secret}, code: 1),
      },
    );
    final first = await engine.refresh();
    expect(first.tasks.single.localizedError(zh), isNot(contains('secret')));
    for (var i = 0; i < 5; ++i) {
      final result = await engine.refresh();
      expect(result.localizedError(zh), isNotEmpty);
      expect(result.localizedError(zh), isNot(contains('secret')));
      expect(result.tasks, same(first.tasks));
      expect(result.edge, isTrue);
    }
  });

  test('only resumable, partially written failures offer resume', () {
    DownloadTask failed(int done, bool resumable) => DownloadTask(
      state: 'failed',
      size: 10,
      done: done,
      resumable: resumable,
    );
    expect(failed(1, true).action, 'resume');
    expect(failed(0, true).action, 'retry');
    expect(failed(10, true).action, 'retry');
    expect(failed(1, false).action, 'retry');
    for (final state in ['queued', 'probing', 'running']) {
      final task = DownloadTask(state: state);
      expect(task.action, 'pause');
      expect(task.isActive, isTrue);
      expect(task.isEnded, isFalse);
    }
    for (final state in ['completed', 'canceled']) {
      final task = DownloadTask(state: state);
      expect(task.action, 'folder');
      expect(task.isActive, isFalse);
      expect(task.isEnded, isTrue);
    }
  });

  test('formatting distinguishes unknown sizes and unavailable estimates', () {
    expect(formatBytes(-1, zh), '未知大小');
    expect(formatBytes(0, zh), '0 B');
    expect(formatBytes(1536, zh), '1.5 KiB');
    expect(
      const DownloadTask(state: 'running', speed: 4).localizedEta(zh),
      isEmpty,
    );
    expect(
      const DownloadTask(state: 'running', size: 4).localizedEta(zh),
      isEmpty,
    );
    expect(
      const DownloadTask(state: 'running', size: 7, speed: 4).localizedEta(zh),
      '2 秒',
    );
    expect(
      const DownloadTask(state: 'paused', size: 7, speed: 4).localizedEta(zh),
      isEmpty,
    );
  });
}
