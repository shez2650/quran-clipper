import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../core/ayah_timing.dart';
import '../core/models.dart';
import '../core/time_format.dart';
import '../services/storage.dart';
import '../services/timing_sheet_file.dart';
import 'project_saver.dart';
import 'save_problem.dart';
import 'shortcuts.dart';
import 'text_dialog.dart';
import 'timing_sheet_screen.dart';

/// What marking timings needs of the editor's player: its playhead, in
/// seconds of the recording, and playing parts back to back.
class TimingPlayer {
  const TimingPlayer({
    required this.position,
    required this.playing,
    required this.part,
    required this.play,
    required this.pause,
    required this.seek,
    required this.tick,
    this.problem,
  });

  final ValueListenable<double> position;
  final ValueListenable<bool> playing;

  /// Id of the part last started by [play].
  final ValueListenable<String?> part;
  final ValueChanged<List<Segment>> play;
  final VoidCallback pause;
  final ValueChanged<double> seek;

  /// Moves [position] on. Called every frame while playing.
  final VoidCallback tick;

  /// Why the recording can't be played, if it can't.
  final String? problem;
}

/// Marks which ayah is recited when, by tapping along. Only references are
/// kept, and only [Project.cues] is changed: never the parts or the audio.
///
/// The playhead always counts as being in the chosen part, so a tap is never
/// ambiguous even where parts overlap in the recording.
class AyahTimingScreen extends StatefulWidget {
  const AyahTimingScreen({
    super.key,
    required this.project,
    required this.player,
    required this.saver,
    this.partId,
    this.settings,
    this.saveSheet = saveTimingSheet,
  });

  /// Has at least one part.
  final Project project;
  final TimingPlayer player;
  final ProjectSaver saver;

  /// The part to start in, if the playhead is in it.
  final String? partId;

  /// How the export will join the parts. The export defaults when null.
  final ExportSettings? settings;
  final SaveSheet saveSheet;

  @override
  State<AyahTimingScreen> createState() => _AyahTimingScreenState();
}

class _AyahTimingScreenState extends State<AyahTimingScreen> with SingleTickerProviderStateMixin {
  Project get project => widget.project;
  TimingPlayer get _player => widget.player;
  List<Segment> get _parts => project.segments;

  late final ExportSettings _settings = widget.settings?.copy() ?? SettingsStore.instance.exportDefaults;
  late final Ticker _ticker;

  late int _index = _startingPart();
  String? _selectedId;

  final _undo = <_Marks>[];
  final _redo = <_Marks>[];

  Segment get _part => _parts[_index];

  /// The playhead, in the chosen part.
  double get _time => _inPart(_player.position.value);
  double _inPart(double t) => t.clamp(_part.start, _end).toDouble();
  double get _end => partEnd(project, _part);

  AyahCue? get _selected => project.cues.where((c) => c.id == _selectedId).firstOrNull;
  TimingSheet get _sheet => buildTimingSheet(project, _settings);

  int _startingPart() {
    final at = _player.position.value;
    bool here(Segment s) => at >= s.start && at < s.end;
    final given = _parts.indexWhere((s) => s.id == widget.partId);
    if (given >= 0 && here(_parts[given])) return given;
    final playhead = _parts.indexWhere(here);
    return playhead >= 0 ? playhead : max(0, given);
  }

  @override
  void initState() {
    super.initState();
    // As the export screen does: footage is cut on its own frame grid.
    if (_settings.video == VideoMode.original && !project.canUseFootage) _settings.video = VideoMode.stillImage;
    _ticker = createTicker((_) => _player.tick());
    FocusManager.instance.addEarlyKeyEventHandler(_onKey);
    _player.playing.addListener(_onPlaying);
    _player.part.addListener(_onPart);
    widget.saver.addListener(_rebuild);
    if (_player.playing.value) _ticker.start();
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_onKey);
    _player.playing.removeListener(_onPlaying);
    _player.part.removeListener(_onPart);
    widget.saver.removeListener(_rebuild);
    _ticker.dispose();
    super.dispose();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  void _onPlaying() {
    final playing = _player.playing.value;
    if (playing && !_ticker.isActive) _ticker.start();
    if (!playing && _ticker.isActive) _ticker.stop();
    _rebuild();
  }

  void _onPart() {
    final i = _parts.indexWhere((s) => s.id == _player.part.value);
    if (i >= 0 && mounted) setState(() => _index = i);
  }

  // ---- playback ----

  /// Plays from [time] in part [index], then the parts after it.
  void _playFrom(int index, double time) {
    // Not left to the player's notice, which only comes when it is a
    // different part from the one last played.
    setState(() => _index = index);
    final part = _parts[index];
    _player.play([
      Segment(id: part.id, start: time, end: part.end, label: part.label),
      ..._parts.skip(index + 1),
    ]);
  }

  void _toggle() {
    if (_player.problem != null) return;
    if (_player.playing.value) return _player.pause();
    if (_time < _end - minCueGap) return _playFrom(_index, _time);
    // At the end of a part: on to the next one, or this one again.
    final next = _index + 1 < _parts.length ? _index + 1 : _index;
    _playFrom(next, _parts[next].start);
  }

  /// Moves the playhead, and carries on playing if it was.
  void _go(int index, double time) {
    setState(() => _index = index);
    final at = _inPart(time);
    if (_player.playing.value) {
      _playFrom(index, at);
    } else {
      _player.seek(at);
    }
  }

  void _skip(double by) => _go(_index, _time + by);

  void _goToPart(int index) {
    if (index >= 0 && index < _parts.length) _go(index, _parts[index].start);
  }

  /// Plays the two seconds either side of the selected boundary.
  void _hear() {
    final cue = _selected;
    if (cue == null || _player.problem != null) return;
    final i = _parts.indexWhere((s) => s.id == cue.segmentId);
    if (i < 0) return _toast('The part this cue belongs to was deleted.');
    setState(() => _index = i);
    final at = _inPart(cue.sourceTime);
    final (start, end) = (max(_part.start, at - 2), min(_end, at + 2));
    _player.play([Segment(id: _part.id, start: start, end: end, label: _part.label)]);
  }

  // ---- editing ----

  /// The cues are replaced rather than changed, so their lists can be kept.
  _Marks get _marks => (cues: project.cues, damaged: project.damagedCues);

  void _remember() {
    _undo.add(_marks);
    if (_undo.length > 50) _undo.removeAt(0);
    _redo.clear();
  }

  void _changed() {
    setState(() {});
    widget.saver.changed();
  }

  void _swap(List<_Marks> from, List<_Marks> to) {
    if (from.isEmpty) return;
    to.add(_marks);
    final marks = from.removeLast();
    project
      ..cues = marks.cues
      ..damagedCues = marks.damaged;
    _changed();
  }

  void _undoLast() => _swap(_undo, _redo);
  void _redoLast() => _swap(_redo, _undo);

  void _replace(AyahCue cue) {
    _remember();
    project.cues = [for (final c in project.cues) c.id == cue.id ? cue : c];
    _changed();
  }

  /// Starts [ref], or a blank, at the playhead or at a [spot] noted earlier.
  void _record(AyahRef? ref, {String label = '', (Segment, double)? spot}) {
    final (part, at) = spot ?? (_part, _time);
    if (at > partEnd(project, part) - minCueGap) return _toast('This is the end of the part. Move back a little, or play on.');
    for (final c in cuesIn(project.cues, part.id)) {
      if ((c.sourceTime - at).abs() >= minCueGap) continue;
      setState(() => _selectedId = c.id);
      return _toast('A cue already starts here. Change that one, or play on a little.');
    }
    final cue = AyahCue.mark(part, at, ref, label: label);
    _remember();
    project.cues = [...project.cues, cue];
    _selectedId = cue.id;
    _changed();
  }

  void _next() {
    final last = _sheet.refBefore(_index, _time);
    last == null ? unawaited(_chooseReference()) : _record(last.next);
  }

  void _repeat() {
    final last = _sheet.refBefore(_index, _time);
    last == null ? unawaited(_chooseReference()) : _record(last);
  }

  void _blank() {
    if (_sheet.rowAt(_index, _time)?.cue?.isBlank ?? false) return _toast('It is already blank here.');
    _record(null);
  }

  /// Starts any reference where the playhead was when asked, however long
  /// typing it takes.
  Future<void> _chooseReference() async {
    final spot = (_part, _time);
    final last = _sheet.refBefore(_index, _time);
    final answer = await showDialog<_Reference>(
      context: context,
      builder: (_) => _ReferenceDialog(
        title: last == null ? 'Starting reference' : 'Choose a reference',
        note: 'Starts at ${formatTime(_time, decimals: 2)} in part ${_index + 1}',
        ref: last?.next,
      ),
    );
    if (answer != null && mounted) _record(answer.ref, label: answer.label, spot: spot);
  }

  Future<void> _changeReference(AyahCue cue) async {
    final answer = await showDialog<_Reference>(
      context: context,
      builder: (_) => _ReferenceDialog(
        title: 'Change the reference',
        note: 'Only this cue changes, not the ones after it',
        ref: cue.ref,
        label: cue.label,
        canBlank: true,
      ),
    );
    final now = project.cues.where((c) => c.id == cue.id).firstOrNull;
    if (answer != null && mounted && now != null) _replace(now.withRef(answer.ref, label: answer.label));
  }

  /// Moves the boundary of [cue] alone. Goes no further than the cues next to
  /// it: when [time] is past one, stops there if [stop], or else says so.
  void _move(AyahCue cue, double time, {bool stop = false}) {
    final part = _parts.where((s) => s.id == cue.segmentId).firstOrNull;
    if (part == null) return _toast('The part this cue belongs to was deleted.');
    final range = cueRange(project, cue);
    if (range == null) return _toast('There is no room for it here. Move or delete the cue next to it first.');
    if (!stop && (time < range.min - 1e-6 || time > range.max + 1e-6)) {
      return _toast('It can go from ${formatTime(range.min, decimals: 2)} to ${formatTime(range.max, decimals: 2)}, '
          'between the cues next to it.');
    }
    final to = time.clamp(range.min, range.max).toDouble();
    if (to == cue.sourceTime) return;
    _replace(cue.placedIn(part, to));
    if (!_player.playing.value) _go(_parts.indexOf(part), to);
  }

  void _nudge(double by) {
    final cue = _selected;
    if (cue != null) _move(cue, cue.sourceTime + by, stop: true);
  }

  void _setToPlayhead() {
    final cue = _selected;
    if (cue == null) return;
    if (cue.segmentId != _part.id) return _toast('The playhead is in part ${_index + 1}, and this cue is not.');
    _move(cue, _time);
  }

  Future<void> _typeTime() async {
    final cue = _selected;
    if (cue == null) return;
    final time = await askForTime(
      context,
      title: 'Start time in the recording',
      time: cue.sourceTime,
      playhead: () => _time,
    );
    if (time != null && mounted && _selected?.id == cue.id) _move(_selected!, time);
  }

  /// Accepts what [cue] covers now that its part is cut differently.
  void _checked(AyahCue cue) {
    final part = _parts.where((s) => s.id == cue.segmentId).firstOrNull;
    if (part != null) _replace(cue.placedIn(part, cue.sourceTime));
  }

  /// The first other part that includes the time of [cue], for a cue that
  /// lost its own.
  int _otherPart(AyahCue cue) => _parts.indexWhere(
      (s) => s.id != cue.segmentId && cue.sourceTime >= s.start && cue.sourceTime <= partEnd(project, s) - minCueGap);

  void _moveToPart(AyahCue cue, int index) {
    final part = _parts[index];
    if (cuesIn(project.cues, part.id).any((c) => (c.sourceTime - cue.sourceTime).abs() < minCueGap)) {
      return _toast('Part ${index + 1} already has a cue there.');
    }
    _replace(cue.placedIn(part, cue.sourceTime));
  }

  void _delete() {
    final cue = _selected;
    if (cue == null) return;
    _remember();
    project.cues = [
      for (final c in project.cues)
        if (c.id != cue.id) c,
    ];
    _selectedId = null;
    _changed();
  }

  void _removeDamaged() {
    _remember();
    project.damagedCues = [];
    _changed();
  }

  void _select(TimingRow row) {
    setState(() => _selectedId = row.cue?.id);
    if (row.part case final part?) _go(part, row.sourceStart);
  }

  /// Steps to the cue before or after the selected one, in the final order.
  /// With none selected, starts from the playhead.
  void _step(int by) {
    final sheet = _sheet;
    final rows = [
      for (final r in sheet.all)
        if (r.cue != null) r,
    ];
    final selected = rows.indexWhere((r) => r.cue!.id == _selectedId);
    final int to;
    if (selected >= 0) {
      to = selected + by;
    } else {
      final heard = rows.lastIndexWhere((r) =>
          r.start != null && (r.part! < _index || (r.part == _index && r.sourceStart <= _time)));
      to = by < 0 ? heard : heard + 1;
    }
    if (to >= 0 && to < rows.length) _select(rows[to]);
  }

  Future<void> _openSheet() async {
    _player.pause();
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => TimingSheetScreen(project: project, settings: _settings, save: widget.saveSheet),
    ));
    _rebuild(); // The joins may have changed.
  }

  void _toast(String text) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  void _help() => showModalBottomSheet<void>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        builder: (_) => const _HelpSheet(),
      );

  // ---- UI ----

  /// Takes shortcuts before anything focused does, so Space never presses a
  /// button as well, nor an arrow or Page Down scroll the list.
  KeyEventResult _onKey(KeyEvent e) =>
      mounted && runShortcut(context, e, _shortcuts) ? KeyEventResult.handled : KeyEventResult.ignored;

  Map<SingleActivator, VoidCallback> get _shortcuts => {
        const SingleActivator(LogicalKeyboardKey.space): _toggle,
        const SingleActivator(LogicalKeyboardKey.keyN): _next,
        const SingleActivator(LogicalKeyboardKey.keyR): _repeat,
        const SingleActivator(LogicalKeyboardKey.keyB): _blank,
        const SingleActivator(LogicalKeyboardKey.keyS): _chooseReference,
        const SingleActivator(LogicalKeyboardKey.arrowUp): () => _step(-1),
        const SingleActivator(LogicalKeyboardKey.arrowDown): () => _step(1),
        const SingleActivator(LogicalKeyboardKey.bracketLeft): () => _nudge(-0.1),
        const SingleActivator(LogicalKeyboardKey.bracketRight): () => _nudge(0.1),
        const SingleActivator(LogicalKeyboardKey.keyM): _setToPlayhead,
        const SingleActivator(LogicalKeyboardKey.keyT): _typeTime,
        const SingleActivator(LogicalKeyboardKey.keyH): _hear,
        const SingleActivator(LogicalKeyboardKey.delete): _delete,
        const SingleActivator(LogicalKeyboardKey.backspace): _delete,
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _skip(-1),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => _skip(1),
        const SingleActivator(LogicalKeyboardKey.arrowLeft, shift: true): () => _skip(-5),
        const SingleActivator(LogicalKeyboardKey.arrowRight, shift: true): () => _skip(5),
        const SingleActivator(LogicalKeyboardKey.comma): () => _skip(-0.1),
        const SingleActivator(LogicalKeyboardKey.period): () => _skip(0.1),
        const SingleActivator(LogicalKeyboardKey.pageUp): () => _goToPart(_index - 1),
        const SingleActivator(LogicalKeyboardKey.pageDown): () => _goToPart(_index + 1),
        const SingleActivator(LogicalKeyboardKey.keyZ, meta: true): _undoLast,
        const SingleActivator(LogicalKeyboardKey.keyZ, control: true): _undoLast,
        const SingleActivator(LogicalKeyboardKey.keyZ, meta: true, shift: true): _redoLast,
        const SingleActivator(LogicalKeyboardKey.keyZ, control: true, shift: true): _redoLast,
        const SingleActivator(LogicalKeyboardKey.keyY, control: true): _redoLast,
        const SingleActivator(LogicalKeyboardKey.keyE, meta: true): _openSheet,
        const SingleActivator(LogicalKeyboardKey.keyE, control: true): _openSheet,
      };

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final wide = MediaQuery.sizeOf(context).width >= 900;
    final sheet = _sheet;
    final error = widget.saver.unsaved ? widget.saver.error : null;
    final controls = [
      if (error != null) SaveProblem(saver: widget.saver, error: error),
      if (_player.problem case final problem?)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(problem, style: TextStyle(color: t.colorScheme.error)),
        ),
      if (project.damagedCues.isNotEmpty) _damaged(t),
      if (_parts.length > 1) _partChips(),
      _now(t, sheet),
      _transport(),
    ];
    final list = _cueList(t, sheet);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Ayah timings', overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(tooltip: 'How to use', icon: const Icon(Icons.help_outline), onPressed: _help),
          IconButton(tooltip: 'Undo', icon: const Icon(Icons.undo), onPressed: _undo.isEmpty ? null : _undoLast),
          IconButton(tooltip: 'Redo', icon: const Icon(Icons.redo), onPressed: _redo.isEmpty ? null : _redoLast),
          Padding(
            padding: const EdgeInsets.only(left: 4, right: 8),
            child: FilledButton(onPressed: _openSheet, child: const Text('Sheet')),
          ),
        ],
      ),
      // Within reach of a thumb on a phone, however long the list is.
      bottomNavigationBar: wide
          ? null
          : Material(
              elevation: 3,
              child: SafeArea(
                child: Padding(padding: const EdgeInsets.fromLTRB(12, 8, 12, 8), child: _markButtons()),
              ),
            ),
      body: SafeArea(
        child: wide
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: ListView(
                      padding: const EdgeInsets.all(16),
                      children: [
                        ...controls,
                        const SizedBox(height: 12),
                        _markButtons(),
                        const SizedBox(height: 12),
                        _boundary(t, sheet),
                      ],
                    ),
                  ),
                  VerticalDivider(width: 1, color: t.colorScheme.outlineVariant),
                  SizedBox(
                    width: 420,
                    child: ListView(padding: const EdgeInsets.all(12), children: list),
                  ),
                ],
              )
            : ListView(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
                children: [...controls, _boundary(t, sheet), ...list],
              ),
      ),
    );
  }

  /// Saved timings that could not be read, shown as they were saved so they
  /// can be marked again.
  Widget _damaged(ThemeData t) => Card(
        color: t.colorScheme.errorContainer,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${damagedNote(project.damagedCues.length)} The rest are fine.',
                        style: TextStyle(color: t.colorScheme.onErrorContainer)),
                    Text(
                      project.damagedCues.map(jsonEncode).join('\n'),
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                      style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onErrorContainer),
                    ),
                  ],
                ),
              ),
              TextButton(onPressed: _removeDamaged, child: const Text('Remove')),
            ],
          ),
        ),
      );

  Widget _partChips() => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final (i, p) in _parts.indexed)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ChoiceChip(
                  label: Text(p.label.isEmpty ? 'Part ${i + 1}' : '${i + 1}. ${p.label}'),
                  selected: i == _index,
                  onSelected: (_) => _goToPart(i),
                ),
              ),
          ],
        ),
      );

  /// What the caption would refer to at the playhead.
  Widget _now(ThemeData t, TimingSheet sheet) => ValueListenableBuilder<double>(
        valueListenable: _player.position,
        builder: (context, _, _) {
          final row = sheet.rowAt(_index, _time);
          return Column(
            children: [
              const SizedBox(height: 8),
              Text(
                row == null ? 'Not marked' : describeRow(row),
                key: const ValueKey('now'),
                textAlign: TextAlign.center,
                style: t.textTheme.headlineMedium,
              ),
              Text(
                '${formatTime(_time)} in the recording · ${formatTime(sheet.finalTime(_index, _time))} when exported',
                textAlign: TextAlign.center,
                style: t.textTheme.bodySmall?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
              Slider(
                min: _part.start,
                max: _end,
                value: _time,
                semanticFormatterCallback: formatTime,
                onChanged: (v) => _go(_index, v),
              ),
            ],
          );
        },
      );

  Widget _transport() {
    final playing = _player.playing.value;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        IconButton(tooltip: 'Back 5s', icon: const Icon(Icons.replay_5), onPressed: () => _skip(-5)),
        IconButton(tooltip: 'Back 1s', icon: const Icon(Icons.keyboard_arrow_left), onPressed: () => _skip(-1)),
        IconButton.filled(
          iconSize: 30,
          tooltip: playing ? 'Pause (Space)' : 'Play (Space)',
          icon: Icon(playing ? Icons.pause : Icons.play_arrow),
          onPressed: _player.problem == null ? _toggle : null,
        ),
        IconButton(tooltip: 'Forward 1s', icon: const Icon(Icons.keyboard_arrow_right), onPressed: () => _skip(1)),
        IconButton(tooltip: 'Forward 5s', icon: const Icon(Icons.forward_5), onPressed: () => _skip(5)),
      ],
    );
  }

  Widget _markButtons() {
    final style = ButtonStyle(
      minimumSize: const WidgetStatePropertyAll(Size.fromHeight(48)),
      padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Expanded(
              flex: 2,
              child: FilledButton.icon(
                style: style,
                onPressed: _next,
                icon: const Icon(Icons.skip_next),
                label: const Text('Next ayah', maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.tonal(
                style: style,
                onPressed: _repeat,
                child: const Text('Repeat', maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              flex: 2,
              child: OutlinedButton(
                style: style,
                onPressed: _chooseReference,
                child: const Text('Choose reference', maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.tonal(
                style: style,
                onPressed: _blank,
                child: const Text('Blank', maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// The selected cue and its one boundary.
  Widget _boundary(ThemeData t, TimingSheet sheet) {
    final row = sheet.all.where((r) => r.cue != null && r.cue!.id == _selectedId).firstOrNull;
    final cue = row?.cue;
    final back = IconButton(
      tooltip: 'Previous cue (↑)',
      icon: const Icon(Icons.arrow_upward),
      onPressed: project.cues.isEmpty ? null : () => _step(-1),
    );
    final forward = IconButton(
      tooltip: 'Next cue (↓)',
      icon: const Icon(Icons.arrow_downward),
      onPressed: project.cues.isEmpty ? null : () => _step(1),
    );
    if (row == null || cue == null) {
      return Card(
        child: Row(children: [
          back,
          forward,
          const Expanded(child: Text('Go back to a cue to correct when it starts.')),
        ]),
      );
    }
    final hasPart = row.part != null;
    final placed = row.start != null;
    final other = placed ? -1 : _otherPart(cue);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 4, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                back,
                forward,
                const SizedBox(width: 4),
                Expanded(child: Text(describeRow(row), key: const ValueKey('selected'), style: t.textTheme.titleMedium)),
              ],
            ),
            Wrap(
              spacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                IconButton(
                  tooltip: '0.1s earlier ([)',
                  icon: const Icon(Icons.remove),
                  onPressed: hasPart ? () => _nudge(-0.1) : null,
                ),
                TextButton(
                  onPressed: hasPart ? _typeTime : null,
                  child: Text('Starts ${formatTime(cue.sourceTime, decimals: 2)}'),
                ),
                IconButton(
                  tooltip: '0.1s later (])',
                  icon: const Icon(Icons.add),
                  onPressed: hasPart ? () => _nudge(0.1) : null,
                ),
                TextButton(onPressed: hasPart ? _setToPlayhead : null, child: const Text('Set to playhead')),
                TextButton(
                  onPressed: hasPart && _player.problem == null ? _hear : null,
                  child: const Text('Hear it'),
                ),
                TextButton(onPressed: () => _changeReference(cue), child: const Text('Change reference')),
                if (other >= 0)
                  TextButton(onPressed: () => _moveToPart(cue, other), child: Text('Move to part ${other + 1}')),
                TextButton(onPressed: _delete, child: const Text('Delete')),
              ],
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _cueList(ThemeData t, TimingSheet sheet) {
    if (project.cues.isEmpty) {
      return [
        Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            'No timings yet.\nPress Choose reference where the first ayah begins, then play and press Next ayah as '
            'each one starts. Only references are kept, such as 2:255.',
            textAlign: TextAlign.center,
            style: t.textTheme.bodyMedium?.copyWith(color: t.colorScheme.onSurfaceVariant),
          ),
        ),
      ];
    }
    Widget tile(TimingRow row) {
      final cue = row.cue;
      return TimingRowTile(
        key: ValueKey(cue?.id ?? 'unmarked ${row.part}'),
        row: row,
        selected: cue != null && cue.id == _selectedId,
        onTap: () => _select(row),
        onChecked: cue != null && row.has(CueIssue.partChanged) ? () => _checked(cue) : null,
      );
    }

    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
        child: Text('On the final timeline', style: t.textTheme.titleSmall),
      ),
      for (final row in sheet.rows) tile(row),
      if (sheet.unplaced.isNotEmpty) ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 16, 12, 4),
          child: Text('Not on the final timeline', style: t.textTheme.titleSmall),
        ),
        for (final row in sheet.unplaced) tile(row),
      ],
    ];
  }
}

typedef _Marks = ({List<AyahCue> cues, List<Object?> damaged});

typedef _Reference = ({AyahRef? ref, String label});

/// Asks for a surah and ayah by number, with an optional note.
class _ReferenceDialog extends StatefulWidget {
  const _ReferenceDialog({required this.title, required this.note, this.ref, this.label = '', this.canBlank = false});
  final String title;
  final String note;
  final AyahRef? ref;
  final String label;
  final bool canBlank;

  @override
  State<_ReferenceDialog> createState() => _ReferenceDialogState();
}

class _ReferenceDialogState extends State<_ReferenceDialog> {
  late final _surah = TextEditingController(text: '${widget.ref?.surah ?? ''}');
  late final _ayah = TextEditingController(text: '${widget.ref?.ayah ?? ''}');
  late final _label = TextEditingController(text: widget.label);
  bool _wrong = false;

  @override
  void dispose() {
    _surah.dispose();
    _ayah.dispose();
    _label.dispose();
    super.dispose();
  }

  void _done() {
    final ref = AyahRef(int.tryParse(_surah.text) ?? 0, int.tryParse(_ayah.text) ?? 0);
    if (!ref.isValid) return setState(() => _wrong = true);
    Navigator.pop<_Reference>(context, (ref: ref, label: _label.text.trim()));
  }

  Widget _number(String name, TextEditingController text, {bool autofocus = false}) => Expanded(
        child: TextField(
          controller: text,
          autofocus: autofocus,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(3)],
          decoration: InputDecoration(labelText: name),
          onSubmitted: (_) => _done(),
        ),
      );

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        title: Text(widget.title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.note),
            const SizedBox(height: 16),
            Row(children: [
              _number('Surah', _surah, autofocus: true),
              const SizedBox(width: 12),
              _number('Ayah', _ayah),
            ]),
            if (_wrong)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'Enter a surah from 1 to ${AyahRef.surahs} and an ayah from 1.',
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            const SizedBox(height: 12),
            TextField(
              controller: _label,
              decoration: const InputDecoration(labelText: 'Note (optional)', hintText: 'e.g. second half'),
              onSubmitted: (_) => _done(),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          if (widget.canBlank)
            TextButton(
              onPressed: () => Navigator.pop<_Reference>(context, (ref: null, label: _label.text.trim())),
              child: const Text('Make blank'),
            ),
          FilledButton(onPressed: _done, child: const Text('Set')),
        ],
      );
}

class _HelpSheet extends StatelessWidget {
  const _HelpSheet();

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    Widget row(String k, String v) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(
            children: [
              SizedBox(width: 120, child: Text(k, style: t.textTheme.labelLarge)),
              Expanded(child: Text(v)),
            ],
          ),
        );
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('How to time ayahs', style: t.textTheme.titleLarge),
            const SizedBox(height: 8),
            const Text(
              '1. Where the first ayah begins, press Choose reference and enter its surah and ayah numbers.\n'
              '2. Play. As each ayah starts press Next ayah, or Repeat if the last one is recited again.\n'
              '3. Press Blank where the caption should be empty while the audio carries on.\n'
              '4. Tapped late? Go back to the cue and nudge it, type its time, or set it to the playhead. '
              'The other cues stay where they are.\n'
              '5. Open Sheet to check the times on the final timeline, then copy or save them.\n\n'
              'Next ayah only counts up: at the end of a surah, choose the next reference yourself. '
              'Timings never change your parts or the audio.',
            ),
            const SizedBox(height: 16),
            Text('Keyboard (computer)', style: t.textTheme.titleMedium),
            const SizedBox(height: 4),
            row('Space', 'Play / pause'),
            row('N', 'Next ayah'),
            row('R', 'Repeat'),
            row('B', 'Blank'),
            row('S', 'Choose a reference'),
            row('↑ / ↓', 'Previous / next cue'),
            row('[ / ]', 'Move the cue 0.1s earlier / later'),
            row('M', 'Move the cue to the playhead'),
            row('T', 'Type when the cue starts'),
            row('H', 'Hear the 2 seconds either side'),
            row('Delete', 'Delete the cue'),
            row('← / →', 'Back / forward 1s (Shift: 5s)'),
            row(', / .', 'Back / forward 0.1s'),
            row('Page Up / Down', 'Previous / next part'),
            row('Ctrl/⌘ Z', 'Undo (Shift: redo)'),
            row('Ctrl/⌘ E', 'Timing sheet'),
          ],
        ),
      ),
    );
  }
}
