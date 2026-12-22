import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/core/render.dart';
import 'package:quran_clipper/platform/ffmpeg_runner.dart';

/// Run with flutter test tool/benchmark_audio_seek.dart. The Android integration
/// test runs the same comparison with the bundled FFmpeg instead of the CLI.
void main() {
  test('single audio cut on host FFmpeg', () async {
    final version = await Process.run('ffmpeg', ['-version']);
    debugPrint((version.stdout as String).split('\n').first);
    await benchmarkAudioSeek(ProcessFfmpegRunner(), Directory.systemTemp);
  }, timeout: const Timeout(Duration(minutes: 5)));
}

Future<void> benchmarkAudioSeek(FfmpegRunner ffmpeg, Directory parent) async {
  final dir = await parent.createTemp('qc_seek');
  try {
    final block = p.join(dir.path, 'block.aac');
    final source = p.join(dir.path, 'source.m4a');
    // Repeat 24 seconds of ADTS packets 75 times, then mux once to build the
    // seek index. Drop one frame to account for the AAC encoder's priming.
    // Impulses 30 ms either side of both cuts reveal extra or missing audio.
    const signal = r'0.08*sin(2*PI*267*t)+0.8*eq(mod(n\,576000)\,193440)+0.8*eq(mod(n\,576000)\,190560)';
    await ffmpeg.run([
      '-f', 'lavfi', '-i', 'aevalsrc=$signal:s=48000:d=24',
      '-af', 'atrim=start_sample=1024', '-c:a', 'aac', '-b:a', '128k', block,
    ]);
    // Some FFmpeg builds drop one packet on each -stream_loop of raw AAC.
    final packets = await File(block).readAsBytes();
    final repeated = File(p.join(dir.path, 'full.aac'));
    final sink = repeated.openWrite();
    try {
      for (var i = 0; i < 75; i++) {
        sink.add(packets);
      }
    } finally {
      await sink.close();
    }
    await ffmpeg.run(['-i', repeated.path, '-c:a', 'copy', source]);
    await repeated.delete();
    final probed = await ffmpeg.probe(source);
    expect(probed.duration, closeTo(1800, 0.001));
    expect(probed.seeksExactly, isTrue);

    for (final start in [4.0, 1780.0]) {
      final times = {false: <int>[], true: <int>[]};
      String output(bool automatic) => p.join(dir.path, '$automatic.mp3');
      for (var pair = 0; pair < 6; pair++) {
        for (final automatic in [pair.isOdd, pair.isEven]) {
          final args = buildAudioArgs(
            input: source,
            segments: [Segment(id: 'cut', start: start, end: start + 12)],
            settings: ExportSettings(format: AudioFormat.mp3, bitrateKbps: 192),
            output: output(automatic),
            seekEachPart: automatic ? null : false,
          );
          expect(args.contains('-ss'), automatic && start >= lateCutSeconds);
          final clock = Stopwatch()..start();
          await ffmpeg.run(args);
          times[automatic]!.add(clock.elapsedMicroseconds);
        }
      }
      for (final entry in times.entries) {
        final us = entry.value..sort();
        final median = (us[2] + us[3]) / 2000;
        debugPrint('cut $start s, ${entry.key ? "auto" : "linear"}: median $median ms, runs (µs) $us');
      }

      Future<Int16List> decode(bool automatic) async {
        final pcm = p.join(dir.path, 'samples.raw');
        await ffmpeg.run(['-y', '-i', output(automatic), '-ac', '1', '-f', 's16le', pcm]);
        final samples = (await File(pcm).readAsBytes()).buffer.asInt16List();
        expect(samples.length, 12 * 48000);
        final peaks = [for (var i = 0; i < samples.length; i++) if (samples[i].abs() > 8000) i];
        expect(peaks, [1440, samples.length - 1440]);
        return samples;
      }

      final linear = await decode(false);
      final automatic = await decode(true);
      var sum = 0.0;
      for (var i = 0; i < linear.length; i++) {
        final delta = linear[i] - automatic[i];
        sum += delta * delta;
      }
      final rms = sqrt(sum / linear.length) / 32768;
      debugPrint('cut $start s, decoded RMS difference (full scale) $rms');
      expect(rms, lessThan(0.001));
    }
    if (Platform.isAndroid) debugPrint('Android app peak RSS (bytes) ${ProcessInfo.maxRss}');
  } finally {
    await dir.delete(recursive: true);
  }
}
