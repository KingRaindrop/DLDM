import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'engine.dart';
import 'localization.dart';
import 'settings.dart';
import 'desktop.dart';
import 'diagnostics.dart';
import 'dialogs.dart';
import 'download_link.dart';
import 'queue_view.dart';
import 'records.dart';
import 'tray.dart';

enum _Group {
  all(Icons.inbox_outlined, Icons.inbox_rounded),
  active(Icons.downloading_outlined, Icons.downloading_rounded),
  paused(Icons.pause_circle_outline_rounded, Icons.pause_circle_rounded),
  done(Icons.check_circle_outline_rounded, Icons.check_circle_rounded),
  issues(Icons.error_outline_rounded, Icons.error_rounded);

  const _Group(this.icon, this.selected);
  String title(AppLocalizations l) => switch (this) {
    all => l.allDownloads,
    active => l.statusRunning,
    paused => l.statusPaused,
    done => l.statusCompleted,
    issues => l.issues,
  };
  final IconData icon, selected;
}

class DownloadHome extends StatefulWidget {
  const DownloadHome({
    super.key,
    this.diagnostics,
    this.downloadHere,
    required this.engine,
    required this.mode,
    required this.onTheme,
    required this.language,
    required this.onLanguage,
    required this.initial,
    required this.trayStarter,
  });
  final DownloadEngine engine;
  final CrashDiagnostics? diagnostics;
  final String? downloadHere;
  final QueueView initial;
  final TrayStarter trayStarter;
  final ThemeMode mode;
  final ValueChanged<ThemeMode> onTheme;
  final Locale? language;
  final ValueChanged<Locale?> onLanguage;
  @override
  State<DownloadHome> createState() => _DownloadHomeState();
}

// A burst of F5 / paging events behind a slow query needs only the latest
// view. Commands are barriers and always get their own turn in the queue.
class _QueuedRead {
  _QueuedRead(this.revision, this.force);
  int revision;
  bool force;
}

// Only mounted rows subscribe. A different verb supersedes a prior command,
// so completion of an older request must not release its replacement.
class _PendingActions extends ChangeNotifier {
  final _entries = <String, ({String verb, Object token})>{};
  final batch = ValueNotifier<String?>(null);

  bool pending(DownloadTask? task) =>
      task != null &&
      _entries.isNotEmpty &&
      _entries[task.id]?.verb == task.action;

  Object? begin(String id, String verb) {
    if (_entries[id]?.verb == verb) return null;
    final token = Object();
    if (id.isEmpty) {
      _entries.removeWhere((_, value) => value.verb != verb);
    } else if (batch.value != verb) {
      _entries.remove('');
    }
    _entries[id] = (verb: verb, token: token);
    batch.value = _entries['']?.verb;
    notifyListeners();
    return token;
  }

  void finish(String id, Object token) {
    if (_entries[id]?.token != token) return;
    _entries.remove(id);
    if (id.isEmpty) {
      batch.value = null;
    } else {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    batch.dispose();
    super.dispose();
  }
}

class _DownloadHomeState extends State<DownloadHome> {
  final search = TextEditingController();
  final focus = FocusNode();
  final source = ValueNotifier(const QueueSnapshot());
  // A dialog may reopen the same ID while the previous read is still in
  // flight. Only a read started for this opening can enable its controls.
  final _details = ValueNotifier(const QueueSnapshot());
  int _detailsGeneration = 0;
  QueueSnapshot get queue => source.value;
  _Group group = _Group.all;
  final history = SpeedHistory();
  final _inFlight = _PendingActions();
  Timer? timer, debounce, standby;
  bool loading = true, closing = false, hidden = false, handingOff = false;
  late final AppLifecycleListener lifecycle;
  String? scanningId;
  final _relink = ValueNotifier<String?>(null);
  String? get relinkingId => _relink.value;
  String filter = '', detail = '';
  String rawSearch = '';
  int page = 0, revision = 0, displayed = -1, pending = 0;
  Future<void> sequence = Future.value();
  _QueuedRead? queuedRead;
  bool _checkMarkers = false;
  bool _queueEvents = false;
  bool get active => queue.counts[1] > 0;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    group =
        _Group.values.where((e) => e.name == initial.group).firstOrNull ??
        _Group.all;
    filter = rawSearch = search.text = initial.search;
    page = initial.page;
    lifecycle = AppLifecycleListener(
      onHide: () => _visibility(true),
      onShow: () => _visibility(false),
    );
    search.addListener(_searchChanged);
    windows.setMethodCallHandler((call) async {
      if (call.method == 'windowHidden') _visibility(call.arguments as bool);
      if (call.method == 'diagnosticsChanged') {
        await widget.diagnostics?.checkNative();
      }
      if (call.method == 'queueChanged' && !hidden && !handingOff) {
        _checkMarkers = true;
        unawaited(_refresh());
      }
      if (call.method == 'requestClose') await _closeRequested();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.downloadHere case final directory?) {
        unawaited(_newTask('', directory));
      }
      unawaited(widget.diagnostics?.checkNative());
    });
    _refresh(const [
      ['start'],
    ]).whenComplete(() {
      if (mounted) unawaited(widget.diagnostics?.checkNative());
    });
  }

  String? _nativeLocale;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final l = context.l10n;
    if (_nativeLocale != l.localeName) {
      _nativeLocale = l.localeName;
      sendNativeLabels(l).then((listening) {
        if (mounted) _queueEvents = listening == true;
      }).ignore();
    }
  }

  void _searchChanged() {
    if (rawSearch == search.text) return;
    final toggle = rawSearch.isEmpty != search.text.isEmpty;
    rawSearch = search.text;
    if (toggle) setState(() {});
    final text = search.text.trim();
    if (text == filter) {
      debounce?.cancel();
      return;
    }
    debounce?.cancel();
    if (text.isEmpty) {
      _select(group);
    } else {
      debounce = Timer(const Duration(milliseconds: 180), () => _select(group));
    }
  }

  void _select(_Group next, [int target = 0, bool refresh = true]) {
    debounce?.cancel();
    final text = search.text.trim();
    if (text != filter || group != next) target = 0;
    if (next == group && page == target && text == filter) return;
    group = next;
    filter = text;
    page = target;
    revision++;
    if (refresh) _refresh();
  }

  void _forceRefresh() {
    _refresh(const [], null, true);
  }

  void _visibility(bool next) {
    if (hidden == next) return;
    hidden = next;
    setRasterBudget(hidden: hidden, active: active);
    if (handingOff) return;
    if (hidden) {
      debounce?.cancel();
      _schedule();
    } else {
      // A hide can interrupt a search debounce or an in-flight query.
      // Apply the current text and coalesce one fresh read after restore.
      _select(group, page, false);
      _checkMarkers = true;
      _refresh();
    }
  }

  void _schedule() {
    timer?.cancel();
    standby?.cancel();
    if (pending != 0 || handingOff) return;
    if (hidden) {
      unawaited(widget.engine.releaseView());
    } else {
      if (active) {
        timer = Timer(const Duration(seconds: 1), _refresh);
        return;
      }
      // Keep the reader warm during bursts of typing and paging. Release it
      // and the associated console host when no task needs progress updates.
      final retry = queue.failure != null;
      standby = Timer(const Duration(milliseconds: 1500), () {
        unawaited(widget.engine.releaseView(idle: !retry));
      });
      timer = Timer(const Duration(seconds: 15), retry ? _refresh : _checkIdle);
    }
  }

  Future<void> _checkIdle([int elapsed = 15]) async {
    // Keep a five-minute full resync even if the file timestamps are stale.
    // An older runner or a failed native subscription keeps the 15 s probes.
    if (elapsed >= 300) {
      await _refresh(const [], null, true);
      return;
    }
    final token = timer;
    final changed = await widget.engine.idleChanged();
    if (!mounted || hidden || handingOff || pending != 0 || timer != token) {
      return;
    }
    if (changed) {
      await _refresh();
    } else {
      // The first stable check was at 15 s. Align the next checks with the
      // minute marks. A native queue event still wakes this view immediately.
      final delay = _queueEvents ? 60 - elapsed % 60 : 15;
      timer = Timer(
        Duration(seconds: delay),
        () => _checkIdle(elapsed + delay),
      );
    }
  }

  // Never drop commands. Superseded page/search requests need no engine work.
  Future<void> _refresh([
    List<List<String>> commands = const [],
    Socks5Proxy? proxy,
    bool force = false,
    Future<bool> Function(int count)? confirmPause,
  ]) {
    if (handingOff || (commands.isEmpty && hidden && !closing)) return sequence;
    timer?.cancel();
    standby?.cancel();
    final queued = queuedRead;
    if (commands.isEmpty && queued != null) {
      queued.revision = revision;
      queued.force |= force;
      return sequence;
    }
    final read = queuedRead = commands.isEmpty
        ? _QueuedRead(revision, force)
        : null;
    pending++;
    sequence = sequence.then((_) async {
      if (identical(queuedRead, read)) queuedRead = null;
      try {
        if (!mounted ||
            (read != null && hidden && !closing) ||
            (read != null && !read.force && read.revision != revision)) {
          return;
        }
        // Coalesce marker checks with native queue notifications. A burst
        // of completed jobs should cost a single set of filesystem probes.
        if (_checkMarkers && !hidden) {
          _checkMarkers = false;
          unawaited(widget.diagnostics?.checkNative());
        }
        final current = revision;
        final generation = _detailsGeneration;
        final next = await widget.engine
            .refresh(
              commands,
              proxy,
              QueueView(
                group: group.name,
                page: page,
                search: filter,
                focus: detail,
                force: read?.force ?? force,
                confirmPause: confirmPause,
              ),
            )
            .onError<Object>(
              (_, _) => queue.withError((l) => l.errorReadQueue),
            );
        if (!mounted) return;
        if (current != revision) {
          if (commands.isNotEmpty && next.failure != null) {
            inform(context, next.localizedError(context.l10n));
          }
          return;
        }
        if (detail.isNotEmpty && generation == _detailsGeneration) {
          // A valid "same" reply can reuse the identical snapshot.
          _details.value = next;
        }
        final previous = queue;
        if (!loading && identical(previous, next) && displayed == current) {
          return;
        }
        final structural =
            loading ||
            displayed != current ||
            previous.page != next.page ||
            previous.matched != next.matched ||
            previous.tasks.length != next.tasks.length ||
            previous.failure != next.failure ||
            !listEquals(previous.counts, next.counts);
        page = next.page;
        displayed = current;
        loading = false;
        if (!hidden && active != (next.counts[1] > 0)) {
          setRasterBudget(hidden: false, active: next.counts[1] > 0);
        }
        if (next.counts[1] > 0) {
          history.add(next.speed);
        } else if (active) {
          history.clear();
        }
        source.value = next;
        if (structural) setState(() {});
      } finally {
        pending--;
        if (mounted && pending == 0) {
          _schedule();
        }
      }
    });
    return sequence;
  }

  @override
  void dispose() {
    windows.setMethodCallHandler(null);
    timer?.cancel();
    standby?.cancel();
    lifecycle.dispose();
    debounce?.cancel();
    unawaited(widget.engine.close());
    search.dispose();
    focus.dispose();
    source.dispose();
    _details.dispose();
    _inFlight.dispose();
    _relink.dispose();
    history.dispose();
    super.dispose();
  }

  bool get atHome => ModalRoute.of(context)?.isCurrent == true;
  Future<void> _closeRequested() async {
    if (handingOff || (closing && atHome)) return;
    if (!atHome || relinkingId != null) {
      if (hidden) {
        await windows.invokeMethod<void>('showClosePrompt');
      }
      if (mounted && relinkingId != null) {
        inform(context, context.l10n.replaceWait);
      }
      return;
    }
    closing = true;
    try {
      // A browser, another window or the CLI may have changed this queue
      // while the reader was asleep. Serialize behind outstanding commands
      // and never close from a discarded or stale search/page result.
      await _refresh(const [], null, true);
      while (mounted && pending != 0) {
        await sequence;
      }
      if (!mounted || !atHome || displayed != revision) return;
      if (!active && queue.failure == null) {
        await windows.invokeMethod<void>('exitApp');
        return;
      }
      if (hidden) await windows.invokeMethod<void>('showClosePrompt');
      if (!mounted || !atHome) return;
      if (queue.failure != null) {
        final l = context.l10n;
        if (await confirm(
              context,
              queue.localizedError(l),
              l.closeUnknown,
              l.dialogClose,
            ) &&
            mounted) {
          await windows.invokeMethod<void>('exitApp');
        }
        return;
      }
      if (!active) return;
      final decision = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(context.l10n.runningTitle),
          scrollable: true,
          content: SizedBox(
            width: 420,
            child: Text(context.l10n.runningMessage),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(context.l10n.back),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, 'pause'),
              child: Text(context.l10n.pauseExit),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, 'tray'),
              child: Text(context.l10n.toTray),
            ),
          ],
        ),
      );
      if (decision == 'tray' && mounted) await _toTray();
      if (decision == 'pause') {
        if (!await _batch(true)) return;
        if (!mounted) return;
        if (active || queue.failure != null) {
          inform(context, context.l10n.pauseFailed);
          return;
        }
        await windows.invokeMethod<void>('exitApp');
      }
    } on PlatformException catch (e) {
      if (mounted) inform(context, e.message ?? context.l10n.closeFailed);
    } finally {
      closing = false;
    }
  }

  Future<void> _toTray() async {
    if (scanningId != null) {
      inform(context, context.l10n.scanWait);
      return;
    }
    setState(() => handingOff = true);
    timer?.cancel();
    standby?.cancel();
    debounce?.cancel();
    VoidCallback? cancel;
    try {
      await sequence;
      if (!mounted) return;
      cancel = await widget.trayStarter(
        TrayState(
          mode: widget.mode,
          view: QueueView(group: group.name, page: page, search: filter),
        ),
        context.l10n,
      );
      await widget.engine.releaseView();
      if (mounted) await windows.invokeMethod<void>('exitApp');
    } on Object {
      cancel?.call();
      if (mounted) {
        setState(() => handingOff = false);
        _select(group, page, false);
        _checkMarkers = true;
        await _refresh(const [], null, true);
      }
      rethrow;
    }
  }

  void _clear({bool refresh = true}) {
    search.removeListener(_searchChanged);
    search.clear();
    search.addListener(_searchChanged);
    rawSearch = '';
    _select(_Group.all, 0, refresh);
  }

  Future<void> _newTask([String link = '', String? downloadHere]) async {
    if (!atHome || closing) return;
    final request = await showDialog<NewTaskRequest>(
      context: context,
      builder: (context) => NewDownload(
        link: link,
        directory: queue.directory,
        downloadHere: downloadHere,
      ),
    );
    if (!mounted || request == null) return;
    _clear(refresh: false);
    await _refresh([request.args], request.proxy);
  }

  Future<void> _browsers() async {
    await showDialog<void>(
      context: context,
      builder: (context) => IntegrationDialog(queue: queue),
    );
    if (mounted) _forceRefresh();
  }

  Future<bool> _submit(
    String id,
    String verb,
    Future<bool> Function() run,
  ) async {
    if (handingOff || !mounted) return false;
    final token = _inFlight.begin(id, verb);
    if (token == null) return false;
    try {
      return await run();
    } finally {
      if (mounted) _inFlight.finish(id, token);
    }
  }

  Future<bool> _pause([DownloadTask? task]) =>
      _submit(task?.id ?? '', 'pause', () async {
        var accepted = true;
        await _refresh(
          [
            if (task == null) ['pause-all'] else ['pause', task.id],
          ],
          null,
          false,
          (count) async {
            if (!mounted || hidden || !atHome) return accepted = false;
            final l = context.l10n;
            final proceed = await confirm(
              context,
              l.pauseUnsafeTitle,
              task == null
                  ? l.pauseUnsafeBatch(count)
                  : '${task.name}\n${l.pauseUnsafeMessage}',
              l.pauseAnyway,
            );
            accepted = proceed && mounted;
            return accepted;
          },
        );
        return accepted;
      });

  Future<bool> _batch(bool pause) async {
    if (pause) return _pause();
    if (relinkingId != null) {
      inform(context, context.l10n.replaceWait);
      return false;
    }
    return _submit('', 'resume', () async {
      await _refresh(const [
        ['resume-all'],
      ]);
      return true;
    });
  }

  Future<void> _manageRecords() async {
    if (!atHome || closing || displayed != revision) return;
    focus.unfocus();
    final result = await showDialog<List<String>>(
      context: context,
      builder: (_) => RecordSelection(tasks: queue.tasks),
    );
    if (!mounted || result == null) return;
    if (result.first == 'clear') {
      final visible = {
        for (final t in queue.tasks)
          if (t.canClear) t.id,
      };
      if (result.length < 2 || !result.skip(1).every(visible.contains)) {
        inform(context, context.l10n.errorChanged);
        return;
      }
    }
    await _refresh([result]);
  }

  Future<void> _command(DownloadTask t, String command) async {
    if (handingOff) return;
    if (command == 'clear') {
      if (!t.canClear || !atHome || closing) return;
      final l = context.l10n;
      if (await confirm(
            context,
            l.clearRecord,
            '${t.name}\n\n${l.clearConfirm(1)}',
            l.clearAction,
          ) &&
          mounted) {
        await _refresh([
          ['clear', t.id],
        ]);
      }
      return;
    }
    if (command == 'folder') return openFolder(context, t.path);
    if (t.id == relinkingId &&
        command != 'details' &&
        command != 'limit' &&
        command != 'cancel') {
      inform(context, context.l10n.replaceWait);
      return;
    }
    if (command == 'scan') {
      if (closing ||
          scanningId != null ||
          t.state != 'completed' ||
          t.path.isEmpty) {
        return;
      }
      setState(() => scanningId = t.id);
      try {
        final result = await scanWithDefender(t.path);
        if (mounted) {
          inform(context, '${scanResult(context.l10n, result)}\n${t.name}');
        }
      } finally {
        if (mounted) setState(() => scanningId = null);
      }
      return;
    }
    List<String> args = [command, t.id];
    if (command == 'details' || command == 'limit') {
      detail = t.id;
      _detailsGeneration++;
      _details.value = const QueueSnapshot();
      // The range map is sent only for the selected task. Fetch it now
      // rather than waiting for the next fallback timer on paused tasks.
      unawaited(_refresh());
      final result = await showDialog<List<String>>(
        context: context,
        builder: (context) => ValueListenableBuilder<String?>(
          valueListenable: _relink,
          builder: (_, id, _) =>
              TaskDetails(task: t, source: _details, relinking: t.id == id),
        ),
      );
      detail = '';
      if (result == null || !mounted) return;
      args = result;
    }
    if (args.first == 'pause') {
      await _pause(t);
      return;
    } else if (args.first == 'relink') {
      if (relinkingId != null || closing) {
        inform(context, context.l10n.replaceWait);
        return;
      }
      final replacement = await showDialog<String>(
        context: context,
        builder: (context) => ReplaceLinkDialog(name: t.name),
      );
      if (!mounted || replacement == null) return;
      setState(() => _relink.value = t.id);
      try {
        final failure = await widget.engine.relink(t.id, replacement);
        if (!mounted) return;
        if (failure != null) inform(context, failure(context.l10n));
      } finally {
        if (mounted) {
          setState(() => _relink.value = null);
          if (!hidden) await _refresh();
        }
      }
      return;
    } else if (args.first == 'retry') {
      // A task can gain a checkpoint while its details dialog is open.
      if (!await confirm(
        context,
        context.l10n.retryTitle,
        '${t.name}\n${context.l10n.retryMessage}',
        context.l10n.rowRetry,
      )) {
        return;
      }
    } else if (args.first == 'cancel') {
      if (!await confirm(
        context,
        context.l10n.cancelTitle,
        '${t.name}\n${context.l10n.cancelMessage}',
        context.l10n.confirmCancel,
      )) {
        return;
      }
    }
    if (!mounted) return;
    if (args.first == 'limit') {
      await _refresh([args]);
      return;
    }
    await _submit(t.id, args.first, () async {
      await _refresh([args]);
      return true;
    });
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      ExcludeFocus(excluding: handingOff, child: _content(context)),
      if (handingOff) ...[
        const ModalBarrier(dismissible: false, color: Colors.black38),
        Center(
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Semantics(
                liveRegion: true,
                child: Text(context.l10n.trayPending),
              ),
            ),
          ),
        ),
      ],
    ],
  );

  Widget _content(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final compact = width < 850;
    final narrow = width < 700;
    final c = Theme.of(context).colorScheme;
    final counts = queue.counts;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyN, control: true): _newTask,
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () {
          if (!atHome || handingOff) return;
          focus.requestFocus();
          search.selection = TextSelection(
            baseOffset: 0,
            extentOffset: search.text.length,
          );
        },
        const SingleActivator(LogicalKeyboardKey.f5): _forceRefresh,
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          body: SafeArea(
            child: Row(
              children: [
                _navigation(context, compact, counts),
                Expanded(
                  child: Container(
                    margin: EdgeInsets.fromLTRB(
                      0,
                      narrow ? 8 : 14,
                      narrow ? 8 : 14,
                      narrow ? 8 : 14,
                    ),
                    padding: EdgeInsets.symmetric(horizontal: narrow ? 14 : 24),
                    decoration: BoxDecoration(
                      color: c.surfaceContainerLowest,
                      borderRadius: BorderRadius.circular(26),
                    ),
                    child: Column(
                      children: [
                        SizedBox(
                          height: narrow ? 76 : 90,
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  group.title(context.l10n),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: narrow ? 20 : 26,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              SizedBox(
                                width: narrow
                                    ? 155
                                    : width < 985
                                    ? 228
                                    : 280,
                                child: SearchBar(
                                  key: const Key('search'),
                                  controller: search,
                                  focusNode: focus,
                                  constraints: const BoxConstraints(
                                    minHeight: 46,
                                    maxHeight: 46,
                                  ),
                                  hintText: narrow
                                      ? context.l10n.search
                                      : context.l10n.searchHint,
                                  hintStyle: WidgetStatePropertyAll(
                                    TextStyle(
                                      color: c.onSurfaceVariant,
                                      fontSize: 14,
                                    ),
                                  ),
                                  elevation: const WidgetStatePropertyAll(0),
                                  backgroundColor: WidgetStatePropertyAll(
                                    c.surfaceContainer,
                                  ),
                                  padding: const WidgetStatePropertyAll(
                                    EdgeInsets.symmetric(horizontal: 15),
                                  ),
                                  leading: Icon(
                                    Icons.search_rounded,
                                    size: 22,
                                    color: c.onSurfaceVariant,
                                  ),
                                  trailing: [
                                    if (rawSearch.isNotEmpty)
                                      IconButton(
                                        tooltip: context.l10n.clear,
                                        icon: const Icon(
                                          Icons.close_rounded,
                                          size: 18,
                                        ),
                                        onPressed: search.clear,
                                      ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 5),
                              if (counts[3] + counts[4] > 0)
                                IconButton(
                                  key: const Key('manageRecords'),
                                  tooltip: context.l10n.manageRecords,
                                  onPressed: _manageRecords,
                                  icon: const Icon(
                                    Icons.playlist_remove_rounded,
                                  ),
                                ),
                              IconButton(
                                tooltip: context.l10n.refreshTip,
                                onPressed: _forceRefresh,
                                icon: const Icon(Icons.refresh_rounded),
                              ),
                            ],
                          ),
                        ),
                        if (queue.failure != null)
                          Container(
                            margin: const EdgeInsets.only(bottom: 12),
                            padding: const EdgeInsets.fromLTRB(16, 5, 5, 5),
                            decoration: BoxDecoration(
                              color: c.errorContainer,
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    queue.localizedError(context.l10n),
                                    style: TextStyle(color: c.onErrorContainer),
                                  ),
                                ),
                                TextButton(
                                  onPressed: _forceRefresh,
                                  child: Text(context.l10n.refresh),
                                ),
                              ],
                            ),
                          ),
                        Expanded(
                          child: loading
                              ? const Center(child: CircularProgressIndicator())
                              : queue.tasks.isEmpty
                              ? EmptyQueue(
                                  newTask: _newTask,
                                  searching: filter.isNotEmpty,
                                  filtered: group != _Group.all,
                                  clear: filter.isNotEmpty
                                      ? search.clear
                                      : _clear,
                                )
                              : _Rows(
                                  key: ValueKey((displayed, queue.page)),
                                  source: source,
                                  scanningId: scanningId,
                                  relinkingId: relinkingId,
                                  actions: _inFlight,
                                  onCommand: _command,
                                ),
                        ),
                        if (queue.matched > QueueView.pageSize)
                          _pagination(context),
                        Divider(
                          color: c.outlineVariant.withValues(alpha: .6),
                          height: 1,
                        ),
                        SizedBox(
                          height: 66,
                          child: Row(
                            children: [
                              SpeedMeter(history: history, graph: !narrow),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  active
                                      ? context.l10n.activeCount(counts[1])
                                      : counts[2] > 0
                                      ? context.l10n.pausedCount(counts[2])
                                      : context.l10n.noActive,
                                  style: TextStyle(
                                    color: c.onSurfaceVariant,
                                    fontSize: 13,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (active || counts[2] > 0)
                                ValueListenableBuilder<String?>(
                                  valueListenable: _inFlight.batch,
                                  builder: (context, verb, _) =>
                                      TextButton.icon(
                                        onPressed:
                                            verb ==
                                                (active ? 'pause' : 'resume')
                                            ? null
                                            : () => _batch(active),
                                        icon: Icon(
                                          active
                                              ? Icons.pause_rounded
                                              : Icons.play_arrow_rounded,
                                        ),
                                        label: Text(
                                          active
                                              ? context.l10n.pauseAll
                                              : context.l10n.resumeAll,
                                        ),
                                      ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _pagination(BuildContext context) {
    final first = queue.page * QueueView.pageSize;
    final last = (queue.matched - 1) ~/ QueueView.pageSize;
    Widget jump(String label, IconData icon, int target) => IconButton(
      tooltip: label,
      icon: Icon(icon, size: 20),
      onPressed: target < 0 || target > last || target == queue.page
          ? null
          : () => _select(group, target),
    );
    return Row(
      children: [
        Expanded(
          child: Text(
            '${first + 1}–${first + queue.tasks.length} / ${queue.matched}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        jump(context.l10n.firstPage, Icons.first_page_rounded, 0),
        jump(context.l10n.prevPage, Icons.chevron_left_rounded, queue.page - 1),
        jump(
          context.l10n.nextPage,
          Icons.chevron_right_rounded,
          queue.page + 1,
        ),
        jump(context.l10n.lastPage, Icons.last_page_rounded, last),
      ],
    );
  }

  Widget _navigation(BuildContext context, bool compact, List<int> counts) {
    final c = Theme.of(context).colorScheme;
    final settings = IconButton(
      key: const Key('settings'),
      tooltip: context.l10n.settings,
      icon: const Icon(Icons.settings_outlined),
      onPressed: () => showDialog<void>(
        context: context,
        builder: (_) => SettingsDialog(
          diagnostics: widget.diagnostics,
          mode: widget.mode,
          language: widget.language,
          onTheme: widget.onTheme,
          onLanguage: widget.onLanguage,
        ),
      ),
    );
    final mark = Container(
      width: 37,
      height: 37,
      decoration: BoxDecoration(
        color: c.primaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Icon(
        Icons.download_rounded,
        color: c.onPrimaryContainer,
        size: 26,
      ),
    );
    void select(int index) {
      focus.unfocus();
      _select(_Group.values[index]);
    }

    if (compact) {
      return SizedBox(
        width: 84,
        child: Column(
          children: [
            const SizedBox(height: 14),
            FloatingActionButton.small(
              elevation: 0,
              tooltip: '${context.l10n.dialogNewDownload}  (Ctrl+N)',
              onPressed: _newTask,
              child: const Icon(Icons.add_rounded),
            ),
            Expanded(
              child: NavigationRail(
                scrollable: true,
                groupAlignment: -1,
                backgroundColor: Colors.transparent,
                selectedIndex: group.index,
                onDestinationSelected: select,
                destinations: [
                  for (final g in _Group.values)
                    NavigationRailDestination(
                      icon: Icon(g.icon),
                      selectedIcon: Icon(g.selected),
                      label: Text(
                        g.title(context.l10n),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
            ),
            IconButton(
              tooltip: context.l10n.dialogBrowserTitle,
              onPressed: _browsers,
              icon: const Icon(Icons.extension_outlined),
            ),
            settings,
            const SizedBox(height: 8),
          ],
        ),
      );
    }
    return SizedBox(
      width: 224,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(26, 27, 16, 27),
            child: Row(
              children: [
                mark,
                const SizedBox(width: 12),
                const Tooltip(
                  message: productName,
                  child: Text(
                    'DLDM',
                    style: TextStyle(
                      fontSize: 23,
                      letterSpacing: .9,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: FloatingActionButton.extended(
              key: const Key('create'),
              elevation: 0,
              hoverElevation: 3,
              tooltip: '${context.l10n.dialogNewDownload}  (Ctrl+N)',
              icon: const Icon(Icons.add_rounded, size: 25),
              label: Text(
                context.l10n.dialogNewDownload,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
              onPressed: _newTask,
            ),
          ),
          const SizedBox(height: 24),
          Expanded(
            child: NavigationDrawer(
              elevation: 0,
              backgroundColor: Colors.transparent,
              indicatorColor: c.secondaryContainer,
              selectedIndex: group.index,
              onDestinationSelected: select,
              children: [
                for (final g in _Group.values)
                  NavigationDrawerDestination(
                    icon: Icon(g.icon, size: 22),
                    selectedIcon: Icon(g.selected, size: 22),
                    label: SizedBox(
                      width: 126,
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              g.title(context.l10n),
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontWeight: group == g
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                              ),
                            ),
                          ),
                          if (counts[g.index] > 0)
                            Text(
                              '${counts[g.index]}',
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 12, 22),
            child: Row(
              children: [
                Expanded(
                  child: TextButton.icon(
                    style: TextButton.styleFrom(
                      foregroundColor: c.onSurfaceVariant,
                      minimumSize: const Size(0, 46),
                    ),
                    onPressed: _browsers,
                    icon: const Icon(Icons.extension_outlined, size: 21),
                    label: Text(
                      context.l10n.browsers,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                settings,
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Rows extends StatelessWidget {
  const _Rows({
    super.key,
    required this.source,
    required this.scanningId,
    required this.relinkingId,
    required this.actions,
    required this.onCommand,
  });
  final ValueNotifier<QueueSnapshot> source;
  final String? scanningId, relinkingId;
  final _PendingActions actions;
  final void Function(DownloadTask, String) onCommand;
  @override
  Widget build(BuildContext context) => ListView.builder(
    itemCount: source.value.tasks.length,
    scrollCacheExtent: const ScrollCacheExtent.pixels(32),
    addAutomaticKeepAlives: false,
    padding: const EdgeInsets.only(bottom: 14),
    itemBuilder: (_, i) => Padding(
      padding: EdgeInsets.only(top: i == 0 ? 0 : 10),
      child: _RowSlot(list: this, index: i),
    ),
  );
}

// A page holds up to 50 tasks. Subscribe only while a row is mounted, so
// progress deltas don't allocate or visit a notifier for every offscreen task.
class _RowSlot extends StatefulWidget {
  const _RowSlot({required this.list, required this.index});
  final _Rows list;
  final int index;

  @override
  State<_RowSlot> createState() => _RowSlotState();
}

class _RowSlotState extends State<_RowSlot> {
  DownloadTask? get current =>
      widget.list.source.value.tasks.elementAtOrNull(widget.index);
  late DownloadTask? task;
  late bool actionPending;

  @override
  void initState() {
    super.initState();
    widget.list.source.addListener(_changed);
    widget.list.actions.addListener(_changed);
    task = current;
    actionPending = widget.list.actions.pending(task);
  }

  @override
  void didUpdateWidget(_RowSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.list.source != widget.list.source) {
      oldWidget.list.source.removeListener(_changed);
      widget.list.source.addListener(_changed);
    }
    if (oldWidget.list.actions != widget.list.actions) {
      oldWidget.list.actions.removeListener(_changed);
      widget.list.actions.addListener(_changed);
    }
    task = current;
    actionPending = widget.list.actions.pending(task);
  }

  void _changed() {
    final next = current;
    final pending = widget.list.actions.pending(next);
    if (identical(next, task) && actionPending == pending) return;
    setState(() {
      task = next;
      actionPending = pending;
    });
  }

  @override
  void dispose() {
    widget.list.source.removeListener(_changed);
    widget.list.actions.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final item = task;
    if (item == null) return const SizedBox.shrink();
    return TransferRow(
      key: ValueKey(item.id),
      task: item,
      scanningId: widget.list.scanningId,
      relinking: item.id == widget.list.relinkingId,
      actionPending: actionPending,
      onCommand: (command) => widget.list.onCommand(item, command),
    );
  }
}
