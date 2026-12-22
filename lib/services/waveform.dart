import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../core/models.dart';
import '../core/render.dart';
import '../platform/ffmpeg_runner.dart';

/// Peak levels (0..1) at [peaksPerSecond] across the whole source, with
/// coarser copies so a zoomed-out view never scans every peak.
class Waveform {
  Waveform(this.peaks, this.peaksPerSecond) : levels = buildPeakLevels(peaks);
  final Float32List peaks;
  final int peaksPerSecond;

  /// [peaks], then the loudest of every [levelFactor] of them, then of every
  /// [levelFactor] of those, and so on.
  final List<Float32List> levels;

  static const levelFactor = 10;

  double get duration => peaks.length / peaksPerSecond;

  /// The loudest peak from [t0] to [t1] seconds, reading at most a few
  /// dozen values per level whatever the span.
  ///
  /// Coarse values are only used where the whole stretch they stand for is
  /// inside the span; the ragged ends are read from finer levels, down to
  /// single peaks, so a loud moment just outside the span never shows in it.
  double maxBetween(double t0, double t1) {
    final from = t0 * peaksPerSecond, to = t1 * peaksPerSecond;
    if (to <= 0 || from >= peaks.length) return 0;
    var lo = max(0, from.floor());
    var hi = min(peaks.length, max(lo + 1, to.ceil()));
    var m = 0.0;
    for (var level = 0; lo < hi; level++) {
      final values = levels[level];
      if (level + 1 == levels.length) {
        for (var i = lo; i < hi; i++) {
          if (values[i] > m) m = values[i];
        }
        break;
      }
      // Values at this level up to where the next level's stretches line up.
      while (lo < hi && lo % levelFactor != 0) {
        if (values[lo] > m) m = values[lo];
        lo++;
      }
      // At the very end the next level's last value may stand for fewer.
      while (lo < hi && hi % levelFactor != 0 && hi != values.length) {
        hi--;
        if (values[hi] > m) m = values[hi];
      }
      if (lo >= hi) break;
      lo ~/= levelFactor;
      hi = (hi + levelFactor - 1) ~/ levelFactor;
    }
    return m;
  }
}

/// Each level holds the loudest of every [Waveform.levelFactor] values of the
/// one before, down to a level of under a thousand values.
List<Float32List> buildPeakLevels(Float32List peaks) {
  final out = <Float32List>[peaks];
  while (out.last.length > 1000) {
    final prev = out.last;
    final next = Float32List((prev.length / Waveform.levelFactor).ceil());
    for (var i = 0; i < next.length; i++) {
      var m = 0.0;
      final end = min(prev.length, (i + 1) * Waveform.levelFactor);
      for (var j = i * Waveform.levelFactor; j < end; j++) {
        if (prev[j] > m) m = prev[j];
      }
      next[i] = m;
    }
    out.add(next);
  }
  return out;
}

const _sampleRate = 4000;
const _peaksPerSecond = 50;

/// FNV-1a, so cache names stay the same from one run to the next.
String _stableHash(String s) {
  var h = 0x811c9dc5;
  for (final b in utf8.encode(s)) {
    h = ((h ^ b) * 0x01000193) & 0xffffffff;
  }
  return h.toRadixString(16).padLeft(8, '0');
}

/// Loads the cached waveform for [source] or builds it with ffmpeg. The cache
/// is keyed on the file's path, size and modification time, so a replaced
/// file never shows the old one's waveform.
Future<Waveform> loadWaveform(String source, Directory cacheDir, {CancelHandle? cancel}) async {
  final stat = await File(source).stat();
  if (stat.type == FileSystemEntityType.notFound) {
    throw FileSystemException('The recording is no longer there', source);
  }
  final name = 'waveform_${_stableHash('$source|${stat.size}|${stat.modified.millisecondsSinceEpoch}')}.peaks';
  final cache = File(p.join(cacheDir.path, name));
  if (await cache.exists()) {
    final bytes = await cache.readAsBytes();
    if (bytes.isNotEmpty && bytes.length % 4 == 0) {
      return Waveform(bytes.buffer.asFloat32List(bytes.offsetInBytes, bytes.lengthInBytes ~/ 4), _peaksPerSecond);
    }
  }
  final raw = File(p.join(cacheDir.path, 'waveform.${newId()}.raw'));
  try {
    try {
      await FfmpegRunner.instance.run(buildWaveformArgs(input: source, output: raw.path, sampleRate: _sampleRate),
          cancel: cancel);
    } on FfmpegAbandoned catch (e) {
      unawaited(e.stopped.then((_) => _deleteQuietly(raw)));
      rethrow;
    }
    cancel?.throwIfCancelled();
    final peaks = await compute(peaksFromPcmFile, raw.path);
    cancel?.throwIfCancelled();
    final tmp = File('${cache.path}.${newId()}.tmp');
    try {
      await tmp.writeAsBytes(peaks.buffer.asUint8List(peaks.offsetInBytes, peaks.lengthInBytes), flush: true);
      await tmp.rename(cache.path);
    } catch (_) {
      await _deleteQuietly(tmp);
      rethrow;
    }
    // Waveforms of earlier versions of this file are no use any more.
    await for (final e in cacheDir.list()) {
      final base = p.basename(e.path);
      if (e is File && base.startsWith('waveform_') && base.endsWith('.peaks') && base != name) {
        await _deleteQuietly(e);
      }
    }
    return Waveform(peaks, _peaksPerSecond);
  } finally {
    await _deleteQuietly(raw);
  }
}

Future<void> _deleteQuietly(File f) async {
  try {
    if (await f.exists()) await f.delete();
  } catch (_) {}
}

/// Peaks of a raw mono 16-bit file, read a megabyte at a time so a long
/// recording never has to fit in memory at once. Runs in an isolate.
Float32List peaksFromPcmFile(String path) {
  const per = _sampleRate ~/ _peaksPerSecond;
  final file = File(path).openSync();
  try {
    final length = file.lengthSync();
    final out = Float32List((length ~/ 2 / per).ceil());
    final buffer = Uint8List(1 << 20);
    var sample = 0, peak = 0, carry = -1;
    var loudest = 1;
    while (true) {
      final got = file.readIntoSync(buffer);
      if (got <= 0) break;
      var i = 0;
      if (carry >= 0) {
        // A sample split across two reads.
        final v = (buffer[0] << 8 | carry).toSigned(16).abs();
        if (v > peak) peak = v;
        sample++;
        if (sample % per == 0) {
          out[sample ~/ per - 1] = peak.toDouble();
          if (peak > loudest) loudest = peak;
          peak = 0;
        }
        carry = -1;
        i = 1;
      }
      for (; i + 1 < got; i += 2) {
        final v = (buffer[i + 1] << 8 | buffer[i]).toSigned(16).abs();
        if (v > peak) peak = v;
        sample++;
        if (sample % per == 0) {
          out[sample ~/ per - 1] = peak.toDouble();
          if (peak > loudest) loudest = peak;
          peak = 0;
        }
      }
      if (i < got) carry = buffer[i];
    }
    if (sample % per != 0 && sample ~/ per < out.length) {
      out[sample ~/ per] = peak.toDouble();
      if (peak > loudest) loudest = peak;
    }
    // Normalise so quiet recordings still draw a readable shape.
    for (var i = 0; i < out.length; i++) {
      out[i] = out[i] / loudest;
    }
    return out;
  } finally {
    file.closeSync();
  }
}
