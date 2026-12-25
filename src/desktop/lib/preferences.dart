import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import 'accent.dart';
import 'desktop.dart';
import 'engine.dart';
import 'profile_ownership.dart';

const segmentChoices = [1, 2, 4, 8, 16];

class DownloadDefaults {
  const DownloadDefaults({this.directory = '', this.segments = 4, this.proxy});
  final String directory;
  final int segments;
  final Socks5Proxy? proxy;

  Map<String, Object?> toJson() => {
    'version': 1,
    'directory': directory,
    'segments': segments,
    'proxy': proxy?.toJson(),
  };

  factory DownloadDefaults.decode(Uint8List bytes) {
    final body = jsonDecode(utf8.decode(bytes));
    if (body is! Map<String, dynamic> ||
        body['version'] != 1 ||
        body['directory'] is! String ||
        body['segments'] is! int ||
        !segmentChoices.contains(body['segments']) ||
        !body.containsKey('proxy')) {
      throw const FormatException();
    }
    final proxy = body['proxy'];
    return DownloadDefaults(
      directory: body['directory'],
      segments: body['segments'],
      proxy: proxy == null ? null : Socks5Proxy.fromJson(proxy),
    );
  }
}

// Store only the folder handle in the widget tree. Open and decrypt credentials
// on demand, never during startup, queue refresh, tray handoff or repaint.
class PreferencesScope extends InheritedWidget {
  const PreferencesScope({
    super.key,
    required this.store,
    required super.child,
  });
  final PreferenceStore? store;

  static PreferenceStore? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<PreferencesScope>()?.store;

  @override
  bool updateShouldNotify(PreferencesScope oldWidget) =>
      oldWidget.store != store;
}

class PreferenceStore {
  const PreferenceStore(this.directory);
  final Directory? directory;

  factory PreferenceStore.current() {
    final home = Platform.environment['DLDM_HOME'];
    final root = home != null && home.isNotEmpty
        ? home
        : Platform.environment['LOCALAPPDATA'];
    return PreferenceStore(
      root == null || root.isEmpty ? null : Directory('$root/DLDM'),
    );
  }

  File _file(String name) {
    final root = directory;
    if (root == null) {
      throw const FileSystemException('Missing app data folder');
    }
    return File('${root.path}/$name');
  }

  // Write only on explicit changes. The old preferences remain intact until
  // the OS replaces them with the complete new file on the same volume.
  void _replace(String name, List<int> bytes) {
    final file = _file(name);
    file.parent.createSync(recursive: true);
    final temporary = File('${file.path}.$pid.tmp');
    temporary.createSync(exclusive: true);
    try {
      temporary.writeAsBytesSync(bytes);
      markProfileFile(temporary, bytes);
      temporary.renameSync(file.path);
    } on FileSystemException {
      if (temporary.existsSync()) temporary.deleteSync();
      rethrow;
    }
  }

  Accent loadAccent() {
    try {
      final file = _file('accent.txt');
      if (file.lengthSync() <= 24) {
        final id = file.readAsStringSync().trim();
        return Accent.values.where((value) => value.name == id).firstOrNull ??
            Accent.amber;
      }
    } on FileSystemException {
      return Accent.amber;
    } on FormatException {
      return Accent.amber;
    }
    return Accent.amber;
  }

  void saveAccent(Accent accent) =>
      _replace('accent.txt', utf8.encode(accent.name));

  ThemeMode loadTheme() {
    try {
      final file = _file('theme.txt');
      if (file.lengthSync() <= 16) {
        final name = file.readAsStringSync().trim();
        return ThemeMode.values
                .where((mode) => mode.name == name)
                .firstOrNull ??
            ThemeMode.system;
      }
    } on FileSystemException {
      return ThemeMode.system;
    } on FormatException {
      return ThemeMode.system;
    }
    return ThemeMode.system;
  }

  void saveTheme(ThemeMode mode) =>
      _replace('theme.txt', utf8.encode(mode.name));

  Future<DownloadDefaults> load() async {
    final file = _file('downloads.dat');
    Uint8List sealed;
    try {
      // Do not treat denied access, a malformed file or a DPAPI failure as
      // permission to start a download via the system network route.
      final handle = await file.open();
      try {
        final length = await handle.length();
        if (length <= 0 || length > 16384) throw const FormatException();
        sealed = await handle.read(length);
        if (sealed.length != length) throw const FormatException();
      } finally {
        await handle.close();
      }
    } on PathNotFoundException {
      return const DownloadDefaults();
    }
    final bytes = await windows.invokeMethod<Uint8List>(
      'unprotectDownloadDefaults',
      sealed,
    );
    if (bytes == null || bytes.isEmpty) throw const FormatException();
    try {
      return DownloadDefaults.decode(bytes);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  Future<void> save(DownloadDefaults defaults) async {
    final bytes = utf8.encode(jsonEncode(defaults.toJson()));
    try {
      final sealed = await windows.invokeMethod<Uint8List>(
        'protectDownloadDefaults',
        bytes,
      );
      if (sealed == null || sealed.isEmpty || sealed.length > 16384) {
        throw const FormatException();
      }
      _replace('downloads.dat', sealed);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }
}
