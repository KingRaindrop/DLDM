import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'localization.dart';

const productName = 'Direct Link Download Manager';
const windows = MethodChannel('dldm/windows');

// Keep the larger cache for active transfers. The idle view is mostly text
// and vectors, and a minimized window needs only a small working cache.
void setRasterBudget({required bool hidden, bool active = false}) {
  final mib = hidden ? 2 : (active ? 8 : 4);
  SystemChannels.skia
      .invokeMethod<bool>('Skia.setResourceCacheMaxBytes', mib * 1024 * 1024)
      .ignore();
}

void inform(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
}

Future<void> openFolder(BuildContext context, [String? path]) async {
  try {
    await windows.invokeMethod<void>(
      path == null ? 'extensionFolder' : 'showFolder',
      path,
    );
  } on PlatformException catch (error) {
    if (context.mounted) {
      inform(context, error.message ?? context.l10n.nativeOpenFolderError);
    }
  }
}

Future<String> scanWithDefender(String path) async {
  if (path.isEmpty) return 'empty';
  try {
    return await windows.invokeMethod<String>('scanWithDefender', path) ??
        'failed';
  } on PlatformException {
    return 'failed';
  } on MissingPluginException {
    return 'unavailable';
  }
}

// Choose the translation when the scan finishes, even if the language changed.
String scanResult(AppLocalizations l, String status) => switch (status) {
  'empty' => l.scanEmpty,
  'completed' => l.scanComplete,
  'attention' => l.scanAttention,
  'missing' => l.scanMissing,
  'unavailable' => l.scanUnavailable,
  'busy' => l.scanBusy,
  'canceled' => l.scanCanceled,
  'denied' => l.scanDenied,
  _ => l.scanFailed,
};

Future<bool?> sendNativeLabels(AppLocalizations l) {
  return windows.invokeMethod<bool>('setLabels', <String, String>{
    'nativeChooseFolder': l.nativeChooseFolder,
    'nativeSelectFolder': l.nativeSelectFolder,
    'nativeWindowsError': l.nativeWindowsError,
    'nativeInvalidLabels': l.nativeInvalidLabels,
    'nativeInvalidPath': l.nativeInvalidPath,
    'nativeOpenFolderError': l.nativeOpenFolderError,
    'nativeInvalidBrowserAction': l.nativeInvalidBrowserAction,
    'nativeInvalidStatus': l.nativeInvalidStatus,
    'nativeCloseError': l.nativeCloseError,
    'nativeHostPathTooLong': l.nativeHostPathTooLong,
    'nativeHostConflict': l.nativeHostConflict,
    'nativeHostVerificationError': l.nativeHostVerificationError,
    'nativeHostUnregisterError': l.nativeHostUnregisterError,
    'nativeHostMissingExe': l.nativeHostMissingExe,
    'nativeHostCreateError': l.nativeHostCreateError,
    'nativeHostSaveError': l.nativeHostSaveError,
    'nativeHostChanged': l.nativeHostChanged,
    'nativeHostRegisterError': l.nativeHostRegisterError,
    'nativeHostUpdateError': l.nativeHostUpdateError,
  });
}

Future<bool> confirm(
  BuildContext context,
  String title,
  String message,
  String action,
) async {
  return await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          scrollable: true,
          content: SizedBox(width: 420, child: Text(message)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(context.l10n.back),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
        ),
      ) ??
      false;
}
