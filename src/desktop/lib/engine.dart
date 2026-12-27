import 'dart:async';
import 'dart:collection' show UnmodifiableListView;
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'localization.dart';
import 'view_pipe.dart';

// Store only safe presentation functions. Cached pages can change language
// without requerying the database or retaining arbitrary engine output.
typedef FailureMessage = String Function(AppLocalizations strings);

abstract class DownloadEngine {
  Future<QueueSnapshot> refresh([
    List<List<String>> commands = const [],
    Socks5Proxy? proxy,
    QueueView view = const QueueView(),
  ]);
  Future<FailureMessage?> relink(String id, String url);
  Future<void> releaseView({bool idle = false});
  Future<bool> idleChanged();
  Future<void> close();
}

class QueueView {
  const QueueView({
    this.group = 'all',
    this.search = '',
    this.page = 0,
    this.focus = '',
    this.force = false,
    this.confirmPause,
  });

  static const pageSize = 50;
  final String group, search, focus;
  final int page;
  final bool force;
  final Future<bool> Function(int count)? confirmPause;
}

class Socks5Proxy {
  const Socks5Proxy({
    required this.host,
    required this.port,
    this.username = '',
    this.password = '',
  });

  final String host, username, password;
  final int port;

  @override
  bool operator ==(Object other) =>
      other is Socks5Proxy &&
      host == other.host &&
      port == other.port &&
      username == other.username &&
      password == other.password;
  @override
  int get hashCode => Object.hash(host, port, username, password);

  Map<String, Object> toJson() => {
    'host': host,
    'port': port,
    'username': username,
    'password': password,
  };

  factory Socks5Proxy.fromJson(Map<String, dynamic> values) {
    final host = values['host'];
    final port = values['port'];
    final username = values['username'];
    final password = values['password'];
    if (host is! String ||
        host.isEmpty ||
        port is! int ||
        port < 1 ||
        port > 65535 ||
        username is! String ||
        password is! String ||
        username.isEmpty != password.isEmpty) {
      throw const FormatException();
    }
    return Socks5Proxy(
      host: host,
      port: port,
      username: username,
      password: password,
    );
  }
}

class QueueSnapshot {
  const QueueSnapshot({
    this.tasks = const [],
    this.counts = const [0, 0, 0, 0, 0],
    this.nonResumable = 0,
    this.speed = 0,
    this.matched = 0,
    this.page = 0,
    this.focus,
    this.focusId = '',
    this.chrome = false,
    this.edge = false,
    this.directory = '',
    this.failure,
  });

  final List<DownloadTask> tasks;
  final List<int> counts;
  final int nonResumable;
  final int speed, matched, page;
  final DownloadTask? focus;
  // Distinguish a pending inspector read from a confirmed missing task.
  final String focusId;
  final bool chrome, edge;
  final String directory;
  final FailureMessage? failure;
  String localizedError(AppLocalizations l10n) => failure?.call(l10n) ?? '';

  QueueSnapshot withError(FailureMessage message) => QueueSnapshot(
    tasks: tasks,
    counts: counts,
    nonResumable: nonResumable,
    speed: speed,
    matched: matched,
    page: page,
    focus: focus,
    focusId: focusId,
    chrome: chrome,
    edge: edge,
    directory: directory,
    failure: message,
  );

  QueueSnapshot _merge(
    Map<String, dynamic> data, {
    required bool force,
    required String requestedFocus,
  }) {
    if (data['ok'] != true) throw _Error(_message(data['error'] ?? ''));
    if (force && data['tasks'] == null) throw const FormatException();
    if (data['same'] == true) {
      if (requestedFocus != focusId) throw const FormatException();
      return this;
    }
    if (requestedFocus.isNotEmpty && !data.containsKey('focus')) {
      throw const FormatException();
    }

    final totals = List<int>.unmodifiable(data['counts'] as List);
    final rows = (data['tasks'] ?? data['updates']) as List;
    if (totals.length != 5 || rows.length > QueueView.pageSize) {
      throw const FormatException();
    }
    var next = tasks;
    if (data['tasks'] != null) {
      next = List.unmodifiable(rows.map((row) => DownloadTask.fromJson(row)));
    } else if (rows.length == 1) {
      // The common one-download delta needs no map or per-row string hashes.
      final update = DownloadTask.fromJson(rows.single);
      final index = tasks.indexWhere((t) => t.id == update.id);
      if (index < 0) throw const FormatException();
      next = UnmodifiableListView(
        List<DownloadTask>.of(tasks, growable: false)..[index] = update,
      );
    } else if (rows.isNotEmpty) {
      final changed = <String, DownloadTask>{};
      for (final row in rows) {
        final task = DownloadTask.fromJson(row);
        changed[task.id] = task;
      }
      next = List.unmodifiable(tasks.map((t) => changed.remove(t.id) ?? t));
      // Never apply a delta on a different page after a malformed response.
      if (changed.isNotEmpty) throw const FormatException();
    }
    final pageIndex = data['page'] as int;
    final total = data['matched'] as int;
    if (pageIndex < 0 ||
        total < 0 ||
        (total == 0
            ? pageIndex != 0
            : pageIndex * QueueView.pageSize >= total) ||
        next.length !=
            (total - pageIndex * QueueView.pageSize).clamp(
              0,
              QueueView.pageSize,
            )) {
      throw const FormatException();
    }
    return QueueSnapshot(
      tasks: next,
      counts: totals,
      nonResumable: data['nonResumable'] ?? 0,
      speed: data['speed'] as int,
      page: pageIndex,
      matched: total,
      focusId: requestedFocus,
      focus: data['focus'] == null
          ? null
          : DownloadTask.fromJson(data['focus']),
      chrome: data['chrome'] ?? chrome,
      edge: data['edge'] ?? edge,
      directory: data['directory'] ?? directory,
    );
  }
}

// Absolute byte offsets. Each interval includes start and excludes end.
typedef DownloadRange = ({int start, int done, int end});

List<DownloadRange> _readRanges(Object? raw, int size) {
  if (raw is! List || raw.isEmpty || raw.length > 256 || size <= 0) {
    return const [];
  }
  final ranges = <DownloadRange>[];
  var previousEnd = 0;
  for (final point in raw) {
    if (point case [int start, int done, int end]
        when start >= previousEnd &&
            start <= done &&
            done <= end &&
            start < end &&
            end <= size) {
      ranges.add((start: start, done: done, end: end));
      previousEnd = end;
    } else {
      // A malformed optional overlay should never break queue controls.
      return const [];
    }
  }
  return List.unmodifiable(ranges);
}

class DownloadTask {
  const DownloadTask({
    this.id = '',
    this.name = '',
    this.state = 'queued',
    this.path = '',
    this.host = '',
    this.proxy = 'system',
    this.failure,
    this.waitingForSlot = false,
    this.size = -1,
    this.done = 0,
    this.checked = 0,
    this.checkTotal = 0,
    this.speed = 0,
    this.limit = 0,
    this.segments = 0,
    this.requested = 0,
    this.inFlight = 0,
    this.target = 0,
    this.peak = 0,
    this.requests = 0,
    this.splits = 0,
    this.steals = 0,
    this.growths = 0,
    this.backoffs = 0,
    this.resumable = false,
    this.canClear = false,
    this.canRepublish = false,
    this.ranges = const [],
    this.checkpointVerified,
  });

  factory DownloadTask.fromJson(Map<String, dynamic> task) {
    final error = task['error'] as String? ?? '';
    final waiting = error == 'Waiting for a download slot';
    return DownloadTask(
      id: task['id'] as String,
      name: task['name'] as String,
      state: task['state'] as String,
      path: task['path'] ?? '',
      host: task['host'] ?? '',
      proxy: task['proxy'] == 'socks5' ? 'socks5' : 'system',
      failure: error.isEmpty || waiting ? null : _message(error),
      waitingForSlot: waiting,
      size: task['size'] ?? -1,
      done: task['done'] ?? 0,
      checked: task['checked'] ?? 0,
      checkTotal: task['checkTotal'] ?? 0,
      speed: task['speed'] ?? 0,
      limit: task['limit'] ?? 0,
      segments: task['segments'] ?? 0,
      requested: task['requested'] ?? 0,
      inFlight: task['active'] ?? 0,
      target: task['target'] ?? 0,
      peak: task['peak'] ?? 0,
      requests: task['requests'] ?? 0,
      splits: task['splits'] ?? 0,
      steals: task['steals'] ?? 0,
      growths: task['growths'] ?? 0,
      backoffs: task['backoffs'] ?? 0,
      resumable: task['resumable'] ?? false,
      canClear: task['canClear'] == true,
      canRepublish: task['canRepublish'] == true && task['state'] == 'failed',
      checkpointVerified: task['hasCheckpoint'],
      ranges: _readRanges(task['ranges'], task['size'] ?? -1),
    );
  }

  final String id, name, state, path, host, proxy;
  final FailureMessage? failure;
  String localizedError(AppLocalizations l10n) => failure?.call(l10n) ?? '';
  final int size, done, speed, limit;
  final int checked, checkTotal;
  final bool waitingForSlot;
  bool get verifying => state == 'probing' && checkTotal > 0;
  double get verificationProgress =>
      verifying ? (checked / checkTotal).clamp(0.0, 1.0) : 0;
  final int segments, requested, inFlight, target, peak;
  final int requests, splits, steals, growths, backoffs;
  final bool resumable;
  final bool canClear;
  final bool canRepublish;
  final bool? checkpointVerified;
  final List<DownloadRange> ranges;

  bool get isActive =>
      state == 'queued' || state == 'probing' || state == 'running';
  bool get isEnded => state == 'completed' || state == 'canceled';
  bool get hasCheckpoint =>
      checkpointVerified ?? (resumable && done > 0 && done < size);
  bool get canReplaceLink =>
      !canRepublish &&
      (state == 'paused' || state == 'failed') &&
      hasCheckpoint;
  bool get unsafePause => state == 'running' && !resumable;

  String localizedStatus(AppLocalizations l10n) => switch (state) {
    'queued' => l10n.statusQueued,
    'probing' || 'running' when waitingForSlot => l10n.statusWaitingForSlot,
    'probing' when verifying =>
      l10n.statusChecking((verificationProgress * 100).floor()),
    'probing' => l10n.statusConnecting,
    'running' => l10n.statusRunning,
    'paused' => l10n.statusPaused,
    'completed' => l10n.statusCompleted,
    'canceled' => l10n.statusCanceled,
    'failed' => l10n.statusFailed,
    _ => l10n.statusUnknown,
  };

  String get action => switch (state) {
    'queued' || 'probing' || 'running' => 'pause',
    'paused' => 'resume',
    'failed' => canRepublish || hasCheckpoint ? 'resume' : 'retry',
    _ => 'folder',
  };

  String localizedEta(AppLocalizations l10n) {
    if (state != 'running' || speed <= 0 || size <= done) return '';
    final seconds = ((size - done) / speed).ceil();
    if (seconds >= 3600) {
      return l10n.etaHours(seconds ~/ 3600, seconds ~/ 60 % 60);
    }
    if (seconds >= 60) return l10n.etaMinutes(seconds ~/ 60, seconds % 60);
    return l10n.etaSeconds(seconds);
  }
}

String formatBytes(num bytes, AppLocalizations l10n) {
  if (!bytes.isFinite || bytes < 0) return l10n.unknownSize;
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB', 'EiB'];
  var unit = 0;
  while (bytes >= 1024 && unit < units.length - 1) {
    bytes /= 1024;
    unit++;
  }
  return '${bytes.toStringAsFixed(unit == 0 ? 0 : 1)} ${units[unit]}';
}

typedef CommandRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
  List<int>? input,
);

class CliEngine implements DownloadEngine {
  CliEngine({
    String? executable,
    CommandRunner? run,
    ViewPipe? pipe,
    Map<String, String>? environment,
  }) : _executable =
           executable ??
           File(Platform.resolvedExecutable).parent.uri
               .resolve('dldm.exe')
               .toFilePath(),
       _run = run != null
           ? ((exe, args, input) =>
                 run(exe, args, input).timeout(_commandTimeout(args)))
           : ((exe, args, input) async {
               final child = await Process.start(
                 exe,
                 args,
                 environment: environment,
               );
               return collectCommand(
                 child,
                 input,
                 timeout: _commandTimeout(args),
               );
             }) {
    _pipe = pipe ?? ViewPipe(_executable, environment: environment);
    final home = environment?['DLDM_HOME'] ?? Platform.environment['DLDM_HOME'];
    final root = home != null && home.isNotEmpty
        ? home
        : environment?['LOCALAPPDATA'] ?? Platform.environment['LOCALAPPDATA'];
    if (root != null && root.isNotEmpty) _database = '$root/DLDM/queue.db';
  }

  final String _executable;
  final CommandRunner _run;
  late final ViewPipe _pipe;
  bool _resync = true;
  QueueSnapshot _last = const QueueSnapshot();

  @override
  Future<void> releaseView({bool idle = false}) async {
    final generation = ++_generation;
    _idleStamp = null;
    await _pipe.release();
    if (!idle || generation != _generation) return;
    final stamp = await _fileStamp();
    if (generation != _generation) return;
    _idleChecks = 0;
    _idleStamp = stamp;
  }

  int _generation = 0, _idleChecks = 0;
  String? _database;
  (DateTime, int, DateTime, int)? _idleStamp;

  // Native events wake the view immediately. For external writers check
  // metadata only; opening SQLite here would defeat the reader shutdown.
  Future<(DateTime, int, DateTime, int)?> _fileStamp() async {
    final path = _database;
    if (path == null) return null;
    try {
      final db = await FileStat.stat(path);
      if (db.type != FileSystemEntityType.file) return null;
      final wal = await FileStat.stat('$path-wal');
      return (db.modified, db.size, wal.modified, wal.size);
    } on FileSystemException {
      return null;
    }
  }

  @override
  Future<bool> idleChanged() async {
    final last = _idleStamp;
    // Coarse or delayed filesystem timestamps must not hide a lost event
    // permanently. Resync fully every five minutes even if metadata is stable.
    if (last == null || ++_idleChecks >= 20) return true;
    return await _fileStamp() != last;
  }

  @override
  Future<void> close() {
    ++_generation;
    _idleStamp = null;
    return _pipe.close();
  }

  // Pipe raw bytes. The engine always writes UTF-8, even on GBK systems.
  // Passing argv directly also preserves spaces, ampersands and query strings.
  static const _timeout = Duration(seconds: 20);
  // Verifying up to 4 MiB at the minimum 1 KiB/s can take 4096 seconds.
  // This child runs independently from the view and control commands.
  static Duration _commandTimeout(List<String> args) =>
      switch (args.firstOrNull) {
        'relink' => const Duration(hours: 2),
        'clear-all' => const Duration(minutes: 5),
        _ => _timeout,
      };

  static Future<ProcessResult> collectCommand(
    Process child,
    List<int>? input, {
    Duration timeout = _timeout,
  }) async {
    Future<void> writeInput() async {
      if (input != null) child.stdin.add(input);
      await child.stdin.close();
    }

    // Consume both pipes while writing the request. Never echo diagnostics
    // because they may contain signed links or credentials from the engine.
    final output = BytesBuilder(copy: false);
    // Desktop commands acknowledge a single operation. History pages have a
    // separate bounded pipe. Drain an invalid reply without retaining it.
    var oversized = false;
    final done = (
      child.exitCode,
      child.stdout.forEach((chunk) {
        if (oversized) return;
        if (output.length + chunk.length > 64 * 1024) {
          oversized = true;
          output.clear();
          child.kill();
          return;
        }
        output.add(chunk);
      }),
      child.stderr.drain<void>(),
      writeInput(),
    ).wait;
    try {
      final (code, _, _, _) = await done.timeout(timeout);
      if (oversized) throw const FormatException('Command reply too large');
      return ProcessResult(child.pid, code, output.takeBytes(), <int>[]);
    } on TimeoutException {
      // Stop only this short-lived command. The worker started by the CLI
      // is a separate process which does not inherit these pipe handles.
      child.kill();
      try {
        await done.timeout(const Duration(seconds: 2));
      } on Object {
        // Killing a command may interrupt a pending write to its stdin.
      }
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _send(
    List<String> args, [
    Socks5Proxy? proxy,
  ]) async {
    // Keep signed links out of argv. The optional SOCKS5 object follows
    // the URL on a separate line so neither can change the other's framing.
    var argv = args;
    List<int>? input;
    final add = args.firstOrNull == 'add';
    if (add || args.firstOrNull == 'relink') {
      if (add ? args.length < 2 : args.length != 3) {
        throw _Error((l) => l.errorUrl);
      }
      final url = args[add ? 1 : 2];
      if (url.isEmpty || url.contains(RegExp(r'[\x00\r\n]'))) {
        throw _Error((l) => l.errorUrl);
      }
      argv = [
        args.first,
        if (!add) args[1],
        '--url-stdin',
        if (add) ...args.skip(2),
        if (proxy != null) '--socks5-stdin',
      ];
      final settings = proxy == null ? '' : '${jsonEncode(proxy.toJson())}\n';
      input = utf8.encode('$url\n$settings');
    }
    final result = await _run(_executable, argv, input);
    final json = jsonDecode(
      utf8.decode(result.stdout as List<int>),
    ) as Map<String, dynamic>;
    if (result.exitCode != 0 || json['ok'] != true) {
      final message = _message(json['error'] as String? ?? '');
      final count = json['changed'];
      if (args.firstOrNull == 'clear-all' && count is int && count > 0) {
        throw _Error((l) => l.historyPartial(count, message(l)));
      }
      throw _Error(message);
    }
    return json;
  }

  // This command can block on remote probes. Keep it independent of the
  // serialized view pipe so the user can still inspect and pause other jobs.
  @override
  Future<FailureMessage?> relink(String id, String url) async {
    try {
      if (_executable.toLowerCase() ==
          Platform.resolvedExecutable.toLowerCase()) {
        return (AppLocalizations l) => l.errorSameExe;
      }
      await _send(['relink', id, url]);
      return null;
    } on _Error catch (e) {
      return e.message;
    } on TimeoutException {
      return (AppLocalizations l) => l.errorTimeout;
    } on ProcessException {
      return (AppLocalizations l) => l.errorEngineStart;
    } on Object {
      return (AppLocalizations l) => l.errorGeneric;
    }
  }

  @override
  Future<QueueSnapshot> refresh([
    List<List<String>> commands = const [],
    Socks5Proxy? proxy,
    QueueView view = const QueueView(),
  ]) async {
    ++_generation;
    _idleStamp = null;
    FailureMessage? error;
    try {
      if (_executable.toLowerCase() ==
          Platform.resolvedExecutable.toLowerCase()) {
        throw _Error((l) => l.errorSameExe);
      }
      if (proxy != null &&
          (commands.length != 1 || commands.single.firstOrNull != 'add')) {
        throw _Error((l) => l.errorSingleProxy);
      }
      for (final command in commands) {
        try {
          final confirm = view.confirmPause;
          if (confirm != null &&
              (command.first == 'pause' || command.first == 'pause-all')) {
            // No queue lock is held while the user decides. A newly running
            // unsafe task requires another confirmation, even if the count
            // didn't change.
            var approved = const <String>[];
            for (var attempt = 0; ; attempt++) {
              final reply = await _send([...command, '--guarded', ...approved]);
              final ids = reply['confirmPause'];
              if (ids == null) break;
              if (attempt >= 2 ||
                  ids is! List ||
                  ids.isEmpty ||
                  ids.length > 50) {
                throw _Error((l) => l.errorChanged);
              }
              approved = List<String>.from(ids);
              if (!await confirm(approved.length)) break;
            }
          } else {
            await _send(command, proxy);
          }
        } on _Error catch (e) {
          // A single stale task must not prevent other batch actions.
          error ??= e.message;
        }
      }
      final force = view.force || _resync;
      _resync = true;
      final data = await _pipe.request({
        'group': view.group,
        'search': view.search,
        'page': view.page,
        'focus': view.focus,
        'force': force,
      });
      _last = _last._merge(data, force: force, requestedFocus: view.focus);
      _resync = false;
    } on _Error catch (e) {
      error = e.message;
    } on TimeoutException {
      error = (l) => l.errorTimeout;
    } on ProcessException {
      error = (l) => l.errorEngineStart;
    } on Object {
      // A raw exception or command line may contain signed download URLs.
      error = (l) => l.errorReadQueue;
    }
    return error == null ? _last : _last.withError(error);
  }
}

class _Error implements Exception {
  const _Error(this.message);
  final FailureMessage message;
}

// Only show known messages and numeric codes. Never display raw CLI output.
FailureMessage _message(String message) {
  final http = RegExp(r'^Unexpected HTTP status (\d{3})$').firstMatch(message);
  if (http != null) {
    final number = http[1]!;
    return (l) => l.errorHttp(number);
  }
  final code = RegExp(r'\((WinHTTP|Windows) (\d+)\)$').firstMatch(message);
  if (code != null) {
    final number = code[2]!;
    return code[1] == 'WinHTTP'
        ? (l) => l.errorNetwork(number)
        : (l) => l.errorWindows(number);
  }
  return switch (message) {
    'Missing partial file. Retry from the start.' => (l) => l.errorPartial,
    'Saved data changed or incomplete. Retry from the start.' ||
    'Invalid checkpoint or missing partial data. Retry from the start.' ||
    'Temporary file was replaced' => (l) => l.errorCheckpoint,
    'Cannot verify this checkpoint within 4 MiB. Restart the download.' => (
      l,
    ) => l.errorCheckBudget,
    'Reserved DLDM profile path. Choose another folder or filename.' => (
      l,
    ) => l.errorReservedProfile,
    'Worker resource unavailable' => (l) => l.errorWorker,
    'Invalid SOCKS5 proxy settings' => (l) => l.errorProxy,
    'Cannot read saved SOCKS5 proxy settings' => (l) => l.errorReadProxy,
    'SOCKS5 authentication failed' => (l) => l.errorProxyAuth,
    'SOCKS5 connection failed' => (l) => l.errorProxyConnect,
    'SOCKS5 TLS verification failed' => (l) => l.errorProxyTls,
    'SOCKS5 request failed' => (l) => l.errorProxyRequest,
    'Invalid download URL' ||
    'Use an HTTP(S) URL without embedded credentials' => (l) => l.errorUrl,
    'Invalid Windows filename' ||
    'Unsafe filename characters' ||
    'Reserved device name' => (l) => l.errorName,
    'Destination directory does not exist' => (l) => l.errorFolder,
    'Destination path too long' ||
    'Use a local drive and a shorter directory path' => (l) => l.errorLongPath,
    'Invalid SHA-256' ||
    'Expected 64 hexadecimal SHA-256 digits' => (l) => l.errorDigest,
    'Task not found or action unavailable in its current state' => (
      l,
    ) => l.errorChanged,
    'Rate changed. Refresh and try again.' => (l) => l.errorRateChanged,
    'Replacement link does not match the original file' => (
      l,
    ) => l.replaceInvalid,
    'Task is busy or has no verified checkpoint' => (l) => l.replaceUnavailable,
    'Not enough disk space. Free space and resume.' => (l) => l.errorDisk,
    'SHA-256 mismatch. Retry from the start.' => (l) => l.errorMismatch,
    'Source changed or no longer supports ranges. Retry from the start.' ||
    'Resource changed or range ignored. Restart the download' ||
    'Resource changed. Restart the download' => (l) => l.errorRanges,
    'Browser resource changed. Start a new download.' => (l) => l.errorResource,
    'Cannot save the Internet zone marker. Use an NTFS destination.' => (
      l,
    ) => l.errorNtfs,
    'Destination already exists. Choose another name.' => (l) => l.errorExists,
    'Cannot open queue database' => (l) => l.errorDatabase,
    _ => (l) => l.errorGeneric,
  };
}
