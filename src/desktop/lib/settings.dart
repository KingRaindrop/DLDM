import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'accent.dart';
import 'diagnostics.dart';
import 'localization.dart';
import 'dialogs.dart' show DownloadDefaultsDialog;

class SettingsDialog extends StatefulWidget {
  const SettingsDialog({
    super.key,
    this.diagnostics,
    required this.mode,
    required this.language,
    required this.onTheme,
    required this.onLanguage,
  });

  final ThemeMode mode;
  final CrashDiagnostics? diagnostics;
  final Locale? language;
  final ValueChanged<ThemeMode> onTheme;
  final ValueChanged<Locale?> onLanguage;

  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog> {
  late ThemeMode mode = widget.mode;
  late Locale? language = widget.language;
  bool failed = false;
  bool themeFailed = false;

  void _choose(String? tag) {
    if (tag == null) return;
    final next = languageForTag(tag);
    if (next == language) return;
    try {
      widget.onLanguage(next);
      setState(() {
        language = next;
        failed = false;
      });
    } on FileSystemException {
      setState(() => failed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final palette = AccentScope.of(context);
    final choices = <String, String>{
      'system': l.followSystem,
      for (final locale in AppLocalizations.supportedLocales)
        locale.toLanguageTag(): lookupAppLocalizations(locale).languageName,
    };
    return AlertDialog(
      scrollable: true,
      title: Text(l.settings),
      content: SizedBox(
        width: 352,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  Icons.language,
                  color: theme.colorScheme.primary,
                  size: 22,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(l.language, style: theme.textTheme.titleMedium),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Material(
              color: theme.colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(18),
              clipBehavior: Clip.antiAlias,
              child: RadioGroup<String>(
                groupValue: language?.toLanguageTag() ?? 'system',
                onChanged: _choose,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final choice in choices.entries)
                      RadioListTile<String>(
                        key: ValueKey('language-${choice.key}'),
                        value: choice.key,
                        title: Text(choice.value),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                        ),
                        dense: true,
                        selected:
                            choice.key ==
                            (language?.toLanguageTag() ?? 'system'),
                      ),
                  ],
                ),
              ),
            ),
            if (failed)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  l.saveLanguageError,
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ),
            const SizedBox(height: 24),
            DropdownButtonFormField<ThemeMode>(
              key: const Key('appearance'),
              initialValue: mode,
              decoration: InputDecoration(
                labelText: l.theme,
                prefixIcon: const Icon(Icons.contrast_rounded),
              ),
              isExpanded: true,
              items: [
                for (final item in {
                  ThemeMode.system: l.followSystem,
                  ThemeMode.light: l.light,
                  ThemeMode.dark: l.dark,
                }.entries)
                  DropdownMenuItem(
                    value: item.key,
                    child: Text(
                      item.value,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (value) {
                if (value == null) return;
                try {
                  widget.onTheme(value);
                  setState(() {
                    mode = value;
                    themeFailed = false;
                  });
                } on FileSystemException {
                  setState(() => themeFailed = true);
                }
              },
            ),
            if (palette != null) ...[
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      l.accentLabel,
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  Text(
                    palette.accent.title(l),
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: theme.colorScheme.primary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 5),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                children: [
                  for (final color in Accent.values)
                    _ColorChoice(
                      color: color,
                      active: color == palette.accent,
                      choose: () {
                        try {
                          palette.change(color);
                          if (themeFailed) setState(() => themeFailed = false);
                        } on FileSystemException {
                          setState(() => themeFailed = true);
                        }
                      },
                    ),
                ],
              ),
            ],
            if (themeFailed)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  l.defaultSaveFailed,
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ),
            const SizedBox(height: 18),
            FilledButton.tonalIcon(
              key: const Key('download-defaults'),
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => const DownloadDefaultsDialog(),
              ),
              style: FilledButton.styleFrom(
                backgroundColor: theme.colorScheme.secondaryContainer,
                foregroundColor: theme.colorScheme.onSecondaryContainer,
              ),
              icon: const Icon(Icons.download_rounded),
              label: Text(l.defaultDownloads),
            ),
            if (widget.diagnostics case final diagnostics?)
              TextButton.icon(
                key: const Key('recent-diagnostics'),
                onPressed: () => diagnostics.show(diagnostics.recent),
                icon: const Icon(Icons.troubleshoot_rounded),
                label: Text(l.diagnostics),
              ),
          ],
        ),
      ),
      actions: [
        FilledButton(
          key: const Key('settings-done'),
          onPressed: () => Navigator.pop(context),
          child: Text(l.dialogDone),
        ),
      ],
    );
  }
}

class _ColorChoice extends StatelessWidget {
  const _ColorChoice({
    required this.color,
    required this.active,
    required this.choose,
  });
  final Accent color;
  final bool active;
  final VoidCallback choose;
  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final label = color.title(context.l10n);
    return Semantics(
      button: true,
      selected: active,
      inMutuallyExclusiveGroup: true,
      label: label,
      child: Tooltip(
        message: label,
        excludeFromSemantics: true,
        child: InkResponse(
          key: ValueKey('accent-${color.name}'),
          onTap: choose,
          radius: 20,
          child: SizedBox.square(
            dimension: 42,
            child: Center(
              child: Container(
                width: 35,
                height: 35,
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    width: 2,
                    color: active ? c.primary : Colors.transparent,
                  ),
                ),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: c.brightness == Brightness.dark
                        ? color.dark
                        : color.light,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: c.onSurface.withValues(alpha: .13),
                    ),
                  ),
                  child: active
                      ? Icon(
                          Icons.check_rounded,
                          size: 19,
                          color: c.onPrimaryContainer,
                        )
                      : null,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
