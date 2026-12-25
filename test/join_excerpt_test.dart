import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:quran_clipper/core/join_excerpt.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/core/render.dart';
import 'package:quran_clipper/platform/ffmpeg_runner.dart';
import 'package:quran_clipper/services/reverb.dart';

/// System ffmpeg, when installed.
final ffmpeg = ['/opt/homebrew/bin/ffmpeg', '/usr/local/bin/ffmpeg', '/usr/bin/ffmpeg']
    .firstWhere((p) => File(p).existsSync(), orElse: () => '');

Project project(List<List<double>> parts, {String audioPath = '/a.wav', double duration = 0}) => Project(
      id: 'p',
      title: 't',
      audioPath: audioPath,
      duration: duration,
      segments: [for (var i = 0; i < parts.length; i++) Segment(id: '$i', start: parts[i][0], end: parts[i][1])],
    );

/// The parts of [e] by id, with where each is cut.
Map<String, (double, double)> cuts(JoinExcerpt e) => {for (final p in e.parts) p.id: (p.start, p.end)};

/// Where [e], the join after part [join] of [p], starts in the full export.
double placeInExport(Project p, ExportSettings s, int join, JoinExcerpt e) {
  final fps = s.video == VideoMode.original ? videoFrameRate : null;
  final segs = exportSegments(p.segments, p.duration, fps: fps);
  final used = fps == null ? s : alignSettingsToFrames(s);
  return stitchedStarts(segs, used, fps: fps)[join] + segs[join].length - e.outgoingEnd;
}

/// Notes what is asked of the real ffmpeg, and can get in the way of seeking.
class _SpyRunner extends FfmpegRunner {
  _SpyRunner(this.real);
  final FfmpegRunner real;
  final runs = <List<String>>[];
  bool exact = true;
  void Function()? onOutputProbe;
  Future<void> Function(List<String> args)? whenSeeking;

  @override
  Future<void> run(List<String> args, {void Function(double seconds)? onProgress, CancelHandle? cancel}) async {
    runs.add(args);
    final broken = whenSeeking;
    if (broken != null && args.contains('-ss')) return broken(args);
    return real.run(args, onProgress: onProgress, cancel: cancel);
  }

  @override
  Future<MediaInfo> probe(String path) async {
    if (runs.isNotEmpty && path == runs.last.last) onOutputProbe?.call();
    final info = await real.probe(path);
    return MediaInfo(duration: info.duration, hasAudio: info.hasAudio, hasVideo: info.hasVideo, seeksExactly: exact);
  }
}

void main() {
  group('what is heard', () {
    final p = project([[10, 60], [100, 150], [200, 250]]);

    test('about 3 seconds each side of a hard cut, in the chosen order', () {
      final e = joinExcerpt(p, ExportSettings(), 1);
      expect(e.length, 6);
      expect((e.outgoingEnd, e.incomingStart), (3, 3));
      expect(cuts(e).keys, ['1', '2']);
      expect(cuts(e)['1']!.$2, 150);
      expect(cuts(e)['2']!.$1, 200);
    });

    test('parts out of time order are joined as arranged, not as recorded', () {
      final e = joinExcerpt(project([[200, 250], [10, 60]]), ExportSettings(), 0);
      expect(cuts(e).keys, ['0', '1']);
      expect(cuts(e)['0']!.$2, 250);
      expect(cuts(e)['1']!.$1, 10);
    });

    test('a gap is heard in full, between the parts', () {
      final e = joinExcerpt(p, ExportSettings(join: JoinMode.gap, joinSeconds: 2.5), 0);
      expect(e.length, 8.5);
      expect((e.outgoingEnd, e.incomingStart), (3, 5.5));
    });

    test('a fade keeps 3 untouched seconds on each side of it', () {
      final e = joinExcerpt(p, ExportSettings(join: JoinMode.fade, joinSeconds: 3), 0);
      expect(e.length, 12);
      expect(audioGraph(e.parts, e.settings, window: e.window), allOf(contains('afade=t=out:st='), contains(':d=3.000')));
    });

    test('a crossfade overlaps, with 3 untouched seconds on each side of it', () {
      final e = joinExcerpt(p, ExportSettings(join: JoinMode.crossfade, joinSeconds: 2), 0);
      expect(e.length, 3 + 2 + 3);
      expect((e.outgoingEnd, e.incomingStart), (5, 3));
    });

    test('a crossfade is as long as in the export, even when a part elsewhere limits it', () {
      final short = project([[10, 60], [100, 150], [200, 201]]);
      final s = ExportSettings(join: JoinMode.crossfade, joinSeconds: 2);
      final e = joinExcerpt(short, s, 0);
      expect(crossfadeSeconds(short.segments, s), closeTo(0.49, 1e-9));
      expect(e.outgoingEnd - e.incomingStart, closeTo(0.49, 1e-9));
      expect(audioGraph(e.parts, e.settings), contains('acrossfade=d=0.490:'));
    });

    test('parts under 3 seconds are heard whole, and no more than those two', () {
      final e = joinExcerpt(project([[0, 50], [100, 101], [200, 201.5], [300, 350]]), ExportSettings(), 1);
      expect(e.length, 2.5);
      expect(e.outgoingEnd, 1);
    });

    test('a short part keeps the fades of its other joins', () {
      final short = project([[0, 50], [100, 102], [200, 201], [300, 350]]);
      final e = joinExcerpt(short, ExportSettings(join: JoinMode.fade, joinSeconds: 3), 1);
      final graph = audioGraph(e.parts, e.settings, window: e.window);
      final at = e.parts.indexWhere((s) => s.id == '1');
      expect(at, 1, reason: 'the part before is rendered too, so this one fades in');
      expect(graph, contains('afade=t=in:d=1.000,afade=t=out:st=1.000:d=1.000[a1]'));
      expect(graph, contains('afade=t=in:d=0.500,afade=t=out:st=0.500:d=0.500[a2]'));
    });

    test('the echo after a short last part is heard too, but not one that is cut off by the next', () {
      final short = project([[0, 50], [100, 101], [200, 201]]);
      final s = ExportSettings(masjidReverb: true);
      expect(joinExcerpt(short, s, 1).length, 1 + 3);
      expect(joinExcerpt(short, s, 0).length, 3 + 1);
    });

    test('dry is the same sound of both parts, straight back to back', () {
      final s = ExportSettings(join: JoinMode.gap, joinSeconds: 2, normalize: true, masjidReverb: true, fadeEdges: true);
      final e = joinExcerpt(p, s, 0, dry: true);
      expect(e.length, 6);
      expect((e.outgoingEnd, e.incomingStart), (3, 3));
      expect(audioGraph(e.parts, e.settings, window: e.window),
          allOf(isNot(contains('afir')), isNot(contains('loudnorm')), isNot(contains('apad'))));

      s.join = JoinMode.crossfade;
      expect(joinExcerpt(p, s, 0, dry: true).length, 10, reason: 'both parts in full where the export blends them');
    });

    test('footage is cut on the same frames as the export', () {
      final odd = project([[10.01, 60.02], [100.03, 150.04]]);
      final s = ExportSettings(video: VideoMode.original, join: JoinMode.gap, joinSeconds: 0.55);
      final e = joinExcerpt(odd, s, 0);
      expect(e.fps, videoFrameRate);
      expect(e.incomingStart - e.outgoingEnd, closeTo(17 / 30, 1e-9));
      for (final part in e.parts) {
        for (final edge in [part.start, part.end]) {
          expect((edge * 30 - (edge * 30).round()).abs(), lessThan(1e-6));
        }
      }
    });

    test('the project is left as it was', () {
      final before = p.toJson();
      final e = joinExcerpt(p, ExportSettings(join: JoinMode.fade), 0);
      for (final part in e.parts) {
        part.start += 1;
      }
      expect(p.toJson(), before);
    });

    test('long recordings cost no more than short ones', () {
      final long = project([[0, 3600], [4000, 9000], [9100, 9200]]);
      final e = joinExcerpt(long, ExportSettings(masjidReverb: true, normalize: true), 1);
      expect(e.parts.fold(0.0, (t, s) => t + s.length), lessThan(30));
    });

    test('only an export that joins parts has joins', () {
      expect(joinCount(p), 2);
      expect(joinCount(project([[0, 5]])), 0);
      expect(joinCount(project([])), 0);
      expect(joinCount(project([[0, 5], [6, 9]])..useOriginal()), 0);
      expect(joinCount(project([[0, 5], [6, 9]], duration: 20)..useWholeFile()), 0);
      expect(() => joinExcerpt(p, ExportSettings(), 2), throwsRangeError);
    });
  });

  group('same sound, same key', () {
    final p = project([[10, 60], [100, 150], [200, 250]]);
    String key(ExportSettings s, {bool dry = false}) => joinExcerpt(p, s, 0, dry: dry).key;

    test('everything that changes the sound changes the key', () {
      ExportSettings base() => ExportSettings(join: JoinMode.gap, joinSeconds: 1, masjidReverb: true);
      final changes = <void Function(ExportSettings)>[
        (s) => s.join = JoinMode.fade,
        (s) => s.joinSeconds = 1.1,
        (s) => s.normalize = true,
        (s) => s.masjidReverb = false,
        (s) => s.reverbAmount = ReverbAmount.strong,
        (s) => s.reverbSparkle = false,
      ];
      final keys = {key(base())};
      for (final change in changes) {
        final s = base();
        change(s);
        expect(keys.add(key(s)), isTrue);
      }
    });

    test('what does not reach the join leaves it alone', () {
      final s = ExportSettings();
      for (final change in <void Function(ExportSettings)>[
        (s) => s.format = AudioFormat.flac,
        (s) => s.bitrateKbps = 320,
        (s) => s.video = VideoMode.stillImage,
        (s) => s.joinSeconds = 2, // Unused by a hard cut.
        (s) => s.reverbAmount = ReverbAmount.light, // The reverb is off.
        (s) => s.fadeEdges = true, // Far from either end.
      ]) {
        final changed = s.copy();
        change(changed);
        expect(key(changed), key(s));
      }
      expect(key(s, dry: true), key(s), reason: 'a hard cut adds nothing');
    });

    test('moving an edge or changing the order changes it', () {
      final before = key(ExportSettings());
      final moved = project([[10, 59.9], [100, 150], [200, 250]]);
      expect(joinExcerpt(moved, ExportSettings(), 0).key, isNot(before));
      final reordered = project([[100, 150], [10, 60], [200, 250]]);
      expect(joinExcerpt(reordered, ExportSettings(), 0).key, isNot(before));
    });
  });

  group('switching between dry and exported', () {
    JoinExcerpt of(ExportSettings s, {bool dry = false}) => joinExcerpt(project([[10, 60], [100, 150]]), s, 0, dry: dry);

    test('carries on at the same spot, across a gap', () {
      final s = ExportSettings(join: JoinMode.gap, joinSeconds: 2);
      final wet = of(s), dry = of(s, dry: true);
      expect(wet.sameSpotIn(dry, 1), 1);
      expect(wet.sameSpotIn(dry, 4), 3, reason: 'in the gap: where the next part starts');
      expect(wet.sameSpotIn(dry, 6), 4);
      expect(dry.sameSpotIn(wet, 2.9), closeTo(2.9, 1e-9));
      expect(dry.sameSpotIn(wet, 4), 6);
    });

    test('and across a crossfade', () {
      final s = ExportSettings(join: JoinMode.crossfade, joinSeconds: 2);
      final wet = of(s), dry = of(s, dry: true);
      expect(wet.sameSpotIn(dry, 2), 2);
      expect(wet.sameSpotIn(dry, 3.5), 5.5, reason: 'the incoming part, half a second in');
      expect(dry.sameSpotIn(wet, 4), 4);
      expect(dry.sameSpotIn(wet, 6), 4);
    });

    test('parts of 0.2 seconds carry on too, right up to their end', () {
      final tiny = project([[10, 10.2], [100, 100.2]]);
      final s = ExportSettings(join: JoinMode.gap, joinSeconds: 1);
      final wet = joinExcerpt(tiny, s, 0), dry = joinExcerpt(tiny, s, 0, dry: true);
      expect(wet.length, closeTo(1.4, 1e-9));
      expect(dry.length, closeTo(0.4, 1e-9));
      expect(wet.sameSpotIn(dry, 0.1), closeTo(0.1, 1e-9));
      expect(wet.sameSpotIn(dry, 0.7), closeTo(0.2, 1e-9), reason: 'in the gap: the second part is next');
      expect(wet.sameSpotIn(dry, 1.25), closeTo(0.25, 1e-9), reason: 'inside the second part');
      expect(wet.sameSpotIn(dry, 1.38), closeTo(0.38, 1e-9));
      expect(wet.sameSpotIn(dry, 1.4 - 1 / renderSampleRate), closeTo(0.4 - 1 / renderSampleRate, 1e-9));
      expect(wet.sameSpotIn(dry, 1.4), 0, reason: 'all of it has been heard');
      expect(dry.sameSpotIn(wet, 0.1), closeTo(0.1, 1e-9));
      expect(dry.sameSpotIn(wet, 0.35), closeTo(1.35, 1e-9));
    });

    test('from the start when there is nothing left to hear', () {
      final s = ExportSettings(join: JoinMode.gap, joinSeconds: 2);
      expect(of(s).sameSpotIn(of(s, dry: true), 7.9), closeTo(5.9, 1e-9));
      expect(of(s).sameSpotIn(of(s, dry: true), 8), 0);
      final echo = ExportSettings(masjidReverb: true);
      final short = project([[10, 60], [100, 101]]);
      expect(joinExcerpt(short, echo, 0).sameSpotIn(joinExcerpt(short, echo, 0, dry: true), 5), 0);
    });
  });

  group('real ffmpeg', skip: ffmpeg.isEmpty ? 'ffmpeg not installed' : null, () {
    late Directory dir;
    late String src;
    late ReverbRig rig;
    final runner = ProcessFfmpegRunner(ffmpeg: ffmpeg, ffprobe: ffmpeg.replaceAll('ffmpeg', 'ffprobe'));

    setUpAll(() async {
      dir = await Directory.systemTemp.createTemp('qc_join');
      src = '${dir.path}/src.wav';
      // Noise that swells and dips: any slip in timing or level shows up.
      await runner.run([
        '-y', '-f', 'lavfi', '-i', 'anoisesrc=seed=7:color=pink:sample_rate=48000:duration=120:amplitude=0.6',
        '-af', "volume='0.55+0.45*sin(2*PI*0.7*t)':eval=frame,aformat=channel_layouts=stereo", src,
      ]);
      const mainIr = 'assets/reverb/masjid_ir_main.flac';
      final engine = await detectReverbEngine(runner, mainIr: mainIr, workDir: dir);
      rig = ReverbRig(mainIr: mainIr, shimmerIr: 'assets/reverb/masjid_ir_shimmer.flac', engine: engine);
    });
    tearDownAll(() => dir.delete(recursive: true));

    var n = 0;
    Future<Float32List> samplesOf(String wav) async {
      final raw = '$wav.raw';
      await runner.run(['-y', '-i', wav, '-ac', '1', '-c:a', 'pcm_f32le', '-f', 'f32le', raw]);
      final bytes = File(raw).readAsBytesSync();
      return bytes.buffer.asFloat32List(0, bytes.length ~/ 4);
    }

    Future<Float32List> render(List<String> Function(String out) args) async {
      final wav = '${dir.path}/${n++}.wav';
      await runner.run(args(wav));
      return samplesOf(wav);
    }

    Future<Float32List> renderExcerpt(JoinExcerpt e) =>
        render((out) => buildJoinExcerptArgs(e, output: out, seek: true, reverb: e.settings.masjidReverb ? rig : null));

    Future<Float32List> renderExport(Project p, ExportSettings s) {
      final fps = s.video == VideoMode.original ? videoFrameRate : null;
      return render((out) => buildAudioArgs(
            input: p.audioPath,
            segments: exportSegments(p.segments, p.duration, fps: fps),
            settings: (fps == null ? s.copy() : alignSettingsToFrames(s))..format = AudioFormat.wav,
            output: out,
            reverb: s.masjidReverb ? rig : null,
            fps: fps,
          ));
    }

    double rmsDb(Iterable<double> v) => 10 * log(v.fold(0.0, (t, x) => t + x * x) / v.length + 1e-20) / ln10;

    /// How far the excerpt is from the same stretch of [full], in dB below it,
    /// leaving out the de-click at its two ends.
    double difference(Float32List excerpt, Float32List full, double at) {
      final from = (at * renderSampleRate).round();
      const edge = 600;
      final same = [for (var i = edge; i < excerpt.length - edge; i++) full[from + i]];
      final diff = [for (var i = edge; i < excerpt.length - edge; i++) excerpt[i] - full[from + i]];
      return rmsDb(diff) - rmsDb(same);
    }

    /// Every join of [p] against the same places in its full export.
    Future<void> expectSameAsExport(Project p, ExportSettings s, {double within = -80}) async {
      final full = await renderExport(p, s);
      for (var i = 0; i < joinCount(p); i++) {
        final e = joinExcerpt(p, s, i);
        final heard = await renderExcerpt(e);
        expect(heard.length / renderSampleRate, closeTo(e.length, 0.002), reason: 'join $i');
        expect(difference(heard, full, placeInExport(p, s, i, e)), lessThan(within), reason: 'join $i');
      }
    }

    Project long() => project([[80, 100], [20, 34], [50, 66]], audioPath: src, duration: 120);
    Project short() => project([[80, 100], [20, 21.2], [50, 50.9], [5, 6.5], [30, 42]], audioPath: src, duration: 120);

    test('the comparison notices a single sample of slip', () async {
      final p = long();
      final e = joinExcerpt(p, ExportSettings(), 0);
      final full = await renderExport(p, ExportSettings());
      final at = placeInExport(p, ExportSettings(), 0, e);
      expect(difference(await renderExcerpt(e), full, at + 1 / renderSampleRate), greaterThan(-25));
    });

    for (final (name, make) in [('long parts, out of order', long), ('parts under 3 seconds', short)]) {
      for (final join in JoinMode.values) {
        for (final reverb in [false, true]) {
          test('${join.name}${reverb ? ' with reverb' : ''}, $name: the same as in the full export', () =>
              expectSameAsExport(make(), ExportSettings(join: join, joinSeconds: 2.2, masjidReverb: reverb, reverbSparkle: false)));
        }
      }
    }

    test('with sparkle too, but for the shimmer, which never comes out the same twice', () =>
        expectSameAsExport(long(), ExportSettings(join: JoinMode.crossfade, joinSeconds: 1, masjidReverb: true), within: -25));

    test('parts shorter than the fades at the start and end of the recording', () => expectSameAsExport(
          project([[80, 80.6], [20, 20.4], [50, 50.3], [5, 5.8]], audioPath: src, duration: 120),
          ExportSettings(join: JoinMode.gap, joinSeconds: 0.3, fadeEdges: true),
        ));

    test('many very short parts, whose echoes all reach the join', () => expectSameAsExport(
          project([for (var i = 0; i < 24; i++) [100 - i * 4, 100.3 - i * 4]], audioPath: src, duration: 120),
          ExportSettings(join: JoinMode.crossfade, joinSeconds: 3, masjidReverb: true, reverbSparkle: false),
        ));

    test('footage, on its frame grid', () => expectSameAsExport(
          project([[80.013, 100.02], [20.127, 21.345], [50.5, 66.777]], audioPath: src, duration: 120),
          ExportSettings(join: JoinMode.crossfade, joinSeconds: 0.77, video: VideoMode.original),
        ));

    test('the end of a part that runs past the recording is cut the same', () => expectSameAsExport(
          project([[50, 60], [110, 120.3], [20, 30]], audioPath: src, duration: 120),
          ExportSettings(join: JoinMode.fade, joinSeconds: 1),
        ));

    test('volume levelling keeps its timing, and is only near in level', () async {
      final p = long();
      final s = ExportSettings(join: JoinMode.gap, joinSeconds: 1.5, normalize: true);
      final full = await renderExport(p, s);
      final e = joinExcerpt(p, s, 0);
      final heard = await renderExcerpt(e);
      expect(heard.length / renderSampleRate, closeTo(e.length, 0.002));
      final from = (placeInExport(p, s, 0, e) * renderSampleRate).round();
      final there = Float32List.sublistView(full, from, from + heard.length);
      expect(rmsDb(heard), closeTo(rmsDb(there), 3));
      // Silent in just the same place.
      for (final sound in [heard, there]) {
        final gap = sound.sublist((e.outgoingEnd * renderSampleRate).round() + 50, (e.incomingStart * renderSampleRate).round() - 50);
        expect(rmsDb(gap), lessThan(-80));
      }
    });

    test('dry is the recording itself', () async {
      final p = long();
      final s = ExportSettings(join: JoinMode.crossfade, joinSeconds: 1, normalize: true, masjidReverb: true);
      final dry = await renderExcerpt(joinExcerpt(p, s, 0, dry: true));
      final whole = await render((out) => ['-y', '-i', src, '-c:a', 'pcm_s16le', out]);
      expect(dry.length, 8 * renderSampleRate);
      const clear = 600;
      for (final (at, source) in [(0, 96), (4, 20)]) {
        final a = at * renderSampleRate, b = source * renderSampleRate;
        final off = [for (var i = clear; i < 4 * renderSampleRate - clear; i++) dry[a + i] - whole[b + i]];
        expect(rmsDb(off), lessThan(-90));
      }
    });

    group('recordings that change when read from a seek point', () {
      // Chronological, so the export reads the recording once from the start;
      // then not, so it reads every part from just before it.
      const inOrder = [[4.0, 9.0], [31.5, 52.0], [64.25, 88.0], [90.0, 91.0], [97.0, 110.0]];
      const outOfOrder = [[64.25, 88.0], [31.5, 52.0], [97.0, 110.0], [4.0, 9.0]];
      late FfmpegRunner before;
      setUp(() {
        before = FfmpegRunner.instance;
        FfmpegRunner.instance = runner;
      });
      tearDown(() => FfmpegRunner.instance = before);

      Future<String> make(String name, List<String> args) async {
        final out = '${dir.path}/$name';
        await runner.run(['-y', ...args, out]);
        return out;
      }

      /// Two files one after the other: the clock starts again half way.
      Future<String> twice(String name, List<String> args) async {
        final halves = [
          for (final at in [0, 60]) await make('$at$name', ['-ss', '$at', '-t', '60', '-i', src, ...args]),
        ];
        final out = File('${dir.path}/$name');
        await out.writeAsBytes([for (final h in halves) ...File(h).readAsBytesSync()]);
        return out.path;
      }

      final sources = <String, Future<String> Function()>{
        'picture that starts after the sound': () => make('late picture.mp4', [
              '-i', src, '-itsoffset', '20', '-f', 'lavfi', '-i', 'testsrc=size=64x64:rate=5:duration=100',
              '-map', '0:a', '-map', '1:v', '-c:a', 'aac', '-aac_pns', '0', '-c:v', 'libx264', '-g', '100', '-pix_fmt', 'yuv420p',
            ]),
        'sound that starts late, in a transport stream': () => make('late sound.ts', [
              '-itsoffset', '3.3', '-i', src, '-f', 'lavfi', '-i', 'testsrc=size=64x64:rate=5:duration=120',
              '-map', '0:a', '-map', '1:v', '-c:a', 'aac', '-aac_pns', '0', '-c:v', 'libx264', '-g', '25', '-pix_fmt', 'yuv420p',
            ]),
        'joined Ogg files': () => twice('joined.ogg', ['-c:a', 'libopus']),
        'WebM, whose clock is rounded': () => make('rounded.webm', ['-i', src, '-c:a', 'libopus']),
      };

      sources.forEach((name, make) {
        test('$name: the preview is still the same as the export', () async {
          final input = await make();
          expect((await runner.probe(input)).seeksExactly, isFalse);
          for (final (parts, linear) in [
            (inOrder, true),
            // The export itself loses parts of joined Ogg files out of order.
            if (!input.endsWith('.ogg')) (outOfOrder, false),
          ]) {
            for (final s in [
              ExportSettings(join: JoinMode.crossfade, joinSeconds: 1),
              ExportSettings(join: JoinMode.gap, joinSeconds: 0.7, video: VideoMode.original),
            ]) {
              final p = project(parts, audioPath: input);
              final full = await renderExport(p, s);
              for (var i = 0; i < joinCount(p); i++) {
                final e = joinExcerpt(p, s, i);
                expect(buildJoinExcerptArgs(e, output: 'o.wav', seek: false), linear ? isNot(contains('-ss')) : contains('-ss'));
                final path = await renderJoinPreview(project: p, excerpt: e, dir: dir);
                expect(difference(await samplesOf(path), full, placeInExport(p, s, i, e)), lessThan(-80),
                    reason: '${linear ? 'in order' : 'out of order'}, ${s.join.name}, join $i');
              }
            }
          }
        });
      });
    });

    group('renderJoinPreview', () {
      late Directory out;
      late FfmpegRunner before;
      setUp(() async {
        before = FfmpegRunner.instance;
        FfmpegRunner.instance = runner;
        out = await dir.createTemp('previews');
      });
      tearDown(() => FfmpegRunner.instance = before);

      test('makes a file in the folder given', () async {
        final p = long();
        final e = joinExcerpt(p, ExportSettings(), 1);
        final path = await renderJoinPreview(project: p, excerpt: e, dir: out);
        expect(File(path).parent.path, out.path);
        expect((await runner.probe(path)).duration, closeTo(e.length, 0.002));
      });

      test('skips straight to the join only where that is exact', () async {
        final spy = _SpyRunner(runner);
        FfmpegRunner.instance = spy;
        final p = project([[1, 50], [60, 110]], audioPath: src, duration: 120);
        final e = joinExcerpt(p, ExportSettings(), 0);
        await renderJoinPreview(project: p, excerpt: e, dir: out);
        expect(spy.runs.single, containsAllInOrder(['-ss', '44.000000', '-i', src, '-ss', '59.000000', '-i', src]));
        spy
          ..runs.clear()
          ..exact = false;
        await renderJoinPreview(project: p, excerpt: e, dir: out);
        expect(spy.runs.single, isNot(contains('-ss')));
      });

      test('reads it as the export does when skipping to it fails or finds too little', () async {
        final p = project([[1, 50], [60, 110]], audioPath: src, duration: 120);
        final e = joinExcerpt(p, ExportSettings(), 0);
        for (final broken in [
          (List<String> args) => throw FfmpegException('nothing there'),
          (List<String> args) => runner.run(['-y', '-i', src, '-t', '1', args.last]),
        ]) {
          final spy = _SpyRunner(runner)..whenSeeking = broken;
          FfmpegRunner.instance = spy;
          final path = await renderJoinPreview(project: p, excerpt: e, dir: out);
          expect(spy.runs, hasLength(2));
          expect(spy.runs.last, isNot(contains('-ss')));
          expect((await runner.probe(path)).duration, closeTo(e.length, 0.002));
          expect(out.listSync().map((f) => f.path), [path], reason: 'the short one is gone');
          File(path).deleteSync();
        }
      });

      test('discards a seek result when its probe fails or is cancelled', () async {
        final p = project([[1, 50], [60, 110]], audioPath: src, duration: 120);
        final e = joinExcerpt(p, ExportSettings(), 0);
        final spy = _SpyRunner(runner)..onOutputProbe = () => throw FfmpegException('bad output');
        FfmpegRunner.instance = spy;
        final path = await renderJoinPreview(project: p, excerpt: e, dir: out);
        expect(spy.runs, hasLength(2));
        expect(out.listSync().single.path, path);
        File(path).deleteSync();

        final cancel = CancelHandle();
        spy.onOutputProbe = cancel.cancel;
        await expectLater(renderJoinPreview(project: p, excerpt: e, dir: out, cancel: cancel),
            throwsA(isA<CancelledException>()));
        expect(spy.runs, hasLength(3), reason: 'no retry after cancellation');
        expect(out.listSync(), isEmpty);
      });

      test('leaves nothing behind when cancelled or failed', () async {
        final p = long();
        final cancel = CancelHandle();
        final making = renderJoinPreview(project: p, excerpt: joinExcerpt(p, ExportSettings(), 0), dir: out, cancel: cancel);
        final stopped = expectLater(making, throwsA(isA<CancelledException>()));
        await cancel.cancel();
        await stopped;
        expect(out.listSync(), isEmpty);

        final broken = project([[1, 5], [6, 9]], audioPath: '${dir.path}/broken.wav');
        File(broken.audioPath).writeAsStringSync('not sound');
        await expectLater(renderJoinPreview(project: broken, excerpt: joinExcerpt(broken, ExportSettings(), 0), dir: out),
            throwsA(isA<FfmpegException>()));
        expect(out.listSync(), isEmpty);
      });

      test('refuses what an export refuses, in the same words', () async {
        final gone = project([[1, 5], [6, 9]], audioPath: '${dir.path}/gone.wav');
        await expectLater(renderJoinPreview(project: gone, excerpt: joinExcerpt(gone, ExportSettings(), 0), dir: out),
            throwsA(isA<FfmpegException>().having((e) => e.message, 'message', contains('no longer there'))));
        final sliver = project([[1, 5], [6, 6.1]], audioPath: src, duration: 120);
        await expectLater(renderJoinPreview(project: sliver, excerpt: joinExcerpt(sliver, ExportSettings(), 0), dir: out),
            throwsA(isA<FfmpegException>().having((e) => e.message, 'message', contains('Part 2 is shorter'))));
      });
    });
  });
}
