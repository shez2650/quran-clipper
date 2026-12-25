import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/ui/part_playback.dart';

/// A player whose seeks finish only when the test says so, and a clock the
/// test moves by hand.
class _Rig {
  _Rig() {
    playback = PartPlayback(
      seek: (t) {
        final done = Completer<void>();
        seeks.add((t, done));
        return done.future;
      },
      play: () => plays++,
      pause: () => pauses++,
      onPart: (part) {
        started.add(part);
        startedAt.add(playback.position);
      },
      onStopped: () => stops++,
      duration: () => 600,
      clock: () => now,
    );
  }

  late final PartPlayback playback;
  var now = DateTime(2026);
  final seeks = <(double, Completer<void>)>[];
  final started = <Segment>[];

  /// The playhead as each part was announced.
  final startedAt = <double>[];
  var plays = 0, pauses = 0, stops = 0;

  void wait(double seconds) => now = now.add(Duration(microseconds: (seconds * 1e6).round()));

  /// The player carries out the latest seek, then starts reporting from it.
  Future<void> finishSeek() async {
    seeks.last.$2.complete();
    await Future<void>.delayed(Duration.zero);
  }

  /// Plays for [seconds], with the player reporting every [step].
  void playFor(double seconds, double from, {double step = 0.05}) {
    for (var t = 0.0; t <= seconds + 1e-9; t += step) {
      wait(step);
      playback.onPosition(from + t);
    }
  }
}

Segment part(String id, double start, double end) => Segment(id: id, start: start, end: end);

void main() {
  test('a part right before the one just played, out of order, plays in full', () async {
    final r = _Rig();
    r.playback.onPlaying(true);
    r.playback.playQueue([part('a', 10.0, 10.5), part('b', 9.5, 9.8)]);
    expect(r.seeks.single.$1, 10.0);
    await r.finishSeek();
    r.playFor(0.5, 10.0);
    // Part a reached its end: on to b.
    expect(r.started.map((p) => p.id), ['a', 'b']);
    expect(r.seeks.last.$1, 9.5);
    expect(r.playback.index, 1);

    // The player is still where a ended, and says so, before and after it
    // carries out the seek back to 9.5.
    r.playback.onPosition(10.5);
    r.playback.onPosition(10.0);
    expect(r.playback.index, 1, reason: 'not mistaken for b ending');
    expect(r.playback.position, 9.5);
    await r.finishSeek();
    r.playback.onPosition(10.0);
    r.playback.onPosition(10.45);
    expect(r.playback.queue, isNotNull, reason: 'stale reports after the seek are ignored too');
    expect(r.pauses, 0);

    // Then b really plays, from 9.5 to 9.8, and only then does it stop.
    r.playFor(0.25, 9.5);
    expect(r.pauses, 0);
    r.wait(0.05);
    r.playback.onPosition(9.8);
    expect(r.pauses, 1);
    expect(r.stops, 1);
    expect(r.playback.queue, isNull);
  });

  test('the frame that moves on to a part is already at its start, whichever noticed first', () async {
    for (final byReport in [false, true]) {
      final r = _Rig();
      r.playback.onPlaying(true);
      // Reordered: the later part of the recording comes first.
      r.playback.playQueue([part('b', 100, 120), part('a', 10, 40)]);
      await r.finishSeek();
      r.playback.onPosition(100);
      r.wait(19.99);
      expect(r.playback.tick(), closeTo(119.99, 1e-6));
      r.wait(0.02);
      if (byReport) {
        r.playback.onPosition(120.01);
        expect(r.playback.position, 10);
      }
      expect(r.playback.tick(), 10, reason: 'never past the end of the part before');
      expect(r.started.map((p) => p.id), ['b', 'a']);
      expect(r.startedAt, [100, 10], reason: 'nor when the part is announced');
      await r.finishSeek();
      r.playback.onPosition(10);
      r.wait(30.01);
      expect(r.playback.tick(), 40, reason: 'and it stops at the end of the last one');
      expect(r.stops, 1);
    }
  });

  test('a very short part is not used up by a slow seek', () async {
    final r = _Rig();
    r.playback.onPlaying(true);
    r.playback.playQueue([part('long', 20, 21), part('short', 5.0, 5.2)]);
    await r.finishSeek();
    r.playFor(1.0, 20);
    expect(r.seeks.last.$1, 5.0);
    // The seek takes a whole second; the ticker keeps asking meanwhile.
    for (var i = 0; i < 60; i++) {
      r.wait(1 / 60);
      expect(r.playback.tick(), 5.0, reason: 'the playhead waits at the target');
    }
    expect(r.pauses, 0, reason: 'nothing ends while the seek is under way');
    await r.finishSeek();
    // From now on the playhead runs on from 5.0.
    r.wait(0.1);
    expect(r.playback.tick(), closeTo(5.1, 1e-6));
    expect(r.pauses, 0);
    r.wait(0.1);
    expect(r.playback.tick(), closeTo(5.2, 1e-6));
    expect(r.pauses, 1, reason: 'stops once the 0.2 s have really played');
  });

  test('a seek finishing after a newer one does not count for the newer one', () async {
    final r = _Rig();
    r.playback.onPlaying(true);
    unawaited(r.playback.seekTo(30));
    unawaited(r.playback.seekTo(40));
    expect(r.playback.generation, 2);
    // The first seek finishes: the second is still under way.
    r.seeks.first.$2.complete();
    await Future<void>.delayed(Duration.zero);
    r.wait(0.5);
    expect(r.playback.position, 40, reason: 'still waiting for the newer seek');
    r.playback.onPosition(30.2);
    expect(r.playback.position, 40);
    await r.finishSeek();
    r.playback.onPosition(40.05);
    expect(r.playback.seeking, isFalse);
    expect(r.playback.position, closeTo(40.05, 1e-9));
  });

  test('"reached the end" from the old spot does not stop the next part', () async {
    final r = _Rig();
    r.playback.onPlaying(true);
    r.playback.playQueue([part('end', 590, 600), part('next', 12, 14)]);
    await r.finishSeek();
    r.playFor(10, 590);
    expect(r.seeks.last.$1, 12, reason: 'on to the next part');
    // The player also says it reached the end of the file.
    r.playback.onCompleted();
    expect(r.playback.queue, isNotNull);
    await r.finishSeek();
    r.playback.onPosition(12.0);
    r.playback.onCompleted();
    // Now settled at the next part, a real end of file finishes it.
    expect(r.playback.queue, isNull);
    expect(r.pauses, 1);
  });

  test('a player that lands somewhere else is believed after a while', () async {
    final r = _Rig();
    r.playback.onPlaying(true);
    unawaited(r.playback.seekTo(100));
    await r.finishSeek();
    r.playback.onPosition(97.4);
    expect(r.playback.position, 100, reason: 'too far from the target, at first');
    r.wait(PartPlayback.confirmTimeout.inMicroseconds / 1e6);
    r.playback.onPosition(97.6);
    expect(r.playback.seeking, isFalse);
    expect(r.playback.position, closeTo(97.6, 1e-9));
  });

  test('moving the playhead by hand ends playing parts back to back', () async {
    final r = _Rig();
    r.playback.onPlaying(true);
    r.playback.playQueue([part('a', 1, 2), part('b', 3, 4)]);
    await r.finishSeek();
    r.playback.userSeek(50);
    expect(r.playback.queue, isNull);
    expect(r.playback.stopAt, isNull);
    await r.finishSeek();
    r.playFor(3, 50);
    expect(r.pauses, 0);
    expect(r.started.map((p) => p.id), ['a']);
  });

  test('playing one stretch stops at its end and leaves the playhead there', () async {
    final r = _Rig();
    r.playback.playRange(7, 8);
    expect(r.plays, 1);
    r.playback.onPlaying(true);
    await r.finishSeek();
    r.playFor(1, 7);
    expect(r.pauses, 1);
    expect(r.seeks.last.$1, 8);
    expect(r.playback.position, 8);
  });

  test('the playhead runs at the playing speed', () async {
    final r = _Rig();
    unawaited(r.playback.seekTo(10));
    await r.finishSeek();
    r.playback.onPosition(10);
    r.playback.onPlaying(true);
    r.playback.rate = 0.5;
    r.wait(2);
    expect(r.playback.position, closeTo(11, 1e-6));
    r.playback.onPlaying(false);
    r.wait(5);
    expect(r.playback.position, closeTo(11, 1e-6), reason: 'paused');
  });
}
