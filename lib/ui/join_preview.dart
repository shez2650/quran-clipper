import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path_provider/path_provider.dart';

import '../core/join_excerpt.dart';
import '../core/models.dart';
import '../core/time_format.dart';
import '../platform/ffmpeg_runner.dart';
import '../services/reverb.dart';
import 'preview_turn.dart';
import 'stall_hint.dart';

typedef JoinRenderer = Future<String> Function({
  required Project project,
  required JoinExcerpt excerpt,
  required Directory dir,
  CancelHandle? cancel,
});

/// Finished previews kept for playing again, such as the exported and dry
/// sound of a join or two. Others are quick to make again.
const _filesKept = 6;

/// What [JoinPreview] needs of a media player. A stand-in in tests, which have
/// no real one.
abstract class JoinPlayer {
  /// Seconds into the open file.
  Stream<double> get position;

  /// The end was reached. Never while repeating.
  Stream<void> get finished;

  /// Plays [path] from [start] seconds in, instead of what was open before.
  Future<void> open(String path, {double start = 0});

  /// Whether to start over at the end. Can change while playing.
  Future<void> setRepeat(bool repeat);

  /// Stops and lets go of the file.
  Future<void> stop();

  Future<void> dispose();
}

class MediaKitJoinPlayer implements JoinPlayer {
  final _player = Player();

  @override
  Stream<double> get position => _player.stream.position.map((p) => p.inMicroseconds / 1e6);

  @override
  Stream<void> get finished => _player.stream.completed.where((done) => done);

  @override
  Future<void> open(String path, {double start = 0}) =>
      _player.open(Media(path, start: Duration(microseconds: (start * 1e6).round())));

  @override
  Future<void> setRepeat(bool repeat) => _player.setPlaylistMode(repeat ? PlaylistMode.single : PlaylistMode.none);

  @override
  Future<void> stop() => _player.stop();

  @override
  Future<void> dispose() => _player.dispose();
}

/// Plays a few seconds around one join as the export will have it, so a gap,
/// fade or reverb can be judged without exporting the whole recording. It can
/// repeat, switch to the untouched ("dry") sound at the same spot, and move
/// between joins. Shows nothing when there are no joins.
class JoinPreview extends StatefulWidget {
  const JoinPreview({
    super.key,
    required this.project,
    required this.settings,
    required this.enabled,
    this.turn,
    this.render,
    this.player,
  });

  final Project project;
  final ExportSettings settings;

  /// False while exporting: stops everything and removes the preview files.
  final bool enabled;

  /// Shared with the other previews on the screen.
  final PreviewTurn? turn;

  /// Makes the preview file. [renderJoinPreview] by default; a stand-in for tests.
  @visibleForTesting
  final JoinRenderer? render;

  /// Makes the player. [MediaKitJoinPlayer] by default; a stand-in for tests.
  @visibleForTesting
  final JoinPlayer Function()? player;

  @override
  State<JoinPreview> createState() => _JoinPreviewState();
}

class _JoinPreviewState extends State<JoinPreview> with AutomaticKeepAliveClientMixin {
  JoinPlayer? _player;
  final _subs = <StreamSubscription<dynamic>>[];

  /// Finished renders by [JoinExcerpt.key], oldest first, all in [_dir].
  final _files = <String, String>{};
  Directory? _dir;

  /// Renders whose ffmpeg may still be writing, cancelled ones included.
  final _writing = <Future<void>>{};
  CancelHandle? _cancel;

  /// When the player lets go of the file it was last told to stop playing.
  Future<void>? _released;

  /// Counts everything that starts or stops the preview, so a late result
  /// from before is ignored.
  int _request = 0;

  // What's chosen.
  int _join = 0;
  bool _dry = false;
  bool _repeat = false;

  /// Being made ready to play, and playing. Both at once when switching to or
  /// from the dry sound: the old one plays until the new one is ready.
  JoinExcerpt? _next;
  JoinExcerpt? _playing;

  /// The key of the last file the player was given, even if it isn't open yet.
  String? _opened;

  double _position = 0;

  /// Where the file being opened starts, until the player gets there: position
  /// reports from before that are ignored.
  double? _startingAt;

  Timer? _stallTimer;
  bool _stalled = false;

  /// Stopped because the parts or settings changed.
  bool _outdated = false;
  String? _error;

  bool get _active => _next != null || _playing != null;

  /// The chosen join and settings survive being scrolled out of sight.
  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    widget.turn?.addListener(_onTurn);
  }

  @override
  void didUpdateWidget(JoinPreview old) {
    super.didUpdateWidget(old);
    if (!identical(old.turn, widget.turn)) {
      old.turn?.removeListener(_onTurn);
      widget.turn?.addListener(_onTurn);
    }
    if (!widget.enabled && old.enabled) {
      // An export is starting.
      _halt();
      _discardFiles();
    }
    // The parts and settings are edited in place, so compare what they come
    // to with what was rendered.
    if (_isStale(_next) || _isStale(_playing)) {
      _halt();
      _outdated = true;
    }
    final joins = joinCount(widget.project);
    if (_join >= joins) _join = joins == 0 ? 0 : joins - 1;
  }

  @override
  void dispose() {
    widget.turn?.removeListener(_onTurn);
    _request++;
    _cancelRender();
    _stallTimer?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _released = _player?.dispose();
    _discardFiles();
    super.dispose();
  }

  bool _isStale(JoinExcerpt? made) =>
      made != null &&
      (_join >= joinCount(widget.project) ||
          made.key != joinExcerpt(widget.project, widget.settings, _join, dry: made.dry).key);

  void _onTurn() {
    if (!widget.turn!.isHeldBy(this) && _active) setState(_halt);
  }

  /// Stops playing and rendering. What's already rendered is kept.
  void _halt() {
    _request++;
    _cancelRender();
    _stallTimer?.cancel();
    _stalled = false;
    _next = null;
    _playing = null;
    _opened = null;
    _position = 0;
    _startingAt = null;
    // Also stops a file that is only just being opened.
    _released = _player?.stop()?..ignore();
  }

  void _cancelRender() {
    _cancel?.cancel().ignore();
    _cancel = null;
  }

  /// A folder of this preview's own, so two previews never share files.
  Future<Directory> _folder(CancelHandle cancel) async {
    final existing = _dir;
    if (existing != null) return existing;
    final temp = await (await getTemporaryDirectory()).create(recursive: true);
    final dir = await temp.createTemp('quran_clipper_join_');
    if (cancel.cancelled) {
      await _remove(dir, const []);
      throw CancelledException();
    }
    return _dir = dir;
  }

  /// Removes everything rendered so far. Nothing may be playing.
  void _discardFiles() {
    final dir = _dir;
    _dir = null;
    _files.clear();
    if (dir != null) unawaited(_remove(dir, [..._writing, ?_released]));
  }

  /// Deletes [dir] now, and again once its [users] are done: a cancelled
  /// ffmpeg can still be writing there, and Windows keeps files that are open.
  static Future<void> _remove(Directory dir, List<Future<void>> users) async {
    Future<void> delete() async {
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
    }

    await delete();
    for (final user in users) {
      try {
        await user;
      } catch (_) {}
    }
    await delete();
  }

  Future<String> _render(JoinExcerpt excerpt, CancelHandle cancel) async {
    final dir = await _folder(cancel);
    final render = (widget.render ?? renderJoinPreview)(project: widget.project, excerpt: excerpt, dir: dir, cancel: cancel);
    late final Future<void> written;
    written = () async {
      try {
        await render;
      } on FfmpegAbandoned catch (e) {
        await e.stopped;
      } catch (_) {}
      _writing.remove(written);
    }();
    _writing.add(written);
    final path = await render;
    if (cancel.cancelled) {
      File(path).delete().ignore();
      throw CancelledException();
    }
    _files.remove(excerpt.key);
    _files[excerpt.key] = path;
    while (_files.length > _filesKept) {
      File(_files.remove(_files.keys.first)!).delete().ignore();
    }
    return path;
  }

  JoinPlayer _ensurePlayer() {
    final existing = _player;
    if (existing != null) return existing;
    final player = _player = (widget.player ?? MediaKitJoinPlayer.new)();
    _subs.addAll([
      player.position.listen(_onPosition),
      player.finished.listen((_) {
        if (!mounted || _playing == null) return;
        setState(() {
          // When a switch is on its way, that starts from the beginning.
          if (_next == null) {
            _halt();
          } else {
            _playing = null;
            _position = 0;
          }
        });
      }),
    ]);
    if (_repeat) player.setRepeat(true).ignore();
    return player;
  }

  void _onPosition(double at) {
    if (!mounted) return;
    final from = _startingAt;
    if (from != null) {
      // Still from before it got there.
      if (at < from - 0.3) return;
      _startingAt = null;
    }
    // Just below zero while the end of the last round is still in the sound buffer.
    if (_playing != null) setState(() => _position = at < 0 ? 0 : at);
  }

  /// Plays the chosen join and sound, carrying on from the same spot when the
  /// join is already playing.
  Future<void> _start() async {
    final excerpt = joinExcerpt(widget.project, widget.settings, _join, dry: _dry);
    final request = ++_request;
    _cancelRender();
    _stallTimer?.cancel();
    if (_playing?.key == excerpt.key && _opened == excerpt.key) {
      // Already what's playing: switched back, or both sound the same.
      setState(() {
        _playing = excerpt;
        _next = null;
        _stalled = false;
      });
      return;
    }
    final cancel = _cancel = CancelHandle();
    widget.turn?.take(this);
    setState(() {
      _next = excerpt;
      _error = null;
      _outdated = false;
      _stalled = false;
    });
    _stallTimer = Timer(stallHintAfter, () {
      if (mounted && request == _request) setState(() => _stalled = true);
    });
    String? error;
    var opening = false;
    try {
      var path = _files[excerpt.key];
      if (path == null || !File(path).existsSync()) path = await _render(excerpt, cancel);
      if (!mounted || request != _request) return;
      final at = _playing?.sameSpotIn(excerpt, _position) ?? 0;
      final player = _ensurePlayer();
      opening = true;
      _opened = excerpt.key;
      _startingAt = double.infinity;
      await player.open(path, start: at);
      if (!mounted || request != _request) return;
      _playing = excerpt;
      _position = _startingAt = at;
    } on CancelledException {
      // A newer request took over, or the screen closed.
    } catch (e) {
      error = e.toString();
    }
    if (!mounted || request != _request) return;
    _stallTimer?.cancel();
    setState(() {
      if (opening && error != null) _halt();
      _next = null;
      _stalled = false;
      _error = error;
      // Back to showing what is still playing.
      if (error != null) _dry = _playing?.dry ?? _dry;
    });
  }

  /// Moves to another join, and plays it if this one was playing.
  void _choose(int join) {
    if (join == _join) return;
    final carryOn = _active;
    setState(() {
      _halt();
      _join = join;
      _outdated = false;
      _error = null;
    });
    if (carryOn) _start();
  }

  void _setDry(bool dry) {
    setState(() => _dry = dry);
    if (_active) _start();
  }

  void _setRepeat(bool repeat) {
    setState(() => _repeat = repeat);
    _player?.setRepeat(repeat).ignore();
  }

  String _partName(int i) {
    final label = widget.project.segments[i].label.trim();
    return label.isEmpty ? 'Part ${i + 1}' : '${i + 1}. $label';
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final joins = joinCount(widget.project);
    if (joins == 0) return const SizedBox.shrink();
    final t = Theme.of(context);
    final on = widget.enabled;
    final playing = _playing;
    return Card(
      margin: const EdgeInsets.only(top: 8, bottom: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Hear a join', style: t.textTheme.titleSmall),
            Row(
              children: [
                IconButton(
                  tooltip: 'Previous join',
                  icon: const Icon(Icons.chevron_left),
                  onPressed: on && _join > 0 ? () => _choose(_join - 1) : null,
                ),
                Expanded(
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<int>(
                      isExpanded: true,
                      value: _join,
                      onChanged: on ? (v) => _choose(v!) : null,
                      items: [
                        for (var i = 0; i < joins; i++)
                          DropdownMenuItem(
                            value: i,
                            child: Text('${_partName(i)} → ${_partName(i + 1)}', overflow: TextOverflow.ellipsis),
                          ),
                      ],
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Next join',
                  icon: const Icon(Icons.chevron_right),
                  onPressed: on && _join < joins - 1 ? () => _choose(_join + 1) : null,
                ),
              ],
            ),
            Row(
              children: [
                IconButton.filled(
                  tooltip: _active ? 'Stop' : 'Play this join',
                  icon: Icon(_active ? Icons.stop : Icons.play_arrow),
                  onPressed: !on ? null : _active ? () => setState(_halt) : _start,
                ),
                IconButton(
                  tooltip: 'Repeat',
                  isSelected: _repeat,
                  icon: const Icon(Icons.repeat),
                  selectedIcon: Icon(Icons.repeat_on, color: t.colorScheme.primary),
                  onPressed: on ? () => _setRepeat(!_repeat) : null,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: LinearProgressIndicator(
                    value: _next != null
                        ? null
                        : playing == null
                            ? 0
                            : (_position / playing.length).clamp(0.0, 1.0),
                    minHeight: 6,
                    borderRadius: BorderRadius.circular(3),
                    semanticsLabel: _next != null ? 'Making a preview' : 'Preview',
                  ),
                ),
                const SizedBox(width: 12),
                Text(
                  playing == null
                      ? ''
                      : '${formatTime(_position, decimals: 0)} / ${formatTime(playing.length, decimals: 0)}',
                  style: t.textTheme.labelMedium?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ],
            ),
            const SizedBox(height: 4),
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('As exported')),
                ButtonSegment(value: true, label: Text('Dry')),
              ],
              selected: {_dry},
              onSelectionChanged: on ? (v) => _setDry(v.first) : null,
            ),
            if (_dry) _note(t, 'Dry is both parts straight back to back, with nothing added.'),
            if (widget.settings.normalize)
              _note(t, 'Volume is approximate here. "Even out the volume" works on the whole recording, but a preview '
                  'only has these few seconds to go by, so the export may be louder or quieter.'),
            if (_outdated) _note(t, 'Something changed, so the preview stopped. Play it again to hear the change.'),
            if (_stalled) const StallHint(),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: SelectableText(_error!, style: TextStyle(color: t.colorScheme.error)),
              ),
          ],
        ),
      ),
    );
  }

  Widget _note(ThemeData t, String text) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(text, style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant)),
      );
}
