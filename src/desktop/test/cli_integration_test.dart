import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dldm_desktop/engine.dart';
import 'package:dldm_desktop/localization.dart';

import 'dart:ui' show Locale;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

// No browser registration, external HTTP service, or user queue is involved.
class _RangeServer {
  static const etag = '"dldm-desktop-fixture-v1"';
  final bytes = Uint8List(16 * 1024 * 1024 + 193);
  final starts = <int>[];
  final spans = <(int, int)>[];
  bool requireRenewedLink = false;
  int active = 0, peak = 0;

  _RangeServer() {
    final random = Random(42);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = random.nextInt(256);
    }
  }

  Future<void> serve(HttpRequest request) async {
    final response = request.response;
    if (requireRenewedLink &&
        request.uri.queryParameters['signature'] != 'renewed') {
      response.statusCode = HttpStatus.forbidden;
      await response.close();
      return;
    }
    final range = request.headers.value(HttpHeaders.rangeHeader) ?? '';
    final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range);
    final start = int.tryParse(match?[1] ?? '') ?? -1;
    final end = int.tryParse(match?[2] ?? '') ?? -1;
    if (start < 0 || end < start || end >= bytes.length) {
      response.statusCode = 416;
      await response.close();
      return;
    }
    final validator = request.headers.value(HttpHeaders.ifRangeHeader);
    final probe = start == 0 && end == 0 && validator == null;
    if (!probe && validator != etag) {
      response.statusCode = 412;
      await response.close();
      return;
    }

    if (!probe) {
      starts.add(start);
      spans.add((start, end + 1));
      peak = max(peak, ++active);
    }
    try {
      response.statusCode = HttpStatus.partialContent;
      response.contentLength = end - start + 1;
      response.headers
        ..set(HttpHeaders.etagHeader, etag)
        ..set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${bytes.length}',
        );
      // Throttling per response gives the adaptive scheduler time to scale up.
      const chunk = 64 * 1024;
      for (var offset = start; offset <= end; offset += chunk) {
        if (!probe) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        response.add(
          Uint8List.sublistView(bytes, offset, min(offset + chunk, end + 1)),
        );
        await response.flush();
      }
      await response.close();
    } on IOException {
      // Pausing or reassigning a slow tail can close a request mid-response.
    } finally {
      if (!probe) active--;
    }
  }
}

Future<void> _waitForWorker(Directory root) async {
  // The C++ worker idles for one second before releasing the queue lock.
  await Future<void>.delayed(const Duration(milliseconds: 1500));
  final lock = File.fromUri(root.uri.resolve('DLDM/worker.lock'));
  for (var n = 0; n < 100 && await lock.exists(); n++) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  expect(await lock.exists(), isFalse, reason: 'Worker still holds the queue');
}

void main() {
  final zh = lookupAppLocalizations(const Locale('zh'));
  test(
    'SOCKS5 credentials arrive via stdin; rejection never contacts the origin',
    () async {
      final exe = File.fromUri(
        Directory.current.uri.resolve('../../build/dldm.exe'),
      );
      final temp = await exe.parent.createTemp('dart-proxy-');
      final socks = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final origin = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      var direct = false;
      origin.listen((socket) {
        direct = true;
        socket.destroy();
      });
      final proxy = Socks5Proxy(
        host: '127.0.0.1',
        port: socks.port,
        username: 'local-账号',
        password: 'test-密"&码',
      );
      // Refuse authentication on the loopback socket, never relay traffic.
      final seen = <bool>[];
      socks.listen((socket) async {
        final bytes = StreamIterator<int>(
          socket
              .expand<int>((data) => data)
              .timeout(const Duration(seconds: 5)),
        );
        Future<int> byte() async {
          if (!await bytes.moveNext()) throw const FormatException('Early EOF');
          return bytes.current;
        }

        Future<List<int>> field() async {
          final n = await byte();
          return [for (int i = 0; i < n; i++) await byte()];
        }

        try {
          if (await byte() != 5 || !(await field()).contains(2)) return;
          socket.add([5, 2]);
          await socket.flush();
          if (await byte() != 1) return;
          final user = await field();
          final password = await field();
          seen.add(
            listEquals(user, utf8.encode(proxy.username)) &&
                listEquals(password, utf8.encode(proxy.password)),
          );
          socket.add([1, 1]);
          await socket.flush();
        } finally {
          await bytes.cancel();
          socket.destroy();
        }
      });
      final engine = CliEngine(
        executable: exe.path,
        environment: {'DLDM_HOME': temp.path, 'DLDM_DOWNLOADS': temp.path},
      );
      try {
        var result = await engine.refresh([
          ['add', 'http://127.0.0.1:${origin.port}/fixture.bin'],
        ], proxy);
        final clock = Stopwatch()..start();
        while (result.localizedError(zh).isEmpty &&
            result.tasks.single.isActive &&
            clock.elapsed < const Duration(seconds: 20)) {
          await Future<void>.delayed(const Duration(milliseconds: 120));
          result = await engine.refresh();
        }
        expect(result.localizedError(zh), isEmpty);
        final task = result.tasks.single;
        expect(task.proxy, 'socks5');
        expect(task.state, 'failed');
        expect(task.localizedError(zh), contains('SOCKS5 认证失败'));
        expect(task.localizedError(zh), isNot(contains(proxy.password)));
        expect(seen, isNotEmpty);
        expect(seen, everyElement(isTrue));
        expect(direct, isFalse);
      } finally {
        await socks.close();
        await origin.close();
        await engine.close();
        await _waitForWorker(temp);
        await temp.delete(recursive: true);
      }
    },
    skip: !Platform.isWindows,
    timeout: const Timeout(Duration(seconds: 50)),
  );

  for (final replace in [false, true]) {
    test(
      replace
          ? 'Dart to C++ verifies replacement links and reuses the checkpoint'
          : 'Dart to C++ downloads, pauses, resumes ranges and verifies file bytes',
      () async {
        final exe = File.fromUri(
          Directory.current.uri.resolve('../../build/dldm.exe'),
        );
        expect(
          await exe.exists(),
          isTrue,
          reason: 'Run scripts/Build.ps1 first',
        );
        final temp = await exe.parent.createTemp('dart-cli-');
        final fixture = _RangeServer();
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen(fixture.serve);
        final engine = CliEngine(
          executable: exe.path,
          environment: {'DLDM_HOME': temp.path, 'DLDM_DOWNLOADS': temp.path},
        );
        Future<DownloadTask> read([List<String>? command]) async {
          final data = await engine.refresh([?command]);
          expect(data.localizedError(zh), isEmpty);
          expect(data.directory, temp.path);
          final task = data.tasks.single;
          expect(task.state, isNot('failed'), reason: task.localizedError(zh));
          return task;
        }

        Future<DownloadTask> waitFor(bool Function(DownloadTask) done) async {
          final clock = Stopwatch()..start();
          while (clock.elapsed < const Duration(seconds: 20)) {
            final task = await read();
            if (done(task)) return task;
            expect(task.isActive, isTrue, reason: task.localizedStatus(zh));
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          fail('Timed out waiting for the download queue');
        }

        try {
          const name = '桌面 测试 & 数据.bin';
          final added = await read([
            'add',
            'http://127.0.0.1:${server.port}/sample.bin',
            '--name',
            name,
            '--segments',
            '4',
          ]);
          expect(added.name, name);
          expect(added.proxy, 'system');
          final running = await waitFor(
            (t) => t.inFlight >= 2 && t.resumable && t.done > 0,
          );
          expect(running.requested, 4);
          expect(fixture.peak, greaterThanOrEqualTo(2));
          expect((await read(['pause', added.id])).state, 'paused');
          await _waitForWorker(temp);
          final paused = await read();
          expect(paused.state, 'paused');
          expect(paused.hasCheckpoint, isTrue);
          expect(paused.done, greaterThanOrEqualTo(running.done));

          final details = await engine.refresh(
            [],
            null,
            QueueView(focus: added.id),
          );
          expect(details.focus?.ranges, isNotEmpty);
          final saved = details.focus!.ranges.fold<int>(
            0,
            (n, r) => n + r.done - r.start,
          );
          expect(saved, paused.done);
          if (replace) {
            final changed = await engine.relink(
              added.id,
              'http://127.0.0.1:${server.port}/other.bin',
            );
            expect(changed!(zh), zh.replaceInvalid);
            final same = await read();
            expect(same.state, 'paused');
            expect(same.done, paused.done);
          }
          fixture.starts.clear();
          fixture.spans.clear();
          if (replace) {
            fixture.requireRenewedLink = true;
            final failure = await engine.relink(
              added.id,
              'http://127.0.0.1:${server.port}/sample.bin?signature=renewed',
            );
            expect(failure?.call(zh), isNull);
          } else {
            await read(['resume', added.id]);
          }
          final finished = await waitFor((t) => t.state == 'completed');
          expect(fixture.starts, isNotEmpty);
          // A changed query requires checking every saved byte. On an
          // ordinary resume the durable ranges must not be downloaded again.
          final regions = details.focus!.ranges
              .where((r) => r.start < r.done)
              .map((r) => (r.start, r.done))
              .toList();
          if (replace) {
            expect(saved, lessThanOrEqualTo(4 * 1024 * 1024));
            expect(fixture.spans.take(regions.length), orderedEquals(regions));
          } else {
            expect(fixture.starts, isNot(contains(0)));
            for (final (start, end) in fixture.spans) {
              for (final (a, b) in regions) {
                expect(start >= b || end <= a, isTrue);
              }
            }
          }
          expect(finished.id, added.id);
          expect(finished.done, fixture.bytes.length);
          expect(finished.size, fixture.bytes.length);
          final file = File.fromUri(temp.uri.resolve(name));
          expect(finished.path, file.path);
          expect(listEquals(await file.readAsBytes(), fixture.bytes), isTrue);
        } finally {
          await server.close(force: true);
          await engine.close();
          await _waitForWorker(temp);
          await temp.delete(recursive: true);
        }
      },
      skip: !Platform.isWindows,
      timeout: const Timeout(Duration(seconds: 65)),
    );
  }
}
