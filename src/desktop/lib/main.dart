import 'package:material_ui/material_ui.dart';

import 'accent.dart';
import 'desktop.dart';
import 'diagnostics.dart';
import 'engine.dart';
import 'home.dart';
import 'localization.dart';
import 'tray.dart';
import 'preferences.dart';

// Explorer may open only the editor. A startup directory is never a URL,
// a command, or a change to the user's saved download location.
String? downloadHereFolder(List<String> args) {
  if (args.length != 2 || args.first != '--download-here') return null;
  final path = args.last;
  if (path.length >= 260 || !RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(path)) {
    return null;
  }
  final rest = path.substring(3);
  if (RegExp(r'[<>:"|?*\x00-\x1f]').hasMatch(rest) ||
      rest.split(RegExp(r'[\\/]')).any((part) => part == '..' || part == '.')) {
    return null;
  }
  return path;
}

void main(List<String> args) {
  WidgetsFlutterBinding.ensureInitialized();
  final preferences = PreferenceStore.current();
  final diagnostics = CrashDiagnostics(preferences.directory)..install();
  setRasterBudget(hidden: false);
  final language = LanguageStore.current();
  final tray = TrayState.restore(args);
  runApp(
    DldmApp(
      engine: CliEngine(),
      downloadHere: downloadHereFolder(args),
      initial: TrayState(mode: preferences.loadTheme(), view: tray.view),
      preferences: preferences,
      diagnostics: diagnostics,
      initialLanguage: language.load(),
      saveLanguage: language.save,
    ),
  );
}

class DldmApp extends StatefulWidget {
  const DldmApp({
    super.key,
    required this.engine,
    this.initial = const TrayState(),
    this.initialLanguage,
    this.downloadHere,
    this.preferences,
    this.diagnostics,
    this.saveLanguage,
    this.trayStarter = startTray,
  });
  final TrayState initial;
  final String? downloadHere;
  final Locale? initialLanguage;
  final PreferenceStore? preferences;
  final CrashDiagnostics? diagnostics;
  final ValueChanged<Locale?>? saveLanguage;
  final TrayStarter trayStarter;
  final DownloadEngine engine;
  @override
  State<DldmApp> createState() => _DldmAppState();
}

class _DldmAppState extends State<DldmApp> {
  late Locale? language = widget.initialLanguage;
  late ThemeMode mode = widget.initial.mode;
  late Accent accent = widget.preferences?.loadAccent() ?? Accent.amber;
  // Construct one palette per active brightness and accent. Do not build
  // both Material color schemes on startup or when a swatch is selected.
  ThemeData? _theme;

  void changeAccent(Accent value) {
    if (accent == value) return;
    widget.preferences?.saveAccent(value);
    setState(() {
      accent = value;
      _theme = null;
    });
  }

  ThemeData design(Brightness brightness) {
    final c = accent.scheme(brightness);
    return ThemeData(
      colorScheme: c,
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: c.primaryContainer,
          foregroundColor: c.onPrimaryContainer,
        ),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: accent.progress(brightness),
      ),
      fontFamily: 'Segoe UI',
      fontFamilyFallback: const ['Microsoft YaHei UI', 'Microsoft YaHei'],
      inputDecorationTheme: InputDecorationThemeData(
        isDense: true,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 13,
        ),
      ),
      tooltipTheme: const TooltipThemeData(
        waitDuration: Duration(milliseconds: 550),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final brightness = switch (mode) {
      ThemeMode.system => MediaQuery.platformBrightnessOf(context),
      ThemeMode.light => Brightness.light,
      ThemeMode.dark => Brightness.dark,
    };
    if (_theme?.brightness != brightness) _theme = design(brightness);
    return PreferencesScope(
      store: widget.preferences,
      child: AccentScope(
        accent: accent,
        change: changeAccent,
        child: MaterialApp(
          navigatorKey: widget.diagnostics?.navigator,
          title: 'DLDM - $productName',
          debugShowCheckedModeBanner: false,
          theme: _theme,
          themeMode: mode,
          locale: language,
          localeListResolutionCallback: resolveLanguage,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: DownloadHome(
            diagnostics: widget.diagnostics,
            downloadHere: widget.downloadHere,
            engine: widget.engine,
            initial: widget.initial.view,
            trayStarter: widget.trayStarter,
            mode: mode,
            language: language,
            onLanguage: (value) {
              widget.saveLanguage?.call(value);
              setState(() => language = value);
            },
            onTheme: (value) {
              if (value == mode) return;
              widget.preferences?.saveTheme(value);
              setState(() => mode = value);
            },
          ),
        ),
      ),
    );
  }
}
