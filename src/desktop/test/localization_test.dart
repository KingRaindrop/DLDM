import 'dart:convert';
import 'dart:io';

import 'package:dldm_desktop/desktop.dart';
import 'package:dldm_desktop/localization.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('each supported language has a complete catalog and fits the tray', () {
    final tags = <String>{};
    final catalogs = Directory('lib/l10n')
        .listSync()
        .whereType<File>()
        .where((file) => file.path.endsWith('.arb'));
    Set<String> messages(Map<String, dynamic> catalog) =>
        catalog.keys.where((key) => !key.startsWith('@')).toSet();
    final reference = jsonDecode(
      File('lib/l10n/app_en.arb').readAsStringSync(),
    ) as Map<String, dynamic>;
    for (final file in catalogs) {
      final catalog =
          jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      final tag = (catalog['@@locale'] as String).replaceAll('_', '-');
      expect(tags.add(tag), isTrue, reason: file.path);
      expect(messages(catalog), messages(reference), reason: file.path);
      for (final key in messages(reference)) {
        expect(
          (catalog[key] as String).trim(),
          isNotEmpty,
          reason: '$tag.$key',
        );
      }
      final locale = languageForTag(tag);
      expect(locale, isNotNull, reason: 'Regenerate translations for $tag');
      final strings = lookupAppLocalizations(locale!);
      expect(strings.languageName, catalog['languageName']);
      expect('DLDM - $productName · ${strings.trayTip}'.length, lessThan(128));
      expect(strings.trayRestoreError.length, lessThan(512));
    }
    expect(
      tags,
      AppLocalizations.supportedLocales.map((l) => l.toLanguageTag()).toSet(),
    );
  });
}
