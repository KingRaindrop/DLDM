import 'package:material_ui/material_ui.dart';

import 'desktop.dart';
import 'engine.dart';
import 'localization.dart';

// The shortlist is a snapshot of one page. A newly arrived task never
// inherits the selection of an item previously displayed in the same slot.
class RecordSelection extends StatefulWidget {
  const RecordSelection({super.key, required this.tasks});
  final List<DownloadTask> tasks;

  @override
  State<RecordSelection> createState() => _RecordSelectionState();
}

class _RecordSelectionState extends State<RecordSelection> {
  late final records = widget.tasks
      .where((t) => t.canClear)
      .toList(growable: false);
  final selected = <String>{};

  Future<void> submit({required bool global}) async {
    if (!global && selected.isEmpty) return;
    final l = context.l10n;
    final command = global ? ['clear-all'] : ['clear', ...selected];
    final proceed = await confirm(
      context,
      global ? l.clearHistoryAll : l.clearSelected(selected.length),
      global ? l.clearHistoryWarning : l.clearConfirm(selected.length),
      l.clearAction,
    );
    if (mounted && proceed) Navigator.pop(context, command);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final all = records.length == selected.length;
    return AlertDialog(
      scrollable: true,
      title: Text(l.manageRecords),
      content: SizedBox(
        width: 480,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (records.isEmpty)
              Text(l.clearPageEmpty)
            else ...[
              Text(l.clearHistoryHint),
              CheckboxListTile(
                key: const Key('selectRecordsPage'),
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(l.clearPage),
                tristate: true,
                value: all
                    ? true
                    : selected.isEmpty
                    ? false
                    : null,
                onChanged: (_) => setState(() {
                  if (all) {
                    selected.clear();
                  } else {
                    selected.addAll(records.map((t) => t.id));
                  }
                }),
              ),
              Material(
                color: colors.surfaceContainerLowest,
                borderRadius: BorderRadius.circular(16),
                clipBehavior: Clip.antiAlias,
                child: SizedBox(
                  height: (records.length * 64.0).clamp(
                    64.0,
                    (MediaQuery.sizeOf(context).height * .38).clamp(
                      80.0,
                      340.0,
                    ),
                  ),
                  child: ListView.builder(
                    primary: false,
                    itemCount: records.length,
                    itemBuilder: (context, index) {
                      final t = records[index];
                      return CheckboxListTile(
                        key: ValueKey('record-${t.id}'),
                        dense: true,
                        selected: selected.contains(t.id),
                        controlAffinity: ListTileControlAffinity.leading,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 8,
                        ),
                        title: Text(
                          t.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          [
                            t.localizedStatus(l),
                            if (t.host.isNotEmpty) t.host,
                          ].join('   ·   '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        value: selected.contains(t.id),
                        onChanged: (v) => setState(() {
                          if (v == true) {
                            selected.add(t.id);
                          } else {
                            selected.remove(t.id);
                          }
                        }),
                      );
                    },
                  ),
                ),
              ),
            ],
            const Divider(height: 22),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                key: const Key('clearAllRecords'),
                style: TextButton.styleFrom(foregroundColor: colors.error),
                onPressed: () => submit(global: true),
                icon: const Icon(Icons.clear_all_rounded),
                label: Text(l.clearHistoryAll),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l.dialogCancel),
        ),
        FilledButton(
          key: const Key('clearSelection'),
          onPressed: selected.isEmpty ? null : () => submit(global: false),
          child: Text(l.clearSelected(selected.length)),
        ),
      ],
    );
  }
}
