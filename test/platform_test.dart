import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:quran_clipper/platform/ffmpeg_runner.dart';
import 'package:quran_clipper/services/waveform.dart';
import 'package:quran_clipper/ui/settings_screen.dart';

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('qc platform '));
  tearDown(() => dir.delete(recursive: true));

  test('a failed ffmpeg cancel is reported, never left unhandled', () async {
    final errors = <Object>[];
    cancelQuietly(() => Future<void>.error(StateError('plugin gone')), onError: errors.add);
    cancelQuietly(() => throw StateError('thrown at once'), onError: errors.add);
    cancelQuietly(() async {}, onError: errors.add);
    await Future<void>.delayed(Duration.zero);
    expect(errors.map((e) => '$e'), [contains('thrown at once'), contains('plugin gone')]);
  });

  test("only the file picker's own copy of the client secret is removed", () async {
    final cache = await Directory(p.join(dir.path, 'cache')).create();
    final copy = File(p.join(cache.path, 'file_picker', 'client_secret.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync('{}');
    final mine = File(p.join(dir.path, 'Downloads', 'client_secret.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync('{}');
    await discardPickedCopy(mine.path, cacheDir: cache.path);
    expect(mine.existsSync(), isTrue, reason: "the user's own file");
    await discardPickedCopy(p.join(cache.path, '..', 'Downloads', 'client_secret.json'), cacheDir: cache.path);
    expect(mine.existsSync(), isTrue, reason: 'not through ..');
    await discardPickedCopy(copy.path, cacheDir: null);
    expect(copy.existsSync(), isTrue, reason: 'computers hand over the real file');
    await discardPickedCopy(copy.path, cacheDir: cache.path);
    expect(copy.existsSync(), isFalse);
    await discardPickedCopy(copy.path, cacheDir: cache.path);
    await discardPickedCopy(null, cacheDir: cache.path);
  });

  group('waveform', () {
    test('a loud moment shows only in spans that really contain it', () {
      final peaks = Float32List(50 * 600);
      peaks[12345] = 1.0;
      final w = Waveform(peaks, 50);
      final at = 12345 / 50;
      expect(w.maxBetween(at - 100, at + 100), 1.0);
      // The coarse stretches around it overlap these spans, but the peak
      // itself is outside them.
      expect(w.maxBetween(at - 100, at - 0.04), 0);
      expect(w.maxBetween(at + 0.04, at + 100), 0);
      expect(w.maxBetween(0, at - 0.02), 0);
      expect(w.maxBetween(at + 0.02, 600), 0);
    });

    test('matches reading every peak, for any span', () {
      final rnd = Random(7);
      for (final length in [1, 9, 10, 11, 999, 1000, 1001, 12345, 50 * 600 + 7]) {
        final peaks = Float32List.fromList([for (var i = 0; i < length; i++) rnd.nextDouble()]);
        final w = Waveform(peaks, 50);
        for (var k = 0; k < 300; k++) {
          final a = rnd.nextDouble() * (length + 20) / 50 - 0.2;
          final b = a + rnd.nextDouble() * rnd.nextDouble() * length / 50;
          final from = a * 50, to = b * 50;
          var expected = 0.0;
          if (to > 0 && from < length) {
            final lo = max(0, from.floor());
            final hi = min(length, max(lo + 1, to.ceil()));
            for (var i = lo; i < hi; i++) {
              expected = max(expected, peaks[i]);
            }
          }
          expect(w.maxBetween(a, b), expected, reason: 'length $length, $a..$b');
        }
      }
    });
  });
}
