import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'engine.dart';
import 'localization.dart';

class TransferRow extends StatelessWidget {
  const TransferRow({
    super.key,
    required this.task,
    required this.onCommand,
    required this.scanningId,
    this.relinking = false,
    this.actionPending = false,
  });
  final DownloadTask task;
  final ValueChanged<String> onCommand;
  final String? scanningId;
  final bool relinking;
  final bool actionPending;
  bool get scanning => scanningId == task.id;

  RoundedRectangleBorder _menuShape(BuildContext context) =>
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: Theme.of(context).colorScheme.outlineVariant),
      );

  List<PopupMenuEntry<String>> _recordActions(AppLocalizations l10n) {
    PopupMenuItem<String> action(
      String value,
      IconData icon,
      String label, {
      bool enabled = true,
    }) => PopupMenuItem(
      value: value,
      enabled: enabled,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 20),
          const SizedBox(width: 12),
          Flexible(child: Text(label)),
        ],
      ),
    );

    return [
      action('details', Icons.info_outline_rounded, l10n.rowDetails),
      action('folder', Icons.folder_open_outlined, l10n.rowOpenLocation),
      if (task.state == 'completed' && task.path.isNotEmpty)
        action(
          'scan',
          Icons.shield_outlined,
          scanning ? l10n.rowScanning : l10n.rowScan,
          enabled: scanningId == null,
        ),
      if (task.canClear)
        action('clear', Icons.playlist_remove_rounded, l10n.clearRecord),
    ];
  }

  Future<void> _showContextMenu(BuildContext context, Offset position) async {
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final selection = await showMenu<String>(
      context: context,
      shape: _menuShape(context),
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      position: RelativeRect.fromRect(
        overlay.globalToLocal(position) & Size.zero,
        Offset.zero & overlay.size,
      ),
      items: _recordActions(context.l10n),
    );
    if (context.mounted && selection != null) onCommand(selection);
  }

  IconData get glyph => switch (task.name.split('.').last.toLowerCase()) {
    'zip' || 'rar' || '7z' || 'tar' || 'gz' => Icons.folder_zip_outlined,
    'exe' || 'msi' || 'iso' => Icons.install_desktop_rounded,
    'mp4' || 'mov' || 'mkv' || 'webm' => Icons.movie_outlined,
    'mp3' || 'wav' || 'flac' => Icons.music_note_rounded,
    'png' || 'jpeg' || 'jpg' || 'gif' || 'webp' => Icons.image_outlined,
    'pdf' => Icons.picture_as_pdf_outlined,
    _ => Icons.description_outlined,
  };

  @override
  Widget build(BuildContext context) {
    final t = task;
    final l10n = context.l10n;
    final c = Theme.of(context).colorScheme;
    final narrow = MediaQuery.sizeOf(context).width < 720;
    final complete = t.state == 'completed';
    final failed = t.state == 'failed';
    final fraction = complete
        ? 1.0
        : t.size > 0
        ? (t.done / t.size).clamp(0.0, 1.0)
        : null;
    final tint = relinking
        ? c.primary
        : failed
        ? c.error
        : complete
        ? c.tertiary
        : t.isActive
        ? c.primary
        : c.onSurfaceVariant;
    final (icon, label) = switch (t.action) {
      'pause' => (Icons.pause_rounded, l10n.rowPause),
      'resume' when t.canRepublish => (
        Icons.save_alt_rounded,
        l10n.rowRepublish,
      ),
      'resume' => (Icons.play_arrow_rounded, l10n.rowResume),
      'retry' => (Icons.refresh_rounded, l10n.rowRetry),
      _ => (Icons.folder_open_outlined, l10n.rowOpenFolder),
    };
    final detail = [
      if (!complete && t.size > 0)
        '${formatBytes(t.done, l10n)} / ${formatBytes(t.size, l10n)}'
      else
        formatBytes(t.done, l10n),
      if (!narrow && t.host.isNotEmpty) t.host,
      if (t.state == 'running' && t.inFlight > 0)
        l10n.rowConnections(t.inFlight),
    ].join('   ·   ');
    final eta = !narrow && t.state == 'running' ? t.localizedEta(l10n) : '';
    final speed = relinking
        ? l10n.replaceWorking
        : t.state == 'running'
        ? '${formatBytes(t.speed, l10n)}/s${eta.isNotEmpty ? '   ·   ${l10n.rowRemaining(eta)}' : ''}'
        : scanning
        ? l10n.rowScanning
        : t.localizedStatus(l10n);
    final error = (failed || t.state == 'paused') && !relinking
        ? t.localizedError(l10n)
        : '';
    final indeterminate = t.state == 'probing' || t.state == 'running';
    return Material(
      color: c.surfaceContainerLow,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        // A disabled button otherwise lets rapid taps open the row's dialog.
        onTap: actionPending ? null : () => onCommand('details'),
        onSecondaryTapUp: complete || t.canClear
            ? (event) => _showContextMenu(context, event.globalPosition)
            : null,
        borderRadius: BorderRadius.circular(20),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            narrow ? 12 : 20,
            17,
            narrow ? 4 : 12,
            17,
          ),
          child: Row(
            children: [
              if (!narrow) ...[
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: tint.withValues(alpha: 0.11),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Icon(glyph, color: tint, size: 25),
                ),
                const SizedBox(width: 16),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            t.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (complete)
                          Icon(
                            scanning
                                ? Icons.shield_outlined
                                : Icons.check_circle_rounded,
                            size: 19,
                            color: tint,
                          )
                        else if (fraction != null)
                          Text(
                            '${(fraction * 100).floor()}%',
                            style: TextStyle(
                              color: tint,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                      ],
                    ),
                    if (!complete) ...[
                      const SizedBox(height: 11),
                      LinearProgressIndicator(
                        value: fraction ?? (indeterminate ? null : 0),
                        minHeight: 6,
                        borderRadius: BorderRadius.circular(6),
                        color: t.isActive ? null : tint,
                        backgroundColor: c.surfaceContainerHighest,
                      ),
                    ],
                    const SizedBox(height: 9),
                    DefaultTextStyle(
                      style: Theme.of(context).textTheme.bodySmall!
                          .copyWith(color: c.onSurfaceVariant),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              detail,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 8),
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: narrow ? 156 : 240,
                            ),
                            child: Tooltip(
                              message: t.verifying ? l10n.verificationHint : '',
                              child: Text(
                                speed,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: tint,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (error.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          error,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 13, color: c.error),
                        ),
                      ),
                  ],
                ),
              ),
              SizedBox(width: narrow ? 4 : 20),
              IconButton.filledTonal(
                tooltip: relinking ? l10n.replaceWorking : label,
                icon: Icon(
                  relinking ? Icons.hourglass_top_rounded : icon,
                  size: 21,
                ),
                onPressed: relinking || actionPending
                    ? null
                    : () => onCommand(t.action),
              ),
              PopupMenuButton<String>(
                tooltip: l10n.rowMore,
                shape: _menuShape(context),
                elevation: 0,
                clipBehavior: Clip.antiAlias,
                icon: const Icon(Icons.more_vert_rounded, size: 21),
                onSelected: onCommand,
                itemBuilder: (context) => complete
                    ? _recordActions(l10n)
                    : [
                        PopupMenuItem(
                          value: 'details',
                          child: Text(l10n.rowDetails),
                        ),
                        if (!t.isEnded)
                          PopupMenuItem(
                            value: 'limit',
                            child: Text(l10n.rowSpeedLimit),
                          ),
                        PopupMenuItem(
                          value: 'folder',
                          child: Text(l10n.rowOpenLocation),
                        ),
                        if (t.canReplaceLink && !relinking)
                          PopupMenuItem(
                            value: 'relink',
                            child: Text(l10n.rowReplaceLink),
                          ),
                        if (t.canClear)
                          PopupMenuItem(
                            value: 'clear',
                            child: Text(l10n.clearRecord),
                          ),
                        if (!relinking &&
                            (t.state == 'failed' || t.state == 'paused'))
                          PopupMenuItem(
                            value: 'retry',
                            child: Text(l10n.rowRetry),
                          ),
                        if (!t.isEnded)
                          PopupMenuItem(
                            value: 'cancel',
                            child: Text(
                              l10n.rowCancel,
                              style: TextStyle(color: c.error),
                            ),
                          ),
                      ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class EmptyQueue extends StatefulWidget {
  const EmptyQueue({
    super.key,
    required this.newTask,
    required this.searching,
    required this.filtered,
    required this.clear,
  });
  final void Function(String) newTask;
  final bool searching, filtered;
  final VoidCallback clear;
  @override
  State<EmptyQueue> createState() => _EmptyQueueState();
}

class _EmptyQueueState extends State<EmptyQueue> {
  final input = TextEditingController();
  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    final c = theme.colorScheme;
    final empty = !widget.searching && !widget.filtered;
    return LayoutBuilder(
      builder: (context, bounds) {
        final short = bounds.maxHeight < 350;
        return Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 470),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (empty && !short)
                    ExcludeSemantics(
                      child: CustomPaint(
                        size: const Size(254, 158),
                        painter: _Inbox(c.primaryContainer),
                      ),
                    )
                  else
                    Icon(
                      widget.searching
                          ? Icons.search_off_rounded
                          : Icons.inbox_outlined,
                      color: c.primary,
                      size: 46,
                    ),
                  SizedBox(height: short ? 14 : 24),
                  Text(
                    widget.searching
                        ? l10n.rowNoMatches
                        : widget.filtered
                        ? l10n.rowCategoryEmpty
                        : l10n.rowFirstDownload,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.headlineSmall!.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    widget.searching
                        ? l10n.rowSearchHint
                        : widget.filtered
                        ? l10n.rowCategoryHint
                        : l10n.rowFirstHint,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: c.onSurfaceVariant, height: 1.6),
                  ),
                  SizedBox(height: short ? 14 : 25),
                  if (empty)
                    TextField(
                      key: const Key('quick-link'),
                      controller: input,
                      keyboardType: TextInputType.url,
                      onSubmitted: widget.newTask,
                      decoration: InputDecoration(
                        hintText: l10n.rowPasteLink,
                        filled: true,
                        fillColor: c.surfaceContainer,
                        contentPadding: const EdgeInsets.symmetric(
                          vertical: 20,
                        ),
                        border: OutlineInputBorder(
                          borderSide: BorderSide.none,
                          borderRadius: BorderRadius.circular(32),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderSide: BorderSide.none,
                          borderRadius: BorderRadius.circular(32),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderSide: BorderSide(color: c.primary, width: 2),
                          borderRadius: BorderRadius.circular(32),
                        ),
                        prefixIcon: const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 17),
                          child: Icon(Icons.link_rounded),
                        ),
                        suffixIcon: Padding(
                          padding: const EdgeInsets.all(7),
                          child: IconButton.filled(
                            tooltip: l10n.rowDownloadOptions,
                            style: IconButton.styleFrom(
                              backgroundColor: c.primaryContainer,
                              foregroundColor: c.onPrimaryContainer,
                            ),
                            icon: const Icon(Icons.arrow_forward_rounded),
                            onPressed: () => widget.newTask(input.text),
                          ),
                        ),
                      ),
                    )
                  else
                    FilledButton.tonal(
                      style: FilledButton.styleFrom(
                        backgroundColor: c.secondaryContainer,
                        foregroundColor: c.onSecondaryContainer,
                      ),
                      onPressed: widget.clear,
                      child: Text(
                        widget.searching
                            ? l10n.rowClearSearch
                            : l10n.rowViewAll,
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

// A small vector illustration built from the same rounded shapes as the app mark.
class _Inbox extends CustomPainter {
  const _Inbox(this.accent);
  final Color accent;

  // Preserve the original amber illustration. Reuse its shading and relative
  // highlights while matching the hue and chroma of the active theme.
  Color paintColor(int value) {
    final source = Color(value);
    if (accent == const Color(0xffffb434) ||
        accent == const Color(0xffffc15c)) {
      return source;
    }
    final hsl = HSLColor.fromColor(source);
    final tone = HSLColor.fromColor(accent);
    return hsl
        .withHue((tone.hue + (hsl.hue - 34) * .42) % 360)
        .withSaturation(hsl.saturation * tone.saturation)
        .toColor();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final ink = Paint()..isAntiAlias = true;
    void path(Path p, int color) =>
        canvas.drawPath(p, ink..color = paintColor(color));
    void dot(double x, double y, double radius, int color) =>
        canvas.drawCircle(Offset(x, y), radius, ink..color = paintColor(color));
    void star(double x, double y, double r, int color) {
      final p = Path()
        ..moveTo(x, y - r)
        ..quadraticBezierTo(x + r * .12, y - r * .12, x + r, y)
        ..quadraticBezierTo(x + r * .12, y + r * .12, x, y + r)
        ..quadraticBezierTo(x - r * .12, y + r * .12, x - r, y)
        ..quadraticBezierTo(x - r * .12, y - r * .12, x, y - r);
      path(p, color);
    }

    void box(Rect r, double radius, int color) => canvas.drawRRect(
      RRect.fromRectAndRadius(r, Radius.circular(radius)),
      ink..color = paintColor(color),
    );
    canvas.drawOval(
      const Rect.fromLTWH(47, 133, 167, 18),
      ink..color = paintColor(0x24b16a12),
    );
    star(30, 68, 12, 0xffffac2d);
    star(226, 104, 8, 0xffffc659);
    dot(24, 116, 4, 0xffe87921);
    dot(215, 27, 4, 0xffffae4d);
    path(
      Path()
        ..moveTo(46, 94)
        ..lineTo(73, 61)
        ..quadraticBezierTo(77, 55, 86, 55)
        ..lineTo(169, 55)
        ..quadraticBezierTo(176, 55, 182, 64)
        ..lineTo(206, 94)
        ..lineTo(174, 121)
        ..lineTo(76, 121)
        ..close(),
      0xff9d470d,
    );
    canvas.save();
    canvas.translate(121, 68);
    canvas.rotate(-math.pi / 10);
    box(const Rect.fromLTWH(-52, -48, 88, 94), 12, 0xffffc375);
    canvas.restore();
    canvas.save();
    canvas.translate(130, 68);
    canvas.rotate(.1);
    box(const Rect.fromLTWH(-44, -56, 93, 107), 13, 0xfffff0d1);
    box(const Rect.fromLTWH(-28, -36, 53, 6), 3, 0xffdc923f);
    box(const Rect.fromLTWH(-28, -22, 39, 6), 3, 0xffefc58c);
    box(const Rect.fromLTWH(-28, -8, 56, 6), 3, 0xffefc58c);
    canvas.restore();
    path(
      Path()
        ..moveTo(44, 99)
        ..quadraticBezierTo(44, 89, 54, 89)
        ..lineTo(89, 89)
        ..cubicTo(104, 89, 98, 107, 115, 107)
        ..lineTo(137, 107)
        ..cubicTo(154, 107, 149, 89, 163, 89)
        ..lineTo(198, 89)
        ..quadraticBezierTo(208, 89, 208, 99)
        ..lineTo(205, 123)
        ..quadraticBezierTo(204, 143, 184, 143)
        ..lineTo(68, 143)
        ..quadraticBezierTo(48, 143, 47, 125)
        ..close(),
      0xffec8219,
    );
    box(const Rect.fromLTWH(108, 123, 36, 5), 3, 0xffffedd2);
    dot(177, 56, 33, 0xffffc343);
    canvas.drawPath(
      Path()
        ..moveTo(177, 39)
        ..lineTo(177, 70)
        ..moveTo(164, 58)
        ..lineTo(177, 71)
        ..lineTo(190, 58),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 6
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = paintColor(0xff432500),
    );
    star(62, 19, 7, 0xfff6b52d);
  }

  @override
  bool shouldRepaint(_Inbox oldDelegate) => oldDelegate.accent != accent;
}

// Fixed-size ring. Constant speed stops invalidating the meter once the
// chart is full. No timers or animations are needed to advance the line.
class SpeedHistory extends ChangeNotifier {
  static const capacity = 38;
  final _values = List.filled(capacity, 0);
  int _next = 0, _repeats = capacity;
  int operator [](int index) => _values[(_next + index) % capacity];
  int get latest => this[capacity - 1];

  void add(int value) {
    if (_repeats == capacity && latest == value) return;
    _repeats = latest == value ? _repeats + 1 : 1;
    _values[_next] = value;
    _next = (_next + 1) % capacity;
    notifyListeners();
  }

  void clear() {
    if (latest == 0 && _repeats == capacity) return;
    _values.fillRange(0, capacity, 0);
    _repeats = capacity;
    notifyListeners();
  }
}

class SpeedMeter extends StatelessWidget {
  const SpeedMeter({super.key, required this.history, required this.graph});
  final SpeedHistory history;
  final bool graph;
  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    final l = context.l10n;
    return RepaintBoundary(
      child: ListenableBuilder(
        listenable: history,
        child: Icon(Icons.south_rounded, size: 18, color: color),
        builder: (context, icon) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            icon!,
            const SizedBox(width: 6),
            Text(
              '${formatBytes(history.latest, l)}/s',
              style: TextStyle(
                color: color,
                fontWeight: FontWeight.w600,
                fontSize: 13,
              ),
            ),
            if (graph &&
                (history.latest != 0 ||
                    history._repeats < SpeedHistory.capacity))
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: CustomPaint(
                  painter: _SpeedGraph(history, color),
                  size: const Size(74, 20),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SpeedGraph extends CustomPainter {
  _SpeedGraph(this.history, this.color) : super(repaint: history);
  final SpeedHistory history;
  final Color color;
  @override
  bool shouldRepaint(_SpeedGraph old) =>
      old.history != history || old.color != color;
  @override
  void paint(Canvas canvas, Size size) {
    final peak = math.max(1, history._values.reduce(math.max));
    final path = Path()..moveTo(0, size.height);
    for (var i = 0; i < SpeedHistory.capacity; i++) {
      path.lineTo(
        (i + 1) * size.width / SpeedHistory.capacity,
        size.height * (1 - history[i] / peak),
      );
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = 1.6
        ..style = PaintingStyle.stroke,
    );
    path.lineTo(size.width, size.height);
    canvas.drawPath(path, Paint()..color = color.withValues(alpha: .12));
  }
}
