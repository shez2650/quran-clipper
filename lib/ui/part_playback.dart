import 'dart:async';
import 'dart:math';

import '../core/models.dart';

/// Plays marked parts back to back (or one stretch) on a player whose seeks
/// land some time after they are asked for, and estimates the playhead
/// between the player's position reports.
///
/// Every seek starts a new generation, and until the player has carried it
/// out nothing from before counts: position reports and "reached the end"
/// events still arriving from the old spot are ignored, the playhead waits at
/// the target instead of running on, and no part is ended early. So parts in
/// any order, right next to each other or very short, each play in full.
class PartPlayback {
  PartPlayback({
    required this._seek,
    required this._play,
    required this._pause,
    this.onPart,
    this.onStopped,
    double Function()? duration,
    DateTime Function()? clock,
  })  : _duration = duration ?? (() => double.infinity),
        _clock = clock ?? DateTime.now {
    _reportedAt = _clock();
  }

  final Future<void> Function(double seconds) _seek;
  final void Function() _play;
  final void Function() _pause;
  final double Function() _duration;
  final DateTime Function() _clock;

  /// A part of the queue starts playing. [position] is already its start.
  final void Function(Segment part)? onPart;

  /// Playing the queue or stretch came to its end, where [position] now is.
  final void Function()? onStopped;

  /// After the player says a seek is done, the first report this close to
  /// the target confirms it; reports further away are still from before.
  static const confirmTolerance = 0.15;

  /// ...unless none comes this soon after: the player landed somewhere else
  /// (at the end of the file, say), and its reports are believed again.
  static const confirmTimeout = Duration(milliseconds: 1500);

  /// Counts seeks: a seek finishing after a newer one was asked for is
  /// ignored.
  int get generation => _generation;
  int _generation = 0;

  double? _target;
  bool _settled = true;
  DateTime? _settledAt;

  double _reported = 0;
  late DateTime _reportedAt;
  bool _playing = false;
  double _rate = 1;

  List<Segment>? _queue;
  int _index = 0;
  double? _stopAt;

  bool get playing => _playing;

  /// A seek hasn't been confirmed by the player yet.
  bool get seeking => _target != null;

  /// The parts being played back to back, if any, and which one is playing.
  List<Segment>? get queue => _queue;
  int get index => _index;

  /// Where playing stops (or moves on to the next part).
  double? get stopAt => _stopAt;

  set rate(double r) {
    _reported = position;
    _reportedAt = _clock();
    _rate = r;
  }

  /// Where the playhead is now: the last report, run on at the playing speed
  /// while playing, and held at the target while a seek is under way.
  double get position {
    if (!_playing || !_settled) return _reported;
    final elapsed = _clock().difference(_reportedAt).inMicroseconds / 1e6;
    return min(_duration(), _reported + elapsed * _rate);
  }

  /// Moves the playhead to [seconds] at once and asks the player to follow.
  Future<void> seekTo(double seconds) {
    final t = seconds.clamp(0, _duration()).toDouble();
    final gen = ++_generation;
    _target = t;
    _settled = false;
    _settledAt = null;
    _reported = t;
    _reportedAt = _clock();
    void settle() {
      if (gen != _generation) return;
      _settled = true;
      _settledAt = _reportedAt = _clock();
    }

    return _seek(t).then((_) => settle(), onError: (Object _) => settle());
  }

  /// A position report from the player.
  void onPosition(double at) {
    final target = _target;
    if (target != null) {
      // Still from before the seek.
      if (!_settled) return;
      final near = (at - target).abs() <= confirmTolerance;
      final waited = _clock().difference(_settledAt!) >= confirmTimeout;
      if (!near && !waited) return;
      _target = null;
    }
    _reported = at;
    _reportedAt = _clock();
    _checkStop(at);
  }

  void onPlaying(bool playing) {
    _reported = position;
    _reportedAt = _clock();
    _playing = playing;
  }

  /// The player reached the end of the file.
  void onCompleted() {
    // From the old spot, before a seek away from it.
    if (_target != null) return;
    if (_stopAt != null) {
      _finishPart();
    } else {
      _queue = null;
    }
  }

  /// For the ticker: the playhead now, ending (or moving on from) the part
  /// it has reached. In the frame that moves on, that is the start of the
  /// next part, never the end of the last one.
  double tick() {
    if (_playing && _settled) _checkStop(position);
    return position;
  }

  /// Plays [parts] one after another, each from its start to its end.
  void playQueue(List<Segment> parts) {
    if (parts.isEmpty) return;
    _queue = List.of(parts);
    _index = 0;
    _stopAt = parts.first.end;
    unawaited(seekTo(parts.first.start));
    onPart?.call(parts.first);
    _play();
  }

  /// Plays from [start] to [end].
  void playRange(double start, double end) {
    _queue = null;
    _stopAt = end;
    unawaited(seekTo(start));
    _play();
  }

  /// The user moved the playhead: whatever was being played back to back
  /// stops being so.
  void userSeek(double seconds) {
    stop();
    unawaited(seekTo(seconds));
  }

  /// Forgets the queue and where to stop (pausing is the caller's).
  void stop() {
    _queue = null;
    _stopAt = null;
  }

  void _checkStop(double t) {
    final stop = _stopAt;
    if (stop == null || t < stop) return;
    _finishPart();
  }

  void _finishPart() {
    final q = _queue;
    if (q != null && _index + 1 < q.length) {
      _index++;
      final next = q[_index];
      _stopAt = next.end;
      unawaited(seekTo(next.start));
      onPart?.call(next);
      // In case the player had stopped at the end of the file.
      _play();
      return;
    }
    final stop = _stopAt;
    _stopAt = null;
    _queue = null;
    _pause();
    if (stop != null) unawaited(seekTo(stop));
    onStopped?.call();
  }
}
