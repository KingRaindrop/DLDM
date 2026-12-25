import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'l10n/generated/app_localizations.dart';
import 'profile_ownership.dart';
export 'l10n/generated/app_localizations.dart';

extension LocalizedContext on BuildContext {
  AppLocalizations get l10n => AppLocalizations.of(this);
}

const fallbackLanguage = Locale('en');

// Resolve regional variants against the generated catalog. Flutter supplies
// the current system locales on startup and when the OS preferences change.
Locale resolveLanguage(List<Locale>? preferred, Iterable<Locale> supported) {
  if (preferred != null && preferred.isNotEmpty) {
    final primary = preferred.first;
    final matches = supported.where(
      (l) => l.languageCode == primary.languageCode,
    );
    if (matches.isNotEmpty) {
      return basicLocaleListResolution([primary], matches);
    }
  }
  return fallbackLanguage;
}

Locale? languageForTag(String? tag) => AppLocalizations.supportedLocales
    .where((locale) => locale.toLanguageTag() == tag)
    .firstOrNull;

// The UI and isolated test queues use the same root as the C++ engine.
// Only a short BCP 47 tag is stored. No queue or credentials are read here.
class LanguageStore {
  const LanguageStore(this.file);
  final File? file;

  factory LanguageStore.current() {
    final home = Platform.environment['DLDM_HOME'];
    final root = home != null && home.isNotEmpty
        ? home
        : Platform.environment['LOCALAPPDATA'];
    return LanguageStore(
      root == null || root.isEmpty ? null : File('$root/DLDM/language.txt'),
    );
  }

  Locale? load() {
    final source = file;
    if (source == null) return null;
    try {
      if (!source.existsSync() || source.lengthSync() > 64) return null;
      return languageForTag(source.readAsStringSync().trim());
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  void save(Locale? locale) {
    final destination = file;
    if (destination == null) {
      throw const FileSystemException('Missing app data folder');
    }
    destination.parent.createSync(recursive: true);
    final temporary = File('${destination.path}.$pid.tmp');
    temporary.createSync(exclusive: true);
    try {
      final bytes = utf8.encode(locale?.toLanguageTag() ?? 'system');
      temporary.writeAsBytesSync(bytes);
      markProfileFile(temporary, bytes);
      temporary.renameSync(destination.path);
    } on FileSystemException {
      if (temporary.existsSync()) temporary.deleteSync();
      rethrow;
    }
  }
}
