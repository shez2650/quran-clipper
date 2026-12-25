import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/core/render.dart';
import 'package:quran_clipper/core/time_format.dart';
import 'package:quran_clipper/platform/ffmpeg_runner.dart';
import 'package:quran_clipper/services/reverb.dart';

List<Segment> segs(List<List<double>> r) =>
    [for (var i = 0; i < r.length; i++) Segment(id: '$i', start: r[i][0], end: r[i][1])];

/// Runs system ffmpeg, when installed, so the generated graphs are proven to
/// work and not just to look right.
final ffmpeg = ['/opt/homebrew/bin/ffmpeg', '/usr/local/bin/ffmpeg', '/usr/bin/ffmpeg']
    .firstWhere((p) => File(p).existsSync(), orElse: () => '');
final ffprobe = ffmpeg.replaceAll('ffmpeg', 'ffprobe');

Future<void> run(List<String> args) async {
  final r = await Process.run(ffmpeg, args);
  if (r.exitCode != 0) fail('ffmpeg failed: ${r.stderr}');
}

Future<Map<String, dynamic>> probe(String path) async {
  final r = await Process.run(ffprobe, [
    '-v', 'error', '-show_entries', 'format=duration:stream=codec_type,codec_name,width,height,sample_aspect_ratio,pix_fmt', '-of', 'json', path,
  ]);
  return jsonDecode(r.stdout as String) as Map<String, dynamic>;
}

double durationOf(Map<String, dynamic> p) => double.parse((p['format'] as Map)['duration'] as String);

/// Duration and frame count of each stream, by type.
Future<Map<String, (double, int?)>> streamsOf(String path) async {
  final r = await Process.run(ffprobe, [
    '-v', 'error', '-show_entries', 'stream=codec_type,duration,nb_frames', '-of', 'json', path,
  ]);
  final j = jsonDecode(r.stdout as String) as Map<String, dynamic>;
  return {
    for (final s in (j['streams'] as List).cast<Map>())
      s['codec_type'] as String: (double.parse('${s['duration']}'), int.tryParse('${s['nb_frames']}')),
  };
}

/// The loudest sample in each [window] seconds of [path]'s sound, 0..1.
Future<List<double>> levels(String path, {double window = 0.1}) async {
  final r = await Process.run(ffmpeg, ['-v', 'error', '-i', path, '-map', '0:a:0', '-ac', '1', '-ar', '8000', '-f', 's16le', '-'],
      stdoutEncoding: null);
  final bytes = Uint8List.fromList(r.stdout as List<int>);
  final samples = bytes.buffer.asInt16List(0, bytes.length ~/ 2);
  final per = (8000 * window).round();
  return [
    for (var i = 0; i < samples.length; i += per)
      samples.sublist(i, min(samples.length, i + per)).fold<int>(0, (m, v) => max(m, v.abs())) / 32768,
  ];
}

/// The mean brightness (0..255) of every frame of [path]'s picture.
Future<List<double>> frameBrightness(String path) async {
  final r = await Process.run(ffmpeg, ['-v', 'error', '-i', path, '-map', '0:v:0', '-vf', 'scale=16:16,format=gray',
      '-fps_mode', 'passthrough', '-f', 'rawvideo', '-'], stdoutEncoding: null);
  final bytes = r.stdout as List<int>;
  return [
    for (var i = 0; i + 256 <= bytes.length; i += 256) bytes.sublist(i, i + 256).reduce((a, b) => a + b) / 256,
  ];
}

/// Peak memory of an ffmpeg run, in megabytes.
Future<double> peakMemory(List<String> args) async {
  final r = await Process.run(ffmpeg, ['-benchmark', ...args]);
  if (r.exitCode != 0) fail('ffmpeg failed: ${r.stderr}');
  final kib = int.parse(RegExp(r'maxrss=(\d+)KiB').firstMatch(r.stderr as String)!.group(1)!);
  // macOS reports bytes where Linux reports kilobytes.
  return Platform.isMacOS ? kib / 1024 / 1024 : kib / 1024;
}

/// Major version of the system ffmpeg, or 0.
int ffmpegMajor() {
  if (ffmpeg.isEmpty) return 0;
  final out = Process.runSync(ffmpeg, ['-version']).stdout as String;
  return int.tryParse(RegExp(r'ffmpeg version n?(\d+)').firstMatch(out)?.group(1) ?? '') ?? 0;
}

/// Footage the way the exporter makes it: frame-aligned sound rendered once,
/// then the picture cut to the same frames under it.
Future<void> exportFootage(String videoSrc, List<Segment> parts, ExportSettings s, String out,
    {ReverbRig? reverb, String? audioSrc}) async {
  final segs = alignSegmentsToFrames(parts);
  final aligned = alignSettingsToFrames(s);
  final sound = '$out.sound.flac';
  await run(buildAudioArgs(
    input: audioSrc ?? videoSrc,
    segments: segs,
    settings: aligned.copy()..format = AudioFormat.flac,
    output: sound,
    reverb: reverb,
    fps: videoFrameRate,
  ));
  await run(buildOriginalVideoArgs(audioInput: sound, videoInput: videoSrc, segments: segs, settings: aligned, output: out));
  File(sound).deleteSync();
}

/// Footage the way the exporter makes it past [footageBatchParts] parts: the
/// picture in batches of at most [maxParts] parts, joined without encoding
/// again. Returns the peak memory of the hungriest batch, in megabytes.
Future<double> exportFootageBatched(String videoSrc, List<Segment> parts, ExportSettings s, String out,
    {String? audioSrc, int maxParts = footageBatchParts}) async {
  final segs = alignSegmentsToFrames(parts);
  final aligned = alignSettingsToFrames(s);
  final sound = '$out.sound.flac';
  await run(buildAudioArgs(
    input: audioSrc ?? videoSrc,
    segments: segs,
    settings: aligned.copy()..format = AudioFormat.flac,
    output: sound,
    fps: videoFrameRate,
  ));
  final batches = planFootage(segs, aligned, maxParts: maxParts);
  final files = <String>[];
  var worst = 0.0;
  for (var i = 0; i < batches.length; i++) {
    final file = '$out.batch$i.mp4';
    worst = max(worst, await peakMemory(buildFootageBatchArgs(videoInput: videoSrc, batch: batches[i], settings: aligned, output: file)));
    files.add(file);
  }
  final list = '$out.batches.txt';
  File(list).writeAsStringSync(footageBatchList(files, batches));
  await run(buildFootageJoinArgs(batchList: list, audioInput: sound, settings: aligned, output: out));
  for (final f in [...files, list, sound]) {
    File(f).deleteSync();
  }
  return worst;
}

const mainIr = 'assets/reverb/masjid_ir_main.flac';
const shimmerIr = 'assets/reverb/masjid_ir_shimmer.flac';
const engine = ReverbEngine(noAutoGain: 'irnorm=-1', pitchUp: ReverbEngine.pitchResample);
const rig = ReverbRig(mainIr: mainIr, shimmerIr: shimmerIr, engine: engine);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('durations', () {
    final s3 = segs([[1, 4], [10, 12], [20, 25]]); // 3 + 2 + 5 = 10
    test('hard cut and fade keep the sum', () {
      expect(stitchedDuration(s3, ExportSettings()), 10);
      expect(stitchedDuration(s3, ExportSettings(join: JoinMode.fade)), 10);
    });
    test('gap adds a pause per join', () {
      expect(stitchedDuration(s3, ExportSettings(join: JoinMode.gap, joinSeconds: 1)), 12);
    });
    test('crossfade overlaps and is clamped to half the shortest part', () {
      expect(stitchedDuration(s3, ExportSettings(join: JoinMode.crossfade, joinSeconds: 0.5)), 9);
      expect(crossfadeSeconds(s3, ExportSettings(join: JoinMode.crossfade, joinSeconds: 5)), closeTo(0.99, 1e-9));
    });
    test('single part has no joins', () {
      expect(stitchedDuration(segs([[0, 5]]), ExportSettings(join: JoinMode.gap, joinSeconds: 2)), 5);
    });
  });

  group('validation', () {
    test('flags bad parts', () {
      expect(validateSegments([], 10), isNotEmpty);
      expect(validateSegments(segs([[5, 4]]), 10).first, contains('ends before'));
      expect(validateSegments(segs([[11, 12]]), 10).first, contains('after the end'));
      expect(validateSegments(segs([[1, 4]]), 10), isEmpty);
    });

    test('rejects times that are not numbers', () {
      for (final bad in [double.nan, double.infinity, double.negativeInfinity]) {
        expect(validateSegments(segs([[bad, 4]]), 10).single, contains('not a number'));
        expect(validateSegments(segs([[1, bad]]), 10).single, contains('not a number'));
        expect(validateSegments(segs([[1, bad]]), 0).single, contains('not a number'));
      }
    });

    test('a part of exactly 0.2 seconds is long enough, whatever floating point makes of it', () {
      expect(1.2 - 1.0, lessThan(0.2), reason: 'the arithmetic that used to refuse it');
      expect(validateSegments(segs([[1.0, 1.2]]), 10), isEmpty);
      expect(validateSegments(segs([[1.0, 1.2]]), 10, fps: videoFrameRate), isEmpty);
      expect(validateSegments(segs([[1.0, 1.19]]), 10).single, contains('shorter than 0.2s'));
    });

    test('parts are checked as they will really be cut, after the end of the source and the frame grid', () {
      // Starts inside the source, but only a sliver of it is left.
      expect(validateSegments(segs([[9.99, 10.30]]), 10).single, contains('shorter than 0.2s once it stops'));
      // On the frame grid it would start exactly at the end.
      expect(alignSegmentsToFrames(segs([[9.99, 10.30]])).single.start, 10.0);
      expect(validateSegments(segs([[9.99, 10.30]]), 10, fps: videoFrameRate).single, contains('very end of the source'));
      // Still fine with room to spare.
      expect(validateSegments(segs([[9.5, 10.30]]), 10, fps: videoFrameRate), isEmpty);
      final cut = exportSegments(segs([[9.5, 10.30]]), 10, fps: videoFrameRate).single;
      expect([cut.start, cut.end], [9.5, 10.0]);
    });

    test('lining up with the frames never moves an end past the source', () {
      // 10.02 rounds to the frame at 10.0333, after the source's last whole frame.
      final cut = exportSegments(segs([[5, 10.02]]), 10.02, fps: videoFrameRate).single;
      expect(cut.end, 10.0);
      expect(alignSegmentsToFrames(segs([[5, 10.02]])).single.end, closeTo(10.0333, 1e-3), reason: 'without the source length');
    });

    test('a part may not run past the end of the source', () {
      expect(validateSegments(segs([[5, 10.4]]), 10), isEmpty, reason: 'within the tolerance');
      expect(validateSegments(segs([[5, 11]]), 10).single, contains('ends after the end'));
      expect(validateSegments(segs([[5, 11]]), 0), isEmpty, reason: 'length unknown');
      final clamped = clampToSource(segs([[5, 10.4], [1, 2]]), 10);
      expect([clamped[0].end, clamped[1].end], [10, 2]);
    });
  });

  group('time format', () {
    test('format and parse round trip', () {
      expect(formatTime(75.25), '1:15.3');
      expect(formatTime(3725), '1:02:05.0');
      expect(parseTime('1:15.5'), 75.5);
      expect(parseTime('1:02:05'), 3725);
      expect(parseTime('abc'), isNull);
    });

    test('rounding carries into minutes and hours', () {
      expect(formatTime(59.96), '1:00.0');
      expect(formatTime(59.96, decimals: 1), '1:00.0');
      expect(formatTime(59.994, decimals: 2), '0:59.99');
      expect(formatTime(59.996, decimals: 2), '1:00.00');
      expect(formatTime(3599.96), '1:00:00.0');
      expect(formatTime(119.6, decimals: 0), '2:00');
      expect(formatTime(-0.01), '0:00.0');
      expect(formatTime(-61.25), '-1:01.3');
      expect(formatTime(double.nan), '--:--');
    });

    test('parse rejects non-finite and negative values', () {
      for (final bad in ['NaN', 'nan', 'Infinity', '-Infinity', '1:NaN', '1e999', '-1', '1:-5']) {
        expect(parseTime(bad), isNull, reason: bad);
      }
      expect(formatLength(double.nan), '0s');
    });
  });

  group('graph', () {
    test('hard cut uses concat with de-click fades', () {
      final g = audioGraph(segs([[1, 4], [10, 12]]), ExportSettings());
      expect(g, contains('concat=n=2:v=0:a=1'));
      expect(g, contains('afade=t=in:d=0.010'));
    });
    test('crossfade chains acrossfade', () {
      final g = audioGraph(segs([[1, 4], [10, 12], [20, 25]]), ExportSettings(join: JoinMode.crossfade));
      expect('acrossfade'.allMatches(g).length, 2);
    });
  });

  group('reverb off', () {
    // Recorded from the code as it was before the reverb existed. Any change
    // here means ordinary exports changed.
    final golden = jsonDecode(File('test/goldens/graphs_reverb_off.json').readAsStringSync()) as Map<String, dynamic>;
    final parts = [
      Segment(id: 'a', start: 1, end: 4),
      Segment(id: 'b', start: 10, end: 12),
      Segment(id: 'c', start: 20, end: 25),
    ];
    final one = [Segment(id: 'a', start: 1.5, end: 9.25)];
    // UPDATE_GOLDENS=1 rewrites only the footage entries; the audio and
    // still-image entries are never regenerated.
    final updateGoldens = Platform.environment['UPDATE_GOLDENS'] == '1';
    final updated = <String, Object?>{};
    tearDownAll(() {
      if (!updateGoldens) return;
      final next = <String, Object?>{
        for (final e in golden.entries)
          if (!e.key.startsWith('video_')) e.key: e.value,
        ...updated,
      };
      File('test/goldens/graphs_reverb_off.json').writeAsStringSync('${const JsonEncoder.withIndent(' ').convert(next)}\n');
    });

    for (final join in JoinMode.values) {
      for (final extras in [false, true]) {
        for (final p in [parts, one]) {
          final k = '${join.name}_${extras ? 'extras' : 'plain'}_${p.length}';
          test('$k is unchanged', () {
            final s = ExportSettings(
              join: join,
              joinSeconds: 0.5,
              normalize: extras,
              fadeEdges: extras,
              video: VideoMode.original,
            );
            expect(buildAudioArgs(input: 'in.m4a', segments: p, settings: s, output: 'out.mp3'), golden['audio_$k']);
            // Footage changed on purpose (see the golden file's note): the
            // picture is now cut per part from its own seek point, on the
            // 30 fps frame grid, under sound rendered once beforehand.
            final footage = buildOriginalVideoArgs(
              audioInput: 'sound.flac',
              videoInput: 'in.mp4',
              segments: alignSegmentsToFrames(p),
              settings: alignSettingsToFrames(s),
              output: 'out.mp4',
            );
            if (updateGoldens) updated['video_$k'] = footage;
            expect(footage, updateGoldens ? footage : golden['video_$k']);
          });
        }
      }
    }

    test('still image is unchanged', () {
      expect(
        buildStillImageArgs(
          image: 'i.png',
          audio: 'a.mp3',
          durationSeconds: 10,
          settings: ExportSettings(video: VideoMode.stillImage),
          output: 'o.mp4',
        ),
        golden['still'],
      );
    });

    test('no reverb filters appear', () {
      final g = audioGraph(parts, ExportSettings());
      for (final f in ['afir', 'amix', 'alimiter', 'extrastereo', 'highpass', 'acompressor', 'reverbed']) {
        expect(g, isNot(contains(f)));
      }
      // Parts are padded to whole frames, but nothing holds the picture for a tail.
      expect(videoGraph(parts, ExportSettings()), endsWith('[vcat]null[vout]'));
      expect(videoGraph(parts, ExportSettings()), isNot(contains('stop_duration=9')));
    });
  });

  group('still image shape', () {
    test('every resolution has exact, even sides in both shapes', () {
      final sizes = {
        for (final o in VideoOrientation.values)
          for (final r in [480, 720, 1080]) (o, r): stillFrameSize(r, o),
      };
      expect(sizes, {
        (VideoOrientation.landscape, 480): (width: 854, height: 480),
        (VideoOrientation.landscape, 720): (width: 1280, height: 720),
        (VideoOrientation.landscape, 1080): (width: 1920, height: 1080),
        (VideoOrientation.portrait, 480): (width: 480, height: 854),
        (VideoOrientation.portrait, 720): (width: 720, height: 1280),
        (VideoOrientation.portrait, 1080): (width: 1080, height: 1920),
      });
      for (final f in sizes.values) {
        expect([f.width.isEven, f.height.isEven], [true, true], reason: 'yuv420p needs even sides');
      }
    });

    test('settings saved before there was a choice load as landscape', () {
      final old = ExportSettings(video: VideoMode.stillImage, imagePath: '/c.png', videoHeight: 1080).toJson()..remove('orientation');
      final s = ExportSettings.fromJson(old);
      expect(s.orientation, VideoOrientation.landscape);
      expect([s.video, s.imagePath, s.videoHeight], [VideoMode.stillImage, '/c.png', 1080]);
      expect(ExportSettings().orientation, VideoOrientation.landscape);
      expect(ExportSettings.fromJson({'orientation': 'diagonal'}).orientation, VideoOrientation.landscape);
      expect(ExportSettings.fromJson({'orientation': null}).orientation, VideoOrientation.landscape);
    });

    test('the choice survives saving, copying and switching back and forth', () {
      final s = ExportSettings(video: VideoMode.stillImage, orientation: VideoOrientation.portrait);
      expect(s.copy().orientation, VideoOrientation.portrait);
      expect(s.forWholeFile().orientation, VideoOrientation.portrait);
      expect(s.defaultsKeeping(ExportSettings()).orientation, VideoOrientation.portrait);
      final saved = jsonEncode(s.toJson());
      s.orientation = VideoOrientation.landscape;
      expect(jsonEncode(s.toJson()), isNot(saved));
      expect(ExportSettings.fromJson(jsonDecode(jsonEncode(s.toJson())) as Map<String, dynamic>).orientation, VideoOrientation.landscape);
      s.orientation = VideoOrientation.portrait;
      expect(jsonEncode(s.toJson()), saved);
    });

    test('original footage is made the same whatever the still image shape', () {
      List<String> args(VideoOrientation o) => buildOriginalVideoArgs(
            audioInput: 'a.flac',
            videoInput: 'v.mp4',
            segments: segs([[1, 4], [10, 12]]),
            settings: ExportSettings(video: VideoMode.original, orientation: o),
            output: 'o.mp4',
          );
      expect(args(VideoOrientation.portrait), args(VideoOrientation.landscape));
      expect(args(VideoOrientation.portrait).join(' '), allOf(contains("scale=-2:'trunc(min(720,ih)/2)*2'"), isNot(contains('1280'))));
    });
  });

  group('reverb settings', () {
    test('old saved settings still load, with the reverb off', () {
      final s = ExportSettings.fromJson({'format': 'wav', 'bitrateKbps': 128});
      expect(s.masjidReverb, isFalse);
      expect(s.reverbAmount, ReverbAmount.normal);
      expect(s.reverbSparkle, isTrue);
      expect(s.format, AudioFormat.wav);
    });
    test('survive saving and loading', () {
      final s = ExportSettings(masjidReverb: true, reverbAmount: ReverbAmount.strong, reverbSparkle: false).copy();
      expect(s.masjidReverb, isTrue);
      expect(s.reverbAmount, ReverbAmount.strong);
      expect(s.reverbSparkle, isFalse);
    });
    test('an unknown amount falls back to normal', () {
      expect(ExportSettings.fromJson({'reverbAmount': 'huge'}).reverbAmount, ReverbAmount.normal);
    });
  });

  group('reverb graph', () {
    final parts = segs([[1, 4], [10, 12]]);
    ExportSettings on({ReverbAmount amount = ReverbAmount.normal, bool sparkle = true, bool extras = false}) =>
        ExportSettings(masjidReverb: true, reverbAmount: amount, reverbSparkle: sparkle, normalize: extras, fadeEdges: extras);

    test('is exactly the tuned chain, in order', () {
      expect(
        reverbGraph('acat', on(), engine, ir: 1),
        '[acat]highpass=f=100,equalizer=f=850:t=o:w=1.2:g=3.5,equalizer=f=3500:t=o:w=1.5:g=-2,'
        'acompressor=threshold=0.063:ratio=3:attack=15:release=180,extrastereo=m=0.7,apad=pad_dur=9,'
        'asplit=3[rdry][rv][rsh];'
        '[1:a]aformat=sample_fmts=fltp:channel_layouts=stereo[ir1];'
        '[2:a]aformat=sample_fmts=fltp:channel_layouts=stereo[ir2];'
        '[rv][ir1]afir=irnorm=-1:irfmt=input,volume=-49.39dB[rwet];'
        '[rsh]asetrate=96000,aresample=48000,atempo=0.5,highpass=f=900[rshp];'
        '[rshp][ir2]afir=irnorm=-1:irfmt=input,highpass=f=1500,lowpass=f=6000,volume=-57.42dB[rshw];'
        '[rdry][rwet][rshw]amix=inputs=3:normalize=0,alimiter=limit=0.84:level=0[reverbed]',
      );
    });

    test('runs after the join and before loudnorm and edge fades', () {
      final g = audioGraph(parts, on(extras: true), engine: engine);
      final order = ['concat=', 'highpass=f=100', 'alimiter', '[reverbed]loudnorm', 'afade=t=in:d=1.500'];
      final at = order.map(g.indexOf).toList();
      expect(at, isNot(contains(-1)));
      expect(at, orderedEquals([...at]..sort()));
      expect(g, endsWith('[aout]'));
    });

    test('amount moves wet and shimmer together', () {
      final light = reverbGraph('a', on(amount: ReverbAmount.light), engine, ir: 1);
      expect(light, allOf(contains('volume=-53.39dB'), contains('volume=-61.42dB')));
      final strong = reverbGraph('a', on(amount: ReverbAmount.strong), engine, ir: 1);
      expect(strong, allOf(contains('volume=-45.39dB'), contains('volume=-53.42dB')));
    });

    test('sparkle off drops the whole shimmer branch', () {
      final g = reverbGraph('a', on(sparkle: false), engine, ir: 1);
      expect(g, allOf(contains('asplit=2[rdry][rv];'), contains('[rdry][rwet]amix=inputs=2:normalize=0')));
      for (final f in ['rsh', 'ir2', 'atempo', 'f=1500', '2:a']) {
        expect(g, isNot(contains(f)));
      }
    });

    test('uses the options found for this ffmpeg', () {
      const old = ReverbEngine(noAutoGain: 'gtype=none', pitchUp: ReverbEngine.pitchRubberband);
      final g = reverbGraph('a', on(), old, ir: 1);
      expect(g, allOf(contains('afir=gtype=none:irfmt=input'), contains('[rsh]rubberband=pitch=2,highpass')));
      expect(g, isNot(contains('irnorm')));
    });

    test('impulse responses are numbered after the other inputs', () {
      final s = on()..video = VideoMode.original;
      final audio = buildAudioArgs(input: 'a.m4a', segments: parts, settings: s, output: 'o.mp3', reverb: rig);
      expect(audio.where((e) => e == '-i').length, 3);
      expect(audio.join(' '), allOf(contains('[1:a]aformat'), contains('[2:a]aformat')));

      // Parts out of order are each read from their own input.
      final reordered = buildAudioArgs(input: 'a.m4a', segments: parts.reversed.toList(), settings: s, output: 'o.mp3', reverb: rig);
      expect(reordered.where((e) => e == '-i').length, 4);
      expect(reordered.join(' '), allOf(contains('[0:a]atrim'), contains('[1:a]atrim'), contains('[2:a]aformat'), contains('[3:a]aformat')));

      final dry = buildAudioArgs(input: 'a.m4a', segments: parts, settings: on(sparkle: false), output: 'o.mp3', reverb: rig);
      expect(dry, isNot(contains(shimmerIr)));
    });

    test('footage reads every part from its own seek point, then the rendered sound', () {
      final s = alignSettingsToFrames(on()..video = VideoMode.original);
      final aligned = alignSegmentsToFrames(parts);
      final args = buildOriginalVideoArgs(audioInput: 'sound.flac', videoInput: 'v.mp4', segments: aligned, settings: s, output: 'o.mp4');
      expect(args.where((e) => e == '-i').length, parts.length + 1);
      // From the keyframe before the part, with no length limit: the graph
      // picks the frame showing at the part's start and stops the read.
      expect(args.sublist(args.indexOf('-noaccurate_seek'), args.indexOf('-noaccurate_seek') + 5),
          ['-noaccurate_seek', '-ss', '1.000000', '-i', 'v.mp4']);
      expect(args, isNot(contains('-t')));
      expect(args, containsAllInOrder(['-map', '[vout]', '-map', '2:a:0']));
      expect(args, isNot(contains(mainIr)), reason: 'the reverb is in the sound already');
      final graph = args[args.indexOf('-filter_complex') + 1];
      expect(graph, allOf(contains('[0:v]fps=30,tpad=stop_mode=clone:stop=-1,fps=30:start_time=0,trim=end_frame=90,'),
          contains('[1:v]fps=30,'), contains('trim=end_frame=60')));
      expect(graph, isNot(contains('[0:a]')));
      expect(buildOriginalVideoArgs(audioInput: 'a.m4a', videoInput: 'v.mp4', segments: aligned, settings: s,
          output: 'o.mp4', copyAudio: true), containsAllInOrder(['-c:a', 'copy']));
    });

    test('adds the tail to the length, for every join', () {
      for (final join in JoinMode.values) {
        final off = ExportSettings(join: join, joinSeconds: 0.5);
        final with9 = off.copy()..masjidReverb = true;
        expect(stitchedDuration(parts, with9), closeTo(stitchedDuration(parts, off) + 9, 1e-9));
      }
      expect(stitchedDuration([], ExportSettings(masjidReverb: true)), 0);
    });

    test('without edge fades the tail still dies away instead of stopping', () {
      final g = audioGraph(parts, on(), engine: engine); // 3 + 2 + 9 = 14
      expect(g, endsWith('[reverbed]afade=t=out:st=13.250:d=0.750[aout]'));
      expect(audioGraph(parts, on(extras: true), engine: engine), isNot(contains('st=13.250')));
      expect(audioGraph(parts, ExportSettings()), isNot(contains('afade=t=out:st=4.250')), reason: 'no reverb, no tail');
    });

    test('edge fades end at the end of the tail', () {
      final s = on(extras: true); // 3 + 2 + 9 = 14, so the fade starts at 12.5.
      expect(audioGraph(parts, s, engine: engine), contains('afade=t=out:st=12.500:d=1.500'));
      expect(videoGraph(parts, s), contains('fade=t=out:st=12.500:d=1.500'));
    });

    test('video holds its last frame for the tail, before any fade', () {
      expect(videoGraph(parts, on()), contains('tpad=stop_mode=clone:stop_duration=9[vout]'));
      final faded = videoGraph(parts, on(extras: true));
      expect(faded.indexOf('tpad=stop_mode=clone'), lessThan(faded.indexOf('fade=t=in')));
    });
  });

  group('preview stretch', () {
    double len(List<Segment> s) => s.fold(0.0, (a, e) => a + e.length);

    test('a long first part gives its ending', () {
      final p = previewSegments(segs([[10, 100], [200, 300]]), 20);
      expect(p.length, 1);
      expect([p[0].start, p[0].end], [80, 100]);
    });
    test('short parts stay whole, then the ending of the next', () {
      final p = previewSegments(segs([[0, 5], [10, 100]]), 20);
      expect(p.length, 2);
      expect([p[1].start, p[1].end], [85, 100]);
      expect(len(p), 20);
    });
    test('never longer than the parts, and leaves them untouched', () {
      final original = segs([[0, 5]]);
      final p = previewSegments(original, 20);
      expect(len(p), 5);
      p[0].start = 3;
      expect(original[0].start, 0);
    });
    test('skips a sliver too short to matter', () {
      expect(previewSegments(segs([[0, 19.5], [30, 90]]), 20).length, 1);
    });
  });

  group('reverb assets', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('qc_assets'));
    tearDown(() => dir.delete(recursive: true));

    test('copies out, and repairs a damaged file', () async {
      final (main, shimmer) = await extractReverbAssets(dir);
      final good = File(mainIr).readAsBytesSync();
      expect(File(main).readAsBytesSync(), good);
      expect(File(shimmer).readAsBytesSync(), File(shimmerIr).readAsBytesSync());

      File(main).writeAsBytesSync(good.sublist(0, 100));
      await extractReverbAssets(dir);
      expect(File(main).readAsBytesSync(), good);
      expect(dir.listSync().map((e) => e.path).where((e) => e.endsWith('.tmp')), isEmpty);
    });
  });

  group('footage in batches', () {
    List<Segment> many(int n) => alignSegmentsToFrames([
          for (var i = 0; i < n; i++) Segment(id: '$i', start: 100 - i * 3.1, end: 100 - i * 3.1 + 0.8 + (i % 4) * 0.13),
        ]);

    test('up to the batch size is one run, beyond it batches of at most that many parts', () {
      final s = alignSettingsToFrames(ExportSettings(video: VideoMode.original));
      expect(planFootage(many(footageBatchParts), s), hasLength(1));
      final batches = planFootage(many(50), s);
      expect(batches.length, (50 / footageBatchParts).ceil());
      expect(batches.every((b) => b.pieces.length <= footageBatchParts), isTrue);
      expect(batches.expand((b) => b.pieces).length, 50, reason: 'each part read once');
      expect([for (final b in batches) b.last], [for (var i = 0; i < batches.length; i++) i == batches.length - 1]);
    });

    for (final join in JoinMode.values) {
      for (final reverb in [false, true]) {
        test('${join.name}${reverb ? ' with the reverb tail' : ''}: the batches add up to exactly the whole picture', () {
          final parts = many(25);
          final s = alignSettingsToFrames(ExportSettings(join: join, joinSeconds: 0.37, video: VideoMode.original, masjidReverb: reverb));
          final total = stitchedDuration(parts, s, fps: videoFrameRate);
          final batches = planFootage(parts, s);
          var at = 0.0;
          for (final b in batches) {
            expect(b.start, closeTo(at, 1e-9));
            expect(b.total, total);
            at += b.length;
          }
          expect(at, closeTo(total, 1e-9));
          // Every batch is a whole number of frames.
          for (final b in batches) {
            expect(b.length * videoFrameRate, closeTo((b.length * videoFrameRate).roundToDouble(), 1e-6));
          }
          // The tail is held only at the very end.
          for (final b in batches) {
            expect(footageGraph(b, s).contains('stop_duration=9'), reverb && b.last);
          }
        });
      }
    }

    test('with crossfades the part where batches meet is split, blending into the batch before', () {
      final parts = many(20);
      final s = alignSettingsToFrames(ExportSettings(join: JoinMode.crossfade, joinSeconds: 0.5, video: VideoMode.original));
      final xf = crossfadeSeconds(parts, s, fps: videoFrameRate);
      final batches = planFootage(parts, s);
      expect(batches.length, greaterThan(2));
      for (var k = 0; k + 1 < batches.length; k++) {
        final head = batches[k].pieces.last, tail = batches[k + 1].pieces.first;
        expect(head.range.id, tail.range.id, reason: 'the same part');
        expect(head.length, closeTo(xf, 1e-9));
        expect(head.blend, isTrue, reason: 'the part before blends into its start');
        expect(tail.range.start, closeTo(head.range.end, 1e-9));
        expect(tail.blend, isFalse, reason: 'its rest starts the next batch with nothing to blend into');
        expect(batches[k + 1].pieces.skip(1).every((p) => p.blend), isTrue);
        expect(footageGraph(batches[k + 1], s), contains('xfade'));
      }
    });

    test('edge fades are applied where they fall in the whole picture', () {
      final parts = alignSegmentsToFrames([for (var i = 0; i < 12; i++) Segment(id: '$i', start: i * 2.0, end: i * 2.0 + 0.5)]);
      final s = alignSettingsToFrames(ExportSettings(video: VideoMode.original, fadeEdges: true));
      final batches = planFootage(parts, s, maxParts: 3);
      final total = stitchedDuration(parts, s, fps: videoFrameRate);
      expect(total, 6.0);
      final graphs = [for (final b in batches) footageGraph(b, s)];
      // 1.5 s fades over 1.5 s batches: the first and last batch each, and
      // nothing in between.
      expect(graphs.first, contains('[vcat]fade=t=in:st=0:d=1.500[vout]'));
      expect(graphs[1], isNot(contains('fade=')));
      expect(graphs.last, contains('setpts=PTS+round(135/(30*TB)),fade=t=out:st=4.500:d=1.500,setpts=PTS-STARTPTS'));
      // A later batch the fade-in reaches into is moved to its place first:
      // a 0.9 s first batch, and a 1.35 s fade.
      final uneven = alignSegmentsToFrames([
        for (var i = 0; i < 12; i++) Segment(id: '$i', start: i * 2.0, end: i * 2.0 + (i < 3 ? 0.3 : 0.5)),
      ]);
      final second = footageGraph(planFootage(uneven, s, maxParts: 3)[1], s);
      expect(second, contains('setpts=PTS+round(27/(30*TB)),fade=t=in:st=0:d=1.350,setpts=PTS-STARTPTS[vout]'));
    });

    test('the batch list quotes each file and gives its exact length', () {
      final parts = many(10);
      final s = alignSettingsToFrames(ExportSettings(video: VideoMode.original));
      final batches = planFootage(parts, s);
      final list = footageBatchList([r"/tmp/it's here/a.mp4", r'C:\Users\x\b.mp4'], batches);
      expect(list, startsWith('ffconcat version 1.0\n'));
      expect(list, contains(r"file '/tmp/it'\''s here/a.mp4'"));
      expect(list, contains(r"file 'C:\Users\x\b.mp4'"));
      expect(list, contains('duration ${batches.first.length.toStringAsFixed(6)}'));
      final join = buildFootageJoinArgs(batchList: 'l.txt', audioInput: 'a.m4a', settings: s, output: 'o.mp4', copyAudio: true);
      expect(join, containsAllInOrder(['-f', 'concat', '-safe', '0', '-i', 'l.txt', '-i', 'a.m4a', '-map', '0:v:0', '-map', '1:a:0', '-c:v', 'copy', '-c:a', 'copy']));
      final batch = buildFootageBatchArgs(videoInput: 'v.mp4', batch: batches.first, settings: s, output: 'b.mp4');
      expect(batch.where((a) => a == '-noaccurate_seek'), hasLength(batches.first.pieces.length));
      expect(batch, containsAllInOrder(['-map', '[vout]', '-an']));
    });
  });

  group('real ffmpeg', skip: ffmpeg.isEmpty ? 'ffmpeg not installed' : null, () {
    late Directory dir;
    late String src;

    setUpAll(() async {
      dir = await Directory.systemTemp.createTemp('qc_test');
      src = '${dir.path}/src.mp4';
      await run([
        '-y', '-f', 'lavfi', '-i', 'testsrc=size=640x360:rate=25:duration=30',
        '-f', 'lavfi', '-i', 'sine=frequency=440:duration=30',
        '-c:v', 'libx264', '-preset', 'ultrafast', '-c:a', 'aac', '-shortest', src,
      ]);
    });
    tearDownAll(() => dir.delete(recursive: true));

    test('a whole file keeps all of its sound and gains the tail', () async {
      final p = Project(id: 'whole', title: 'Whole', audioPath: src, duration: durationOf(await probe(src)))..useWholeFile();
      final s = ExportSettings(join: JoinMode.crossfade).forWholeFile();
      final out = '${dir.path}/whole.mp3';
      await run(buildAudioArgs(input: src, segments: p.segments, settings: s, output: out, reverb: rig));
      expect(durationOf(await probe(out)), closeTo(p.duration + reverbTailSeconds, 0.15));

      // The last second of the file is still there, at full level.
      final r = await Process.run(ffmpeg, ['-hide_banner', '-ss', '${p.duration - 1}', '-t', '0.9', '-i', out, '-af', 'volumedetect', '-f', 'null', '-']);
      final peak = double.parse(RegExp(r'max_volume: (-?[\d.]+) dB').firstMatch(r.stderr as String)!.group(1)!);
      expect(peak, greaterThan(-30));
    });

    group('late cut', () {
      // Two minutes of a rising tone, noise and a click every half second.
      late String wav;
      const rate = 48000;

      Future<String> make(String name, List<String> args) async {
        final out = '${dir.path}/$name';
        await run(['-y', '-v', 'error', '-i', wav, ...args, out]);
        return out;
      }

      setUpAll(() async {
        wav = '${dir.path}/late.wav';
        await run([
          '-y', '-f', 'lavfi', '-i',
          "aevalsrc='0.2*sin(2*PI*(200+t*3)*t)+0.02*(random(0)*2-1)+0.6*lt(mod(t,0.5),0.001)':s=44100:d=120",
          '-c:a', 'pcm_s16le', wav,
        ]);
      });

      /// The cut as stereo 16-bit samples, left channel only.
      Future<List<int>> cut(String input, double start, double end, {bool? seek}) async {
        final out = '${dir.path}/late_cut.wav';
        final raw = '$out.raw';
        await run(buildAudioArgs(
            input: input, segments: segs([[start, end]]), settings: ExportSettings(format: AudioFormat.wav), output: out, seekEachPart: seek));
        await run(['-y', '-i', out, '-f', 's16le', raw]);
        final bytes = File(raw).readAsBytesSync();
        final all = bytes.buffer.asInt16List(0, bytes.length ~/ 2);
        return [for (var i = 0; i < all.length; i += 2) all[i]];
      }

      /// Where clicks are, in seconds from the start of the cut.
      List<double> clicks(List<int> samples) {
        final out = <double>[];
        for (var i = 0; i < samples.length; i++) {
          if (samples[i].abs() > 0.45 * 32768 && (out.isEmpty || i / rate - out.last > 0.1)) out.add(i / rate);
        }
        return out;
      }

      Future<void> same(String input, double start, double end) async {
        expect(seeksToLateCut(input, segs([[start, end]])), isTrue);
        final seeked = await cut(input, start, end);
        final whole = await cut(input, start, end, seek: false);
        expect(whole, isNotEmpty);
        expect(seeked.length, whole.length, reason: 'length of $start-$end');
        var worst = 0;
        for (var i = 0; i < whole.length; i++) {
          worst = max(worst, (seeked[i] - whole[i]).abs());
        }
        expect(worst, lessThanOrEqualTo(1), reason: 'samples of $start-$end');
      }

      // AAC decoders fill in noise at random (PNS), starting from a different
      // point after a seek. Off here, so everything else can be compared
      // sample for sample; the noise has a test of its own below.
      const aac = ['-c:a', 'aac', '-b:a', '128k', '-aac_pns', '0'];
      final sources = <String, List<String>>{
        'aac.m4a': aac,
        'he_rate.m4a': ['-ar', '22050', ...aac],
        'opus.m4a': ['-c:a', 'libopus', '-f', 'mp4'],
        'cbr.mp3': ['-c:a', 'libmp3lame', '-b:a', '128k'],
        'vbr.mp3': ['-c:a', 'libmp3lame', '-q:a', '4'],
        'no_index.mp3': ['-c:a', 'libmp3lame', '-q:a', '4', '-write_xing', '0'],
        'pcm.wav': ['-c:a', 'pcm_s16le'],
        'flac.flac': ['-c:a', 'flac'],
        'fragmented.m4a': [...aac, '-movflags', '+frag_keyframe+empty_moov', '-frag_duration', '2000000'],
        // Sound that starts 7.3 s into the file's own clock, and has a hole.
        'offset.m4a': ['-af', 'asetpts=PTS+7.3/TB', ...aac, '-avoid_negative_ts', 'disabled'],
        'gap.m4a': ['-af', "aselect='not(between(t,40,72))'", ...aac],
      };
      for (final MapEntry(key: name, value: args) in sources.entries) {
        test('$name is the same as reading from the start', () async {
          final f = await make(name, args);
          expect((await ProcessFfmpegRunner().probe(f)).seeksExactly, isTrue);
          // Edges just before clicks, off the millisecond, and past the end.
          await same(f, 89.99, 92.51);
          await same(f, 100.1234567, 103.7654321);
          await same(f, 117.5, 120.4);
          if (name == 'gap.m4a') await same(f, 60, 75);
        });
      }

      test('cover art does not get in the way', () async {
        final cover = '${dir.path}/cover.jpg';
        await run(['-y', '-f', 'lavfi', '-i', 'color=red:s=320x320', '-frames:v', '1', cover]);
        for (final name in ['aac.m4a', 'cbr.mp3']) {
          final f = '${dir.path}/cover_$name';
          await run(['-y', '-i', wav, '-i', cover, '-map', '0', '-map', '1', '-c:v', 'copy',
              '-disposition:v', 'attached_pic', ...sources[name]!, f]);
          expect((await ProcessFfmpegRunner().probe(f)).seeksExactly, isTrue, reason: name);
          await same(f, 100.1234567, 103.7654321);
        }
      });

      test('AAC noise differs, but nothing moves', () async {
        final f = await make('noise.m4a', ['-c:a', 'aac', '-b:a', '128k', '-aac_pns', '1']);
        final seeked = await cut(f, 100.1234567, 103.7654321);
        final whole = await cut(f, 100.1234567, 103.7654321, seek: false);
        expect(seeked.length, whole.length);
        double apart(int lag) {
          var sum = 0.0;
          for (var i = 4; i < whole.length - 4; i++) {
            sum += pow(seeked[i + lag] - whole[i], 2);
          }
          return sqrt(sum / whole.length);
        }

        expect(apart(0), lessThan(100));
        for (final lag in [-2, -1, 1, 2]) {
          expect(apart(lag), greaterThan(5 * apart(0)), reason: 'moved by $lag');
        }
      });

      test('known clicks land where they should', () async {
        for (final name in ['aac.m4a', 'cbr.mp3', 'pcm.wav', 'opus.m4a']) {
          final f = await make('clicks_$name', sources[name]!);
          Future<void> check(double start, double end, {required double first, required int count, double? length}) async {
            final samples = await cut(f, start, end);
            expect(samples.length / rate, closeTo(length ?? end - start, 0.0001), reason: '$name $start-$end');
            final at = clicks(samples);
            expect(at, hasLength(count), reason: '$name $start-$end');
            for (var i = 0; i < count; i++) {
              expect(at[i], closeTo(first + i * 0.5, 0.001), reason: '$name $start-$end');
            }
          }

          // Clicks 20 ms inside both edges are kept (de-click fades cover the
          // first and last 10 ms); 20 ms outside, they are left out.
          await check(89.98, 92.52, first: 0.02, count: 6);
          await check(90.02, 92.48, first: 0.48, count: 4);
          // Up to the very end of the file. Opus pads its last packet.
          if (name != 'opus.m4a') await check(117.48, 120, first: 0.02, count: 6 - 1);
        }
        // offset.m4a has a non-zero start time and a 1024-sample AAC priming
        // shift on both paths; verify seeked clicks match reading from start.
        final offset = await make('clicks_offset.m4a', sources['offset.m4a']!);
        for (final (start, end) in [(89.98, 92.52), (90.02, 92.48), (117.48, 120.0)]) {
          final seeked = await cut(offset, start, end);
          final linear = await cut(offset, start, end, seek: false);
          expect(seeked.length, linear.length, reason: 'offset.m4a $start-$end');
          final at = clicks(seeked);
          final expected = clicks(linear);
          expect(at, hasLength(expected.length), reason: 'offset.m4a $start-$end');
          for (var i = 0; i < expected.length; i++) {
            expect(at[i], closeTo(expected[i], 0.001), reason: 'offset.m4a $start-$end');
          }
        }
      });

      test('other sources are read from the start', () async {
        final late = segs([[100, 104]]);
        String joined(String input, List<Segment> p, {int? fps}) =>
            buildAudioArgs(input: input, segments: p, settings: ExportSettings(), output: 'o.mp3', fps: fps).join(' ');
        expect(joined('a.M4A', late), contains('-ss 99.000000 -t 5.500 -i a.M4A'));
        for (final f in [
          'a.webm', 'a.mkv', 'a.opus', 'a.ogg', 'a.ts', 'a.mp4', 'a.mov', 'a.aac',
          'noext', 'm4a', '/tmp/a.m4a/bar', '/tmp/dir.wav/m4a',
        ]) {
          expect(joined(f, late), isNot(contains('-ss')), reason: f);
        }
        expect(joined('a.m4a', segs([[29.9, 40]])), isNot(contains('-ss')), reason: 'early');
        expect(joined('a.m4a', segs([[100, 104], [110, 114]])), isNot(contains('-ss')), reason: 'several parts');
        expect(joined('a.m4a', late, fps: videoFrameRate), isNot(contains('-ss')), reason: 'footage');
      });

      test('files that only look right are turned away by the probe', () async {
        final probe = ProcessFfmpegRunner().probe;
        // Real contents under a name that would be trusted.
        final webm = await make('really_webm.m4a', ['-c:a', 'libopus', '-f', 'webm']);
        expect((await probe(webm)).seeksExactly, isFalse);
        final adts = await make('really_adts.m4a', ['-c:a', 'aac', '-f', 'adts']);
        expect((await probe(adts)).seeksExactly, isFalse);
        final adpcm = await make('adpcm.wav', ['-c:a', 'adpcm_ima_wav']);
        expect((await probe(adpcm)).seeksExactly, isFalse);
        final video = '${dir.path}/video.m4a';
        await run(['-y', '-i', wav, '-f', 'lavfi', '-i', 'testsrc=s=64x64:r=5:d=5', '-c:a', 'aac',
            '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-f', 'mp4', video]);
        expect((await probe(video)).seeksExactly, isFalse);
      });

      test('only clocks that count samples are exact', () {
        bool exact(String? timeBase, [int? rate = 44100]) => readsExactlyFromSeek(
            format: 'mov,mp4,m4a,3gp,3g2,mj2', codec: 'aac', timeBase: timeBase, sampleRate: rate, hasPicture: false);
        expect(exact('1/44100'), isTrue);
        expect(exact('1/22050'), isTrue, reason: 'HE-AAC');
        expect(exact('1/1000'), isFalse);
        expect(exact('1/1000', 48000), isFalse);
        expect(exact('1/90000'), isFalse);
        expect(exact(null), isFalse);
        expect(exact('0/0'), isFalse);
        expect(exact('1/44100', null), isFalse);
      });
    });

    final parts = segs([[1, 4], [10, 12], [20, 25]]);

    for (final join in JoinMode.values) {
      for (final format in AudioFormat.values) {
        test('audio ${join.name} ${format.name}', () async {
          final s = ExportSettings(join: join, format: format, joinSeconds: 0.5, normalize: format == AudioFormat.mp3);
          final out = '${dir.path}/out_${join.name}.${format.extension}';
          await run(buildAudioArgs(input: src, segments: parts, settings: s, output: out));
          expect(durationOf(await probe(out)), closeTo(stitchedDuration(parts, s), 0.15));
        });
      }

      test('original video ${join.name}', () async {
        final s = ExportSettings(join: join, joinSeconds: 0.5, video: VideoMode.original, videoHeight: 240, fadeEdges: true);
        final out = '${dir.path}/vid_${join.name}.mp4';
        await exportFootage(src, parts, s, out);
        final p = await probe(out);
        expect(durationOf(p), closeTo(stitchedDuration(parts, s), 0.2));
        final streams = (p['streams'] as List).cast<Map>();
        expect(streams.any((e) => e['codec_type'] == 'video' && e['height'] == 240), isTrue);
      });

      test('original video ${join.name} does not upscale', () async {
        final s = ExportSettings(join: join, joinSeconds: 0.5, video: VideoMode.original, videoHeight: 1080);
        final out = '${dir.path}/big_${join.name}.mp4';
        await exportFootage(src, parts, s, out);
        final streams = ((await probe(out))['streams'] as List).cast<Map>();
        expect(streams.any((e) => e['codec_type'] == 'video' && e['height'] == 360), isTrue);
      });
    }

    test('still image video', () async {
      final s = ExportSettings(video: VideoMode.stillImage, videoHeight: 360);
      final audio = '${dir.path}/still.mp3';
      final image = '${dir.path}/img.png';
      await run(['-y', '-f', 'lavfi', '-i', 'color=c=green:s=800x600', '-frames:v', '1', image]);
      await run(buildAudioArgs(input: src, segments: parts, settings: s, output: audio));
      final out = '${dir.path}/still.mp4';
      await run(buildStillImageArgs(image: image, audio: audio, durationSeconds: 10, settings: s, output: out));
      expect(durationOf(await probe(out)), closeTo(10, 0.6));
    });

    for (final (o, resolution, width, height) in const [
      (VideoOrientation.landscape, 480, 854, 480),
      (VideoOrientation.landscape, 720, 1280, 720),
      (VideoOrientation.landscape, 1080, 1920, 1080),
      (VideoOrientation.portrait, 480, 480, 854),
      (VideoOrientation.portrait, 720, 720, 1280),
      (VideoOrientation.portrait, 1080, 1080, 1920),
    ]) {
      test('${o.name} still image at $resolution is $width x $height, with sound', () async {
        final s = ExportSettings(video: VideoMode.stillImage, videoHeight: resolution, orientation: o);
        final audio = '${dir.path}/shape.mp3';
        final image = '${dir.path}/shape.png';
        // Neither shape's proportions, so ffmpeg has to fit it itself.
        await run(['-y', '-f', 'lavfi', '-i', 'color=c=green:s=800x600', '-frames:v', '1', image]);
        await run(buildAudioArgs(input: src, segments: parts, settings: s, output: audio));
        final out = '${dir.path}/shape.mp4';
        await run(buildStillImageArgs(image: image, audio: audio, durationSeconds: 10, settings: s, output: out));
        final found = await probe(out);
        final streams = (found['streams'] as List).cast<Map>();
        final picture = streams.singleWhere((e) => e['codec_type'] == 'video');
        expect([picture['width'], picture['height']], [width, height]);
        expect([picture['codec_name'], picture['pix_fmt'], picture['sample_aspect_ratio']], ['h264', 'yuv420p', '1:1']);
        expect(streams.where((e) => e['codec_type'] == 'audio'), hasLength(1));
        expect((await levels(out)).reduce(max), greaterThan(0.01), reason: 'the sound is really there');
        expect(durationOf(found), closeTo(10, 0.6));
      });
    }

    for (final (size, fitted) in const [('3001x1', (720, 2)), ('1x3001', (2, 1280)), ('301x201', (720, 480))]) {
      test('ffmpeg fits a $size picture into the frame itself', () async {
        final s = ExportSettings(video: VideoMode.stillImage, orientation: VideoOrientation.portrait);
        final audio = '${dir.path}/odd.wav';
        final image = '${dir.path}/odd.png';
        final out = '${dir.path}/odd.mp4';
        await run(['-y', '-f', 'lavfi', '-i', 'color=c=white:s=$size,format=rgb24', '-frames:v', '1', image]);
        await run(['-y', '-f', 'lavfi', '-i', 'sine=duration=2', audio]);
        await run(buildStillImageArgs(image: image, audio: audio, durationSeconds: 2, settings: s, output: out));
        final found = await probe(out);
        final streams = (found['streams'] as List).cast<Map>();
        final picture = streams.singleWhere((e) => e['codec_type'] == 'video');
        expect([picture['width'], picture['height']], [720, 1280]);
        expect([picture['pix_fmt'], picture['sample_aspect_ratio']], ['yuv420p', '1:1']);
        expect(streams.where((e) => e['codec_type'] == 'audio'), hasLength(1));
        expect(durationOf(found), closeTo(2, 0.6));

        // The white picture is as big as it should be, centred on black.
        final r = await Process.run(ffmpeg, ['-v', 'error', '-i', out, '-frames:v', '1', '-f', 'rawvideo', '-pix_fmt', 'gray', '-'],
            stdoutEncoding: null);
        final gray = r.stdout as List<int>;
        expect(gray, hasLength(720 * 1280));
        final lit = [for (var i = 0; i < gray.length; i++) if (gray[i] > 128) i];
        final left = lit.map((i) => i % 720).reduce(min), right = lit.map((i) => i % 720).reduce(max) + 1;
        final top = lit.first ~/ 720, bottom = lit.last ~/ 720 + 1;
        expect((right - left, bottom - top), fitted);
        // Within the pixel it takes to start on an even row or column.
        expect((left + right) / 2, closeTo(360, 1));
        expect((top + bottom) / 2, closeTo(640, 1));
      });
    }

    test('footage stays landscape when the still image shape is portrait', () async {
      final s = ExportSettings(video: VideoMode.original, videoHeight: 240, orientation: VideoOrientation.portrait);
      final out = '${dir.path}/footage_shape.mp4';
      await exportFootage(src, parts, s, out);
      final picture = ((await probe(out))['streams'] as List).cast<Map>().singleWhere((e) => e['codec_type'] == 'video');
      expect(picture['height'], 240);
      expect(picture['width'] as int, greaterThan(240));
    });

    group('reverb', () {
      late ReverbEngine found;
      late ReverbRig realRig;
      setUpAll(() async {
        found = await detectReverbEngine(
          ProcessFfmpegRunner(ffmpeg: ffmpeg, ffprobe: ffprobe),
          mainIr: mainIr,
          workDir: dir,
        );
        realRig = ReverbRig(mainIr: mainIr, shimmerIr: shimmerIr, engine: found);
        // ignore: avoid_print
        print('This ffmpeg uses: ${found.noAutoGain} and ${found.pitchUp}');
      });

      test('a click through the wet branch comes out at -19 dB', () async {
        final click = '${dir.path}/click.wav';
        final out = '${dir.path}/click_out.raw';
        File(click).writeAsBytesSync(clickWav());
        await run(buildWetCheckArgs(click: click, mainIr: mainIr, engine: found, output: out));
        final levels = clickRelativeDb(File(out).readAsBytesSync());
        expect(levels.length, 2);
        for (final db in levels) {
          expect(db, closeTo(-19, 0.75));
        }
      });

      test('click energy is measured correctly', () {
        final raw = Float32List.fromList([0.5, 0.25, 0, 0]);
        final db = clickRelativeDb(raw.buffer.asUint8List());
        expect(db[0], closeTo(0, 1e-6));
        expect(db[1], closeTo(-6.02, 0.01));
      });

      test('auto gain really is the thing being checked', () async {
        // Without the option the level is far off, so the check above can fail.
        const auto = ReverbEngine(noAutoGain: 'irlink=1', pitchUp: ReverbEngine.pitchResample);
        final click = '${dir.path}/click2.wav';
        final out = '${dir.path}/click2_out.raw';
        File(click).writeAsBytesSync(clickWav());
        await run(buildWetCheckArgs(click: click, mainIr: mainIr, engine: auto, output: out));
        expect((clickRelativeDb(File(out).readAsBytesSync())[0] + 19).abs(), greaterThan(5));
      });

      test('a loud tone gets the 9s tail and stays under the limiter', () async {
        final tone = '${dir.path}/tone.wav';
        // The compressor tames anything at full scale, so to really push the
        // limiter this uses sudden bursts well above it, in a float WAV.
        const burst = 'gt(mod(t\\,0.5)\\,0.4)*3*sin(2*PI*850*t)';
        await run(['-y', '-f', 'lavfi', '-i', 'aevalsrc=$burst|$burst:s=48000:d=4', '-c:a', 'pcm_f32le', tone]);
        final s = ExportSettings(masjidReverb: true, format: AudioFormat.wav);
        final parts2 = segs([[0, 4]]);
        final out = '${dir.path}/tone_out.wav';
        await run(buildAudioArgs(input: tone, segments: parts2, settings: s, output: out, reverb: realRig));
        expect(durationOf(await probe(out)), closeTo(4 + 9, 0.1));

        final raw = '${dir.path}/tone_out.raw';
        await run(['-y', '-i', out, '-c:a', 'pcm_f32le', '-f', 'f32le', raw]);
        final bytes = File(raw).readAsBytesSync();
        final samples = bytes.buffer.asFloat32List(0, bytes.length ~/ 4);
        final peak = samples.map((e) => e.abs()).reduce(max);
        expect(peak, lessThanOrEqualTo(reverbLimit + 0.001));
        expect(peak, greaterThan(0.8)); // It really reached the limiter.
        // The tail isn't silence, and it fades to nothing rather than stopping.
        final last = samples.sublist(samples.length - 48000 * 2 * 2);
        expect(last.map((e) => e.abs()).reduce(max), greaterThan(0));
        final end = samples.sublist(samples.length - 240 * 2);
        expect(end.map((e) => e.abs()).reduce(max), lessThan(0.002));
      });

      for (final pitch in [ReverbEngine.pitchResample, ReverbEngine.pitchRubberband]) {
        test('sparkle works with $pitch', () async {
          final check = await Process.run(ffmpeg, ['-hide_banner', '-filters']);
          if (pitch == ReverbEngine.pitchRubberband && !(check.stdout as String).contains('rubberband')) {
            markTestSkipped('this ffmpeg has no rubberband');
            return;
          }
          final tryRig = ReverbRig(
            mainIr: mainIr,
            shimmerIr: shimmerIr,
            engine: ReverbEngine(noAutoGain: found.noAutoGain, pitchUp: pitch),
          );
          final s = ExportSettings(masjidReverb: true, format: AudioFormat.flac);
          final out = '${dir.path}/pitch_${pitch.length}.flac';
          await run(buildAudioArgs(input: src, segments: parts, settings: s, output: out, reverb: tryRig));
          expect(durationOf(await probe(out)), closeTo(stitchedDuration(parts, s), 0.15));
        });
      }

      for (final join in JoinMode.values) {
        for (final format in AudioFormat.values) {
          test('audio ${join.name} ${format.name}', () async {
            final s = ExportSettings(
              join: join,
              format: format,
              joinSeconds: 0.5,
              masjidReverb: true,
              reverbSparkle: format != AudioFormat.opus,
              reverbAmount: ReverbAmount.values[format.index % 3],
              normalize: format == AudioFormat.mp3,
              fadeEdges: format == AudioFormat.m4a,
            );
            final out = '${dir.path}/rev_${join.name}.${format.extension}';
            await run(buildAudioArgs(input: src, segments: parts, settings: s, output: out, reverb: realRig));
            expect(durationOf(await probe(out)), closeTo(stitchedDuration(parts, s), 0.15));
          });
        }

        test('original video ${join.name}', () async {
          final s = ExportSettings(
            join: join,
            joinSeconds: 0.5,
            masjidReverb: true,
            video: VideoMode.original,
            videoHeight: 240,
            fadeEdges: join == JoinMode.fade,
          );
          final out = '${dir.path}/rev_vid_${join.name}.mp4';
          await exportFootage(src, parts, s, out, reverb: realRig);
          final p = await probe(out);
          expect(durationOf(p), closeTo(stitchedDuration(parts, s), 0.2));
          final streams = (p['streams'] as List).cast<Map>();
          expect(streams.any((e) => e['codec_type'] == 'video'), isTrue);
        });
      }

      test('original video from a separate audio file', () async {
        final s = ExportSettings(masjidReverb: true, video: VideoMode.original, videoHeight: 240);
        final audio = '${dir.path}/sep.m4a';
        await run(['-y', '-i', src, '-vn', '-c:a', 'copy', audio]);
        final out = '${dir.path}/sep.mp4';
        await exportFootage(src, parts, s, out, reverb: realRig, audioSrc: audio);
        expect(durationOf(await probe(out)), closeTo(stitchedDuration(parts, s), 0.2));
      });

      test('still image video runs for the tail too', () async {
        final s = ExportSettings(masjidReverb: true, video: VideoMode.stillImage, videoHeight: 360);
        final total = stitchedDuration(parts, s);
        final audio = '${dir.path}/rev_still.mp3';
        final image = '${dir.path}/rev_img.png';
        await run(['-y', '-f', 'lavfi', '-i', 'color=c=green:s=800x600', '-frames:v', '1', image]);
        await run(buildAudioArgs(input: src, segments: parts, settings: s, output: audio, reverb: realRig));
        final out = '${dir.path}/rev_still.mp4';
        await run(buildStillImageArgs(image: image, audio: audio, durationSeconds: total, settings: s, output: out));
        expect(total, 19);
        expect(durationOf(await probe(out)), closeTo(total, 0.6));
      });
    });

    group('footage stays in sync', () {
      // Fifty short parts with fractional edges and lengths: before frame
      // alignment, rounding each part to whole frames drifted sound and
      // picture apart by up to a frame per part.
      List<Segment> fiftyParts() {
        final out = <Segment>[];
        for (var i = 0; i < 50; i++) {
          final start = 1.137 + i * 2.31 + (i % 7) * 0.0173;
          final length = 0.41 + (i * 37 % 100) / 61.3;
          out.add(Segment(id: '$i', start: start, end: start + length));
        }
        return out;
      }

      Future<String> source(int fps) async {
        final path = '${dir.path}/long_$fps.mp4';
        if (!File(path).existsSync()) {
          await run([
            '-y', '-f', 'lavfi', '-i', 'testsrc=size=160x90:rate=$fps:duration=125',
            '-f', 'lavfi', '-i', 'sine=frequency=330:duration=125',
            '-c:v', 'libx264', '-preset', 'ultrafast', '-g', '$fps', '-c:a', 'aac', '-shortest', path,
          ]);
        }
        return path;
      }

      for (final (fps, join) in [(25, JoinMode.hardCut), (30, JoinMode.gap), (30, JoinMode.crossfade), (25, JoinMode.fade)]) {
        test('50 fractional parts from a $fps fps source, ${join.name}', () async {
          final parts = fiftyParts();
          final s = ExportSettings(join: join, joinSeconds: 0.37, video: VideoMode.original, videoHeight: 90);
          final out = '${dir.path}/sync_${fps}_${join.name}.mp4';
          await exportFootage(await source(fps), parts, s, out);
          final streams = await streamsOf(out);
          final (video, frames) = streams['video']!;
          final (audio, _) = streams['audio']!;
          const frame = 1 / videoFrameRate;
          final aligned = alignSegmentsToFrames(parts);
          final expected = stitchedDuration(aligned, alignSettingsToFrames(s), fps: videoFrameRate);
          expect((video - audio).abs(), lessThanOrEqualTo(2 * frame), reason: 'video $video, audio $audio');
          expect(video, closeTo(expected, 2 * frame));
          if (join != JoinMode.crossfade) {
            final gapFrames = join == JoinMode.gap ? framesIn(0.37) * (parts.length - 1) : 0;
            expect(frames, aligned.fold<int>(0, (a, e) => a + framesIn(e.length)) + gapFrames);
          }
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    });

    group('parts out of order', () {
      late String ramp;
      late String rampWav;
      setUpAll(() async {
        // Brightness and loudness both rise with time, so where each part
        // came from can be read back from the result.
        ramp = '${dir.path}/ramp.mp4';
        await run([
          '-y', '-f', 'lavfi', '-i', "color=c=gray:s=64x64:r=30:d=60,geq=lum='16+3.5*T':cb=128:cr=128",
          '-c:v', 'libx264', '-preset', 'ultrafast', '-crf', '10', '-g', '60', '-pix_fmt', 'yuv420p', ramp,
        ]);
        rampWav = '${dir.path}/ramp.wav';
        await run(['-y', '-f', 'lavfi', '-i', 'aevalsrc=0.01*t|0.01*t:s=48000:d=60', '-c:a', 'pcm_s16le', rampWav]);
      });

      final reversed = [
        Segment(id: 'c', start: 50, end: 53),
        Segment(id: 'b', start: 30.4, end: 32.9),
        Segment(id: 'a', start: 5.2, end: 8),
      ];

      test('each part of the picture comes from its own place', () async {
        final s = ExportSettings(video: VideoMode.original, videoHeight: 64);
        final out = '${dir.path}/reversed.mp4';
        await exportFootage(ramp, reversed, s, out, audioSrc: rampWav);
        final aligned = alignSegmentsToFrames(reversed);
        final starts = stitchedStarts(aligned, s, fps: videoFrameRate);
        for (var i = 0; i < aligned.length; i++) {
          final at = starts[i] + 0.5;
          final r = await Process.run(ffmpeg, ['-v', 'error', '-ss', '$at', '-i', out, '-frames:v', '1', '-f', 'rawvideo', '-pix_fmt', 'gray', '-'],
              stdoutEncoding: null);
          final bytes = r.stdout as List<int>;
          final mean = bytes.reduce((a, b) => a + b) / bytes.length;
          // Video luma 16..235 comes out as full-range gray.
          final expected = 3.5 * (aligned[i].start + 0.5) * 255 / 219;
          expect(mean, closeTo(expected, 4), reason: 'part ${i + 1} should come from ${aligned[i].start}s');
        }
      });

      test('reading each part separately gives the same sound as one read', () async {
        final s = ExportSettings(format: AudioFormat.wav);
        final separate = '${dir.path}/rev_separate.wav';
        final once = '${dir.path}/rev_once.wav';
        await run(buildAudioArgs(input: rampWav, segments: reversed, settings: s, output: separate));
        await run(buildAudioArgs(input: rampWav, segments: reversed, settings: s, output: once, seekEachPart: false));
        expect(buildAudioArgs(input: rampWav, segments: reversed, settings: s, output: separate).where((e) => e == '-ss'), hasLength(3));
        final a = File(separate).readAsBytesSync(), b = File(once).readAsBytesSync();
        expect(a.length, b.length);
        final va = a.buffer.asInt16List(44, (a.length - 44) ~/ 2), vb = b.buffer.asInt16List(44, (b.length - 44) ~/ 2);
        var worst = 0;
        for (var i = 0; i < va.length; i++) {
          worst = max(worst, (va[i] - vb[i]).abs());
        }
        expect(worst, lessThanOrEqualTo(2));
        // And the first part really is from 50s in: level 0.5 rising.
        expect(va[48000 * 2] / 32768, closeTo(0.01 * 51, 0.01));
      });
    });

    group('each stream keeps its own timing', () {
      late String delayed;
      late String vfr;
      late String tone;
      setUpAll(() async {
        // Picture from 0 s, sound only from 1 s (as when a camera starts
        // recording sound late).
        delayed = '${dir.path}/delayed.mkv';
        await run([
          '-y', '-f', 'lavfi', '-i', 'color=c=gray:s=64x64:r=30:d=4',
          '-itsoffset', '1', '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000:duration=3',
          '-map', '0:v', '-map', '1:a', '-c:v', 'libx264', '-preset', 'ultrafast', '-c:a', 'pcm_s16le', delayed,
        ]);
        // Variable frame rate: one black frame shown until 3 s, then white.
        vfr = '${dir.path}/vfr.mp4';
        await run([
          '-y', '-f', 'lavfi', '-i', 'color=black:s=64x64:r=30:d=3', '-f', 'lavfi', '-i', 'color=white:s=64x64:r=30:d=1',
          '-filter_complex', '[0][1]concat=n=2:v=1:a=0,mpdecimate=hi=1:lo=1:frac=1:max=0', '-fps_mode', 'vfr',
          '-c:v', 'libx264', '-x264-params', 'keyint=1000:min-keyint=1000:scenecut=0', '-pix_fmt', 'yuv420p', vfr,
        ]);
        tone = '${dir.path}/tone.wav';
        await run(['-y', '-f', 'lavfi', '-i', 'sine=frequency=330:sample_rate=48000:duration=8', tone]);
      });

      test('the variable frame rate source really holds one frame', () async {
        final r = await Process.run(ffprobe, ['-v', 'error', '-select_streams', 'v', '-show_entries', 'frame=pts_time', '-of', 'csv=p=0', vfr]);
        expect([for (final line in (r.stdout as String).trim().split('\n')) double.parse(line.split(',').first)], [0.0, 3.0]);
      });

      test('sound that starts late stays late, in step with the picture', () async {
        final s = ExportSettings(video: VideoMode.original, videoHeight: 64, format: AudioFormat.wav);
        final out = '${dir.path}/delayed_out.mp4';
        await exportFootage(delayed, segs([[0.5, 2.5]]), s, out);
        final l = await levels(out);
        // 0.5-1.0 s of the source has no sound yet: the first half second is silent...
        expect(l.sublist(0, 4).every((v) => v < 0.01), isTrue, reason: '$l');
        // ...and the tone follows from there, not at once.
        expect(l.sublist(6, 19).every((v) => v > 0.05), isTrue, reason: '$l');
      });

      test('the same holds for parts read on their own, out of order', () async {
        final s = ExportSettings(video: VideoMode.original, videoHeight: 64, format: AudioFormat.wav);
        final parts = segs([[2.0, 3.0], [0.2, 1.4]]);
        expect(playsInSourceOrder(parts), isFalse, reason: 'each part read from its own seek point');
        final out = '${dir.path}/delayed_reordered.mp4';
        await exportFootage(delayed, parts, s, out);
        final l = await levels(out);
        expect(l.sublist(1, 9).every((v) => v > 0.05), isTrue, reason: 'part 1 has sound throughout: $l');
        // Part 2 starts at 1.0 s; its source 0.2-1.0 s is silent.
        expect(l.sublist(11, 17).every((v) => v < 0.01), isTrue, reason: '$l');
        expect(l.sublist(19, 21).every((v) => v > 0.05), isTrue, reason: '$l');
      });

      test('a frame held from before a part is the one shown during it', () async {
        final s = ExportSettings(video: VideoMode.original, videoHeight: 64);
        final out = '${dir.path}/vfr_held.mp4';
        await exportFootage(vfr, segs([[1.3, 1.7]]), s, out, audioSrc: tone);
        final frames = await frameBrightness(out);
        expect(frames, hasLength(12));
        expect(frames.every((b) => b < 30), isTrue, reason: 'still the black frame: $frames');
      });

      test('a part across a frame change shows each frame for exactly its time', () async {
        final s = ExportSettings(video: VideoMode.original, videoHeight: 64);
        final out = '${dir.path}/vfr_change.mp4';
        await exportFootage(vfr, segs([[2.8, 3.2]]), s, out, audioSrc: tone);
        final frames = await frameBrightness(out);
        expect(frames, hasLength(12));
        expect(frames.sublist(0, 6).every((b) => b < 30), isTrue, reason: '$frames');
        expect(frames.sublist(6).every((b) => b > 220), isTrue, reason: '$frames');
      });
    });

    group('parts past the end of the picture', () {
      late String short;
      late String long;
      setUpAll(() async {
        short = '${dir.path}/short_picture.mp4';
        await run(['-y', '-f', 'lavfi', '-i', 'testsrc=size=64x64:rate=30:duration=3', '-c:v', 'libx264', '-preset', 'ultrafast', short]);
        long = '${dir.path}/long_sound.wav';
        await run(['-y', '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000:duration=6', long]);
      });

      test('still get every frame, holding the last one', () async {
        final s = ExportSettings(video: VideoMode.original, videoHeight: 64);
        final out = '${dir.path}/past_end.mp4';
        await exportFootage(short, segs([[1.0, 1.4], [4.0, 4.4], [5.0, 5.4]]), s, out, audioSrc: long);
        final streams = await streamsOf(out);
        final (video, frames) = streams['video']!;
        final (audio, _) = streams['audio']!;
        expect(frames, 36);
        expect(video, closeTo(1.2, 0.04));
        expect((video - audio).abs(), lessThanOrEqualTo(2 / videoFrameRate), reason: 'video $video, audio $audio');
      });

      test('even when no part has any picture of its own', () async {
        final s = ExportSettings(video: VideoMode.original, videoHeight: 64);
        final out = '${dir.path}/all_past_end.mp4';
        await exportFootage(short, segs([[4.0, 4.4]]), s, out, audioSrc: long);
        final streams = await streamsOf(out);
        expect(streams.keys, containsAll(['video', 'audio']), reason: 'never a sound-only file');
        expect(streams['video']!.$2, 12);
      });
    });

    group('many parts in batches', () {
      late String ramp;
      late String rampWav;
      setUpAll(() async {
        // Brightness rises with time, so where each frame came from can be
        // read back from the result.
        ramp = '${dir.path}/batch_ramp.mp4';
        await run([
          '-y', '-f', 'lavfi', '-i', "color=c=gray:s=64x64:r=30:d=70,geq=lum='16+3*T':cb=128:cr=128",
          '-c:v', 'libx264', '-preset', 'ultrafast', '-crf', '10', '-g', '45', '-pix_fmt', 'yuv420p', ramp,
        ]);
        rampWav = '${dir.path}/batch_ramp.wav';
        await run(['-y', '-f', 'lavfi', '-i', 'aevalsrc=0.01*t|0.01*t:s=48000:d=70', '-c:a', 'pcm_s16le', rampWav]);
      });

      // Out of order, with fractional edges, short enough that the edge fades
      // reach across batches of three.
      List<Segment> parts() => [
            for (var i = 0; i < 25; i++)
              Segment(id: '$i', start: 66.3 - i * 2.57, end: 66.3 - i * 2.57 + 0.41 + (i % 5) * 0.093),
          ];

      for (final join in JoinMode.values) {
        test('${join.name}: the same picture as one run, frame for frame, in step with the sound', () async {
          final s = ExportSettings(join: join, joinSeconds: 0.17, video: VideoMode.original, videoHeight: 64, fadeEdges: true);
          final once = '${dir.path}/batch_once_${join.name}.mp4';
          final batched = '${dir.path}/batch_split_${join.name}.mp4';
          await exportFootage(ramp, parts(), s, once, audioSrc: rampWav);
          await exportFootageBatched(ramp, parts(), s, batched, audioSrc: rampWav, maxParts: 3);
          final a = await frameBrightness(once), b = await frameBrightness(batched);
          expect(b.length, a.length);
          var worst = 0.0;
          for (var i = 0; i < a.length; i++) {
            worst = max(worst, (a[i] - b[i]).abs());
          }
          final diffs = [for (var i = 0; i < a.length; i++) if ((a[i] - b[i]).abs() >= 2) '$i:${a[i].toStringAsFixed(1)}/${b[i].toStringAsFixed(1)}'];
          expect(worst, lessThan(4), reason: 'largest difference in brightness: $diffs');
          final streams = await streamsOf(batched);
          final expected = stitchedDuration(alignSegmentsToFrames(parts()), alignSettingsToFrames(s), fps: videoFrameRate);
          expect(streams['video']!.$1, closeTo(expected, 2 / videoFrameRate));
          expect((streams['video']!.$1 - streams['audio']!.$1).abs(), lessThanOrEqualTo(2 / videoFrameRate));
        }, timeout: const Timeout(Duration(minutes: 2)));
      }

      test('each part of the picture comes from its own place, across batch boundaries', () async {
        final s = ExportSettings(video: VideoMode.original, videoHeight: 64);
        final out = '${dir.path}/batch_places.mp4';
        await exportFootageBatched(ramp, parts(), s, out, audioSrc: rampWav);
        final aligned = alignSegmentsToFrames(parts());
        final starts = stitchedStarts(aligned, s, fps: videoFrameRate);
        final frames = await frameBrightness(out);
        for (var i = 0; i < aligned.length; i++) {
          final mid = ((starts[i] + aligned[i].length / 2) * videoFrameRate).floor();
          final expected = (16 + 3 * (aligned[i].start + aligned[i].length / 2) - 16) * 255 / 219;
          expect(frames[mid], closeTo(expected, 5), reason: 'part ${i + 1} should come from ${aligned[i].start}s');
        }
      });

      test('peak memory stays bounded however many parts there are', () async {
        final big = '${dir.path}/batch_720.mp4';
        await run([
          '-y', '-f', 'lavfi', '-i', 'testsrc2=size=1280x720:rate=30000/1001:duration=60',
          '-f', 'lavfi', '-i', 'sine=duration=60', '-c:v', 'libx264', '-preset', 'ultrafast', '-g', '60', '-c:a', 'aac', '-shortest', big,
        ]);
        final reversed = [for (var i = 49; i >= 0; i--) Segment(id: '$i', start: 1 + i * 1.1, end: 1.4 + i * 1.1)];
        final s = ExportSettings(video: VideoMode.original, videoHeight: 720);
        final segs = alignSegmentsToFrames(reversed);
        final aligned = alignSettingsToFrames(s);
        final sound = '${dir.path}/batch_720.flac';
        await run(buildAudioArgs(input: big, segments: segs, settings: aligned.copy()..format = AudioFormat.flac, output: sound, fps: videoFrameRate));
        final allAtOnce = await peakMemory(buildOriginalVideoArgs(
            audioInput: sound, videoInput: big, segments: segs, settings: aligned, output: '${dir.path}/batch_720_once.mp4'));
        final batched = await exportFootageBatched(big, reversed, s, '${dir.path}/batch_720_split.mp4');
        expect(batched, lessThan(allAtOnce * 0.7), reason: 'batched $batched MB, all at once $allAtOnce MB');
        expect(batched, lessThan(600), reason: '$batched MB');
        final streams = await streamsOf('${dir.path}/batch_720_split.mp4');
        expect(streams['video']!.$2, 50 * 12);
      }, timeout: const Timeout(Duration(minutes: 3)));
    });

    group('long graphs', () {
      test('move into a script file past the threshold', () {
        final many = [for (var i = 0; i < 200; i++) Segment(id: '$i', start: i * 0.5, end: i * 0.5 + 0.3)];
        final args = buildAudioArgs(input: 'in.wav', segments: many, settings: ExportSettings(), output: 'out.wav');
        final r = withFilterScript(args, '/tmp/graph.txt');
        expect(args[args.indexOf('-filter_complex') + 1].length, greaterThan(filterScriptThreshold));
        expect(r.script, args[args.indexOf('-filter_complex') + 1]);
        expect(r.args, isNot(contains('-filter_complex')));
        expect(r.args, containsAllInOrder(['-filter_complex_script', '/tmp/graph.txt', '-map', '[aout]']));
        expect(withFilterScript(args, '/tmp/graph.txt', option: filterScriptOptionModern).args,
            containsAllInOrder(['-/filter_complex', '/tmp/graph.txt', '-map', '[aout]']));
        final short = buildAudioArgs(input: 'in.wav', segments: many.take(2).toList(), settings: ExportSettings(), output: 'o.wav');
        expect(withFilterScript(short, '/tmp/x.txt').args, same(short));
        expect(withFilterScript(short, '/tmp/x.txt').script, isNull);
      });

      test('run from the script file', () async {
        final many = [for (var i = 0; i < 120; i++) Segment(id: '$i', start: i * 0.2, end: i * 0.2 + 0.2)];
        final s = ExportSettings(format: AudioFormat.flac);
        final out = '${dir.path}/scripted.flac';
        final script = '${dir.path}/graph.txt';
        // The option this ffmpeg understands, as the exporter picks it.
        final option = ProcessFfmpegRunner(ffmpeg: ffmpeg).filterScriptOption;
        expect(option, ffmpegMajor() >= 8 ? filterScriptOptionModern : filterScriptOptionClassic);
        final r = withFilterScript(buildAudioArgs(input: src, segments: many, settings: s, output: out), script, option: option);
        File(script).writeAsStringSync(r.script!);
        await run(r.args);
        expect(durationOf(await probe(out)), closeTo(stitchedDuration(many, s), 0.1));
      });
    });

    test('waveform pcm', () async {
      final out = '${dir.path}/wave.raw';
      await run(buildWaveformArgs(input: src, output: out));
      expect(File(out).lengthSync(), closeTo(30 * 4000 * 2, 4000));
    });
  });
}
