import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../core/ayah_timing.dart';
import '../core/cancellation.dart';
import '../core/models.dart';
import '../core/render.dart' show tooShortForPart;
import '../core/time_format.dart';
import '../services/storage.dart';
import '../services/waveform.dart';
import 'ayah_timing_screen.dart';
import 'export_screen.dart';
import 'part_playback.dart';
import 'project_saver.dart';
import 'rename_dialog.dart';
import 'shortcuts.dart';
import 'text_dialog.dart';
import 'waveform_view.dart';

class MarkScreen extends StatefulWidget {
  const MarkScreen({
    super.key,
    required this.project,
    this.playback = true,
    this.player,
    this.video,
    this.waveform,
    this.save,
  });
  final Project project;

  /// Tests turn this off: playback needs the native media player.
  @visibleForTesting
  final bool playback;

  /// Used instead of the native media player (for tests).
  @visibleForTesting
  final Player? player;

  /// Shown as the recording's video (for tests).
  @visibleForTesting
  final Widget? video;

  /// Used instead of reading the waveform from the recording (for tests).
  @visibleForTesting
  final Waveform? waveform;

  /// Used instead of the project store (for tests).
  @visibleForTesting
  final Future<void> Function(Project project)? save;

  @override
  State<MarkScreen> createState() => _MarkScreenState();
}

class _MarkScreenState extends State<MarkScreen> with SingleTickerProviderStateMixin {
  Project get project => widget.project;

  /// Created on first use, so a screen that never plays (no recording, or a
  /// test) never starts the native player.
  Player? _playerInstance;
  Player get _player => _playerInstance ??=
      widget.player ?? Player(configuration: const PlayerConfiguration(title: 'Quran Clipper'));

  /// The player, when there's something it can play.
  Player? get _activePlayer => widget.playback && _playerError == null ? _player : null;
  VideoController? _video;
  final _waveKey = GlobalKey<WaveformViewState>();

  /// These move between layouts when the screen is rotated or resized, and
  /// keep their state (the place in the parts list, say) as they do.
  final _editorKey = GlobalKey(), _partsKey = GlobalKey(), _videoKey = GlobalKey();
  final _focus = FocusNode();

  Waveform? _waveform;
  String? _waveError;
  final _waveCancel = CancelHandle();

  /// Why the recording can't be played, if it can't.
  String? _playerError;

  /// A problem the player reported while playing (it may carry on).
  String? _playerNotice;

  final _partsScroll = ScrollController();

  /// The user's place in the parts list: the part at its top, and how much of
  /// that part's card (0 to 1) is above the top edge.
  ({String id, double above})? _place;

  /// The scroll offset [_place] was last put back at.
  double? _placedAt;

  final position = ValueNotifier<double>(0);
  final _playingNow = ValueNotifier<bool>(false);
  bool get _playing => _playingNow.value;

  /// The part last played, for the ayah timing screen.
  final _playingPart = ValueNotifier<String?>(null);
  double _rate = 1;
  late final Ticker _ticker;
  final _subs = <StreamSubscription<dynamic>>[];

  double? _pendingStart;
  String? _selectedId;
  bool _showVideo = true;

  /// Seeks, the playhead between position reports, and playing parts back
  /// to back (see [PartPlayback]).
  late final PartPlayback _playback = PartPlayback(
    seek: (t) async => _activePlayer?.seek(Duration(microseconds: (t * 1e6).round())),
    play: () => _activePlayer?.play(),
    pause: () => _activePlayer?.pause(),
    duration: () => _duration,
    onPart: (part) {
      if (!mounted) return;
      // Together: the player can reach the end of a part between two frames,
      // and nothing may see the new part with a playhead still in the old one.
      position.value = _playback.position;
      _playingPart.value = part.id;
      setState(() => _selectedId = part.id);
    },
    onStopped: () {
      if (!mounted) return;
      position.value = _playback.position;
      setState(() {});
    },
  );

  final _undo = <List<Segment>>[];
  final _redo = <List<Segment>>[];

  /// The "Part deleted" message, for as long as its Undo may be used: until
  /// the parts change again or this screen is left.
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _deletedMessage;

  late final _saver = ProjectSaver(() => (widget.save ?? ProjectStore.instance.save)(project));
  late final AppLifecycleListener _lifecycle;

  /// Waiting for the latest edits to be saved before leaving or exporting.
  bool _leaving = false;
  bool _askingToQuit = false;

  double get _duration => project.duration > 0 ? project.duration : 1;

  @override
  void initState() {
    super.initState();
    // Only ticks while playing: nothing wakes up 60+ times a second when paused.
    _ticker = createTicker(_onTick);
    HardwareKeyboard.instance.addHandler(_onKey);
    _saver.addListener(_onSaver);
    _lifecycle = AppLifecycleListener(
      // The system may close an app that isn't in front without warning.
      onStateChange: (state) {
        if (state != AppLifecycleState.resumed) unawaited(_saver.flush());
      },
      onExitRequested: _onExitRequested,
    );
    if (widget.playback) _initPlayer();
    final given = widget.waveform;
    if (given != null) {
      _waveform = given;
    } else {
      _initWaveform();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The screen was turned or resized, or the text size changed. The cards may
    // be about to change height, but are still laid out as they were.
    _notePlace();
    WidgetsBinding.instance.addPostFrameCallback((_) => _returnToPlace());
  }

  Future<void> _initPlayer() async {
    if (!File(project.audioPath).existsSync()) {
      // Still in initState, before the first build.
      _playerError = 'The recording is no longer at ${project.audioPath}. '
          'Open the file again to make a new project.';
      return;
    }
    final hasVideo = project.videoPath != null && File(project.videoPath!).existsSync();
    if (hasVideo) _video = VideoController(_player);
    try {
      final native = _player.platform as dynamic;
      await native.setProperty('hr-seek', 'yes');
      await native.setProperty('keep-open', 'yes');
    } catch (_) {}
    if (!mounted) return;

    _subs.add(
      _player.stream.position.listen((d) {
        _playback.onPosition(d.inMicroseconds / 1e6);
        if (!_playing) position.value = _playback.position;
      }),
    );
    _subs.add(
      _player.stream.playing.listen((p) {
        _playback.onPlaying(p);
        if (p && !_ticker.isActive) _ticker.start();
        if (!p && _ticker.isActive) _ticker.stop();
        if (mounted) setState(() => _playingNow.value = p);
      }),
    );
    _subs.add(
      _player.stream.error.listen((e) {
        if (mounted && e.trim().isNotEmpty) setState(() => _playerNotice = 'Playback problem: $e');
      }),
    );
    _subs.add(
      _player.stream.duration.listen((d) {
        final s = d.inMicroseconds / 1e6;
        if (s > 0 && project.duration <= 0) {
          project.duration = s;
          _changed();
        }
      }),
    );
    _subs.add(
      _player.stream.completed.listen((done) {
        if (done) _playback.onCompleted();
      }),
    );

    try {
      if (hasVideo && project.videoPath != project.audioPath) {
        await _player.open(Media(project.videoPath!), play: false);
        if (!mounted) return;
        await _player.setAudioTrack(AudioTrack.uri(project.audioPath));
      } else {
        await _player.open(Media(hasVideo ? project.videoPath! : project.audioPath), play: false);
      }
    } catch (e) {
      if (mounted) setState(() => _playerError = 'Could not play this recording: $e');
      return;
    }
    if (mounted) setState(() {});
  }

  Future<void> _initWaveform() async {
    try {
      final dir = await ProjectStore.instance.createDir(project.id);
      if (!mounted) return;
      final wf = await loadWaveform(project.audioPath, dir, cancel: _waveCancel);
      if (mounted) setState(() => _waveform = wf);
    } on CancelledException {
      // Left the screen.
    } catch (e) {
      if (mounted) setState(() => _waveError = e.toString());
    }
  }

  void _onTick(Duration _) {
    if (!_playing) return;
    position.value = _playback.tick();
  }

  @override
  void dispose() {
    _deletedMessage = null;
    _lifecycle.dispose();
    _saver.removeListener(_onSaver);
    // Not disposed: it may still be saving.
    unawaited(_saver.flush());
    _waveCancel.cancel();
    HardwareKeyboard.instance.removeHandler(_onKey);
    for (final s in _subs) {
      s.cancel();
    }
    _ticker.dispose();
    _playerInstance?.dispose();
    _focus.dispose();
    _partsScroll.dispose();
    position.dispose();
    _playingNow.dispose();
    _playingPart.dispose();
    super.dispose();
  }

  // ---- playback ----

  void _seek(double t) {
    unawaited(_playback.seekTo(t));
    position.value = _playback.position;
  }

  void _userSeek(double t) {
    _playback.userSeek(t);
    position.value = _playback.position;
    _waveKey.currentState?.followPlayhead();
  }

  void _toggle() {
    if (_playing) {
      _pause();
    } else {
      _activePlayer?.play();
    }
  }

  void _pause() {
    _activePlayer?.pause();
    _playback.stop();
  }

  void _skip(double by) => _userSeek(position.value + by);

  void _playRange(double start, double end) {
    _playback.playRange(start, end);
    position.value = _playback.position;
    _waveKey.currentState?.followPlayhead();
  }

  void _playQueue(List<Segment> parts) {
    if (parts.isEmpty) return;
    _playback.playQueue(parts);
    position.value = _playback.position;
    _waveKey.currentState?.followPlayhead();
  }

  Future<void> _setRate(double r) async {
    await _activePlayer?.setRate(r);
    _playback.rate = r;
    if (mounted) setState(() => _rate = r);
  }

  // ---- editing ----

  List<Segment> _snapshot() => [for (final s in project.segments) s.copy()];

  /// Keeps the parts as they are now, before a change, for undo.
  void _remember() {
    _retireDeletedMessage();
    _undo.add(_snapshot());
    if (_undo.length > 50) _undo.removeAt(0);
    _redo.clear();
  }

  void _changed() {
    _place = null;
    if (mounted) setState(() {});
    _saver.changed();
  }

  void _onSaver() {
    if (mounted) setState(() {});
  }

  /// Saves the latest edits before leaving this screen. False, with the
  /// reason in view, when they couldn't be saved, or when something else was
  /// opened on top meanwhile.
  Future<bool> _saveToLeave() async {
    if (_leaving) return false;
    setState(() => _leaving = true);
    final saved = await _saver.flush();
    if (!mounted) return false;
    setState(() => _leaving = false);
    if (!saved) _toast('Still here, because your latest edits are not saved.');
    return saved && ModalRoute.of(context)?.isCurrent == true;
  }

  Future<void> _leave() async {
    if (await _saveToLeave() && mounted) Navigator.of(context).pop();
  }

  /// Quitting on a computer waits for the save. If that fails, only the user
  /// can decide to lose the edits.
  Future<AppExitResponse> _onExitRequested() async {
    if (_askingToQuit) return AppExitResponse.cancel;
    if (await _saver.flush() || !mounted) return AppExitResponse.exit;
    if (_askingToQuit) return AppExitResponse.cancel;
    _askingToQuit = true;
    try {
      final quit = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Quit without saving?'),
          content: Text('Your latest edits to "${project.title}" could not be saved and will be lost.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Quit without saving')),
            FilledButton(onPressed: () => Navigator.pop(c, false), child: const Text('Keep open')),
          ],
        ),
      );
      return quit == true ? AppExitResponse.exit : AppExitResponse.cancel;
    } finally {
      _askingToQuit = false;
    }
  }

  void _undoLast() {
    if (_undo.isEmpty) return;
    _retireDeletedMessage();
    _redo.add(_snapshot());
    project.segments = _undo.removeLast();
    _changed();
  }

  void _redoLast() {
    if (_redo.isEmpty) return;
    _retireDeletedMessage();
    _undo.add(_snapshot());
    project.segments = _redo.removeLast();
    _changed();
  }

  void _markStart() {
    setState(() => _pendingStart = position.value);
  }

  void _markEnd() {
    final start = _pendingStart;
    final end = position.value;
    if (start == null) {
      _toast('Press "Mark start" at the beginning of the recitation first.');
      return;
    }
    if (tooShortForPart(end - start)) {
      _toast('The end needs to be after the start. Play on a bit, then mark the end.');
      return;
    }
    _remember();
    final seg = Segment(id: newId(), start: start, end: end);
    // Keep time order unless the user has rearranged parts.
    final idx = project.segments.indexWhere((s) => s.start > start);
    if (idx == -1 || !_isSorted()) {
      project.segments.add(seg);
    } else {
      project.segments.insert(idx, seg);
    }
    _pendingStart = null;
    _selectedId = seg.id;
    _changed();
  }

  bool _isSorted() {
    for (var i = 1; i < project.segments.length; i++) {
      if (project.segments[i].start < project.segments[i - 1].start) return false;
    }
    return true;
  }

  void _delete(Segment s) {
    _remember();
    project.segments.removeWhere((e) => e.id == s.id);
    _changed();
    // Shown at once instead of queued: only the message in view can be closed.
    final messenger = ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..removeCurrentSnackBar();
    late final ScaffoldFeatureController<SnackBar, SnackBarClosedReason> message;
    message = messenger.showSnackBar(
      SnackBar(
        content: const Text('Part deleted'),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () {
            // Can still be pressed while it fades out after a newer change.
            if (!identical(_deletedMessage, message)) return;
            _deletedMessage = null; // The button closes its own message.
            _undoLast();
          },
        ),
      ),
    );
    _deletedMessage = message;
    unawaited(message.closed.then((_) {
      if (identical(_deletedMessage, message)) _deletedMessage = null;
    }));
  }

  /// Ends the Undo in the "Part deleted" message, which would otherwise undo
  /// whatever was changed last instead of the deletion.
  void _retireDeletedMessage() {
    final message = _deletedMessage;
    _deletedMessage = null;
    message?.close();
  }

  void _nudge(Segment s, {required bool start, required double by}) {
    _remember();
    if (start) {
      s.start = (s.start + by).clamp(0, s.end - 0.2).toDouble();
      _seek(s.start);
    } else {
      s.end = (s.end + by).clamp(s.start + 0.2, _duration).toDouble();
      _seek(max(s.start, s.end - 2));
    }
    _changed();
  }

  Future<void> _editTime(Segment s, {required bool start}) async {
    final result = await askForTime(
      context,
      title: start ? 'Start time' : 'End time',
      time: start ? s.start : s.end,
      playhead: () => position.value,
    );
    if (result == null || !mounted || !project.segments.contains(s)) return;
    _remember();
    if (start) {
      s.start = result.clamp(0, s.end - 0.2).toDouble();
    } else {
      s.end = result.clamp(s.start + 0.2, _duration).toDouble();
    }
    _changed();
  }

  Future<void> _rename(Segment s) async {
    final v = await showDialog<String>(
      context: context,
      builder: (_) => TextDialog(
        text: s.label,
        builder: (c, ctrl) => AlertDialog(
          // A phone on its side has little room above the keyboard.
          scrollable: true,
          title: const Text('Name this part'),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: const InputDecoration(hintText: 'e.g. Al-Mulk 1–10'),
            onSubmitted: (v) => Navigator.pop(c, v),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(c, ctrl.text), child: const Text('Save')),
          ],
        ),
      ),
    );
    if (v == null || !mounted || v.trim() == s.label) return;
    final i = project.segments.indexWhere((e) => e.id == s.id);
    if (i < 0) return;
    _remember();
    // The snapshot holds copies, so renaming the live part is safe.
    project.segments[i].label = v.trim();
    _changed();
  }

  Future<void> _renameProject() async {
    final title = await askProjectTitle(context, project.title);
    if (title == null || !mounted) return;
    project.title = title;
    _changed();
  }

  void _reorder(int from, int to) {
    _remember();
    project.segments.insert(to, project.segments.removeAt(from));
    _changed();
  }

  /// Moves the selected part one place, for the keyboard.
  void _moveSelected(int by) {
    final from = project.segments.indexWhere((s) => s.id == _selectedId);
    if (from < 0) return _toast('Choose a part to move first.');
    final to = from + by;
    if (to >= 0 && to < project.segments.length) _reorder(from, to);
  }

  void _sortByTime() {
    _remember();
    project.segments.sort((a, b) => a.start.compareTo(b.start));
    _changed();
  }

  void _toast(String msg) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(msg)));

  Future<void> _export() async {
    // The keyboard shortcut works even when the Export button is disabled.
    if (project.segments.isEmpty) {
      _toast('Mark at least one part first.');
      return;
    }
    _playerInstance?.pause();
    if (!await _saveToLeave() || !mounted) return;
    // Parts may have been deleted while that was saving.
    if (project.segments.isEmpty) return _toast('Mark at least one part first.');
    final pending = _pendingStart;
    if (pending != null && !await _exportWithoutPending(pending)) return;
    if (!mounted) return;
    _retireDeletedMessage();
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ExportScreen(project: project)));
  }

  /// Marks which ayah is recited when, on the same player. That screen only
  /// changes the project's cues, never its parts.
  Future<void> _openTimings() async {
    if (project.segments.isEmpty) return _toast('Mark at least one part first.');
    _pause();
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => AyahTimingScreen(
        project: project,
        saver: _saver,
        partId: _selectedId,
        player: TimingPlayer(
          position: position,
          playing: _playingNow,
          part: _playingPart,
          problem: _playerError,
          play: _playQueue,
          pause: _pause,
          seek: _userSeek,
          tick: () => position.value = _playback.tick(),
        ),
      ),
    ));
    if (mounted) _pause();
  }

  /// Says which parts will be exported when one has a start but no end yet.
  Future<bool> _exportWithoutPending(double pending) async {
    final parts = project.segments;
    final count = parts.length == 1 ? '1 part' : '${parts.length} parts';
    final go = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        scrollable: true,
        title: const Text('One part is not finished'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('The part started at ${formatTime(pending)} has no end, so it will not be exported. '
                'Only $count will be:'),
            const SizedBox(height: 8),
            for (final (i, s) in parts.indexed)
              Text('${i + 1}. ${s.label.isEmpty ? '' : '${s.label}, '}${formatTime(s.start)} – ${formatTime(s.end)}'),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, true), child: Text('Export $count')),
          FilledButton(onPressed: () => Navigator.pop(c, false), child: const Text('Go back and finish')),
        ],
      ),
    );
    return go == true;
  }

  void _help() => showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (c) => const _HelpSheet(),
  );

  // ---- place in the parts list ----

  /// The cards built now, from the top, and the scroll offset each starts at.
  List<({String id, double start, double height})> _cards() {
    final cards = <({String id, double start, double height})>[];
    void visit(Element e) {
      final widget = e.widget;
      if (widget is! _PartTile) return e.visitChildren(visit);
      final box = e.renderObject;
      if (box is! RenderBox || !box.hasSize) return;
      final start = RenderAbstractViewport.of(box).getOffsetToReveal(box, 0).offset;
      cards.add((id: widget.segment.id, start: start, height: box.size.height));
    }

    (_partsKey.currentContext as Element?)?.visitChildren(visit);
    return cards;
  }

  void _notePlace() {
    if (!_partsScroll.hasClients) {
      _place = null;
      return;
    }
    final at = _partsScroll.position.pixels;
    // Not scrolled since it was put back, perhaps only as near as the end of
    // the list allowed: the place is still the one before that.
    if (_place != null && at == _placedAt) return;
    final top = _cards().where((c) => c.start + c.height > at).firstOrNull;
    _place = top == null ? null : (id: top.id, above: (at - top.start) / top.height);
  }

  void _returnToPlace([int tries = 3]) {
    final place = _place;
    if (!mounted || place == null || !_partsScroll.hasClients) return;
    final index = project.segments.indexWhere((s) => s.id == place.id);
    if (index < 0) return;
    final list = _partsScroll.position;
    final card = _cards().where((c) => c.id == place.id).firstOrNull;
    final to = card != null
        ? card.start + place.above * card.height
        // So many cards changed height that this one is too far off to be
        // built. Go about there first.
        : (list.maxScrollExtent + list.viewportDimension) * index / project.segments.length;
    final at = to.clamp(list.minScrollExtent, list.maxScrollExtent).toDouble();
    if ((at - list.pixels).abs() > 0.5) list.jumpTo(at);
    _placedAt = list.pixels;
    if (card == null && tries > 0) {
      WidgetsBinding.instance
        ..addPostFrameCallback((_) => _returnToPlace(tries - 1))
        ..scheduleFrame();
    }
  }

  // ---- UI ----

  /// Handles shortcuts before focused buttons see them, so Space never
  /// re-presses the last clicked button.
  bool _onKey(KeyEvent e) => mounted && runShortcut(context, e, _shortcuts);

  Map<SingleActivator, VoidCallback> get _shortcuts => {
    const SingleActivator(LogicalKeyboardKey.space): _toggle,
    const SingleActivator(LogicalKeyboardKey.keyI): _markStart,
    const SingleActivator(LogicalKeyboardKey.keyO): _markEnd,
    const SingleActivator(LogicalKeyboardKey.bracketLeft, includeRepeats: false): _markStart,
    const SingleActivator(LogicalKeyboardKey.bracketRight, includeRepeats: false): _markEnd,
    const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _skip(-1),
    const SingleActivator(LogicalKeyboardKey.arrowRight): () => _skip(1),
    const SingleActivator(LogicalKeyboardKey.arrowLeft, shift: true): () => _skip(-5),
    const SingleActivator(LogicalKeyboardKey.arrowRight, shift: true): () => _skip(5),
    const SingleActivator(LogicalKeyboardKey.comma): () => _skip(-0.1),
    const SingleActivator(LogicalKeyboardKey.period): () => _skip(0.1),
    const SingleActivator(LogicalKeyboardKey.keyP): () => _playQueue(project.segments),
    const SingleActivator(LogicalKeyboardKey.keyT): _openTimings,
    const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): () => _moveSelected(-1),
    const SingleActivator(LogicalKeyboardKey.arrowDown, alt: true): () => _moveSelected(1),
    const SingleActivator(LogicalKeyboardKey.equal): () => _waveKey.currentState?.zoom(0.7),
    // "+" is Shift and = on most keyboards.
    const SingleActivator(LogicalKeyboardKey.equal, shift: true): () => _waveKey.currentState?.zoom(0.7),
    const SingleActivator(LogicalKeyboardKey.add): () => _waveKey.currentState?.zoom(0.7),
    const SingleActivator(LogicalKeyboardKey.numpadAdd): () => _waveKey.currentState?.zoom(0.7),
    const SingleActivator(LogicalKeyboardKey.numpadSubtract): () => _waveKey.currentState?.zoom(1.4),
    const SingleActivator(LogicalKeyboardKey.minus): () => _waveKey.currentState?.zoom(1.4),
    const SingleActivator(LogicalKeyboardKey.escape): () => setState(() => _pendingStart = null),
    const SingleActivator(LogicalKeyboardKey.keyZ, meta: true): _undoLast,
    const SingleActivator(LogicalKeyboardKey.keyZ, control: true): _undoLast,
    const SingleActivator(LogicalKeyboardKey.keyZ, meta: true, shift: true): _redoLast,
    const SingleActivator(LogicalKeyboardKey.keyZ, control: true, shift: true): _redoLast,
    const SingleActivator(LogicalKeyboardKey.keyY, control: true): _redoLast,
    const SingleActivator(LogicalKeyboardKey.keyE, meta: true): _export,
    const SingleActivator(LogicalKeyboardKey.keyE, control: true): _export,
  };

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final screen = MediaQuery.sizeOf(context);
    final insets = MediaQuery.paddingOf(context);
    final width = screen.width - insets.horizontal;
    // A phone on its side, or a very low window.
    final short = screen.height < 500;
    final saveError = _saver.unsaved ? _saver.error : null;
    // With large text on a narrow phone, "Export" would run into the buttons
    // beside it.
    final exportWord = width >= 244 + 64 * _textScale(context);
    final onExport = project.segments.isEmpty ? null : _export;
    return PopScope<Object?>(
      canPop: !_saver.unsaved && !_saver.saving,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          // Messages outlive the screen that showed them.
          _retireDeletedMessage();
        } else {
          unawaited(_leave());
        }
      },
      child: Focus(
        focusNode: _focus,
        autofocus: true,
        child: Scaffold(
          // Text is only typed in dialogs, which avoid the keyboard themselves.
          resizeToAvoidBottomInset: false,
          appBar: AppBar(
            toolbarHeight: short ? kMinInteractiveDimension : kToolbarHeight,
            title: GestureDetector(
              onTap: _renameProject,
              child: Text(_leaving ? 'Saving…' : project.title, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
            actions: [
              IconButton(tooltip: 'How to use', icon: const Icon(Icons.help_outline), onPressed: _help),
              IconButton(tooltip: 'Undo', icon: const Icon(Icons.undo), onPressed: _undo.isEmpty ? null : _undoLast),
              IconButton(tooltip: 'Redo', icon: const Icon(Icons.redo), onPressed: _redo.isEmpty ? null : _redoLast),
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 8, start: 4),
                child: exportWord
                    ? FilledButton.icon(
                        onPressed: onExport,
                        icon: const Icon(Icons.ios_share, size: 18),
                        label: const Text('Export'),
                      )
                    : IconButton.filled(
                        tooltip: 'Export',
                        // The app bar would give it the colour of its plain icons.
                        color: t.colorScheme.onPrimary,
                        onPressed: onExport,
                        icon: const Icon(Icons.ios_share),
                      ),
              ),
            ],
          ),
          body: SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Above everything that scrolls, so it's seen as it appears.
                if (saveError != null)
                  Padding(
                    padding: EdgeInsets.fromLTRB(12, short ? 4 : 8, 12, 0),
                    child: _saveProblem(t, saveError, short: short),
                  ),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, c) => _panes(t, c.biggest, short: short, saveFailed: saveError != null),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The least room for the five playback buttons in a row, and for the four
  /// that move a part's edge, each with the padding around them.
  static const _minEditorWidth = 265.0, _minPartsWidth = 240.0;

  /// The editor and the parts, next to each other or one above the other,
  /// in [room]: what the notch, the app bar and so on leave.
  Widget _panes(ThemeData t, Size room, {required bool short, required bool saveFailed}) {
    final sideBySide = room.width >= 900 ||
        (room.width > _minEditorWidth + _minPartsWidth && MediaQuery.sizeOf(context).height < 600);
    final editor = KeyedSubtree(
      key: _editorKey,
      child: _editor(t, sideBySide: sideBySide, short: short, saveFailed: saveFailed),
    );
    final parts = KeyedSubtree(key: _partsKey, child: _partsPanel(t, short: short));
    if (sideBySide) {
      const divider = 1.0;
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: editor),
          VerticalDivider(width: divider, color: t.colorScheme.outlineVariant),
          SizedBox(
            width: min(room.width - divider - _minEditorWidth, (room.width * 0.45).clamp(320.0, 400.0)),
            child: parts,
          ),
        ],
      );
    }
    return Column(
      children: [
        ConstrainedBox(
          // Large text or a video must not push the parts away.
          constraints: BoxConstraints(maxHeight: room.height - min(200, room.height * 0.35)),
          child: editor,
        ),
        Divider(height: 1, color: t.colorScheme.outlineVariant),
        Expanded(child: parts),
      ],
    );
  }

  /// How much larger than usual the user has asked for button text to be.
  static double _textScale(BuildContext context) => MediaQuery.textScalerOf(context).scale(14) / 14;

  /// Shown until the latest edits are saved, once saving them has failed.
  Widget _saveProblem(ThemeData t, Object error, {required bool short}) {
    final on = t.colorScheme.onErrorContainer;
    final reason = error is FileSystemException ? error.osError?.message ?? error.message : '$error';
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        padding: const EdgeInsetsDirectional.fromSTEB(12, 4, 4, 4),
        decoration: BoxDecoration(color: t.colorScheme.errorContainer, borderRadius: BorderRadius.circular(12)),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Your latest edits are not saved',
                    maxLines: short ? 1 : 2,
                    overflow: TextOverflow.ellipsis,
                    style: t.textTheme.titleSmall?.copyWith(color: on),
                  ),
                  Text(
                    'Check there is free space, then retry. ($reason)',
                    maxLines: MediaQuery.sizeOf(context).height < 600 || _textScale(context) > 1.3 ? 1 : 2,
                    overflow: TextOverflow.ellipsis,
                    style: t.textTheme.bodySmall?.copyWith(color: on),
                  ),
                ],
              ),
            ),
            TextButton(
              onPressed: _saver.saving ? null : () => unawaited(_saver.flush()),
              child: Text(_saver.saving ? 'Saving…' : 'Retry'),
            ),
          ],
        ),
      ),
    );
  }

  /// The video and waveform, above the playback and marking buttons.
  ///
  /// The buttons always stay in view: the waveform gives up its room first,
  /// and past its smallest height it scrolls (with the video).
  Widget _editor(ThemeData t, {required bool sideBySide, required bool short, required bool saveFailed}) {
    final hasVideo = _video != null || widget.video != null;
    final playerProblem = _playerError ?? _playerNotice;
    return Padding(
      padding: short ? const EdgeInsets.fromLTRB(12, 4, 12, 8) : const EdgeInsets.fromLTRB(12, 8, 12, 12),
      child: LayoutBuilder(
        builder: (context, c) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: CustomScrollView(
                shrinkWrap: true,
                primary: false,
                slivers: [
                  if (playerProblem != null)
                    SliverToBoxAdapter(
                      child: Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.all(12),
                        decoration:
                            BoxDecoration(color: t.colorScheme.errorContainer, borderRadius: BorderRadius.circular(12)),
                        child: Text(playerProblem, style: TextStyle(color: t.colorScheme.onErrorContainer)),
                      ),
                    ),
                  SliverLayoutBuilder(
                    builder: (context, s) => SliverToBoxAdapter(
                      child: _media(
                        Size(s.crossAxisExtent, s.viewportMainAxisExtent - s.precedingScrollExtent),
                        video: hasVideo && _showVideo,
                        saveFailed: saveFailed,
                        sideBySide: sideBySide,
                        short: short,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: max(c.maxHeight * 0.7, c.maxHeight - _minWaveHeight - 8)),
              // The app bar colours itself when something scrolls under it.
              // These never do.
              child: NotificationListener<Notification>(
                onNotification: (n) => n is ScrollNotification || n is ScrollMetricsNotification,
                child: SingleChildScrollView(
                  primary: false,
                  // Where not even these fit, the buttons are what shows.
                  reverse: short,
                  child: Column(
                    children: [
                      // Below, it would push the buttons up as it appears.
                      if (short) _pendingMark(t, const EdgeInsets.only(bottom: 4)),
                      _transport(t, hasVideo),
                      SizedBox(height: short ? 6 : 10),
                      _markButtons(t, height: short ? kMinInteractiveDimension : 54),
                      if (!short) _pendingMark(t, const EdgeInsets.only(top: 8)),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Like the other heights here, with the 28 px of the overview strip.
  static const _minWaveHeight = 90.0;

  /// The video, if shown, and the waveform, which takes what is left of
  /// [room] up to its usual height.
  Widget _media(
    Size room, {
    required bool video,
    required bool saveFailed,
    required bool sideBySide,
    required bool short,
  }) {
    final screenH = MediaQuery.sizeOf(context).height;
    final usual = short
        ? double.infinity
        : sideBySide
        ? max(160.0, screenH * 0.28) + 28
        // On a phone the save problem takes its room from the waveform.
        : saveFailed
        ? 118.0
        : video
        ? 148.0
        : 198.0;
    double waveHeight(double left) => left.clamp(_minWaveHeight, usual).toDouble();
    if (!video) return SizedBox(height: waveHeight(room.height), child: _wave());

    const gap = 10.0;
    final picture = AspectRatio(
      aspectRatio: 16 / 9,
      child: ClipRRect(
        key: _videoKey,
        borderRadius: BorderRadius.circular(12),
        child: widget.video ?? Video(controller: _video!, controls: NoVideoControls, fill: Colors.black),
      ),
    );
    if (short) {
      final height = waveHeight(room.height);
      return SizedBox(
        height: height,
        child: Row(
          children: [
            SizedBox(width: min(height * 16 / 9, room.width * 0.45), child: Center(child: picture)),
            const SizedBox(width: gap),
            Expanded(child: _wave()),
          ],
        ),
      );
    }
    final videoHeight = min(screenH * (sideBySide ? 0.42 : 0.22), room.width * 9 / 16);
    return Column(
      children: [
        SizedBox(height: videoHeight, child: picture),
        const SizedBox(height: gap),
        SizedBox(height: waveHeight(room.height - videoHeight - gap), child: _wave()),
      ],
    );
  }

  Widget _wave() => _waveform == null && _waveError == null
      ? _WaveLoading(theme: Theme.of(context))
      : _waveError != null
      ? Center(
          child: SingleChildScrollView(
            primary: false,
            child: Text('Waveform unavailable: $_waveError', textAlign: TextAlign.center),
          ),
        )
      : WaveformView(
          key: _waveKey,
          waveform: _waveform,
          duration: _duration,
          position: position,
          segments: project.segments,
          pendingStart: _pendingStart,
          selectedId: _selectedId,
          onSeek: _userSeek,
          onSegmentEdited: () => setState(() {}),
          // Keep the parts as they were before the drag, for undo.
          onEditStart: _remember,
          onEditEnd: _changed,
          follow: _playing,
        );

  Widget _transport(ThemeData t, bool hasVideo) => LayoutBuilder(builder: (context, c) {
        final style = t.textTheme.labelLarge?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
        final total = formatTime(_duration, decimals: 0);
        final time = ValueListenableBuilder<double>(
          valueListenable: position,
          // Left to right even in a right-to-left layout, which would swap the
          // two times.
          builder: (context, pos, _) =>
              Text('${formatTime(pos)} / $total', textDirection: TextDirection.ltr, style: style),
        );
        // Earlier is on the left, as on the waveform.
        final controls = Directionality(
          textDirection: TextDirection.ltr,
          // On two lines in the narrowest of windows.
          child: Wrap(
            alignment: WrapAlignment.center,
            children: [
              IconButton(tooltip: 'Back 5s', icon: const Icon(Icons.replay_5), onPressed: () => _skip(-5)),
              IconButton(tooltip: 'Back 1s', icon: const Icon(Icons.keyboard_arrow_left), onPressed: () => _skip(-1)),
              IconButton.filled(
                iconSize: 30,
                tooltip: _playing ? 'Pause (Space)' : 'Play (Space)',
                icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
                onPressed: _playerError == null ? _toggle : null,
              ),
              IconButton(tooltip: 'Forward 1s', icon: const Icon(Icons.keyboard_arrow_right), onPressed: () => _skip(1)),
              IconButton(tooltip: 'Forward 5s', icon: const Icon(Icons.forward_5), onPressed: () => _skip(5)),
            ],
          ),
        );
        final menu = _moreMenu(hasVideo);
        const buttons = kMinInteractiveDimension * 6;
        // Measured at its longest, so nothing moves while playing.
        final widest = _textSize(context, '${formatTime(_duration)} / $total', style: style).width;
        final oneRow = c.maxWidth >= widest + 16 + buttons;
        if (oneRow) return Row(children: [time, Expanded(child: Center(child: controls)), menu]);
        // The menu moves up too where all six buttons don't fit in a row.
        final menuBelow = c.maxWidth >= buttons;
        return Column(
          children: [
            Row(
              children: [
                Expanded(child: Align(alignment: AlignmentDirectional.centerStart, child: time)),
                if (!menuBelow) menu,
              ],
            ),
            Row(children: [Expanded(child: Center(child: controls)), if (menuBelow) menu]),
          ],
        );
      });

  // Zoom items keep the menu open so you can press them repeatedly.
  Widget _moreMenu(bool hasVideo) => MenuAnchor(
        builder: (context, menu, _) => IconButton(
          tooltip: 'More',
          icon: const Icon(Icons.tune),
          onPressed: () => menu.isOpen ? menu.close() : menu.open(),
        ),
        menuChildren: [
          MenuItemButton(
            closeOnActivate: false,
            leadingIcon: const Icon(Icons.zoom_in),
            onPressed: () => _waveKey.currentState?.zoom(0.6),
            child: const Text('Zoom in'),
          ),
          MenuItemButton(
            closeOnActivate: false,
            leadingIcon: const Icon(Icons.zoom_out),
            onPressed: () => _waveKey.currentState?.zoom(1.6),
            child: const Text('Zoom out'),
          ),
          if (hasVideo)
            MenuItemButton(
              leadingIcon: Icon(_showVideo ? Icons.videocam_off_outlined : Icons.videocam_outlined),
              onPressed: () => setState(() => _showVideo = !_showVideo),
              child: Text(_showVideo ? 'Hide video' : 'Show video'),
            ),
          const Divider(height: 8),
          for (final r in [0.75, 1.0, 1.25, 1.5, 2.0])
            MenuItemButton(
              leadingIcon: Icon(_rate == r ? Icons.check : null),
              onPressed: () => _setRate(r),
              child: Text('Speed ${r}x'),
            ),
          const Divider(height: 8),
          MenuItemButton(
            leadingIcon: const Icon(Icons.close),
            onPressed: () {},
            child: const Text('Close'),
          ),
        ],
      );

  Widget _markButtons(ThemeData t, {required double height}) {
    final pending = _pendingStart;
    return Row(
      children: [
        Expanded(
          child: FilledButton.tonalIcon(
            onPressed: _markStart,
            icon: const Icon(Icons.flag_outlined),
            label: const Text('Mark start'),
            style: FilledButton.styleFrom(
              minimumSize: Size.fromHeight(height),
              backgroundColor: pending != null ? t.colorScheme.tertiaryContainer : null,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: FilledButton.icon(
            onPressed: pending == null ? null : _markEnd,
            icon: const Icon(Icons.sports_score),
            label: const Text('Mark end'),
            style: FilledButton.styleFrom(minimumSize: Size.fromHeight(height)),
          ),
        ),
      ],
    );
  }

  /// Says where the part being marked started, once it has.
  Widget _pendingMark(ThemeData t, EdgeInsets padding) {
    final pending = _pendingStart;
    return AnimatedSize(
      duration: const Duration(milliseconds: 180),
      child: pending == null
          ? const SizedBox(width: double.infinity)
          : Padding(
              padding: padding,
              child: Row(
                children: [
                  Icon(Icons.radio_button_checked, size: 16, color: t.colorScheme.tertiary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Started at ${formatTime(pending)} — play on and press Mark end when the recitation stops.',
                      // Leaves room for the parts on the smallest phones.
                      maxLines: MediaQuery.sizeOf(context).height < 600 ? 2 : 4,
                      overflow: TextOverflow.ellipsis,
                      style: t.textTheme.bodySmall,
                    ),
                  ),
                  TextButton(onPressed: () => setState(() => _pendingStart = null), child: const Text('Clear')),
                ],
              ),
            ),
    );
  }

  Widget _partsPanel(ThemeData t, {required bool short}) {
    final parts = project.segments;
    final toReview = cuesToReview(project);
    final unsorted = parts.length > 1 && !_isSorted();
    return Column(
      children: [
        Padding(
          padding: EdgeInsetsDirectional.fromSTEB(16, short ? 2 : 10, 8, short ? 2 : 4),
          child: LayoutBuilder(builder: (context, c) => Row(
            children: [
              Text('Parts', style: t.textTheme.titleMedium),
              const SizedBox(width: 8),
              Expanded(
                child: parts.isEmpty
                    ? const SizedBox.shrink()
                    : Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: Text(
                          '${parts.length} · ${formatLength(project.stitchedLength)}',
                          textDirection: TextDirection.ltr,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant),
                        ),
                      ),
              ),
              if (unsorted)
                IconButton(tooltip: 'Sort by time', icon: const Icon(Icons.sort), onPressed: _sortByTime),
              IconButton(
                tooltip: toReview == 0 ? 'Ayah timings' : 'Ayah timings ($toReview to review)',
                onPressed: parts.isEmpty ? null : _openTimings,
                icon: Badge(
                  isLabelVisible: toReview > 0,
                  label: Text('$toReview'),
                  child: const Icon(Icons.menu_book_outlined),
                ),
              ),
              // Just the icon where there's no room for the words.
              if (c.maxWidth < (unsorted ? 400 : 350) * _textScale(context))
                IconButton(
                  tooltip: 'Preview all',
                  onPressed: parts.isEmpty ? null : () => _playQueue(parts),
                  icon: const Icon(Icons.playlist_play),
                )
              else
                TextButton.icon(
                  onPressed: parts.isEmpty ? null : () => _playQueue(parts),
                  icon: const Icon(Icons.playlist_play),
                  label: const Text('Preview all'),
                ),
            ],
          )),
        ),
        Expanded(
          child: parts.isEmpty
              ? Center(
                  child: SingleChildScrollView(
                    primary: false,
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      'No parts yet.\nPlay until a recitation begins, press Mark start, '
                      'then press Mark end when it finishes. Repeat for each recitation.',
                      textAlign: TextAlign.center,
                      style: t.textTheme.bodyMedium?.copyWith(color: t.colorScheme.onSurfaceVariant),
                    ),
                  ),
                )
              : ReorderableListView.builder(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
                  scrollController: _partsScroll,
                  buildDefaultDragHandles: false,
                  itemCount: parts.length,
                  onReorderItem: _reorder,
                  itemBuilder: (context, i) => _PartTile(
                    key: ValueKey(parts[i].id),
                    index: i,
                    segment: parts[i],
                    selected: parts[i].id == _selectedId,
                    onTap: () {
                      setState(() => _selectedId = parts[i].id);
                      _waveKey.currentState?.showTime(parts[i].start);
                      _userSeek(parts[i].start);
                    },
                    onPlay: () => _playRange(parts[i].start, parts[i].end),
                    onPlayEnd: () => _playRange(max(parts[i].start, parts[i].end - 3), parts[i].end),
                    onNudge: (start, by) => _nudge(parts[i], start: start, by: by),
                    onEditTime: (start) => _editTime(parts[i], start: start),
                    onRename: () => _rename(parts[i]),
                    onDelete: () => _delete(parts[i]),
                    onMoveUp: i > 0 ? () => _reorder(i, i - 1) : null,
                    onMoveDown: i + 1 < parts.length ? () => _reorder(i, i + 1) : null,
                    onSetToPlayhead: (start) {
                      _remember();
                      final s = parts[i];
                      if (start) {
                        s.start = min(position.value, s.end - 0.2).clamp(0.0, _duration).toDouble();
                      } else {
                        s.end = max(position.value, s.start + 0.2).clamp(0.0, _duration).toDouble();
                      }
                      _changed();
                    },
                  ),
                ),
        ),
      ],
    );
  }
}

class _PartTile extends StatelessWidget {
  const _PartTile({
    super.key,
    required this.index,
    required this.segment,
    required this.selected,
    required this.onTap,
    required this.onPlay,
    required this.onPlayEnd,
    required this.onNudge,
    required this.onEditTime,
    required this.onRename,
    required this.onDelete,
    required this.onMoveUp,
    required this.onMoveDown,
    required this.onSetToPlayhead,
  });

  final int index;
  final Segment segment;
  final bool selected;
  final VoidCallback onTap, onPlay, onPlayEnd, onRename, onDelete;

  /// Null for the first and last part.
  final VoidCallback? onMoveUp, onMoveDown;
  final void Function(bool start, double by) onNudge;
  final void Function(bool start) onEditTime;
  final void Function(bool start) onSetToPlayhead;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final s = segment;
    final number = 'Part ${index + 1}';
    Widget edge({required bool start}) => _EdgeEditor(
          // The number too, as two parts may have the same name.
          part: s.label.isEmpty ? number : '$number (${s.label})',
          edge: start ? 'Start' : 'End',
          time: start ? s.start : s.end,
          onNudge: (by) => onNudge(start, by),
          onEdit: () => onEditTime(start),
        );
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        color: selected ? t.colorScheme.secondaryContainer : null,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 4, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    ReorderableDragStartListener(
                      index: index,
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: Icon(Icons.drag_indicator, color: t.colorScheme.outline),
                      ),
                    ),
                    CircleAvatar(
                      radius: 13,
                      backgroundColor: t.colorScheme.primary,
                      child: Text('${index + 1}', style: TextStyle(color: t.colorScheme.onPrimary, fontSize: 12)),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            s.label.isEmpty ? number : s.label,
                            style: t.textTheme.titleSmall,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          Text(formatLength(s.length), textDirection: TextDirection.ltr, style: t.textTheme.bodySmall),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: 'Play this part',
                      icon: const Icon(Icons.play_circle_outline),
                      onPressed: onPlay,
                    ),
                    PopupMenuButton<String>(
                      onSelected: (v) {
                        switch (v) {
                          case 'end':
                            onPlayEnd();
                          case 'rename':
                            onRename();
                          case 'startHere':
                            onSetToPlayhead(true);
                          case 'endHere':
                            onSetToPlayhead(false);
                          case 'up':
                            onMoveUp?.call();
                          case 'down':
                            onMoveDown?.call();
                          case 'delete':
                            onDelete();
                        }
                      },
                      itemBuilder: (_) => [
                        const PopupMenuItem(value: 'end', child: Text('Play last 3 seconds')),
                        const PopupMenuItem(value: 'rename', child: Text('Rename')),
                        const PopupMenuItem(value: 'startHere', child: Text('Set start to playhead')),
                        const PopupMenuItem(value: 'endHere', child: Text('Set end to playhead')),
                        PopupMenuItem(value: 'up', enabled: onMoveUp != null, child: const Text('Move up')),
                        PopupMenuItem(value: 'down', enabled: onMoveDown != null, child: const Text('Move down')),
                        const PopupMenuDivider(),
                        const PopupMenuItem(value: 'delete', child: Text('Delete')),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                LayoutBuilder(builder: (context, c) {
                  final width = c.maxWidth < 600 ? c.maxWidth : (c.maxWidth - 8) / 2;
                  return Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      SizedBox(width: width, child: edge(start: true)),
                      SizedBox(width: width, child: edge(start: false)),
                    ],
                  );
                }),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// One edge of a part: its time, which can be tapped to type another, and
/// buttons to move it by 0.1 or 1 second.
class _EdgeEditor extends StatelessWidget {
  const _EdgeEditor({
    required this.part,
    required this.edge,
    required this.time,
    required this.onNudge,
    required this.onEdit,
  });

  /// Names the part to screen readers: every part has the same buttons.
  final String part;
  final String edge;
  final double time;
  final ValueChanged<double> onNudge;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final name = '$part ${edge.toLowerCase()}';
    final timeText = formatTime(time, decimals: 2);
    const digits = [FontFeature.tabularFigures()];

    // The theme makes these at least 48 px to the touch on phones.
    Widget nudge(String sign, String amount) {
      final by = double.parse('$sign$amount');
      final tip = '$name, $sign$amount s';
      return Tooltip(
        message: tip,
        excludeFromSemantics: true,
        child: TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(40, 40),
            padding: const EdgeInsets.symmetric(horizontal: 4),
            textStyle: t.textTheme.labelLarge?.copyWith(fontFeatures: digits),
          ),
          onPressed: () => onNudge(by),
          // Holding a 0.1 s button moves by a second too.
          onLongPress: by.abs() < 1 ? () => onNudge(by * 10) : null,
          child: Text(
            '${sign == '-' ? '−' : sign}${amount}s',
            semanticsLabel: tip,
            textDirection: TextDirection.ltr,
            softWrap: false,
          ),
        ),
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: t.colorScheme.outlineVariant),
        borderRadius: BorderRadius.circular(12),
      ),
      // The buttons go under the time where they don't fit beside it.
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          TextButton(
            style: TextButton.styleFrom(
              minimumSize: const Size(48, 40),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              foregroundColor: t.colorScheme.onSurface,
            ),
            onPressed: onEdit,
            child: Semantics(
              label: '$name time, $timeText',
              excludeSemantics: true,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(edge, style: t.textTheme.labelSmall?.copyWith(color: t.colorScheme.onSurfaceVariant)),
                  Text(
                    timeText,
                    textDirection: TextDirection.ltr,
                    style: t.textTheme.labelLarge?.copyWith(fontFeatures: digits),
                  ),
                ],
              ),
            ),
          ),
          Directionality(
            textDirection: TextDirection.ltr,
            child: Wrap(children: [nudge('-', '1'), nudge('-', '0.1'), nudge('+', '0.1'), nudge('+', '1')]),
          ),
        ],
      ),
    );
  }
}

/// The room [text] takes as the user has it set, on lines up to [maxWidth].
Size _textSize(BuildContext context, String text, {TextStyle? style, double maxWidth = double.infinity}) {
  var shown = DefaultTextStyle.of(context).style.merge(style);
  if (MediaQuery.boldTextOf(context)) shown = shown.copyWith(fontWeight: FontWeight.bold);
  final painter = TextPainter(
    text: TextSpan(text: text, style: shown),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
  )..layout(maxWidth: maxWidth);
  final size = painter.size;
  painter.dispose();
  return size;
}

class _WaveLoading extends StatelessWidget {
  const _WaveLoading({required this.theme});
  final ThemeData theme;

  static const _text = 'Drawing waveform…';

  @override
  Widget build(BuildContext context) => Container(
    decoration: BoxDecoration(
      color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
      borderRadius: BorderRadius.circular(12),
    ),
    padding: const EdgeInsets.symmetric(horizontal: 8),
    alignment: Alignment.center,
    child: LayoutBuilder(builder: (context, c) {
      const size = 24.0, gap = 10.0;
      Widget spinner({String? label}) => SizedBox(
            width: size,
            height: size,
            child: CircularProgressIndicator(strokeWidth: 2.5, semanticsLabel: label),
          );
      // Beside a video, large text may leave room for the spinner only.
      final words = _textSize(context, _text, maxWidth: c.maxWidth).height;
      if (size + gap + words > c.maxHeight) return spinner(label: _text);
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [spinner(), const SizedBox(height: gap), const Text(_text, textAlign: TextAlign.center)],
      );
    }),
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
            Text('How to mark', style: t.textTheme.titleLarge),
            const SizedBox(height: 8),
            const Text(
              '1. Play until a recitation begins and press Mark start.\n'
              '2. Let it play. When the recitation stops, press Mark end.\n'
              '3. Repeat for every recitation. Talking parts are simply skipped.\n'
              '4. Fine-tune: drag the edges on the waveform, use the −/+ buttons, or tap a time to type it.\n'
              '5. Press Preview all to hear the joins, then Export.',
            ),
            const SizedBox(height: 16),
            Text('Waveform', style: t.textTheme.titleMedium),
            const SizedBox(height: 4),
            const Text(
              'Tap to jump. Drag to scroll. While playing, the view follows the playhead until you scroll; '
              'tap "Back to playhead" to follow it again. Pinch or Ctrl/⌘ + scroll to zoom. '
              'The strip underneath shows the whole file. Tap it to jump there.',
            ),
            const SizedBox(height: 16),
            Text('Keyboard (computer)', style: t.textTheme.titleMedium),
            const SizedBox(height: 4),
            row('Space', 'Play / pause'),
            row('I  or  [', 'Mark start'),
            row('O  or  ]', 'Mark end'),
            row('← / →', 'Back / forward 1s (Shift: 5s)'),
            row(', / .', 'Back / forward 0.1s'),
            row('+ / −', 'Zoom in / out'),
            row('P', 'Preview all parts'),
            row('T', 'Ayah timings'),
            row('Alt ↑ / ↓', 'Move the selected part up / down'),
            row('Ctrl/⌘ Z', 'Undo'),
            row('Ctrl/⌘ Shift Z', 'Redo'),
            row('Ctrl/⌘ E', 'Export'),
            row('Esc', 'Cancel a started mark'),
          ],
        ),
      ),
    );
  }
}
