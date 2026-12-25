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

    for (final mode in ['bad', 'invalid_utf8', 'eof', 'large', 'hang']) {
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
            'bad' || 'invalid_utf8' => isA<FormatException>().having(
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
