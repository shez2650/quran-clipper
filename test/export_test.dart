import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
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
import 'package:quran_clipper/platform/ffmpeg_runner.dart';
import 'package:quran_clipper/services/downloader.dart';
import 'package:quran_clipper/services/exporter.dart';
import 'package:quran_clipper/services/storage.dart';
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
class _FakeFfmpeg extends FfmpegRunner {
  final runs = <List<String>>[];
  final scripts = <String>[];
  Future<void> Function(List<String> args)? onRun;

  @override
  Future<void> run(List<String> args, {void Function(double seconds)? onProgress, CancelHandle? cancel}) async {
    runs.add(args);
    final script = args.indexOf(filterScriptOption);
    if (script >= 0) scripts.add(File(args[script + 1]).readAsStringSync());
    await onRun?.call(args);
    await File(args.last).writeAsString('rendered ${runs.length}');
    onProgress?.call(1);
  }

  @override
  Future<MediaInfo> probe(String path) async => const MediaInfo(duration: 60, hasAudio: true, hasVideo: true);
}

class _Footage extends YouTubeDownloader {
  int calls = 0;
  @override
  Future<String> downloadVideo(String id, Directory dir,
      {int maxHeight = 1080, void Function(double fraction)? onProgress, CancelHandle? cancel}) async {
    calls++;
    final f = File(p.join(dir.path, 'video.mp4'));
    await f.writeAsString('footage');
    return f.path;
  }
}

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
      .where((n) => n.startsWith('.staging-') || n.startsWith('.master-') || n.startsWith('.filter-') || n.startsWith('.title-'))
      .toList();

  Exporter exporter({CancelHandle? cancel, YouTubeDownloader? downloader}) =>
      Exporter(onStatus: (_) {}, onProgress: (_) {}, cancel: cancel, downloader: downloader);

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

    test('an unchanged copy of a missing recording says so', () async {
      final pr = project()..useOriginal();
      await File(audio).delete();
      await expectLater(exporter().run(pr, ExportSettings()), throwsA(isA<FileSystemException>()));
    });
  });

  group('upload description', () {
    final parts = [
      Segment(id: 'a', start: 100, end: 110, label: 'Al-Fatiha'),
      Segment(id: 'b', start: 300.4, end: 305.6),
      Segment(id: 'c', start: 1000, end: 1062),
    ];

    test('chapters follow the finished file, after gaps and crossfades', () {
      expect(chapterLines(parts, ExportSettings()), ['0:00 Al-Fatiha', '0:10 Part 2', '0:15 Part 3']);
      expect(chapterLines(parts, ExportSettings(join: JoinMode.gap, joinSeconds: 2)),
          ['0:00 Al-Fatiha', '0:12 Part 2', '0:19 Part 3']);
      expect(chapterLines(parts, ExportSettings(join: JoinMode.crossfade, joinSeconds: 1)),
          ['0:00 Al-Fatiha', '0:09 Part 2', '0:13 Part 3']);
      final hour = [Segment(id: 'x', start: 0, end: 3700), Segment(id: 'y', start: 4000, end: 4010)];
      expect(chapterLines(hour, ExportSettings()), ['0:00 Part 1', '1:01:40 Part 2']);
    });

    test('is chapters, not times in the source', () {
      final d = uploadDescription(Project(id: 'p', title: 't', audioPath: 'a', segments: parts, sourceUrl: 'https://youtu.be/x'),
          ExportSettings(join: JoinMode.gap, joinSeconds: 2));
      expect(d, contains('Source: https://youtu.be/x'));
      expect(d, contains('Chapters:\n0:00 Al-Fatiha\n0:12 Part 2\n0:19 Part 3'));
      expect(d, isNot(contains('1:40')), reason: 'where part 1 was in the source');
      expect(uploadDescription(Project(id: 'p', title: 't', audioPath: 'a')..useOriginal(), ExportSettings()), isNot(contains('Chapters')));
    });
  });

  group('upload', () {
    test('media type comes from the file', () {
      expect(mimeTypeFor('/x/a.mp4'), 'video/mp4');
      expect(mimeTypeFor('/x/a.MKV'), 'video/x-matroska');
      expect(mimeTypeFor('/x/a.webm'), 'video/webm');
      expect(mimeTypeFor('/x/a.mov'), 'video/quicktime');
      expect(mimeTypeFor('/x/a.opus'), 'audio/ogg');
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

    testWidgets('an unchanged copy with no known length does not claim 0:00', (t) async {
      await show(t, Project(id: 'orig', title: 'Recording', audioPath: audio)..useOriginal());
      expect(find.text('Original recording'), findsOneWidget);
      expect(find.textContaining('0:00'), findsNothing);
    });
  });
}
