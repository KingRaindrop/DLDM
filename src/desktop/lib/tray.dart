import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'engine.dart';
import 'localization.dart';
import 'desktop.dart' show productName;

class TrayState {
  const TrayState({
    this.mode = ThemeMode.system,
    this.view = const QueueView(),
  });
  final ThemeMode mode;
  final QueueView view;

  String encode() => jsonEncode({
    'mode': mode.name,
    'group': view.group,
    'page': view.search.length <= 2048 ? view.page : 0,
    'search': view.search.length <= 2048 ? view.search : '',
  });

  static TrayState restore(List<String> args) {
    if (args.length != 2 || args.first != '--from-tray') {
      return const TrayState();
    }
    try {
      final data = jsonDecode(args.last) as Map<String, dynamic>;
      final page = data['page'] as int;
      final search = data['search'] as String;
      if (page < 0 || search.length > 2048) return const TrayState();
      return TrayState(
        mode: ThemeMode.values.byName(data['mode']),
        view: QueueView(group: data['group'], page: page, search: search),
      );
    } on Object {
      // Presentation state is optional. Never block access to the queue.
      return const TrayState();
    }
  }
}

typedef TrayStarter = Future<VoidCallback> Function(
  TrayState state,
  AppLocalizations strings,
);

/// Return a cancellation callback only after Explorer accepted the icon.
/// The GUI must stay open on every startup, registration or handoff error.
Future<VoidCallback> startTray(
  TrayState state,
  AppLocalizations strings,
) async {
  final executable = File(Platform.resolvedExecutable).parent.uri
      .resolve('DldmTray.exe')
      .toFilePath();
  Process? child;
  try {
    final host = child = await Process.start(
      executable,
      ['$pid'],
      environment: {
        'DLDM_TRAY_STATE': state.encode(),
        'DLDM_TRAY_TIP': 'DLDM - $productName · ${strings.trayTip}',
        'DLDM_TRAY_ERROR': strings.trayRestoreError,
      },
    );
    unawaited(host.stderr.drain<void>().catchError((Object _) {}));
    await host.stdin.close();
    final status = await host.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 6));
    if (status == 'denied') {
      throw PlatformException(code: 'tray', message: strings.trayDenied);
    }
    if (status != 'ready') throw const FormatException();
    return () {
      host.kill();
    };
  } on PlatformException {
    rethrow;
  } on Object {
    child?.kill();
    throw PlatformException(code: 'tray', message: strings.trayFailed);
  }
}
