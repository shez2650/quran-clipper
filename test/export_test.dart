import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/youtube/v3.dart' as yt;
import 'package:googleapis_auth/googleapis_auth.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:quran_clipper/core/description.dart';
import 'package:quran_clipper/core/mime.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/core/render.dart';
import 'package:quran_clipper/core/time_format.dart';
import 'package:quran_clipper/platform/ffmpeg_runner.dart';
import 'package:quran_clipper/services/downloader.dart';
import 'package:quran_clipper/services/exporter.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:quran_clipper/services/title_card.dart';
import 'package:quran_clipper/services/youtube_service.dart';
import 'package:quran_clipper/ui/export_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Paths extends Fake with MockPlatformInterfaceMixin implements PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getDownloadsPath() async => p.join(path, 'Downloads');
}

/// Stands in for ffmpeg: writes something to the output and remembers what it
/// was asked, including the filter script while it exists.
/// Stands in for ffmpeg: writes something to the output and remembers what it
/// was asked, including the filter script while it exists.
class _FakeFfmpeg extends FfmpegRunner {
  final runs = <List<String>>[];
  final scripts = <String>[];
  Future<void> Function(List<String> args)? onRun;

  /// What probing [path] finds, or null for the default: a long file with
  /// sound and a 1080p picture.
  MediaInfo? Function(String path)? onProbe;

  @override
  Future<void> run(List<String> args, {void Function(double seconds)? onProgress, CancelHandle? cancel}) async {
    runs.add(args);
    final script = args.indexOf(filterScriptOption);
    if (script >= 0) scripts.add(File(args[script + 1]).readAsStringSync());
    await onRun?.call(args);
    if (args.last.endsWith('reverb_check.raw')) {
      // The reverb is measured before it's used: give it the level it wants.
      final level = 0.5 * pow(10, reverbWetTargetDb / 20);
      await File(args.last).writeAsBytes(Float32List.fromList([level, level]).buffer.asUint8List());
    } else if (args.last != '-') {
      await File(args.last).writeAsString('rendered ${runs.length}: ${args.join(' ')}');
    }
    onProgress?.call(1);
  }

  @override
  Future<MediaInfo> probe(String path) async =>
      onProbe?.call(path) ??
      const MediaInfo(duration: 3600, hasAudio: true, hasVideo: true, videoDuration: 3600, videoHeight: 1080);
}

/// Lets a test act at the moment a job checks whether it was cancelled.
class _HookedCancel extends CancelHandle {
  void Function()? beforeCheck;
  @override
  void throwIfCancelled() {
    beforeCheck?.call();
    super.throwIfCancelled();
  }
}

class _Footage extends YouTubeDownloader {
  int calls = 0;
  final heights = <int>[];
  Object? failWith;
  @override
  Future<String> downloadVideo(String id, Directory dir,
      {int maxHeight = 1080, void Function(double fraction)? onProgress, CancelHandle? cancel,
      VideoFormats? formats}) async {
    calls++;
    heights.add(maxHeight);
    if (failWith != null) throw failWith!;
    await dir.create(recursive: true);
    final f = File(p.join(dir.path, 'video.mp4'));
    await f.writeAsString('footage $calls');
    return f.path;
  }
}

/// System ffmpeg and ffprobe, or empty when not installed.
final _systemFfmpeg = ['/opt/homebrew/bin/ffmpeg', '/usr/local/bin/ffmpeg', '/usr/bin/ffmpeg']
    .firstWhere((p) => File(p).existsSync(), orElse: () => '');
final _systemFfprobe = _systemFfmpeg.replaceAll('ffmpeg', 'ffprobe');

/// Lengths in seconds, and how the title card and the export screen both
/// write them.
const _lengthLabels = [
  (29.0, '0:29'),
  (30.0, '0:30'),
  (31.387, '0:31'),
  (59.96, '1:00'),
  (60.0, '1:00'),
  (90.0, '1:30'),
  (3661.0, '1:01:01'),
];

void main() {
  late Directory dir;
  late FfmpegRunner previous;
  late _FakeFfmpeg ffmpeg;
  late String audio;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('qc export ');
    PathProviderPlatform.instance = _Paths(dir.path);
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    await ProjectStore.init();
    previous = FfmpegRunner.instance;
    FfmpegRunner.instance = ffmpeg = _FakeFfmpeg();
    audio = p.join(dir.path, 'source.m4a');
    await File(audio).writeAsString('sound');
  });
  tearDown(() async {
    FfmpegRunner.instance = previous;
    await dir.delete(recursive: true);
  });

  Project project({String? video, String? sourceUrl, List<Segment>? parts}) => Project(
        id: newId(),
        title: 'Al-Mulk',
        audioPath: audio,
        videoPath: video,
        sourceUrl: sourceUrl,
        duration: 60,
        segments: parts ?? [Segment(id: 'a', start: 1.01, end: 4.37), Segment(id: 'b', start: 10, end: 12.5)],
      );

  Future<Directory> outDir() async => desktopExportDir();

  /// Every file left anywhere under the test folder.
  List<String> leftovers() => dir
      .listSync(recursive: true)
      .whereType<File>()
      .map((f) => p.basename(f.path))
      .where((n) => ['.staging-', '.master-', '.filter-', '.title-', '.picture-', '.pictures-', '.sharper-'].any(n.startsWith))
      .toList();

  Exporter exporter({CancelHandle? cancel, YouTubeDownloader? downloader}) =>
      Exporter(onStatus: (_) {}, onProgress: (_) {}, cancel: cancel, downloader: downloader);

  /// A two-hour recording with [count] parts that last [total] seconds together.
  Project lasting(double total, {int count = 1}) => project(parts: [
        for (var i = 0; i < count; i++) Segment(id: '$i', start: 10 + i * total, end: 10 + i * total + total / count),
      ])
        ..duration = 7200;

  /// A whole recording of [length] seconds, for the reverb only.
  Project wholeFile(double length) => project()
    ..duration = length
    ..useWholeFile();

  group('exports', () {
    test('appear under their real names only when finished, with nothing left behind', () async {
      final r = await exporter().run(project(), ExportSettings(format: AudioFormat.flac));
      expect(p.basename(r.audioPath), 'Al-Mulk.flac');
      expect(p.dirname(r.audioPath), (await outDir()).path);
      expect(p.basename(ffmpeg.runs.single.last), startsWith('.staging-'));
      expect(leftovers(), isEmpty);
      final again = await exporter().run(project(), ExportSettings(format: AudioFormat.flac));
      expect(p.basename(again.audioPath), 'Al-Mulk (2).flac');
    });

    test('a failed render leaves no partial file', () async {
      ffmpeg.onRun = (args) async {
        await File(args.last).writeAsString('partial');
        throw FfmpegException('ffmpeg failed');
      };
      await expectLater(exporter().run(project(), ExportSettings()), throwsA(isA<FfmpegException>()));
      expect(leftovers(), isEmpty);
      expect((await outDir()).listSync(), isEmpty);
    });

    test('footage renders the sound once, and MP3 and the video are both encoded from that master', () async {
      final video = p.join(dir.path, 'video.mp4');
      await File(video).writeAsString('picture');
      final r = await exporter().run(project(video: video), ExportSettings(video: VideoMode.original, format: AudioFormat.mp3));
      expect(ffmpeg.runs, hasLength(3));
      final [render, encode, footage] = ffmpeg.runs;
      expect(p.extension(render.last), '.flac');
      expect(render.join(' '), contains('atrim'));
      expect(render.join(' '), contains('apad=whole_len='), reason: 'parts exactly frame-aligned for the picture');
      expect(encode, containsAllInOrder(['-i', render.last]));
      expect(encode, contains('libmp3lame'));
      expect(encode.join(' '), isNot(contains('atrim')), reason: 'no second render');
      expect(footage, containsAllInOrder(['-i', render.last]));
      expect(footage.join(' '), isNot(contains('atrim')), reason: 'no second render');
      expect(footage.join(' '), isNot(contains('[0:a]')));
      expect(p.basename(r.audioPath), 'Al-Mulk.mp3');
      expect(p.basename(r.videoPath!), 'Al-Mulk.mp4');
      expect(File(render.last).existsSync(), isFalse, reason: 'the master is temporary');
      expect(leftovers(), isEmpty);
    });

    test('M4A goes into the video as it is', () async {
      final r = await exporter().run(project(), ExportSettings(video: VideoMode.stillImage, format: AudioFormat.m4a));
      expect(ffmpeg.runs, hasLength(2));
      final still = ffmpeg.runs.last;
      expect(still, containsAllInOrder(['-i', r.audioPath]));
      expect(still, containsAllInOrder(['-c:a', 'copy']));
    });

    test('if the video fails, the finished audio is kept and reported', () async {
      ffmpeg.onRun = (args) async {
        if (args.last.endsWith('.mp4')) throw FfmpegException('x264 failed');
      };
      final e = await exporter()
          .run(project(), ExportSettings(video: VideoMode.stillImage, format: AudioFormat.wav))
          .then<Object>((_) => fail('should fail'), onError: (Object e) => e);
      expect(e, isA<ExportIncomplete>());
      final incomplete = e as ExportIncomplete;
      expect(incomplete.cancelled, isFalse);
      expect(p.basename(incomplete.audioPath), 'Al-Mulk.wav');
      expect(File(incomplete.audioPath).existsSync(), isTrue);
      expect((await outDir()).listSync().map((f) => p.basename(f.path)), ['Al-Mulk.wav']);
      expect(leftovers(), isEmpty);
    });

    test('a job given up on can never delete a later export', () async {
      final stopped = Completer<void>();
      String? lateOutput;
      ffmpeg.onRun = (args) async {
        lateOutput = args.last;
        throw FfmpegAbandoned(stopped.future);
      };
      await expectLater(exporter().run(project(), ExportSettings()), throwsA(isA<CancelledException>()));
      // The stuck ffmpeg finally gets going and writes its own staging file.
      await File(lateOutput!).writeAsString('late');
      // Meanwhile the user tries again, and that export finishes.
      ffmpeg.onRun = null;
      final retry = await exporter().run(project(), ExportSettings());
      expect(p.basename(retry.audioPath), 'Al-Mulk.mp3');
      stopped.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(File(retry.audioPath).readAsStringSync(), startsWith('rendered'));
      expect(File(lateOutput!).existsSync(), isFalse, reason: 'the stuck job cleans up only its own file');
      expect(leftovers(), isEmpty);
    });

    test('long graphs run from a script file that is removed afterwards', () async {
      final many = [for (var i = 0; i < 150; i++) Segment(id: '$i', start: i * 0.3, end: i * 0.3 + 0.25)];
      await exporter().run(project(parts: many), ExportSettings(format: AudioFormat.wav));
      final args = ffmpeg.runs.single;
      // The bundled FFmpegKit's spelling, which this runner reports.
      expect(args, contains('-filter_complex_script'));
      expect(args, isNot(contains('-filter_complex')));
      expect(ffmpeg.scripts.single, contains('concat=n=150'));
      expect(File(args[args.indexOf('-filter_complex_script') + 1]).existsSync(), isFalse);
      expect(leftovers(), isEmpty);
    });

    test('footage that was deleted is downloaded again when the link is known', () async {
      final footage = _Footage();
      final pr = project(video: p.join(dir.path, 'gone.mp4'), sourceUrl: 'https://youtu.be/BaW_jenozKc');
      await exporter(downloader: footage).run(pr, ExportSettings(video: VideoMode.original, format: AudioFormat.wav));
      expect(footage.calls, 1);
      expect(p.basename(pr.videoPath!), 'video.mp4');
      expect(ffmpeg.runs.last, containsAllInOrder(['-i', pr.videoPath!]));
    });

    test('footage that was deleted with no link to fetch it again is explained', () async {
      final pr = project(video: p.join(dir.path, 'gone.mp4'));
      await expectLater(exporter().run(pr, ExportSettings(video: VideoMode.original)),
          throwsA(isA<FfmpegException>().having((e) => e.message, 'message', contains('no longer there'))));
    });

    test('an unchanged copy is staged, checked and then named', () async {
      final bytes = List<int>.generate(300000, (i) => i % 251);
      await File(audio).writeAsBytes(bytes);
      final pr = project()..useOriginal();
      final progress = <double>[];
      final r = await Exporter(onStatus: (_) {}, onProgress: progress.add).run(pr, ExportSettings());
      expect(p.basename(r.audioPath), 'Al-Mulk (original).m4a');
      expect(await File(r.audioPath).readAsBytes(), bytes);
      expect(progress.last, 1);
      expect(progress.length, lessThan(10), reason: 'progress is reported every 100 ms at most');
      expect(leftovers(), isEmpty);
      expect(ffmpeg.runs, isEmpty);
    });

    test('a snapshot is what gets exported, not what the project has become since', () async {
      final pr = project();
      final snapshot = pr.copy();
      pr
        ..title = 'Renamed'
        ..duration = 3
        ..segments.first.end = 2
        ..segments.removeLast();
      final r = await exporter().run(pr, ExportSettings(format: AudioFormat.wav), snapshot: snapshot);
      expect(p.basename(r.audioPath), 'Al-Mulk.wav');
      expect(r.duration, closeTo(5.86, 0.001));
      expect(ffmpeg.runs.single.join(' '), allOf(contains('start=1.01'), contains('end=4.37'), contains('end=12.5')));
    });

    test('an unchanged copy of a missing recording says so', () async {
      final pr = project()..useOriginal();
      await File(audio).delete();
      await expectLater(exporter().run(pr, ExportSettings()), throwsA(isA<FileSystemException>()));
    });
  });

  group('the title card', () {
    /// Exports a still-image video and returns the subtitles its cards got.
    Future<List<String?>> subtitles(Project pr, {ExportSettings? settings}) async {
      ffmpeg.onProbe = (_) =>
          const MediaInfo(duration: 7200, hasAudio: true, hasVideo: true, videoDuration: 7200, videoHeight: 1080);
      final got = <String?>[];
      await Exporter(
        onStatus: (_) {},
        onProgress: (_) {},
        titleCard: ({required title, subtitle, required outputPath}) {
          expect(title, 'Al-Mulk');
          got.add(subtitle);
          return File(outputPath).writeAsString('card');
        },
      ).run(pr, settings ?? ExportSettings(video: VideoMode.stillImage));
      expect(leftovers(), isEmpty);
      return got;
    }

    for (final (seconds, label) in _lengthLabels) {
      test('says $label for $seconds seconds', () async {
        expect(await subtitles(lasting(seconds)), ['1 part · $label']);
        expect(await subtitles(lasting(seconds, count: 2)), ['2 parts · $label']);
        // The reverb's tail is covered with the real ffmpeg below.
        expect(await subtitles(wholeFile(seconds)), [label]);
      });
    }

    test('counts only what is really cut from a part running past the end', () async {
      final pr = project(parts: [Segment(id: 'a', start: 29.7, end: 60.4)]);
      expect(await subtitles(pr), ['1 part · 0:30']);
    });

    test('is not drawn for an unchanged copy or a chosen picture', () async {
      expect(await subtitles(project()..useOriginal()), isEmpty);
      expect(ffmpeg.runs, isEmpty);
      final image = p.join(dir.path, 'cover.png');
      await File(image).writeAsString('picture');
      expect(await subtitles(project(), settings: ExportSettings(video: VideoMode.stillImage, imagePath: image)), isEmpty);
      expect(ffmpeg.runs.last, containsAllInOrder(['-i', image]));
    });

    group('with real ffmpeg', skip: _systemFfmpeg.isEmpty ? 'ffmpeg not installed' : null, () {
      /// Exports [seconds] of a tone and checks that the subtitle is
      /// [subtitle] and that both files really last [total] seconds.
      Future<void> check(Project pr, ExportSettings s, {required double seconds, required String subtitle, required double total}) async {
        final real = FfmpegRunner.instance = ProcessFfmpegRunner(ffmpeg: _systemFfmpeg, ffprobe: _systemFfprobe);
        await real.run(['-y', '-f', 'lavfi', '-i', 'sine=frequency=440:duration=$seconds', '-c:a', 'aac', pr.audioPath]);
        String? got;
        final r = await Exporter(
          onStatus: (_) {},
          onProgress: (_) {},
          titleCard: ({required title, subtitle, required outputPath}) {
            got = subtitle;
            return renderTitleCard(title: title, subtitle: subtitle, outputPath: outputPath);
          },
        ).run(pr, s);
        expect(got, subtitle);
        expect(r.duration, closeTo(total, 1e-6));
        expect((await real.probe(r.audioPath)).duration, closeTo(total, 0.1));
        final video = await real.probe(r.videoPath!);
        expect(video.hasAudio, isTrue);
        expect(video.videoHeight, 360);
        expect(video.duration, closeTo(total, 0.6));
        expect(video.videoDuration, closeTo(total, 0.6));
        expect(leftovers(), isEmpty);
      }

      test('two parts of 31.387 seconds together', () async {
        final pr = project(parts: [Segment(id: 'a', start: 1, end: 17), Segment(id: 'b', start: 20, end: 35.387)])
          ..duration = 40;
        await check(pr, ExportSettings(video: VideoMode.stillImage, videoHeight: 360),
            seconds: 40, subtitle: '2 parts · 0:31', total: 31.387);
      });

      test('a whole file with the reverb and its tail', () async {
        await check(wholeFile(22.387), ExportSettings(video: VideoMode.stillImage, videoHeight: 360).forWholeFile(),
            seconds: 22.387, subtitle: '0:31', total: 22.387 + reverbTailSeconds);
      });
    });
  });

  group('a single late part', () {
    final late = [Segment(id: 'a', start: 40, end: 44)];
    MediaInfo sound(double duration, {bool exact = false}) =>
        MediaInfo(duration: duration, hasAudio: true, hasVideo: false, seeksExactly: exact);

    /// Exports and tells, for each render, whether it used a seek point.
    Future<List<bool>> seeks() async {
      ffmpeg.runs.clear();
      await exporter().run(project(parts: late), ExportSettings());
      expect(leftovers(), isEmpty);
      return [for (final r in ffmpeg.runs) r.contains('-ss')];
    }

    test('is read from a seek point only when the file allows it', () async {
      ffmpeg.onProbe = (path) => path == audio ? sound(60, exact: true) : sound(4);
      expect(await seeks(), [true]);
      ffmpeg.onProbe = (path) => path == audio ? sound(60) : sound(4);
      expect(await seeks(), [false]);
      ffmpeg.onProbe = (_) => throw FfmpegException('unreadable');
      expect(await seeks(), [false], reason: 'could not be checked');
    });

    test('is read from the start after all when seeking fails or finds too little', () async {
      ffmpeg.onProbe = (path) => path == audio ? sound(60, exact: true) : sound(1.5);
      expect(await seeks(), [true, false]);
      ffmpeg.onProbe = (path) => path == audio ? sound(60, exact: true) : sound(4);
      ffmpeg.onRun = (args) async {
        if (args.contains('-ss')) throw FfmpegException('seek failed');
      };
      expect(await seeks(), [true, false]);
    });

    test('is not tried again when cancelled', () async {
      ffmpeg.onProbe = (path) => path == audio ? sound(60, exact: true) : sound(4);
      ffmpeg.onRun = (_) async => throw CancelledException();
      await expectLater(exporter().run(project(parts: late), ExportSettings()), throwsA(isA<CancelledException>()));
      expect(ffmpeg.runs, hasLength(1));
      expect(leftovers(), isEmpty);
    });

    test('parts out of order are still read apart, without a probe', () async {
      ffmpeg.onProbe = (_) => fail('nothing to check');
      await exporter().run(
          project(parts: [Segment(id: 'b', start: 50, end: 52), Segment(id: 'a', start: 40, end: 44)]), ExportSettings());
      expect(ffmpeg.runs.single.where((a) => a == '-ss'), hasLength(2));
    });
  });

  group('exports that must not go quietly wrong', () {
    test('exports with the same title finishing together each get their own file', () async {
      const jobs = 4;
      final started = [for (var i = 0; i < jobs; i++) Completer<void>()];
      final go = Completer<void>();
      var n = 0;
      ffmpeg.onRun = (args) async {
        started[n++].complete();
        await go.future;
      };
      final runs = [
        for (var i = 0; i < jobs; i++)
          exporter().run(project(parts: [Segment(id: 'p$i', start: i * 10.0 + 1, end: i * 10.0 + 4)]), ExportSettings(format: AudioFormat.wav)),
      ];
      await Future.wait(started.map((c) => c.future));
      go.complete();
      final results = await Future.wait(runs);
      final names = results.map((r) => p.basename(r.audioPath)).toSet();
      expect(names, {'Al-Mulk.wav', 'Al-Mulk (2).wav', 'Al-Mulk (3).wav', 'Al-Mulk (4).wav'});
      for (var i = 0; i < jobs; i++) {
        // Each file is its own job's render, not another one written over it.
        expect(File(results[i].audioPath).readAsStringSync(), contains('atrim=start=${(i * 10.0 + 1).toStringAsFixed(3)}'));
      }
      expect((await outDir()).listSync().whereType<File>(), hasLength(jobs));
      expect(leftovers(), isEmpty);
    });

    test('a name is never taken over from a file something else made meanwhile', () async {
      final out = await outDir();
      // Already there, made by something other than this app.
      File(p.join(out.path, 'Al-Mulk.wav')).writeAsStringSync('mine');
      final r = await exporter().run(project(), ExportSettings(format: AudioFormat.wav));
      expect(p.basename(r.audioPath), 'Al-Mulk (2).wav');
      expect(File(p.join(out.path, 'Al-Mulk.wav')).readAsStringSync(), 'mine');
    });

    test('undoing a half-saved copy never removes a file something else has put there since', () async {
      final video = p.join(dir.path, 'clip.mp4');
      await File(video).writeAsBytes(List.filled(200000, 7));
      await File(audio).writeAsBytes(List.filled(100000, 3));
      final pr = project(video: video)..useOriginal();
      final out = await outDir();
      final saved = p.join(out.path, 'Al-Mulk (original).m4a');
      final cancel = _HookedCancel();
      var replaced = false;
      cancel.beforeCheck = () {
        // The audio is saved and the video is being copied: now something
        // else writes its own file under the audio's name, and the copy is
        // cancelled.
        if (!replaced && File(saved).existsSync()) {
          replaced = true;
          File(saved).writeAsStringSync("someone else's file");
          cancel.cancelled = true;
        }
      };
      await expectLater(exporter(cancel: cancel).run(pr, ExportSettings()), throwsA(isA<CancelledException>()));
      expect(replaced, isTrue);
      expect(File(saved).readAsStringSync(), "someone else's file");
      expect(out.listSync().map((f) => p.basename(f.path)), ['Al-Mulk (original).m4a'], reason: 'no half-saved video');
      expect(leftovers(), isEmpty);
    });

    test('undoing a half-saved copy does remove what it saved itself', () async {
      final video = p.join(dir.path, 'clip.mp4');
      await File(video).writeAsBytes(List.filled(200000, 7));
      final pr = project(video: video)..useOriginal();
      final cancel = _HookedCancel();
      final out = await outDir();
      cancel.beforeCheck = () {
        if (File(p.join(out.path, 'Al-Mulk (original).m4a')).existsSync()) cancel.cancelled = true;
      };
      await expectLater(exporter(cancel: cancel).run(pr, ExportSettings()), throwsA(isA<CancelledException>()));
      expect(out.listSync(), isEmpty);
    });

    group('the finished video is checked before it is kept', () {
      late String video;
      setUp(() async {
        video = p.join(dir.path, 'video.mp4');
        await File(video).writeAsString('picture');
      });

      Future<ExportIncomplete> failing(ExportSettings s) => exporter()
          .run(project(video: video), s)
          .then<ExportIncomplete>((_) => fail('should fail'), onError: (Object e) => e as ExportIncomplete);

      test('one with no picture keeps the audio and says so', () async {
        ffmpeg.onProbe = (path) => path.endsWith('.mp4') ? const MediaInfo(duration: 6, hasAudio: true, hasVideo: false) : null;
        final e = await failing(ExportSettings(video: VideoMode.original, format: AudioFormat.wav));
        expect('${e.cause}', contains('no picture'));
        expect(File(e.audioPath).existsSync(), isTrue);
        expect((await outDir()).listSync().map((f) => p.basename(f.path)), ['Al-Mulk.wav']);
        expect(leftovers(), isEmpty);
      });

      test('one whose picture stops early keeps the audio and says so', () async {
        ffmpeg.onProbe = (path) => path.endsWith('.mp4')
            ? const MediaInfo(duration: 5.9, hasAudio: true, hasVideo: true, videoDuration: 0.4, videoHeight: 720)
            : null;
        final e = await failing(ExportSettings(video: VideoMode.original, format: AudioFormat.wav));
        expect('${e.cause}', contains('shorter than the sound (0.4 of 5.9 seconds)'));
        expect((await outDir()).listSync().map((f) => p.basename(f.path)), ['Al-Mulk.wav']);
      });

      test('one with no sound keeps the audio and says so', () async {
        ffmpeg.onProbe = (path) => path.endsWith('.mp4') ? const MediaInfo(duration: 6, hasAudio: false, hasVideo: true) : null;
        final e = await failing(ExportSettings(video: VideoMode.stillImage, format: AudioFormat.wav));
        expect('${e.cause}', contains('no sound'));
      });
    });

    test('many parts of footage are made in batches, joined, and leave nothing behind', () async {
      final video = p.join(dir.path, 'video.mp4');
      await File(video).writeAsString('picture');
      final many = [for (var i = 0; i < 20; i++) Segment(id: '$i', start: 50 - i * 2.0, end: 50.5 - i * 2.0)];
      String? list;
      ffmpeg.onRun = (args) async {
        final at = args.indexOf('concat');
        if (at > 0) list = File(args[args.indexOf('-i', at)+1]).readAsStringSync();
      };
      final r = await exporter().run(project(video: video, parts: many), ExportSettings(video: VideoMode.original, format: AudioFormat.wav));
      final batches = (20 / footageBatchParts).ceil();
      // The sound once, each batch, then the join.
      expect(ffmpeg.runs, hasLength(1 + batches + 1));
      for (final batch in ffmpeg.runs.sublist(1, 1 + batches)) {
        expect(batch, containsAllInOrder(['-map', '[vout]', '-an']));
        expect(batch.where((a) => a == '-i').length, lessThanOrEqualTo(footageBatchParts));
        expect(p.basename(batch.last), startsWith('.picture-'));
      }
      final join = ffmpeg.runs.last;
      expect(join, containsAllInOrder(['-f', 'concat', '-safe', '0']));
      expect(join, containsAllInOrder(['-i', r.audioPath, '-map', '0:v:0', '-map', '1:a:0', '-c:v', 'copy']));
      expect(list, isNotNull);
      expect('file '.allMatches(list!).length, batches);
      expect(p.basename(r.videoPath!), 'Al-Mulk.mp4');
      expect(leftovers(), isEmpty);
    });

    test('parts are checked as they will really be cut', () async {
      final video = p.join(dir.path, 'video.mp4');
      await File(video).writeAsString('picture');
      Project at(List<double> r) => project(video: video, parts: [Segment(id: 'x', start: r[0], end: r[1])])..duration = 10;
      await expectLater(exporter().run(at([9.99, 10.30]), ExportSettings(video: VideoMode.original)),
          throwsA(isA<FfmpegException>().having((e) => e.message, 'message', contains('very end of the source'))));
      await expectLater(exporter().run(at([9.99, 10.30]), ExportSettings()),
          throwsA(isA<FfmpegException>().having((e) => e.message, 'message', contains('shorter than 0.2s once'))));
      expect(ffmpeg.runs, isEmpty);
      final ok = await exporter().run(at([1.0, 1.2]), ExportSettings(video: VideoMode.original, format: AudioFormat.wav));
      expect(ok.videoPath, isNotNull, reason: 'a 0.2 s part is long enough');
    });
  });

  group('footage saved at a lower quality than asked for', () {
    late Project pr;
    late String old;
    late _Footage youtube;
    // Heights of the footage files, by name.
    late Map<String, int> heights;

    setUp(() async {
      pr = project(sourceUrl: 'https://youtu.be/BaW_jenozKc');
      final folder = await ProjectStore.instance.createDir(pr.id);
      old = p.join(folder.path, 'video.mp4');
      await File(old).writeAsString('480p footage');
      pr
        ..videoPath = old
        ..videoRequestedHeight = 480;
      await ProjectStore.instance.save(pr);
      youtube = _Footage();
      heights = {old: 480};
      String? source;
      ffmpeg.onRun = (args) async {
        final v = args.indexOf('-noaccurate_seek');
        if (v >= 0) source = args[v + 4];
      };
      ffmpeg.onProbe = (path) {
        final name = p.basename(path);
        // The finished video: as sharp as the footage it was cut from.
        if (name.startsWith('.staging-') && name.endsWith('.mp4')) {
          return MediaInfo(duration: 6, hasAudio: true, hasVideo: true, videoDuration: 6, videoHeight: heights[source]);
        }
        final h = heights[path] ?? (path.contains('.sharper-') ? heights['download'] : null);
        return h == null ? null : MediaInfo(duration: 60, hasAudio: true, hasVideo: true, videoDuration: 60, videoHeight: h);
      };
    });

    Future<ExportResult> export1080() => exporter(downloader: youtube)
        .run(pr, ExportSettings(video: VideoMode.original, videoHeight: 1080, format: AudioFormat.wav));

    test('a sharper copy is fetched, checked and used, and the old one goes', () async {
      heights['download'] = 1080;
      final r = await export1080();
      expect(ffmpeg.runs.first.join(' '), isNot(contains('video')), reason: 'the sound comes from the audio file');
      expect(youtube.heights, [1080]);
      expect(pr.videoPath, isNot(old));
      expect(p.basename(pr.videoPath!), startsWith('video-1080p-'));
      expect(p.dirname(pr.videoPath!), p.dirname(old));
      expect(File(pr.videoPath!).readAsStringSync(), 'footage 1');
      expect(File(old).existsSync(), isFalse);
      expect([pr.videoHeight, pr.videoRequestedHeight], [1080, 1080]);
      expect(ffmpeg.runs.last, containsAllInOrder(['-i', pr.videoPath!]));
      expect(r.notice, isNull);
      final saved = jsonDecode(File(p.join(p.dirname(old), 'project.json')).readAsStringSync()) as Map;
      expect([saved['videoPath'], saved['videoHeight'], saved['videoRequestedHeight']], [pr.videoPath, 1080, 1080]);
      expect(Directory(p.dirname(old)).listSync().where((e) => p.basename(e.path).startsWith('.sharper-')), isEmpty);
    });

    test('when YouTube has nothing sharper the saved copy is kept, the export says so, and it is not asked again', () async {
      heights['download'] = 480;
      final r = await export1080();
      expect(youtube.heights, [1080]);
      expect(pr.videoPath, old);
      expect(File(old).readAsStringSync(), '480p footage');
      expect(pr.videoRequestedHeight, 1080);
      expect(ffmpeg.runs.last, containsAllInOrder(['-i', old]));
      expect(r.videoHeight, 480);
      expect(r.notice, contains('480p'));
      await export1080();
      expect(youtube.calls, 1, reason: 'already asked for 1080p');
    });

    test('if the sharper copy cannot be fetched the saved one is used, and it is tried again next time', () async {
      youtube.failWith = DownloadException('YouTube is limiting this connection.');
      final r = await export1080();
      expect(pr.videoPath, old);
      expect(File(old).existsSync(), isTrue);
      expect(r.videoPath, isNotNull);
      expect(r.notice, allOf(contains('could not be downloaded'), contains('480p')));
      expect(pr.videoRequestedHeight, 480);
      youtube.failWith = null;
      heights['download'] = 1080;
      await export1080();
      expect(youtube.calls, 2);
      expect(pr.videoHeight, 1080);
    });

    test('a local video is never replaced', () async {
      pr.sourceUrl = null;
      final r = await export1080();
      expect(youtube.calls, 0);
      expect(pr.videoPath, old);
      expect(r.notice, contains('480p'));
    });

    test('changes made to the project meanwhile are kept, and not mixed into the export', () async {
      heights['download'] = 1080;
      final probe = ffmpeg.onProbe!;
      ffmpeg.onProbe = (path) {
        if (path.contains('.sharper-')) {
          pr
            ..title = 'Renamed'
            ..duration = 11
            ..segments.removeLast();
        }
        return probe(path);
      };
      final r = await export1080();
      expect(p.basename(r.videoPath!), 'Al-Mulk.mp4');
      expect(r.duration, closeTo(5.86, 0.05), reason: 'both parts, uncut');
      // The sharper footage is remembered with the project as it is now.
      final saved = jsonDecode(File(p.join(p.dirname(old), 'project.json')).readAsStringSync()) as Map;
      expect([saved['videoPath'], saved['videoHeight'], saved['videoRequestedHeight']], [pr.videoPath, 1080, 1080]);
      expect(pr.videoPath, isNot(old));
      expect([saved['title'], saved['duration'], saved['segments']], ['Renamed', 11, hasLength(1)]);
    });

    test('a quality already asked for is not asked for again', () async {
      pr.videoRequestedHeight = 1080;
      final r = await export1080();
      expect(youtube.calls, 0);
      expect(r.notice, contains('480p'), reason: 'the export still says what it got');
    });
  });

  group('upload description', () {
    // 30 s, 45.2 s and 62 s long.
    final parts = [
      Segment(id: 'a', start: 100, end: 130, label: 'Al-Fatiha'),
      Segment(id: 'b', start: 300.4, end: 345.6),
      Segment(id: 'c', start: 1000, end: 1062),
    ];
    List<Segment> lengths(List<double> l) {
      var at = 0.0;
      return [
        for (var i = 0; i < l.length; i++) Segment(id: '$i', start: at += 100, end: at + l[i]),
      ];
    }

    test('chapters follow the finished file, after gaps and crossfades', () {
      expect(chapterLines(parts, ExportSettings()), ['0:00 Al-Fatiha', '0:30 Part 2', '1:15 Part 3']);
      expect(chapterLines(parts, ExportSettings(join: JoinMode.gap, joinSeconds: 2)),
          ['0:00 Al-Fatiha', '0:32 Part 2', '1:19 Part 3']);
      expect(chapterLines(parts, ExportSettings(join: JoinMode.crossfade, joinSeconds: 1)),
          ['0:00 Al-Fatiha', '0:29 Part 2', '1:13 Part 3']);
      final hour = [Segment(id: 'x', start: 0, end: 3700), Segment(id: 'y', start: 4000, end: 4010), Segment(id: 'z', start: 5000, end: 5100)];
      expect(chapterLines(hour, ExportSettings()), ['0:00 Part 1', '1:01:40 Part 2', '1:01:50 Part 3']);
    });

    test("follow YouTube's rules: at least three, each at least ten seconds, in rising whole seconds", () {
      // Fewer than three: YouTube would ignore them, so there are none.
      expect(chapterLines(lengths([30, 30]), ExportSettings()), isEmpty);
      // What used to come out (0:00, 0:09, 0:13) breaks the ten-second rule.
      final old = [Segment(id: 'a', start: 100, end: 110), Segment(id: 'b', start: 300.4, end: 305.6), Segment(id: 'c', start: 1000, end: 1062)];
      expect(chapterLines(old, ExportSettings(join: JoinMode.crossfade, joinSeconds: 1)), isEmpty);
      // A part starting under ten seconds after the chapter before joins it.
      expect(chapterLines(lengths([30, 5, 40, 30]), ExportSettings()), ['0:00 Part 1', '0:30 Part 2', '1:15 Part 4']);
      // The same whole second twice is never two chapters.
      expect(chapterLines(lengths([10.2, 0.7, 30, 30]), ExportSettings()), ['0:00 Part 1', '0:10 Part 2', '0:40 Part 4']);
      // A final chapter under ten seconds joins the one before...
      expect(chapterLines(lengths([30, 30, 30, 5]), ExportSettings()), ['0:00 Part 1', '0:30 Part 2', '1:00 Part 3']);
      expect(chapterLines(lengths([30, 30, 5]), ExportSettings()), isEmpty, reason: 'then only two are left');
      // ...but the reverb tail counts towards it.
      expect(chapterLines(lengths([30, 30, 5]), ExportSettings(masjidReverb: true)), ['0:00 Part 1', '0:30 Part 2', '1:00 Part 3']);
      for (final join in JoinMode.values) {
        final lines = chapterLines(lengths([12, 3, 9.5, 11, 0.6, 14, 30, 2]), ExportSettings(join: join, joinSeconds: 0.8));
        final times = [for (final l in lines) parseTime(l.split(' ').first)!];
        expect(times.first, 0, reason: join.name);
        for (var i = 1; i < times.length; i++) {
          expect(times[i] - times[i - 1], greaterThanOrEqualTo(10), reason: '${join.name}: $lines');
        }
        expect(lines.length, anyOf(0, greaterThanOrEqualTo(3)), reason: join.name);
      }
    });

    test('are worked out on the timeline the export really cuts', () {
      // The second part runs 0.45 s past the end of a 50 s source and is cut
      // there, so the third starts at 39.6 s, not 40.05 s.
      final cut = [Segment(id: 'a', start: 0, end: 19.6), Segment(id: 'b', start: 30, end: 50.45), Segment(id: 'c', start: 0, end: 30)];
      expect(chapterLines(cut, ExportSettings()), ['0:00 Part 1', '0:19 Part 2', '0:40 Part 3']);
      expect(chapterLines(cut, ExportSettings(), sourceDuration: 50), ['0:00 Part 1', '0:19 Part 2', '0:39 Part 3']);
      final d = uploadDescription(Project(id: 'p', title: 't', audioPath: 'a', duration: 50, segments: cut), ExportSettings());
      expect(d, contains('0:39 Part 3'));
    });

    test('is chapters, not times in the source', () {
      final d = uploadDescription(Project(id: 'p', title: 't', audioPath: 'a', segments: parts, sourceUrl: 'https://youtu.be/x'),
          ExportSettings(join: JoinMode.gap, joinSeconds: 2));
      expect(d, contains('Source: https://youtu.be/x'));
      expect(d, contains('Chapters:\n0:00 Al-Fatiha\n0:32 Part 2\n1:19 Part 3'));
      expect(d, isNot(contains('1:40')), reason: 'where part 1 was in the source');
      expect(uploadDescription(Project(id: 'p', title: 't', audioPath: 'a')..useOriginal(), ExportSettings()), isNot(contains('Chapters')));
      expect(uploadDescription(Project(id: 'p', title: 't', audioPath: 'a', segments: lengths([30, 30])), ExportSettings()),
          allOf(isNot(contains('Chapters')), contains('Stitched with Quran Clipper')));
    });
  });

  group('upload', () {
    test('media type comes from the file', () {
      expect(mimeTypeFor('/x/a.mp4'), 'video/mp4');
      expect(mimeTypeFor('/x/a.MKV'), 'video/x-matroska');
      expect(mimeTypeFor('/x/a.webm'), 'video/webm');
      expect(mimeTypeFor('/x/a.mov'), 'video/quicktime');
      expect(mimeTypeFor('/x/a.opus'), 'audio/ogg');
      expect(mimeTypeFor('/x/a.AVI'), 'video/x-msvideo');
      expect(mimeTypeFor('/x/a.wmv'), 'video/x-ms-wmv');
      expect(mimeTypeFor('/x/a.3gp'), 'video/3gpp');
      expect(mimeTypeFor('/x/a.ts'), 'video/mp2t');
      expect(mimeTypeFor('/x/a.m2ts'), 'video/mp2t');
      expect(mimeTypeFor('/x/a.flv'), 'video/x-flv');
      expect(mimeTypeFor('/x/a.m4v'), 'video/mp4');
      expect(mimeTypeFor('/x/a'), 'application/octet-stream');
    });

    test('titles lose angle brackets and stay within 100 characters', () {
      expect(youtubeTitle('Surah <Al-Mulk>'), 'Surah Al-Mulk');
      expect(youtubeTitle('  <>  '), 'Recitation');
      expect(youtubeTitle('🕌' * 120).runes.length, 100);
    });

    test('only a rejected sign-in signs out, never a passing server error', () {
      expect(isSignInRejected(AccessDeniedException('denied')), isTrue);
      expect(isSignInRejected(ServerRequestFailedException('x', statusCode: 401, responseContent: null)), isTrue);
      expect(isSignInRejected(ServerRequestFailedException('x', statusCode: 400, responseContent: {'error': 'invalid_grant'})), isTrue);
      expect(isSignInRejected(ServerRequestFailedException('x', statusCode: 503, responseContent: 'busy')), isFalse);
      expect(isSignInRejected(ServerRequestFailedException('x', statusCode: 500, responseContent: null)), isFalse);
      expect(isSignInRejected(yt.DetailedApiRequestError(401, 'expired')), isTrue);
      expect(isSignInRejected(yt.DetailedApiRequestError(500, 'backend')), isFalse);
      expect(isSignInRejected(const SocketException('offline')), isFalse);
    });

    test('Opus never offers more than libopus can do', () {
      expect(bitrateChoices(AudioFormat.opus), isNot(contains(320)));
      expect(bitrateChoices(AudioFormat.opus).last, maxOpusKbps);
      expect(bitrateChoices(AudioFormat.mp3), contains(320));
    });
  });

  group('export screen', () {
    Future<void> show(WidgetTester t, Project pr) async {
      t.view.physicalSize = const Size(1000, 3200);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(home: ExportScreen(project: pr)));
      await t.pump();
    }

    testWidgets('switching from a long gap to a crossfade keeps the fade within 3 seconds', (t) async {
      SettingsStore.instance.exportDefaults = ExportSettings(join: JoinMode.gap, joinSeconds: 4.5);
      await show(t, project());
      expect(find.text('Gap: 4.5s'), findsOneWidget);
      await t.tap(find.text('Crossfade'));
      await t.pump();
      expect(find.text('Fade: 3.0s'), findsOneWidget);
    });

    testWidgets('Opus at 320 kbps from older defaults shows 256', (t) async {
      SettingsStore.instance.exportDefaults = ExportSettings(format: AudioFormat.opus, bitrateKbps: 320);
      await show(t, project());
      expect(find.text('256 kbps'), findsOneWidget);
      await t.tap(find.text('MP3'));
      await t.pump();
      expect(find.text('256 kbps'), findsOneWidget, reason: 'the chosen value stays');
    });

    for (final (seconds, label) in _lengthLabels) {
      testWidgets('says $label for $seconds seconds, like the title card', (t) async {
        await show(t, lasting(seconds));
        expect(find.text('1 part → $label long'), findsOneWidget);
        await t.pumpWidget(const SizedBox());
        await show(t, lasting(seconds, count: 2));
        expect(find.text('2 parts → $label long'), findsOneWidget);
        await t.pumpWidget(const SizedBox());
        // This screen always adds the reverb, and so its tail.
        await show(t, wholeFile(seconds - reverbTailSeconds));
        expect(find.text('Whole file → $label long'), findsOneWidget);
      });
    }

    testWidgets('counts only what is really cut from a part running past the end', (t) async {
      await show(t, project(parts: [Segment(id: 'a', start: 29.7, end: 60.4)]));
      expect(find.text('1 part → 0:30 long'), findsOneWidget);
    });

    testWidgets('an unchanged copy with no known length does not claim 0:00', (t) async {
      await show(t, Project(id: 'orig', title: 'Recording', audioPath: audio)..useOriginal());
      expect(find.text('Original recording'), findsOneWidget);
      expect(find.textContaining('0:00'), findsNothing);
    });

    group('copying the description of a finished video', () {
      const copy = 'Copy YouTube description';
      const copiedNotice = 'Description copied. You can paste it into YouTube Studio.';

      /// Everything put on the clipboard, or tried while [refuse] is set.
      late List<String> clipboard;
      Object? refuse;

      /// Keeps the clipboard from answering until it's completed.
      Completer<void>? hold;

      setUp(() {
        clipboard = [];
        refuse = null;
        hold = null;
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method != 'Clipboard.setData') return null;
          await hold?.future;
          if (refuse case final e?) throw e;
          clipboard.add((call.arguments as Map)['text'] as String);
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      });

      /// 62 s, 30 s and 45 s long, the first taken from last in the source.
      List<Segment> reordered() => [
            Segment(id: 'c', start: 1000, end: 1062, label: 'An-Nas'),
            Segment(id: 'a', start: 100, end: 130, label: ' Al-Fatiha '),
            Segment(id: 'b', start: 300, end: 345),
          ];

      Project clips({List<Segment>? parts, String? sourceUrl = 'https://youtu.be/BaW_jenozKc', String? video}) => Project(
            id: newId(),
            title: 'Private working title',
            audioPath: audio,
            videoPath: video ?? audio,
            videoHeight: 1080,
            sourceUrl: sourceUrl,
            duration: 3600,
            segments: parts ?? reordered(),
          );

      /// Presses [button] and waits until the export says [outcome]. It works
      /// on real files and queues for its names behind other exports, so it
      /// starts outside the test's own time. [meanwhile] happens as soon as it
      /// has started, before it has read any file.
      Future<void> export(WidgetTester t, String button, {String outcome = 'took ', void Function()? meanwhile}) async {
        final press = t
            .widget<ButtonStyleButton>(
                find.ancestor(of: find.text(button), matching: find.bySubtype<ButtonStyleButton>()))
            .onPressed!;
        await t.runAsync(() async {
          press();
          meanwhile?.call();
        });
        await t.pump();
        for (var i = 0; i < 300 && find.textContaining(outcome).evaluate().isEmpty; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await t.pump();
        }
        await t.pumpAndSettle();
        expect(find.textContaining(outcome), findsOneWidget);
      }

      /// How each ffmpeg run since the first [skip] cut and joined the parts.
      List<String> graphs({int skip = 0}) => [
            for (final a in ffmpeg.runs.skip(skip))
              if (a.contains('-filter_complex')) a[a.indexOf('-filter_complex') + 1],
          ];

      List<String> exported() => [
            for (final f in Directory(p.join(dir.path, 'Downloads')).listSync(recursive: true).whereType<File>()) f.path,
          ];

      /// Presses Copy, and checks that copying is all it did.
      Future<void> pressCopy(WidgetTester t) async {
        expect(YouTubeService.instance.isConfigured, isFalse);
        final renders = ffmpeg.runs.length;
        final files = exported();
        expect(files, isNotEmpty);
        await t.tap(find.text(copy));
        await t.pumpAndSettle();
        expect(ffmpeg.runs, hasLength(renders));
        expect(exported(), files);
        expect(find.text('Upload to YouTube'), findsNothing);
        expect(find.textContaining('took '), findsOneWidget, reason: 'the result stays');
      }

      testWidgets('gives the parts, gaps and source it was exported with, whatever is changed afterwards', (t) async {
        SettingsStore.instance.exportDefaults =
            ExportSettings(join: JoinMode.gap, joinSeconds: 2, video: VideoMode.original);
        final pr = clips();
        await show(t, pr);
        expect(find.text(copy), findsNothing, reason: 'nothing is finished yet');
        await export(t, 'Export MP3 + video');

        await t.tap(find.text('Hard cut'));
        await t.tap(find.text('Masjid reverb'));
        await t.tap(find.text('Even out the volume'));
        await t.tap(find.text('Audio only'));
        await t.pumpAndSettle();
        expect(find.text('Export MP3'), findsOneWidget);
        pr
          ..title = 'Another title'
          ..sourceUrl = 'https://youtu.be/another'
          ..duration = 50
          ..segments.first.label = 'Renamed'
          ..segments.removeLast();

        await pressCopy(t);
        expect(clipboard, [
          'Source: https://youtu.be/BaW_jenozKc\n'
              '\n'
              'Chapters:\n'
              '0:00 An-Nas\n'
              '1:04 Al-Fatiha\n'
              '1:36 Part 3\n'
              '\n'
              'Stitched with Quran Clipper.\n',
        ]);
        expect(find.text(copiedNotice), findsOneWidget);
      });

      testWidgets('is of what was rendered, even if the project changes during the export', (t) async {
        SettingsStore.instance.exportDefaults =
            ExportSettings(join: JoinMode.gap, joinSeconds: 2, video: VideoMode.original);
        final pr = clips();
        await show(t, pr);
        await export(t, 'Export MP3 + video');
        await pressCopy(t);
        final undisturbed = graphs();
        expect(undisturbed, isNotEmpty);
        expect(find.textContaining('Done: 2:21 long'), findsOneWidget);

        final before = ffmpeg.runs.length;
        await export(t, 'Export MP3 + video', meanwhile: () {
          pr
            // The player finds the recording is shorter, which would cut the
            // first part from 62 to 30 seconds...
            ..duration = 1030
            // ...and the parts are edited.
            ..segments[1].label = 'Renamed'
            ..segments[1].end = 105
            ..segments.removeLast();
        });
        await pressCopy(t);
        expect(graphs(skip: before), undisturbed);
        expect(find.textContaining('Done: 2:21 long'), findsOneWidget);
        expect(clipboard.last, contains('Chapters:\n0:00 An-Nas\n1:04 Al-Fatiha\n1:36 Part 3\n'));
        expect(clipboard.last, clipboard.first);
        expect([pr.duration, pr.segments.length], [1030, 2], reason: 'the changes themselves are kept');
      });

      testWidgets('follows crossfades, and the latest export rather than an earlier one', (t) async {
        SettingsStore.instance.exportDefaults =
            ExportSettings(join: JoinMode.crossfade, joinSeconds: 1, video: VideoMode.original);
        await show(t, clips(sourceUrl: null));
        await export(t, 'Export MP3 + video');
        await pressCopy(t);
        expect(clipboard.single, 'Chapters:\n0:00 An-Nas\n1:01 Al-Fatiha\n1:30 Part 3\n\nStitched with Quran Clipper.\n');

        await t.tap(find.text('Hard cut'));
        await t.pump();
        await export(t, 'Export MP3 + video');
        await pressCopy(t);
        expect(clipboard.last, 'Chapters:\n0:00 An-Nas\n1:02 Al-Fatiha\n1:32 Part 3\n\nStitched with Quran Clipper.\n');
      });

      testWidgets('invents no chapters when too few are long enough', (t) async {
        SettingsStore.instance.exportDefaults = ExportSettings(video: VideoMode.original);
        await show(t, clips(parts: [
          Segment(id: 'a', start: 100, end: 130, label: 'Al-Fatiha'),
          Segment(id: 'b', start: 200, end: 204, label: 'Short'),
          Segment(id: 'c', start: 300, end: 345, label: 'An-Nas'),
        ]));
        await export(t, 'Export MP3 + video');
        await pressCopy(t);
        expect(clipboard.single, 'Source: https://youtu.be/BaW_jenozKc\n\nStitched with Quran Clipper.\n');
      });

      testWidgets('credits the reverb on a whole file', (t) async {
        // Long enough for the echo to ring out after the hour of sound.
        ffmpeg.onProbe = (_) =>
            const MediaInfo(duration: 3609, hasAudio: true, hasVideo: true, videoDuration: 3609, videoHeight: 1080);
        SettingsStore.instance.exportDefaults = ExportSettings(video: VideoMode.original);
        await show(t, clips()..useWholeFile());
        await export(t, 'Export MP3 + video');
        await pressCopy(t);
        expect(clipboard.single, 'Source: https://youtu.be/BaW_jenozKc\n\nMasjid reverb added with Quran Clipper.\n');
      });

      testWidgets('credits only the source of an unchanged video', (t) async {
        await show(t, clips()..useOriginal());
        await export(t, 'Save unchanged copy');
        await pressCopy(t);
        expect(clipboard.single.trim(), 'Source: https://youtu.be/BaW_jenozKc');
        expect(ffmpeg.runs, isEmpty);
      });

      testWidgets('credits the source of an unchanged YouTube import, whose silent video still cannot be uploaded', (t) async {
        final video = File(p.join(dir.path, 'video.mp4'))..writeAsStringSync('picture');
        await show(t, clips(video: video.path)..useOriginal());
        await export(t, 'Save unchanged copy');
        expect(find.text('Private working title (original).m4a'), findsOneWidget);
        expect(find.text('Private working title (original video).mp4'), findsOneWidget);
        expect(find.text('Upload video to YouTube'), findsNothing);
        await pressCopy(t);
        expect(clipboard.single.trim(), 'Source: https://youtu.be/BaW_jenozKc');
      });

      testWidgets('says so when an unchanged video has nothing to copy', (t) async {
        await show(t, clips(sourceUrl: null)..useOriginal());
        await export(t, 'Save unchanged copy');
        expect(find.text(copy), findsNothing);
        expect(find.textContaining('There is no YouTube description to copy'), findsOneWidget);
        expect(find.text('Upload video to YouTube'), findsOneWidget);
      });

      testWidgets('is not offered for sound alone', (t) async {
        SettingsStore.instance.exportDefaults = ExportSettings();
        await show(t, clips());
        await export(t, 'Export MP3');
        expect(find.text(copy), findsNothing);
        expect(find.textContaining('YouTube description'), findsNothing);
      });

      testWidgets('goes when the next export is only sound', (t) async {
        SettingsStore.instance.exportDefaults = ExportSettings(video: VideoMode.original);
        await show(t, clips());
        await export(t, 'Export MP3 + video');
        expect(find.text(copy), findsOneWidget);
        await t.tap(find.text('Audio only'));
        await t.pump();
        await export(t, 'Export MP3');
        expect(find.text(copy), findsNothing);
        expect(find.textContaining('YouTube description'), findsNothing);
      });

      testWidgets('goes when the next export saves the sound but fails to make the video', (t) async {
        SettingsStore.instance.exportDefaults = ExportSettings(video: VideoMode.original);
        await show(t, clips());
        await export(t, 'Export MP3 + video');
        expect(find.text(copy), findsOneWidget);
        ffmpeg.onProbe = (_) => const MediaInfo(duration: 3600, hasAudio: true, hasVideo: false);
        await export(t, 'Export MP3 + video', outcome: 'The audio was saved, but the video could not be made');
        expect(find.text('Private working title (2).mp3'), findsOneWidget);
        expect(find.text(copy), findsNothing);
        expect(find.textContaining('YouTube description'), findsNothing);
      });

      testWidgets('is still there after giving up on the upload for want of an account', (t) async {
        SettingsStore.instance.exportDefaults = ExportSettings();
        await show(t, clips());
        await export(t, 'Export and upload to YouTube');
        expect(find.textContaining('the app needs your own Google API client'), findsOneWidget);
        await t.tap(find.byTooltip('Close'));
        await t.pumpAndSettle();
        await pressCopy(t);
        expect(clipboard.single, contains('Chapters:\n0:00 An-Nas\n1:02 Al-Fatiha\n1:32 Part 3\n'));
      });

      testWidgets('a clipboard that fails is reported, and trying again works', (t) async {
        SettingsStore.instance.exportDefaults = ExportSettings(video: VideoMode.original);
        await show(t, clips());
        await export(t, 'Export MP3 + video');

        refuse = PlatformException(code: 'Clipboard error', message: 'Unable to open clipboard');
        await pressCopy(t);
        expect(clipboard, isEmpty);
        expect(find.text('Could not copy the description, please try again: Unable to open clipboard'), findsOneWidget);
        expect(find.text(copiedNotice), findsNothing);

        // While that is still on screen: what happened now replaces it.
        refuse = null;
        await pressCopy(t);
        expect(clipboard, hasLength(1));
        expect(find.text(copiedNotice), findsOneWidget);
        expect(find.textContaining('Could not copy'), findsNothing);
      });

      testWidgets('says nothing once the export screen has been left', (t) async {
        t.view.physicalSize = const Size(1000, 3200);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        SettingsStore.instance.exportDefaults = ExportSettings(video: VideoMode.original);
        await t.pumpWidget(const MaterialApp(home: Scaffold(body: Text('Editor'))));
        final navigator = t.state<NavigatorState>(find.byType(Navigator));
        for (final fails in [false, true]) {
          final answer = hold = Completer<void>();
          refuse = fails ? PlatformException(code: 'Clipboard error') : null;
          unawaited(navigator.push(MaterialPageRoute<void>(builder: (_) => ExportScreen(project: clips()))));
          await t.pumpAndSettle();
          await export(t, 'Export MP3 + video');
          await t.tap(find.text(copy));
          await t.pump();
          navigator.pop();
          await t.pumpAndSettle();
          expect(find.text('Editor'), findsOneWidget);
          answer.complete();
          await t.pumpAndSettle();
          expect(find.byType(SnackBar), findsNothing);
          expect(t.takeException(), isNull);
        }
      });
    });
  });
}
