import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals, mapEquals;

/// Serialized, line-delimited requests to the read-only view process.
class ViewPipe {
  ViewPipe(
    String executable, {
    Map<String, String>? environment,
    Duration timeout = const Duration(seconds: 20),
  }) : this.withStarter(
         () => Process.start(
           File(executable).absolute.path,
           const ['view'],
           environment: environment,
           runInShell: false,
         ),
         timeout: timeout,
       );

  ViewPipe.withStarter(
    this._start, {
    this.timeout = const Duration(seconds: 20),
  });

  final Future<Process> Function() _start;
  final Duration timeout;
  _Session? _session;
  Future<void> _tail = Future.value();
  Future<void>? _closing;
  int _pending = 0;

  Future<Map<String, dynamic>> request(Map<String, Object> query) {
    if (_closing != null) return Future.error(StateError('View closed'));
    // Backpressure even if a caller dispatches refreshes without awaiting.
    if (_pending >= 16) return Future.error(StateError('View busy'));
    final snapshot = Map.of(query);
    _pending++;
    final result = _tail.then((_) => _send(snapshot)).whenComplete(() {
      _pending--;
    });
    // Let the caller observe errors without poisoning the next request.
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<Map<String, dynamic>> _send(Map<String, Object> query) async {
    if (_closing != null) throw StateError('View closed');
    if (_session == null || _session!.stopped) {
      // A spontaneous EOF may have started cleanup between two requests.
      if (_session != null) {
        await _session!.stop();
        _session = null;
        if (_closing != null) throw StateError('View closed');
      }
      final startup = _start().then(_Session.new);
      try {
        _session = await startup.timeout(timeout);
      } on TimeoutException {
        // A delayed Process.start can still deliver a live process.
        startup.then((session) => session.stop()).ignore();
        rethrow;
      }
      query['force'] = true;
    }
    final session = _session!;
    try {
      if (_closing != null) throw StateError('View closed');
      return await session.exchange(query).timeout(timeout);
    } on Object {
      await session.stop();
      _session = null;
      rethrow;
    }
  }

  // Relinquish SQLite's page cache and process working set when hidden.
  // A subsequent query starts a new reader and forces a complete page.
  Future<void> release() {
    if (_closing != null) return _closing!;
    if (_pending != 0) return Future.value();
    final session = _session;
    if (session == null) return _tail;
    _session = null;
    // Make shutdown a barrier too. A rapid restore, another release or
    // close must wait for the old reader to exit and return its handles.
    return _tail = session.finish();
  }

  Future<void> close() => _closing ??= _dispose();

  Future<void> _dispose() async {
    await _session?.stop();
    await _tail;
    _session = null;
  }
}

class _Session {
  // Parse directly from the UTF-8 pipe. A page with non-ASCII filenames
  // would otherwise need a second, UTF-16 copy of the entire response.
  static final _json = const Utf8Decoder().fuse(const JsonDecoder());
  static final _unchanged = utf8.encode('{"ok":true,"same":true}\n');

  _Session(this.child) {
    _stdout = child.stdout.listen(_read, onDone: stop, onError: _failed);
    _stderr = child.stderr.listen((_) {}, onError: _failed);
    child.stdin.done.then<void>((_) {}, onError: _failed);
  }

  final Process child;
  late final StreamSubscription<List<int>> _stdout, _stderr;
  final _bytes = BytesBuilder(copy: false);
  Map<String, Object>? _lastQuery;
  Uint8List? _lastMessage;
  Completer<Map<String, dynamic>>? _reply;
  Future<void>? _stopping;
  bool get stopped => _stopping != null;

  Uint8List _encode(Map<String, Object> query) {
    // Polls must still visit the reader. Reuse only the wire representation
    // of our private, scalar-only snapshot, never a cached database answer.
    final reusable = query.values.every(
      (value) => value is String || value is int || value is bool,
    );
    if (reusable && mapEquals(query, _lastQuery)) return _lastMessage!;
    final String encoded;
    try {
      encoded = jsonEncode(query);
    } on JsonUnsupportedObjectError {
      throw const FormatException('Invalid view query');
    }
    final message = utf8.encode('$encoded\n');
    if (message.length > 64 * 1024) {
      throw const FormatException('View query too long');
    }
    _lastQuery = reusable ? query : null;
    _lastMessage = reusable ? message : null;
    return message;
  }

  Future<Map<String, dynamic>> exchange(Map<String, Object> query) {
    final message = _encode(query);
    final reply = _reply = Completer<Map<String, dynamic>>();
    try {
      child.stdin.add(message);
    } on Object {
      unawaited(stop());
    }
    return reply.future;
  }

  void _failed(Object _) => unawaited(stop());

  void _read(List<int> chunk) {
    final reply = _reply;
    final lf = chunk.indexOf(10);
    // Only one reply can be outstanding. Bound unterminated lines before
    // decoding them and never include raw engine output in an error.
    if (reply == null ||
        _bytes.length + chunk.length > 8 * 1024 * 1024 ||
        (lf >= 0 && lf != chunk.length - 1)) {
      unawaited(stop());
      return;
    }
    // The engine emits this exact line for a stable queue. Any other line,
    // including a split reply or a different JSON layout, uses the decoder.
    if (_bytes.isEmpty && listEquals(chunk, _unchanged)) {
      _reply = null;
      reply.complete(const {'ok': true, 'same': true});
      return;
    }
    _bytes.add(chunk);
    if (lf < 0) return;
    try {
      // JSON permits both LF and CRLF as trailing whitespace.
      final result = _json.convert(_bytes.takeBytes());
      if (result is! Map<String, dynamic> || result['ok'] is! bool) {
        throw const FormatException();
      }
      _reply = null;
      reply.complete(result);
    } on FormatException {
      _reply = null;
      reply.completeError(const FormatException('Invalid view response'));
      unawaited(stop());
    }
  }

  Future<void> stop() => _stopping ??= _dispose();
  Future<void> finish() => _stopping ??= _dispose(graceful: true);

  Future<void> _dispose({bool graceful = false}) async {
    _reply?.completeError(StateError('View disconnected'));
    _reply = null;
    _bytes.clear();
    var exited = false;
    if (graceful) {
      try {
        await child.stdin.close().timeout(const Duration(seconds: 1));
        await child.exitCode.timeout(const Duration(seconds: 1));
        exited = true;
      } on Object {
        // An unresponsive reader must not outlive the UI.
      }
    }
    if (!exited) child.kill();
    try {
      await Future.wait<void>([
        _stdout.cancel(),
        _stderr.cancel(),
        if (!exited) child.exitCode.then<void>((_) {}),
        if (!exited) child.stdin.close(),
      ]).timeout(const Duration(seconds: 2));
    } on Object {
      // A broken pipe is expected when the child exits during a write.
    }
  }
}
