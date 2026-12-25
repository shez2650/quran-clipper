import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/ayah_timing.dart';
import '../core/models.dart';
import '../core/time_format.dart';
import '../services/timing_sheet_file.dart';

/// Saves the text of a timing sheet. Says where, or null if the user backed out.
typedef SaveSheet = Future<String?> Function(Project project, String text);

/// The timing sheet as it will be exported, to check and then copy or save.
class TimingSheetScreen extends StatefulWidget {
  const TimingSheetScreen({super.key, required this.project, required this.settings, this.save = saveTimingSheet});
  final Project project;

  /// Changed in place when another way of joining parts is chosen.
  final ExportSettings settings;
  final SaveSheet save;

  @override
  State<TimingSheetScreen> createState() => _TimingSheetScreenState();
}

class _TimingSheetScreenState extends State<TimingSheetScreen> {
  ExportSettings get s => widget.settings;
  bool _saving = false;

  double get _maxSeconds => s.join == JoinMode.gap ? 5 : 3;

  void _toast(String text) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: timingSheetText(widget.project, s)));
    if (mounted) _toast('Timing sheet copied');
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final where = await widget.save(widget.project, timingSheetText(widget.project, s));
      if (mounted && where != null) _toast('Saved: $where');
    } catch (e) {
      if (mounted) _toast('Could not save: ${e is PlatformException ? e.message ?? e.code : e}');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final sheet = buildTimingSheet(widget.project, s);
    final lines = sheet.toReview - sheet.damaged;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyC, control: true): _copy,
        const SingleActivator(LogicalKeyboardKey.keyC, meta: true): _copy,
        const SingleActivator(LogicalKeyboardKey.keyS, control: true): _save,
        const SingleActivator(LogicalKeyboardKey.keyS, meta: true): _save,
        const SingleActivator(LogicalKeyboardKey.escape): () => Navigator.of(context).maybePop(),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          appBar: AppBar(title: const Text('Timing sheet')),
          bottomNavigationBar: SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Flexible(
                    child: OutlinedButton.icon(
                      onPressed: _copy,
                      icon: const Icon(Icons.copy),
                      label: const Text('Copy'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: FilledButton.icon(
                      onPressed: _saving ? null : _save,
                      icon: const Icon(Icons.save_alt),
                      label: Text(_saving ? 'Saving…' : 'Save as text'),
                    ),
                  ),
                ],
              ),
            ),
          ),
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                children: [
                  Text(widget.project.title, style: t.textTheme.titleMedium),
                  Text('${formatTime(sheet.length)} long. Times are on the final timeline, in the order and with the '
                      'joins you export with.'),
                  const SizedBox(height: 16),
                  DropdownButtonFormField<JoinMode>(
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Between parts'),
                    initialValue: s.join,
                    items: [for (final j in JoinMode.values) DropdownMenuItem(value: j, child: Text(j.label))],
                    onChanged: (j) => setState(() {
                      s.join = j ?? s.join;
                      s.joinSeconds = min(s.joinSeconds, _maxSeconds);
                    }),
                  ),
                  if (s.join != JoinMode.hardCut)
                    Row(
                      children: [
                        Text('${s.joinSeconds.toStringAsFixed(1)} s'),
                        Expanded(
                          child: Slider(
                            min: 0.1,
                            max: _maxSeconds,
                            divisions: ((_maxSeconds - 0.1) * 10).round(),
                            value: s.joinSeconds.clamp(0.1, _maxSeconds).toDouble(),
                            onChanged: (v) => setState(() => s.joinSeconds = v),
                          ),
                        ),
                      ],
                    ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Icon(sheet.toReview == 0 ? Icons.check_circle_outline : Icons.flag_outlined, color: t.colorScheme.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          [
                            if (sheet.toReview == 0) 'Nothing left to review.',
                            if (lines > 0)
                              '$lines ${lines == 1 ? 'line' : 'lines'} to review. '
                                  'The notes below are exported with the sheet.',
                            if (sheet.damaged > 0) '${damagedNote(sheet.damaged)} See the screen before this one.',
                          ].join(' '),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  for (final row in sheet.rows) TimingRowTile(row: row),
                  if (sheet.unplaced.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Text('Not on the final timeline', style: t.textTheme.titleSmall),
                    for (final row in sheet.unplaced) TimingRowTile(row: row),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// "2:255 · 3rd time", "Blank" or "Not marked".
String describeRow(TimingRow row) => [
      row.reference,
      if (row.occurrence > 1) '${_ordinal(row.occurrence)} time',
      if (row.cue?.label case final label? when label.isNotEmpty) label,
    ].join(' · ');

String _ordinal(int n) {
  final suffix = switch (n % 100) {
    11 || 12 || 13 => 'th',
    _ => switch (n % 10) { 1 => 'st', 2 => 'nd', 3 => 'rd', _ => 'th' },
  };
  return '$n$suffix';
}

/// One line of the sheet: when, which reference, and what to review.
class TimingRowTile extends StatelessWidget {
  const TimingRowTile({super.key, required this.row, this.selected = false, this.onTap, this.onChecked});
  final TimingRow row;
  final bool selected;
  final VoidCallback? onTap;

  /// Accepts the cue as it is, now that its part is cut differently.
  final VoidCallback? onChecked;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final (start, end) = (row.start, row.end);
    final quiet = t.colorScheme.onSurfaceVariant;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 12),
      selected: selected,
      selectedTileColor: t.colorScheme.secondaryContainer,
      selectedColor: t.colorScheme.onSecondaryContainer,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      onTap: onTap,
      title: Text(
        describeRow(row),
        style: row.cue?.ref == null ? TextStyle(color: quiet, fontStyle: FontStyle.italic) : null,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            [
              if (start != null && end != null)
                '${formatTime(start, decimals: 2)} – ${formatTime(end, decimals: 2)}'
              else
                'At ${formatTime(row.sourceStart, decimals: 2)} in the recording',
              if (row.part case final part?) 'Part ${part + 1}',
            ].join(' · '),
            style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()]),
          ),
          for (final w in row.warnings)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.flag_outlined, size: 16, color: t.colorScheme.error),
                  const SizedBox(width: 6),
                  Expanded(child: Text(w.message, style: TextStyle(color: t.colorScheme.error))),
                ],
              ),
            ),
        ],
      ),
      trailing: onChecked == null ? null : TextButton(onPressed: onChecked, child: const Text("It's right")),
    );
  }
}
