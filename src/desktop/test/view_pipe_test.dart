import 'dart:async';
import 'dart:io';

import 'package:dldm_desktop/view_pipe.dart';
import 'package:flutter_test/flutter_test.dart';

// As in the engine integration tests, use an isolated Python 3 fixture.
// Raw streams also exercise UTF-8 on non-UTF-8 Windows systems.
const _script = r'''
import json, sys, time
mode = None
for number, line in enumerate(sys.stdin.buffer, 1):
    request = json.loads(line)
    mode = request.get('mode')
    if mode == 'echo':
        sys.stdout.buffer.write(json.dumps(dict(ok=True, query=request)).encode() + b'\n')
        continue
    if mode in ('same_split', 'same_bad_prefix'):
        sys.stdout.buffer.write(b'{"ok":' if mode == 'same_split' else b'private')
        time.sleep(.03)
        sys.stdout.buffer.write(b'true,"same":true}\r\n' if mode == 'same_split'
                                else b'{"ok":true,"same":true}\n')
        continue
    if mode == 'stable' and number == 2:
        sys.stdout.buffer.write(b'{"ok":true,"same":true}\n')
        continue
    if mode == 'stable' and number == 3:
        sys.stdout.buffer.write(b'{"ok":true,"same":false,"number":3}\n')
        continue
    if mode == 'stderr':
        sys.stderr.buffer.write(b'private' * 32768)
    if mode == 'eof':
        sys.stdout.buffer.write(b'private')
        sys.exit(1)
    if mode == 'bad':
        sys.stdout.buffer.write(b'private\n')
        continue
    if mode == 'invalid_utf8':
        sys.stdout.buffer.write(b'{"ok":true,"private":"\xff"}\n')
        continue
    if mode == 'large':
        sys.stdout.buffer.write(b'x' * 8388609)
        continue
    if mode == 'hang':
        time.sleep(15)
    reply = dict(ok=mode != 'error', number=number,
                 force=request.get('force', False), search=request.get('search'))
    data = json.dumps(reply, ensure_ascii=False).encode('utf8')
    if mode == 'split':
        # Split a UTF-8 code point across two writes.
        offset = data.index(b'\xf0') + 1
        sys.stdout.buffer.write(data[:offset])
        time.sleep(0.02)
        data = data[offset:]
    sys.stdout.buffer.write(data + (b'\r\n' if number % 2 else b'\n'))
if mode == 'slow_exit':
    time.sleep(0.15)
''';

class _Fixture {
  final processes = <Process>[];
  final started = Completer<void>();

  Future<Process> start() async {
    final process = await Process.start('python.exe', [
      '-I',
      '-u',
      '-c',
      _script,
    ]);
    processes.add(process);
    if (!started.isCompleted) started.complete();
    return process;
  }

  ViewPipe open({Duration timeout = const Duration(seconds: 5)}) {
    final pipe = ViewPipe.withStarter(start, timeout: timeout);
    addTearDown(() async {
      try {
        await pipe.close();
        for (final process in processes) {
          await process.exitCode.timeout(const Duration(seconds: 2));
        }
      } finally {
        for (final process in processes) {
          process.kill();
        }
      }
    });
    return pipe;
  }
}

void main() {
  group('ViewPipe', () {
    test('a cached request changes with every view parameter', () async {
      final fixture = _Fixture();
      final pipe = fixture.open();
      await pipe.request({});
      final query = <String, Object>{
        'mode': 'echo',
        'group': 'all',
        'page': 0,
        'focus': '',
        'search': '',
        'force': false,
      };
      Future<void> verify() async {
        expect((await pipe.request(query))['query'], query);
        expect((await pipe.request(Map.of(query)))['query'], query);
      }

      await verify();
      for (final change in <String, Object>{
        'group': 'paused',
        'page': 2,
        'focus': 'abc',
        'search': '🌐 下载\n文件',
        'force': true,
      }.entries) {
        query[change.key] = change.value;
        await verify();
      }
      final nested = [1];
      query['extra'] = nested;
      await verify();
      nested.add(2);
      await verify();
      expect(fixture.processes, hasLength(1));
    });

    test('a split unchanged response still goes through framing', () async {
      final pipe = _Fixture().open();
      await pipe.request({});
      expect(await pipe.request({'mode': 'same_split'}), {
        'ok': true,
        'same': true,
      });
    });

    test(
      'equal polls reach the reader and later changes are decoded',
      () async {
        final fixture = _Fixture();
        final pipe = fixture.open();
        final query = <String, Object>{
          'mode': 'stable',
          'force': false,
          'search': '原始搜索',
        };
        expect((await pipe.request(query))['force'], isTrue);
        expect(await pipe.request(query), {'ok': true, 'same': true});
        expect(await pipe.request(query), {
          'ok': true,
          'same': false,
          'number': 3,
        });
        final repeated = pipe.request(query);
        query['search'] = '下一页';
        expect((await repeated)['search'], '原始搜索');
        expect((await pipe.request(query))['search'], '下一页');
        query['force'] = true;
        expect((await pipe.request(query))['force'], isTrue);
        expect(fixture.processes, hasLength(1));
      },
    );

    test(
      'releases an idle reader via EOF and reloads on the next request',
      () async {
        final fixture = _Fixture();
        final pipe = fixture.open();
        await pipe.request({});
        await pipe.release();
        expect(await fixture.processes.single.exitCode, 0);
        final reply = await pipe.request({'force': false});
        expect(reply['force'], isTrue);
        expect(fixture.processes, hasLength(2));
      },
    );

    test('reuses one process and serializes UTF-8 requests', () async {
      final fixture = _Fixture();
      final pipe = fixture.open();
      const search = '文 件\n🌊 & 搜索';
      final results = await Future.wait([
        pipe.request({'mode': 'stderr', 'search': search, 'force': false}),
        pipe.request({'mode': 'error'}),
        pipe.request({'mode': 'split', 'search': search * 1000, 'force': true}),
      ]);
      expect(fixture.processes, hasLength(1));
      expect(results.first['search'], search);
      expect(results.last['search'], search * 1000);
      expect(results.map((e) => e['number']), [1, 2, 3]);
      expect(results.map((e) => e['force']), [true, false, true]);
      expect(results.map((e) => e['ok']), [true, false, true]);
    });

    test('restore and close wait for a retiring reader', () async {
      final fixture = _Fixture();
      final pipe = fixture.open();
      await pipe.request({'mode': 'slow_exit'});
      final retiring = pipe.release();
      final duplicate = pipe.release();
      final restored = pipe.request({'force': false});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(fixture.processes, hasLength(1));
      await Future.wait([retiring, duplicate]);
      expect((await restored)['force'], isTrue);
      await pipe.request({'mode': 'slow_exit'});
      var released = false;
      final finishing = pipe.release().whenComplete(() => released = true);
      await pipe.close();
      expect(released, isTrue);
      await finishing;
      expect(fixture.processes, hasLength(2));
      for (final child in fixture.processes) {
        expect(await child.exitCode, 0);
      }
    });

    for (final mode in [
      'bad',
      'invalid_utf8',
      'same_bad_prefix',
      'eof',
      'large',
      'hang',
    ]) {
      test('reaps after $mode and forces a fresh view on recovery', () async {
        final fixture = _Fixture();
        final pipe = fixture.open(timeout: const Duration(seconds: 3));
        await pipe.request({});
        final failure = pipe.request({'mode': mode});
        final recovery = pipe.request({'force': false});
        await expectLater(
          failure,
          throwsA(switch (mode) {
            'hang' => isA<TimeoutException>(),
            'bad' ||
            'invalid_utf8' ||
            'same_bad_prefix' => isA<FormatException>().having(
              (e) => e.toString(),
              'message',
              isNot(contains('private')),
            ),
            _ => isA<StateError>(),
          }),
        );
        await fixture.processes.first.exitCode.timeout(
          const Duration(seconds: 2),
        );
        final refreshed = await recovery;
        expect(fixture.processes, hasLength(2));
        expect(refreshed['force'], isTrue);
        expect(refreshed['number'], 1);
      });
    }

    test('bounds backlog and closes active and queued work once', () async {
      final fixture = _Fixture();
      final pipe = fixture.open();
      await pipe.request({});
      final active = expectLater(
        pipe.request({'mode': 'hang'}),
        throwsStateError,
      );
      final queued = [
        for (var i = 0; i < 15; ++i)
          expectLater(pipe.request({}), throwsStateError),
      ];
      await expectLater(
        pipe.request({}),
        throwsA(
          isA<StateError>().having((e) => e.message, 'message', 'View busy'),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final closing = pipe.close();
      expect(pipe.close(), same(closing));
      await Future.wait([closing, active, ...queued])
          .timeout(const Duration(seconds: 2));
      await expectLater(pipe.request({}), throwsStateError);
      expect(fixture.processes, hasLength(1));
    });

    test('close handles an in-progress startup', () async {
      final fixture = _Fixture();
      final pipe = fixture.open();
      final active = expectLater(pipe.request({}), throwsStateError);
      await fixture.started.future;
      await pipe.close();
      await active;
      expect(fixture.processes, hasLength(1));
    });
  }, skip: !Platform.isWindows);
}
