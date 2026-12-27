import 'dart:convert';
import 'dart:io' show InternetAddress, Directory;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'desktop.dart';
import 'engine.dart';
import 'localization.dart';
import 'download_link.dart';
import 'preferences.dart';
import 'proxy_check.dart';

String? validateRate(String? text, AppLocalizations l10n) {
  final value = text?.trim() ?? '';
  if (value.isEmpty) return null;
  if (!RegExp(r'^\d{1,9}$').hasMatch(value) || int.parse(value) > 100000000) {
    return l10n.dialogRateInvalid;
  }
  return null;
}

typedef NewTaskRequest = ({List<String> args, Socks5Proxy? proxy});

class NewDownload extends StatefulWidget {
  const NewDownload({
    super.key,
    required this.link,
    required this.directory,
    this.downloadHere,
  });
  final String? downloadHere;
  final String link, directory;
  @override
  State<NewDownload> createState() => _NewDownloadState();
}

class _NewDownloadState extends State<NewDownload>
    with _DownloadOptions<NewDownload> {
  @override
  String get fallbackFolder => widget.directory;
  @override
  String? get overrideFolder => widget.downloadHere;
  final form = GlobalKey<FormState>();
  late final link = TextEditingController(text: widget.link.trim());
  final name = TextEditingController();
  final rate = TextEditingController();
  final hash = TextEditingController();
  final advanced = ExpansibleController();
  @override
  void dispose() {
    advanced.dispose();
    for (final c in [link, name, rate, hash]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> submit() async {
    if (ModalRoute.of(context)?.isCurrent != true) return;
    if (!form.currentState!.validate()) {
      if (validateRate(rate.text, context.l10n) != null ||
          (hash.text.trim().isNotEmpty &&
              !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(hash.text.trim()))) {
        advanced.expand();
      }
      return;
    }
    final url = link.text.trim();
    final args = ['add', url, '--segments', segments.toString()];
    for (final pair in {
      '--dir': folder,
      '--name': name,
      '--limit': rate,
      '--sha256': hash,
    }.entries) {
      if (pair.value.text.trim().isNotEmpty) {
        args.addAll([pair.key, pair.value.text.trim()]);
      }
    }
    if (!await confirmHttpLink(context, Uri.parse(url)) || !mounted) return;
    Navigator.pop(context, (args: args, proxy: proxy));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    if (loading) return const Center(child: CircularProgressIndicator());
    if (loadFailed) {
      return AlertDialog(
        title: Text(l10n.defaultDownloads),
        content: SizedBox(width: 385, child: Text(l10n.defaultLoadFailed)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.dialogClose),
          ),
        ],
      );
    }
    return AlertDialog(
      title: Text(l10n.dialogNewDownload),
      scrollable: true,
      content: SizedBox(
        width: 450,
        child: Form(
          key: form,
          autovalidateMode: AutovalidateMode.onUserInteractionIfError,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 8),
              TextFormField(
                key: const Key('url'),
                controller: link,
                autofocus: true,
                maxLines: 1,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                  labelText: l10n.dialogLink,
                  errorMaxLines: 2,
                  hintText: 'https://',
                  prefixIcon: const Icon(Icons.link_rounded),
                ),
                validator: (v) => validateDownloadLink(v, l10n),
                onFieldSubmitted: (_) => submit(),
              ),
              const SizedBox(height: 18),
              folderInput(),
              const SizedBox(height: 18),
              TextFormField(
                controller: name,
                decoration: InputDecoration(
                  labelText: l10n.dialogFilename,
                  errorMaxLines: 2,
                  hintText: l10n.dialogOriginalName,
                ),
                validator: (s) => RegExp(r'[\\/:*?"<>|]').hasMatch(s ?? '')
                    ? l10n.dialogFilenameInvalid
                    : null,
                onFieldSubmitted: (_) => submit(),
              ),
              const SizedBox(height: 12),
              Theme(
                data: Theme.of(context)
                    .copyWith(dividerColor: Colors.transparent),
                child: ExpansionTile(
                  controller: advanced,
                  maintainState: true,
                  tilePadding: EdgeInsets.zero,
                  leading: const Icon(Icons.tune_rounded),
                  title: Text(
                    l10n.dialogAdvanced,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  subtitle: Text(
                    l10n.dialogAdvancedSummary(
                      segments,
                      proxy == null ? l10n.dialogSystem : 'SOCKS5',
                    ),
                  ),
                  childrenPadding: const EdgeInsets.only(top: 8, bottom: 4),
                  children: [
                    concurrency(),
                    const SizedBox(height: 18),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: TextFormField(
                            controller: rate,
                            keyboardType: TextInputType.number,
                            validator: (text) => validateRate(text, l10n),
                            decoration: InputDecoration(
                              labelText: l10n.dialogRate,
                              hintText: l10n.dialogUnlimited,
                              errorMaxLines: 3,
                            ),
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(child: proxyInput()),
                      ],
                    ),
                    const SizedBox(height: 18),
                    TextFormField(
                      controller: hash,
                      decoration: InputDecoration(
                        labelText: l10n.dialogHash,
                        errorMaxLines: 2,
                      ),
                      validator: (s) =>
                          s != null &&
                              s.trim().isNotEmpty &&
                              !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(s.trim())
                          ? l10n.dialogHashInvalid
                          : null,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.dialogCancel),
        ),
        FilledButton.icon(
          onPressed: submit,
          icon: const Icon(Icons.download_rounded),
          label: Text(l10n.dialogStart),
        ),
      ],
    );
  }
}

// Per-task overrides and persisted defaults deliberately share the same
// validation, selectors and proxy editor. Never add credentials to argv.
mixin _DownloadOptions<T extends StatefulWidget> on State<T> {
  final folder = TextEditingController();
  PreferenceStore? store;
  int segments = 4;
  Socks5Proxy? proxy;
  bool browseFailed = false, loading = false, loadFailed = false;
  String get fallbackFolder => '';
  String? get overrideFolder => null;
  bool get global => false;
  DownloadDefaults initial = const DownloadDefaults();

  @override
  void initState() {
    super.initState();
    folder.text = overrideFolder ?? fallbackFolder;
    store = PreferencesScope.of(context);
    if (store != null) load();
  }

  Future<void> load() async {
    loading = true;
    try {
      initial = await store!.load();
      if (!mounted) return;
      if (overrideFolder == null && initial.directory.isNotEmpty) {
        folder.text = initial.directory;
      }
      proxy = initial.proxy;
      segments = initial.segments;
    } on Object {
      loadFailed = true;
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  void dispose() {
    folder.dispose();
    super.dispose();
  }

  Future<void> browse() async {
    try {
      final choice = await windows.invokeMethod<String>('browseFolder');
      if (mounted && choice != null) {
        setState(() {
          folder.text = choice;
          browseFailed = false;
        });
      }
    } on PlatformException {
      if (mounted) setState(() => browseFailed = true);
    }
  }

  Widget folderInput({String? error}) {
    final l = context.l10n;
    return TextFormField(
      key: const Key('download-folder'),
      controller: folder,
      decoration: InputDecoration(
        labelText: l.dialogSaveTo,
        hintText: l.dialogDefaultFolder,
        helperText: global ? l.defaultFolderHint : null,
        helperMaxLines: 2,
        errorText: browseFailed ? l.dialogFolderError : error,
        errorMaxLines: 2,
        suffixIcon: IconButton(
          tooltip: l.dialogChooseFolder,
          onPressed: browse,
          icon: const Icon(Icons.folder_open_rounded),
        ),
      ),
    );
  }

  Future<void> chooseProxy() async {
    final choice = await showDialog<({Socks5Proxy? proxy})>(
      context: context,
      builder: (_) => _ProxyDialog(initial: proxy, global: global),
    );
    if (mounted && choice != null) setState(() => proxy = choice.proxy);
  }

  Widget proxyInput() {
    final l = context.l10n;
    return InkWell(
      key: const Key('download-proxy'),
      onTap: chooseProxy,
      borderRadius: BorderRadius.circular(14),
      child: InputDecorator(
        decoration: InputDecoration(
          labelText: l.dialogProxy,
          suffixIcon: const Icon(Icons.chevron_right_rounded),
        ),
        child: Text(
          proxy == null ? l.dialogSystem : 'SOCKS5',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    );
  }

  Widget concurrency() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        context.l10n.dialogMaxRequests,
        style: Theme.of(context).textTheme.labelLarge,
      ),
      const SizedBox(height: 8),
      SegmentedButton<int>(
        expandedInsets: EdgeInsets.zero,
        showSelectedIcon: false,
        style: SegmentedButton.styleFrom(
          padding: EdgeInsets.zero,
          minimumSize: const Size(38, 40),
        ),
        segments: [
          for (final value in segmentChoices)
            ButtonSegment(value: value, label: Text('$value')),
        ],
        selected: {segments},
        onSelectionChanged: (s) => setState(() => segments = s.single),
      ),
    ],
  );
}

class DownloadDefaultsDialog extends StatefulWidget {
  const DownloadDefaultsDialog({super.key});

  @override
  State<DownloadDefaultsDialog> createState() => _DownloadDefaultsDialogState();
}

class _DownloadDefaultsDialogState extends State<DownloadDefaultsDialog>
    with _DownloadOptions<DownloadDefaultsDialog> {
  @override
  bool get global => true;
  bool saving = false, folderMissing = false, saveFailed = false;

  Future<void> save() async {
    if (saving || loading) return;
    final path = folder.text.trim();
    if (!loadFailed &&
        path == initial.directory &&
        segments == initial.segments &&
        proxy == initial.proxy) {
      Navigator.pop(context);
      return;
    }
    setState(() {
      saving = true;
      folderMissing = saveFailed = false;
    });
    try {
      if (path.isNotEmpty &&
          (!RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(path) ||
              path.length >= 260 ||
              !await Directory(path).exists())) {
        if (mounted) {
          setState(() {
            saving = false;
            folderMissing = true;
          });
        }
        return;
      }
      if (!mounted) return;
      await store!.save(
        DownloadDefaults(directory: path, segments: segments, proxy: proxy),
      );
      if (mounted) Navigator.pop(context);
    } on Object {
      if (mounted) {
        setState(() {
          saving = false;
          saveFailed = true;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final error = theme.colorScheme.error;
    return PopScope(
      canPop: !saving,
      child: AlertDialog(
        scrollable: true,
        title: Text(l.defaultDownloads),
        content: SizedBox(
          width: 410,
          child: loading
              ? const LinearProgressIndicator()
              : AbsorbPointer(
                  absorbing: saving,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        loadFailed ? l.defaultResetNotice : l.defaultScope,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          height: 1.5,
                          color: loadFailed ? error : null,
                        ),
                      ),
                      const SizedBox(height: 22),
                      folderInput(
                        error: folderMissing ? l.defaultFolderMissing : null,
                      ),
                      const SizedBox(height: 20),
                      concurrency(),
                      const SizedBox(height: 20),
                      proxyInput(),
                      if (saveFailed)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(
                            l.defaultSaveFailed,
                            style: TextStyle(color: error),
                          ),
                        ),
                    ],
                  ),
                ),
        ),
        actions: [
          TextButton(
            onPressed: saving ? null : () => Navigator.pop(context),
            child: Text(l.dialogCancel),
          ),
          FilledButton(
            key: const Key('save-defaults'),
            onPressed: loading || saving ? null : save,
            child: Text(l.defaultSave),
          ),
        ],
      ),
    );
  }
}

class _ProxyDialog extends StatefulWidget {
  const _ProxyDialog({required this.initial, required this.global});
  final bool global;
  final Socks5Proxy? initial;

  @override
  State<_ProxyDialog> createState() => _ProxyDialogState();
}

class _ProxyDialogState extends State<_ProxyDialog> {
  final form = GlobalKey<FormState>();
  late bool custom = widget.initial != null;
  ProxyTest? testing;
  ProxyResult? result;

  late final host = TextEditingController(text: widget.initial?.host);
  late final port = TextEditingController(
    text: widget.initial?.port.toString(),
  );
  late final username = TextEditingController(text: widget.initial?.username);
  late final password = TextEditingController(text: widget.initial?.password);

  @override
  void dispose() {
    testing?.cancel();
    for (final c in [host, port, username, password]) {
      c.dispose();
    }
    super.dispose();
  }

  String? parseHost(String input) {
    final value = input.trim();
    if (value.isEmpty || value.length > 253) return null;
    if (value.contains(':')) {
      final ip = value.startsWith('[') && value.endsWith(']')
          ? value.substring(1, value.length - 1)
          : value;
      if (ip.contains('%') || InternetAddress.tryParse(ip) == null) return null;
      return ip;
    }
    if (RegExp(r'^[0-9.]+$').hasMatch(value)) {
      return InternetAddress.tryParse(value)?.address;
    }
    final label = RegExp(r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$');
    return value.split('.').every(label.hasMatch) ? value : null;
  }

  String? validateCredential(String? value) {
    final l10n = context.l10n;
    final text = value ?? '';
    if (text.isEmpty &&
        (username.text.isNotEmpty || password.text.isNotEmpty)) {
      return l10n.dialogCredentialsRequired;
    }
    if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(text)) {
      return l10n.dialogControlCharacters;
    }
    if (utf8.encode(text).length > 255) return l10n.dialogCredentialLength;
    return null;
  }

  Socks5Proxy get values => Socks5Proxy(
    host: parseHost(host.text)!,
    port: int.parse(port.text.trim()),
    username: username.text,
    password: password.text,
  );

  void submit() {
    if (custom && !form.currentState!.validate()) return;
    Navigator.pop(context, (proxy: custom ? values : null));
  }

  // A different proxy must never receive a saved password meant for its
  // predecessor. Let the user enter credentials for the new endpoint.
  void endpointChanged(String _) {
    final initial = widget.initial;
    if (initial != null &&
        initial.password.isNotEmpty &&
        password.text == initial.password &&
        (parseHost(host.text) != initial.host ||
            int.tryParse(port.text.trim()) != initial.port)) {
      if (username.text == initial.username) username.clear();
      password.clear();
    }
  }

  void clearTest() {
    if (testing == null && result == null) return;
    testing?.cancel();
    setState(() {
      testing = null;
      result = null;
    });
  }

  Future<void> test() async {
    if (!form.currentState!.validate() || testing != null) return;
    final probe = ProxyTest();
    setState(() {
      testing = probe;
      result = null;
    });
    final status = await probe.run(values);
    if (mounted && testing == probe) {
      setState(() {
        testing = null;
        result = status;
      });
    }
  }

  String status(AppLocalizations l) => switch (result!) {
    ProxyResult.connected => l.socksConnected,
    ProxyResult.authenticated => l.socksAuthenticated,
    ProxyResult.unavailable => l.socksUnavailable,
    ProxyResult.rejected => l.socksRejected,
    ProxyResult.method => l.socksMethod,
    ProxyResult.timeout => l.socksTimeout,
  };

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return AlertDialog(
      scrollable: true,
      title: Text(l10n.dialogProxy),
      content: SizedBox(
        width: 410,
        child: Form(
          key: form,
          onChanged: clearTest,
          autovalidateMode: AutovalidateMode.onUserInteractionIfError,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SegmentedButton<bool>(
                expandedInsets: EdgeInsets.zero,
                showSelectedIcon: false,
                segments: [
                  ButtonSegment(value: false, label: Text(l10n.dialogSystem)),
                  const ButtonSegment(value: true, label: Text('SOCKS5')),
                ],
                selected: {custom},
                onSelectionChanged: (s) {
                  clearTest();
                  setState(() => custom = s.single);
                },
              ),
              const SizedBox(height: 18),
              if (!custom)
                Text(
                  l10n.dialogSystemHelp,
                  style: theme.textTheme.bodyMedium?.copyWith(height: 1.6),
                )
              else ...[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: TextFormField(
                        key: const Key('proxy-host'),
                        controller: host,
                        onChanged: endpointChanged,
                        autocorrect: false,
                        keyboardType: TextInputType.url,
                        textInputAction: TextInputAction.next,
                        decoration: InputDecoration(
                          labelText: l10n.dialogServer,
                          hintText: '127.0.0.1',
                          errorMaxLines: 3,
                        ),
                        validator: (s) => parseHost(s ?? '') == null
                            ? l10n.dialogServerInvalid
                            : null,
                      ),
                    ),
                    const SizedBox(width: 14),
                    SizedBox(
                      width: 116,
                      child: TextFormField(
                        key: const Key('proxy-port'),
                        controller: port,
                        onChanged: endpointChanged,
                        keyboardType: TextInputType.number,
                        textInputAction: TextInputAction.next,
                        decoration: InputDecoration(
                          labelText: l10n.dialogPort,
                          errorMaxLines: 2,
                          hintText: '1080',
                        ),
                        validator: (s) {
                          final v = s?.trim() ?? '';
                          if (!RegExp(r'^\d{1,5}$').hasMatch(v) ||
                              int.parse(v) < 1 ||
                              int.parse(v) > 65535) {
                            return l10n.dialogPortInvalid;
                          }
                          return null;
                        },
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                TextFormField(
                  key: const Key('proxy-username'),
                  controller: username,
                  autocorrect: false,
                  enableSuggestions: false,
                  textInputAction: TextInputAction.next,
                  decoration: InputDecoration(
                    labelText: l10n.dialogUsername,
                    errorMaxLines: 2,
                    prefixIcon: const Icon(Icons.person_outline_rounded),
                  ),
                  validator: validateCredential,
                ),
                const SizedBox(height: 18),
                TextFormField(
                  key: const Key('proxy-password'),
                  controller: password,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  enableIMEPersonalizedLearning: false,
                  decoration: InputDecoration(
                    labelText: l10n.dialogPassword,
                    errorMaxLines: 2,
                    prefixIcon: const Icon(Icons.lock_outline_rounded),
                  ),
                  validator: validateCredential,
                  onFieldSubmitted: (_) => submit(),
                ),
                const SizedBox(height: 16),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.info_outline_rounded,
                      size: 18,
                      color: colors.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        widget.global
                            ? l10n.defaultProxyWarning
                            : l10n.dialogProxyWarning,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                          height: 1.6,
                        ),
                      ),
                    ),
                  ],
                ),
                if (result != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      status(l10n),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color:
                            result == ProxyResult.connected ||
                                result == ProxyResult.authenticated
                            ? colors.tertiary
                            : colors.error,
                      ),
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (custom)
          TextButton.icon(
            key: const Key('test-proxy'),
            onPressed: testing == null ? test : null,
            icon: const Icon(Icons.network_check_rounded, size: 18),
            label: Text(testing == null ? l10n.testSocks : l10n.testingSocks),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.dialogCancel),
        ),
        FilledButton(onPressed: submit, child: Text(l10n.dialogApply)),
      ],
    );
  }
}

class _SegmentProgress extends StatelessWidget {
  const _SegmentProgress(this.task);
  final DownloadTask task;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final c = theme.colorScheme;
    final written = theme.progressIndicatorTheme.color ?? c.primary;
    final remaining = c.surfaceContainerHighest;
    final bytes = task.ranges.fold<int>(
      0,
      (total, r) => total + r.done - r.start,
    );
    final percent = '${(100 * bytes / task.size).floor()}%';
    Widget legend(Color color, String name) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.circle, size: 10, color: color),
        const SizedBox(width: 5),
        Text(
          name,
          style: theme.textTheme.labelSmall?.copyWith(
            color: c.onSurfaceVariant,
          ),
        ),
      ],
    );
    return Semantics(
      label: l.partsHeading,
      value: '$percent ${l.partsSaved}',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    l.partsHeading,
                    style: theme.textTheme.labelLarge,
                  ),
                ),
                Text(
                  percent,
                  style: theme.textTheme.labelLarge?.copyWith(color: c.primary),
                ),
              ],
            ),
            const SizedBox(height: 8),
            RepaintBoundary(
              child: CustomPaint(
                key: const Key('segmentProgress'),
                size: const Size(0, 14),
                painter: _RangePainter(
                  task.ranges,
                  task.size,
                  written,
                  remaining,
                  c.surfaceContainerHigh,
                ),
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 14,
              children: [
                legend(written, l.partsSaved),
                legend(remaining, l.partsPending),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// Preserve byte positions even when a late split creates a tiny interval.
// Draw the map in one pass instead of making a widget per range.
class _RangePainter extends CustomPainter {
  const _RangePainter(
    this.ranges,
    this.bytes,
    this.written,
    this.waiting,
    this.edge,
  );
  final List<DownloadRange> ranges;
  final int bytes;
  final Color written, waiting, edge;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    final scale = size.width / bytes;
    canvas.save();
    canvas.clipRRect(
      RRect.fromRectAndRadius(bounds, Radius.circular(size.height / 2)),
    );
    final ink = Paint()..color = waiting;
    canvas.drawRect(bounds, ink);
    ink.color = written;
    for (final part in ranges) {
      canvas.drawRect(
        Rect.fromLTRB(part.start * scale, 0, part.done * scale, size.height),
        ink,
      );
    }
    ink.color = edge;
    for (final part in ranges) {
      final x = part.start * scale;
      if (x > 3 && (part.end - part.start) * scale > 6) {
        canvas.drawRect(Rect.fromLTRB(x - 1, 0, x + 1, size.height), ink);
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_RangePainter old) =>
      old.ranges != ranges ||
      old.bytes != bytes ||
      old.written != written ||
      old.waiting != waiting ||
      old.edge != edge;
}

class TaskDetails extends StatefulWidget {
  const TaskDetails({
    super.key,
    required this.task,
    required this.source,
    this.relinking = false,
  });
  final DownloadTask task;
  final ValueNotifier<QueueSnapshot> source;
  final bool relinking;
  @override
  State<TaskDetails> createState() => _TaskDetailsState();
}

class _TaskDetailsState extends State<TaskDetails> {
  late int baseRate = widget.task.limit ~/ 1024;
  late final rate = TextEditingController(text: baseRate.toString());
  final form = GlobalKey<FormState>();

  @override
  void initState() {
    super.initState();
    widget.source.addListener(_syncRate);
    _syncRate();
  }

  // Only the response for this focused ID is authoritative. Running a new
  // search or paging can remove the row without removing the download.
  DownloadTask? _focused(QueueSnapshot queue) {
    final task = queue.focus;
    return queue.failure == null && task?.id == widget.task.id ? task : null;
  }

  void _syncRate() {
    final task = _focused(widget.source.value);
    if (task == null || task.isEnded) return;
    final current = task.limit ~/ 1024;
    if (current == baseRate) return;
    if (rate.text == baseRate.toString() || rate.text == current.toString()) {
      baseRate = current;
      rate.text = current.toString();
    }
  }

  void _save() {
    final task = _focused(widget.source.value);
    if (task == null ||
        task.isEnded ||
        task.limit ~/ 1024 != baseRate ||
        form.currentState?.validate() != true) {
      return;
    }
    Navigator.pop(context, [
      'limit',
      task.id,
      rate.text.trim().isEmpty ? '0' : rate.text.trim(),
      '--if-rate',
      baseRate.toString(),
    ]);
  }

  @override
  void dispose() {
    widget.source.removeListener(_syncRate);
    rate.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<QueueSnapshot>(
    valueListenable: widget.source,
    builder: (context, queue, child) {
      final l10n = context.l10n;
      final t = _focused(queue);
      if (t == null) {
        final message = queue.failure != null
            ? queue.localizedError(l10n)
            : queue.focusId == widget.task.id
            ? l10n.detailsRemoved
            : l10n.detailsLoading;
        return AlertDialog(
          title: Text(l10n.dialogDetails),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l10n.dialogClose),
            ),
          ],
        );
      }
      final current = t.limit ~/ 1024;
      final conflict = current != baseRate;
      final c = Theme.of(context).colorScheme;
      final error = t.localizedError(l10n);
      Widget field(String name, String data) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 138,
              child: Padding(
                padding: const EdgeInsets.only(right: 12),
                child: Text(name, style: TextStyle(color: c.onSurfaceVariant)),
              ),
            ),
            Expanded(
              child: SelectableText(
                data,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ),
          ],
        ),
      );
      return AlertDialog(
        title: Text(l10n.dialogDetails),
        scrollable: true,
        content: SizedBox(
          width: 504,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SelectableText(
                t.name,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              field(
                l10n.dialogStatus,
                '${t.localizedStatus(l10n)}  ·  ${formatBytes(t.done, l10n)} / ${formatBytes(t.size, l10n)}',
              ),
              if (t.verifying) ...[
                field(
                  l10n.verificationLabel,
                  '${formatBytes(t.checked, l10n)} / ${formatBytes(t.checkTotal, l10n)}',
                ),
                LinearProgressIndicator(value: t.verificationProgress),
                const SizedBox(height: 8),
                Text(l10n.verificationHint),
              ],
              if (t.ranges.isNotEmpty && t.size > 0) _SegmentProgress(t),
              field(l10n.dialogSource, t.host),
              field(
                l10n.dialogProxy,
                t.proxy == 'socks5' ? 'SOCKS5' : l10n.dialogSystem,
              ),
              field(l10n.dialogLocation, t.path),
              field(
                l10n.dialogResume,
                t.resumable ? l10n.dialogSupported : l10n.dialogUnconfirmed,
              ),
              const Divider(height: 22),
              field(
                l10n.dialogMaxRequests,
                l10n.dialogParallelLimits(t.requested, t.segments),
              ),
              field(
                l10n.dialogConcurrency,
                l10n.dialogParallelStats(t.inFlight, t.target, t.peak),
              ),
              field(
                l10n.dialogSegments,
                l10n.dialogSegmentStats(t.requests, t.splits, t.backoffs),
              ),
              if (error.isNotEmpty)
                Text(error, style: TextStyle(color: c.error)),
              if (widget.relinking && !t.isEnded) Text(l10n.replaceLimited),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                children: [
                  TextButton.icon(
                    onPressed: () => openFolder(context, t.path),
                    icon: const Icon(Icons.folder_open_rounded),
                    label: Text(l10n.dialogOpenFolder),
                  ),
                  if (t.canRepublish && !widget.relinking)
                    TextButton.icon(
                      onPressed: () => Navigator.pop(context, ['resume', t.id]),
                      icon: const Icon(Icons.save_alt_rounded),
                      label: Text(l10n.rowRepublish),
                    ),
                  if (t.canReplaceLink && !widget.relinking)
                    TextButton.icon(
                      onPressed: () => Navigator.pop(context, ['relink', t.id]),
                      icon: const Icon(Icons.link_rounded),
                      label: Text(l10n.rowReplaceLink),
                    ),
                  if (!widget.relinking &&
                      (t.state == 'paused' || t.state == 'failed'))
                    TextButton(
                      onPressed: () => Navigator.pop(context, ['retry', t.id]),
                      child: Text(l10n.dialogRetry),
                    ),
                  if (!t.isEnded)
                    TextButton(
                      onPressed: () => Navigator.pop(context, ['cancel', t.id]),
                      child: Text(
                        l10n.dialogCancelDownload,
                        style: TextStyle(color: c.error),
                      ),
                    ),
                ],
              ),
              if (!t.isEnded) ...[
                const SizedBox(height: 14),
                Form(
                  key: form,
                  child: TextFormField(
                    key: const Key('detailsRate'),
                    controller: rate,
                    validator: (text) => validateRate(text, l10n),
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      labelText: l10n.dialogRate,
                      helperText: l10n.dialogUnlimited,
                      errorMaxLines: 2,
                    ),
                  ),
                ),
                if (conflict) ...[
                  Text(
                    l10n.rateConflict(current),
                    style: TextStyle(color: c.error),
                  ),
                  Wrap(
                    children: [
                      TextButton(
                        onPressed: () => setState(() {
                          baseRate = current;
                          rate.text = current.toString();
                        }),
                        child: Text(l10n.rateReload),
                      ),
                      TextButton(
                        onPressed: () => setState(() => baseRate = current),
                        child: Text(l10n.rateKeep),
                      ),
                    ],
                  ),
                ],
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.dialogClose),
          ),
          if (!t.isEnded)
            FilledButton(
              onPressed: conflict ? null : _save,
              child: Text(l10n.dialogSaveRate),
            ),
        ],
      );
    },
  );
}

class IntegrationDialog extends StatefulWidget {
  const IntegrationDialog({super.key, required this.queue});
  final QueueSnapshot queue;
  @override
  State<IntegrationDialog> createState() => _IntegrationDialogState();
}

class _IntegrationDialogState extends State<IntegrationDialog> {
  late final states = [widget.queue.chrome, widget.queue.edge];
  bool busy = false;
  String error = '';
  Future<void> toggle(int index, bool value) async {
    final l10n = context.l10n;
    setState(() {
      busy = true;
      error = '';
    });
    try {
      final result = await windows.invokeMethod<String>('setBrowserHost', {
        'edge': index == 1,
        'enable': value,
      });
      if (!mounted) return;
      if (result == '') {
        states[index] = value;
      } else {
        error = result ?? l10n.dialogBrowserUpdateError;
      }
    } on PlatformException catch (e) {
      error = e.message ?? l10n.dialogBrowserSettingsError;
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(l10n.dialogBrowserTitle),
      scrollable: true,
      content: SizedBox(
        width: 430,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(l10n.dialogBrowserHelp),
            const SizedBox(height: 16),
            for (final i in [0, 1])
              SwitchListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                title: Text(i == 0 ? 'Google Chrome' : 'Microsoft Edge'),
                subtitle: Text(
                  states[i] ? l10n.dialogRegistered : l10n.dialogNotRegistered,
                ),
                value: states[i],
                onChanged: busy ? null : (v) => toggle(i, v),
              ),
            if (error.isNotEmpty)
              Text(error, style: TextStyle(color: theme.colorScheme.error)),
            const Divider(height: 30),
            Text(
              l10n.dialogIntegrationSetup,
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(l10n.dialogExtensionSetup),
            const SizedBox(height: 8),
            Text(l10n.dialogExtensionOptions),
          ],
        ),
      ),
      actions: [
        TextButton.icon(
          onPressed: () => openFolder(context),
          icon: const Icon(Icons.folder_open_rounded),
          label: Text(l10n.dialogExtensionFolder),
        ),
        FilledButton(
          onPressed: busy ? null : () => Navigator.pop(context),
          child: Text(l10n.dialogDone),
        ),
      ],
    );
  }
}
