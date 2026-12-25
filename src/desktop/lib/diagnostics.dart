import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:material_ui/material_ui.dart';

import 'localization.dart';
import 'profile_ownership.dart';

enum DiagnosticModule { ui, runtime, desktop, worker, tray }

bool _native(DiagnosticModule module) =>
    module == DiagnosticModule.desktop ||
    module == DiagnosticModule.worker ||
    module == DiagnosticModule.tray;

// Never store exception objects, arbitrary messages, absolute paths or stack
// traces. Match only known source files inside the desktop package.
const _files = {
  'accent.dart',
  'desktop.dart',
  'diagnostics.dart',
  'dialogs.dart',
  'download_link.dart',
  'engine.dart',
  'home.dart',
  'localization.dart',
  'main.dart',
  'preferences.dart',
  'proxy_check.dart',
  'queue_view.dart',
  'records.dart',
  'settings.dart',
  'tray.dart',
  'view_pipe.dart',
};
final _source = RegExp(r'^([a-z_]+\.dart):[1-9][0-9]{0,6}$');
bool _validSource(String value) {
  final match = _source.firstMatch(value);
  return match != null && _files.contains(match[1]);
}

class DiagnosticSummary {
  const DiagnosticSummary._(this.module, this.time, this.code, this.source);
  final DiagnosticModule module;
  final int time, code;
  final String source;
  String get _line => '${module.name}|$time|$code|$source';

  static DiagnosticSummary? _parse(String line) {
    final parts = line.split('|');
    if (parts.length != 4) return null;
    final module = DiagnosticModule.values
        .where((m) => m.name == parts[0])
        .firstOrNull;
    if (module == null) return null;
    final stamp = int.tryParse(parts[1], radix: 10);
    final code = int.tryParse(parts[2], radix: 10);
    if (stamp == null || stamp < 1 || stamp > 253402300799 || code == null) {
      return null;
    }
    final location = parts[3];
    if (_native(module)) {
      if (code < 0 || code > 0xffffffff || location.isNotEmpty) return null;
    } else if (code < 1 ||
        code > 9 ||
        (location.isNotEmpty && !_validSource(location))) {
      return null;
    }
    return DiagnosticSummary._(module, stamp, code, location);
  }

  factory DiagnosticSummary._flutter(
    bool framework,
    Object error,
    StackTrace? stack,
  ) {
    final code = switch (error) {
      StackOverflowError() => 1,
      OutOfMemoryError() => 2,
      FileSystemException() => 3,
      TimeoutException() => 4,
      TypeError() || FormatException() || RangeError() => 5,
      StateError() || ArgumentError() => 6,
      FlutterError() => 7,
      _ => framework ? 8 : 9,
    };
    var location = '';
    if (stack != null && code != 1 && code != 2) {
      final frames = RegExp(
        r'package:dldm_desktop/([a-z_]+\.dart:[1-9][0-9]{0,6})(?:[:)])',
      );
      for (final entry in frames.allMatches(stack.toString()).take(32)) {
        if (_validSource(entry[1]!)) {
          location = entry[1]!;
          break;
        }
      }
    }
    return DiagnosticSummary._(
      framework ? DiagnosticModule.ui : DiagnosticModule.runtime,
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
      code,
      location,
    );
  }

  String get displayCode => _native(module)
      ? '0x${code.toRadixString(16).padLeft(8, '0').toUpperCase()}'
      : 'DLDM-${module == DiagnosticModule.ui ? 'UI' : 'APP'}-${code.toString().padLeft(3, '0')}';

  String name(AppLocalizations l) => switch (module) {
    DiagnosticModule.ui => l.diagUi,
    DiagnosticModule.runtime => l.diagAsync,
    DiagnosticModule.desktop => l.diagDesktop,
    DiagnosticModule.worker => l.diagWorker,
    DiagnosticModule.tray => l.diagTray,
  };

  String cause(AppLocalizations l) {
    if (_native(module)) {
      return switch (code) {
        0 => l.diagUnknownExit,
        0xc0000005 => l.diagAccess,
        0xc00000fd => l.diagStack,
        0xc0000017 || 0xc000009a => l.diagMemory,
        0xc0000374 => l.diagHeap,
        0xc0000409 => l.diagFastFail,
        0xc0000094 => l.diagDivide,
        0xe06d7363 => l.diagCpp,
        _ => l.diagNative,
      };
    }
    return switch (code) {
      1 => l.diagStack,
      2 => l.diagMemory,
      3 => l.diagFile,
      4 => l.diagTimeout,
      5 => l.diagData,
      6 => l.diagState,
      7 || 8 => l.diagFramework,
      _ => l.diagUnexpected,
    };
  }

  String advice(AppLocalizations l) {
    if (_native(module)) {
      if (code == 0xc0000017 || code == 0xc000009a) return l.diagMemoryTip;
      return module == DiagnosticModule.worker
          ? l.diagWorkerTip
          : l.diagDesktopTip;
    }
    return code == 2
        ? l.diagMemoryTip
        : code == 3
        ? l.diagFileTip
        : l.diagUiTip;
  }
}

class CrashDiagnostics {
  CrashDiagnostics(this.directory);
  final Directory? directory;
  final navigator = GlobalKey<NavigatorState>();
  final _recent = <DiagnosticSummary>[];
  List<DiagnosticSummary> get recent => List.unmodifiable(_recent);
  DiagnosticSummary? _pending;
  Future<void>? _work;
  bool _loaded = false, _check = false, _presenting = false, _handling = false;
  int _lastReport = 0;

  void install() {
    FlutterError.onError = (details) {
      capture(details.exception, details.stack, framework: true);
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      capture(error, stack, framework: false);
      return true;
    };
    ErrorWidget.builder = (_) => ErrorWidget.withDetails(message: 'DLDM · UI');
  }

  void capture(Object error, StackTrace? stack, {required bool framework}) {
    if (_handling || _presenting || _pending != null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now >= _lastReport && now - _lastReport < 5000) return;
    _lastReport = now;
    _handling = true;
    try {
      _pending = DiagnosticSummary._flutter(framework, error, stack);
      unawaited(_drain());
    } on Object {
      // A broken error handler must never recurse into itself.
    } finally {
      _handling = false;
    }
  }

  Future<void> checkNative() {
    _check = true;
    return _drain();
  }

  Future<void> _drain() => _work ??= _process().whenComplete(() {
    _work = null;
    if (_check || _pending != null) unawaited(_drain());
  });

  File _file(String name) => File('${directory!.path}/$name');

  Future<String?> _read(File file, int limit) async {
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      final handle = await file.open();
      try {
        final bytes = await handle.read(limit + 1);
        if (bytes.length > limit) return null;
        return ascii.decode(bytes);
      } finally {
        await handle.close();
      }
    } on Object {
      return null;
    }
  }

  Future<bool> _save() async {
    if (directory == null) return false;
    final output = _file('diagnostics.txt');
    final temp = _file('diagnostics.$pid.tmp');
    try {
      await directory!.create(recursive: true);
      await temp.create(exclusive: true);
      try {
        final bytes = ascii.encode(_recent.map((e) => e._line).join('\n'));
        await temp.writeAsBytes(bytes);
        markProfileFile(temp, bytes);
        await temp.rename(output.path);
        return true;
      } on Object {
        await temp.delete();
        return false;
      }
    } on Object {
      return false;
    }
  }

  bool _remember(DiagnosticSummary summary) {
    if (_recent.any((s) => s._line == summary._line)) return false;
    _recent.insert(0, summary);
    _recent.sort((a, b) => b.time.compareTo(a.time));
    if (_recent.length > 5) _recent.removeLast();
    return true;
  }

  Future<void> _process() async {
    try {
      if (!_loaded && directory != null) {
        _loaded = true;
        final text = await _read(_file('diagnostics.txt'), 1024);
        if (text != null) {
          for (final line in const LineSplitter().convert(text).take(5)) {
            final record = DiagnosticSummary._parse(line);
            if (record != null) _remember(record);
          }
        }
      }
      final markers = <File, String>{};
      final fresh = <DiagnosticSummary>[];
      if (_check && directory != null) {
        _check = false;
        for (final module in [
          DiagnosticModule.desktop,
          DiagnosticModule.worker,
          DiagnosticModule.tray,
        ]) {
          final marker = _file('${module.name}-crash.txt');
          final raw = await _read(marker, 64);
          if (raw == null ||
              !RegExp(r'^[0-9]{1,12}\|[0-9]{1,10}\r?\n?$').hasMatch(raw)) {
            continue;
          }
          final record = DiagnosticSummary._parse(
            '${module.name}|${raw.trim()}|',
          );
          if (record == null) continue;
          if (_remember(record)) fresh.add(record);
          markers[marker] = raw;
        }
      } else {
        _check = false;
      }
      final error = _pending;
      _pending = null;
      if (error != null && _remember(error)) fresh.add(error);
      if (fresh.isNotEmpty) unawaited(show(fresh, alert: true));
      if (fresh.isNotEmpty || markers.isNotEmpty) {
        if (await _save()) {
          for (final marker in markers.entries) {
            if (await _read(marker.key, 64) == marker.value) {
              await marker.key.delete();
            }
          }
        }
      }
    } on Object {
      // Missing permissions, concurrent exits and damaged markers are nonfatal.
    }
  }

  Future<void> show(
    List<DiagnosticSummary> entries, {
    bool alert = false,
  }) async {
    if (_presenting || navigator.currentState == null) return;
    _presenting = true;
    try {
      await WidgetsBinding.instance.endOfFrame;
      final context = navigator.currentState?.overlay?.context;
      if (context == null || !context.mounted) return;
      await showDialog<void>(
        context: context,
        builder: (context) {
          final l = context.l10n;
          final theme = Theme.of(context);
          return AlertDialog(
            title: Text(alert ? l.diagTitle : l.diagnostics),
            scrollable: true,
            content: SizedBox(
              width: 458,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (entries.isEmpty) Text(l.diagEmpty),
                  for (final entry in entries) ...[
                    Text(entry.cause(l), style: theme.textTheme.titleMedium),
                    const SizedBox(height: 6),
                    Text(entry.advice(l)),
                    const SizedBox(height: 12),
                    SelectableText(
                      [
                        '${l.diagModule}  ${entry.name(l)}',
                        '${l.diagCode}  ${entry.displayCode}',
                        '${l.diagTime}  ${DateTime.fromMillisecondsSinceEpoch(entry.time * 1000).toString().split('.').first}',
                        if (entry.source.isNotEmpty)
                          '${l.diagLocation}  ${entry.source}',
                      ].join('\n'),
                      style: theme.textTheme.bodyMedium,
                    ),
                    const Divider(height: 24),
                  ],
                  Text(
                    l.diagLocal,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(context),
                child: Text(l.dialogClose),
              ),
            ],
          );
        },
      );
    } on Object {
      // Rendering a diagnostic should not launch another diagnostic.
    } finally {
      _presenting = false;
    }
  }
}
