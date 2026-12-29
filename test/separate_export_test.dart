import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/core/render.dart';
import 'package:quran_clipper/platform/ffmpeg_runner.dart';
import 'package:quran_clipper/platform/file_save.dart';
import 'package:quran_clipper/services/exporter.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:quran_clipper/services/tracks.dart';
import 'package:quran_clipper/ui/export_screen.dart';
import 'package:quran_clipper/ui/reverb_preview.dart';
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

/// Stands in for ffmpeg: writes what it was asked into the output, and
/// remembers how many ran at once.
class _FakeFfmpeg extends FfmpegRunner {
  final runs = <List<String>>[];
  var _now = 0;
  var most = 0;
  Future<void> Function(List<String> args, CancelHandle? cancel)? onRun;

  @override
  Future<void> run(List<String> args, {void Function(double seconds)? onProgress, CancelHandle? cancel}) async {
    runs.add(args);
    most = max(most, ++_now);
    try {
      await File(args.last).writeAsString('partial');
      onProgress?.call(0.5);
      await onRun?.call(args, cancel);
      await File(args.last).writeAsString('rendered: ${args.join(' ')}');
    } finally {
      _now--;
    }
  }

  @override
  Future<MediaInfo> probe(String path) async => const MediaInfo(duration: 3600, hasAudio: true, hasVideo: false);
}

/// The system ffmpeg, when installed (see render_test.dart).
final _ffmpeg = ['/opt/homebrew/bin/ffmpeg', '/usr/local/bin/ffmpeg', '/usr/bin/ffmpeg']
    .firstWhere((p) => File(p).existsSync(), orElse: () => '');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late String audio;
  late FfmpegRunner previous;

  Future<void> useFolder(String name) async {
    dir = await Directory.systemTemp.createTemp(name);
    PathProviderPlatform.instance = _Paths(dir.path);
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    await ProjectStore.init();
    previous = FfmpegRunner.instance;
  }

  Future<void> cleanUp() async {
    FfmpegRunner.instance = previous;
    await dir.delete(recursive: true);
  }

  Directory outDir() => Directory(p.join(dir.path, 'Downloads', 'Quran Clipper'));
  List<String> names(String folder) => Directory(folder).listSync().map((e) => p.basename(e.path)).toList()..sort();

  /// Work files left anywhere under the test folder.
  List<String> leftovers() => dir
      .listSync(recursive: true)
      .whereType<File>()
      .map((f) => p.basename(f.path))
      .where((n) => ['.staging-', '.master-', '.filter-'].any(n.startsWith))
      .toList();

  Project project(List<Segment> parts, {String title = 'Al-Mulk', double duration = 60}) =>
      Project(id: newId(), title: title, audioPath: audio, duration: duration, segments: parts);

  /// Two parts with the same label and one with none.
  List<Segment> threeParts() => [
        Segment(id: 'a', start: 1, end: 4, label: 'Al-Fatiha'),
        Segment(id: 'b', start: 10, end: 12.5, label: 'Al-Fatiha'),
        Segment(id: 'c', start: 20, end: 24),
      ];

  Exporter exporter({CancelHandle? cancel, void Function(String)? onStatus, void Function(double)? onProgress}) =>
      Exporter(onStatus: onStatus ?? (_) {}, onProgress: onProgress ?? (_) {}, cancel: cancel);

  Future<SeparateIncomplete> stopped(Future<SeparateResult> run) =>
      run.then<SeparateIncomplete>((_) => fail('should stop'), onError: (Object e) => e is SeparateIncomplete ? e : fail('$e'));

  group('track names', () {
    List<String> named(List<String> labels) => [
          for (final t in planTracks(
              Project(id: 'p', title: 't', audioPath: 'a', segments: [
                for (final (i, l) in labels.indexed) Segment(id: '$i', start: i * 10, end: i * 10 + 5, label: l),
              ]),
              ExportSettings()))
            t.fileName(AudioFormat.mp3),
        ];

    test('are numbered in the parts\' order, with a stand-in for missing labels', () {
      expect(named(['Al-Fatiha', 'Al-Fatiha', '', '  ', 'سورة الملك Al-Mulk', 'Duʿāʾ 🤲🏽']), [
        '01 - Al-Fatiha.mp3',
        '02 - Al-Fatiha.mp3',
        '03 - Part 3.mp3',
        '04 - Part 4.mp3',
        '05 - سورة الملك Al-Mulk.mp3',
        '06 - Duʿāʾ 🤲🏽.mp3',
      ]);
    });

    test('sort in order however many there are', () {
      for (final count in [1, 9, 10, 99, 100, 1000]) {
        final all = named(List.filled(count, 'Same'));
        expect([...all]..sort(), all, reason: '$count');
        expect(all.map((n) => n.toLowerCase()).toSet(), hasLength(count));
        expect(all.first, startsWith('${'1'.padLeft(max(2, '$count'.length), '0')} - '));
      }
    });

    test('lose what a file system or a reader would trip over', () {
      expect(named([
        r'2:255 a/b\c*d?"e"<f>|g',
        'CON',
        '???',
        'ends in dots... ',
        '.hidden',
        'tab\tand\nnew line',
        'cut \uD83D short',
        '\u202Egpj.exe',
        '\u200F\u202B',
        '\u200D\uFE0F',
        'می\u200Cخواهم 👩\u200D👧',
        '../../etc/passwd',
      ]), [
        '01 - 2 255 a b c d e f g.mp3',
        '02 - CON.mp3',
        '03 - Part 3.mp3',
        '04 - ends in dots.mp3',
        '05 - .hidden.mp3',
        '06 - tab and new line.mp3',
        '07 - cut short.mp3',
        '08 - gpj.exe.mp3',
        '09 - Part 9.mp3',
        '10 - Part 10.mp3',
        '11 - می\u200Cخواهم 👩\u200D👧.mp3',
        '12 - .. .. etc passwd.mp3',
      ]);
    });

    test('stay within every platform\'s limits without cutting a character in half', () async {
      const family = '👨\u200D👩\u200D👧\u200D👦';
      final long = {
        'latin': 'a' * 500,
        'arabic': 'بِسْمِ اللَّهِ الرَّحْمَٰنِ الرَّحِيمِ ' * 20,
        'emoji': '🕌' * 300,
        'odd emoji': 'a${'🕌' * 300}',
        'families': family * 40,
        'three-byte': '清' * 300,
        'mixed': 'Al-Mulk سورة الملك 🕌 ' * 30,
        'one endless character': 'a${'\u0301' * 400}',
      };
      final all = named(long.values.toList());
      final folder = await Directory.systemTemp.createTemp('qc names ');
      addTearDown(() => folder.delete(recursive: true));
      for (final (i, name) in all.indexed) {
        final why = long.keys.elementAt(i);
        // Room for " (1000)" and the longest extension within 255.
        expect(utf8.encode(name).length, lessThanOrEqualTo(240), reason: why);
        expect(name.length, lessThanOrEqualTo(95), reason: why);
        expect(utf8.decode(utf8.encode(name)), name, reason: 'half a surrogate pair in $why');
        await File(p.join(folder.path, name)).create(exclusive: true);
      }
      expect(folder.listSync(), hasLength(long.length));
      expect(all[4], '05 - ${family * 7}.mp3', reason: 'whole families only');
      expect(all[7], '08 - Part 8.mp3', reason: 'nothing of it fits');
    });
  });

  group('separate files', () {
    late _FakeFfmpeg ffmpeg;

    setUp(() async {
      await useFolder('qc separate ');
      FfmpegRunner.instance = ffmpeg = _FakeFfmpeg();
      audio = p.join(dir.path, 'source.m4a');
      await File(audio).writeAsString('sound');
    });
    tearDown(cleanUp);

    /// Cancels while part [number] is being rendered.
    void cancelDuring(int number, CancelHandle cancel) {
      var n = 0;
      ffmpeg.onRun = (args, _) async {
        if (++n != number) return;
        await cancel.cancel();
        throw CancelledException();
      };
    }

    test('are made one at a time, in order, together in a folder of their own', () async {
      final status = <String>[];
      final progress = <double>[];
      final pr = project(threeParts());
      final planned = [for (final t in planTracks(pr, ExportSettings())) t.fileName(AudioFormat.flac)];
      final r = await exporter(onStatus: status.add, onProgress: progress.add).runSeparate(
          pr, ExportSettings(format: AudioFormat.flac, join: JoinMode.gap, joinSeconds: 3, video: VideoMode.stillImage));
      expect(r.folder, p.join(outDir().path, 'Al-Mulk'));
      expect([for (final t in r.tracks) p.basename(t.path)], ['01 - Al-Fatiha.flac', '02 - Al-Fatiha.flac', '03 - Part 3.flac']);
      expect(names(r.folder), planned, reason: 'what the preview showed, and nothing else');
      expect([for (final t in r.tracks) t.duration], [3, 2.5, 4]);
      expect(status, ['Part 1 of 3 · Al-Fatiha', 'Part 2 of 3 · Al-Fatiha', 'Part 3 of 3', 'Done']);
      expect(progress.last, 1);
      expect([...progress]..sort(), progress, reason: 'never goes backwards');

      expect(ffmpeg.most, 1);
      expect(ffmpeg.runs, hasLength(3), reason: 'no video either');
      for (final (i, seg) in pr.segments.indexed) {
        final args = ffmpeg.runs[i].join(' ');
        expect(args, contains('atrim=start=${seg.start.toStringAsFixed(3)}:end=${seg.end.toStringAsFixed(3)}'));
        expect('atrim'.allMatches(args), hasLength(1));
        for (final joining in ['concat', 'acrossfade', 'apad']) {
          expect(args, isNot(contains(joining)));
        }
        expect(File(r.tracks[i].path).readAsStringSync(), contains(args), reason: 'its own render');
      }
      expect(leftovers(), isEmpty);
      expect(names(outDir().path), ['Al-Mulk']);
    });

    test('each get the extras to themselves', () async {
      await exporter().runSeparate(project(threeParts()), ExportSettings(normalize: true, fadeEdges: true));
      for (final (i, length) in [3.0, 2.5, 4.0].indexed) {
        final args = ffmpeg.runs[i].join(' ');
        expect(args, contains('loudnorm'));
        final fade = min(edgeFadeSeconds, length / 4);
        expect(args, contains('afade=t=out:st=${(length - fade).toStringAsFixed(3)}:d=${fade.toStringAsFixed(3)}'));
      }
      final s = ExportSettings(masjidReverb: true, join: JoinMode.gap, joinSeconds: 5);
      expect([for (final t in planTracks(project(threeParts()), s)) t.duration], [12, 11.5, 13]);
    });

    test('never touch what is already there', () async {
      final mine = File(p.join(outDir().path, 'Al-Mulk', '01 - Al-Fatiha.mp3'))
        ..createSync(recursive: true)
        ..writeAsStringSync('mine');
      // Not a folder, but the name is still taken.
      File(p.join(outDir().path, 'Al-Mulk (2)')).writeAsStringSync('also mine');
      final r = await exporter().runSeparate(project(threeParts()), ExportSettings());
      expect(p.basename(r.folder), 'Al-Mulk (3)');
      expect(names(r.folder), ['01 - Al-Fatiha.mp3', '02 - Al-Fatiha.mp3', '03 - Part 3.mp3']);
      final again = await exporter().runSeparate(project(threeParts()), ExportSettings());
      expect(p.basename(again.folder), 'Al-Mulk (4)');
      expect(mine.readAsStringSync(), 'mine');
      expect(names(mine.parent.path), hasLength(1));
      expect(File(p.join(outDir().path, 'Al-Mulk (2)')).readAsStringSync(), 'also mine');
    });

    test('never replace a file that turns up in their folder meanwhile', () async {
      final theirs = File(p.join(outDir().path, 'Al-Mulk', '02 - Al-Fatiha.mp3'));
      ffmpeg.onRun = (args, _) async {
        if (ffmpeg.runs.length == 2) theirs.writeAsStringSync('theirs');
      };
      final r = await exporter().runSeparate(project(threeParts()), ExportSettings());
      expect([for (final t in r.tracks) p.basename(t.path)], ['01 - Al-Fatiha.mp3', '02 - Al-Fatiha (2).mp3', '03 - Part 3.mp3']);
      expect(theirs.readAsStringSync(), 'theirs');
    });

    test('two sets finishing together stay apart', () async {
      final [a, b] = await Future.wait([
        for (var i = 0; i < 2; i++) exporter().runSeparate(project(threeParts()), ExportSettings()),
      ]);
      expect({p.basename(a.folder), p.basename(b.folder)}, {'Al-Mulk', 'Al-Mulk (2)'});
      expect(names(a.folder), names(b.folder));
      expect(names(a.folder), hasLength(3));
    });

    test('cancelling during the second keeps the first, and trying again makes the rest', () async {
      final cancel = CancelHandle();
      cancelDuring(2, cancel);
      final pr = project(threeParts());
      final settings = ExportSettings();
      final e = await stopped(exporter(cancel: cancel).runSeparate(pr, settings));
      expect(e.cancelled, isTrue);
      expect([for (final t in e.tracks) (t.number, p.basename(t.path))], [(1, '01 - Al-Fatiha.mp3')]);
      expect(e.total, 3);
      final first = File(e.tracks.single.path);
      final made = first.readAsStringSync();
      expect(made, startsWith('rendered'));
      expect(names(e.folder), ['01 - Al-Fatiha.mp3'], reason: 'nothing unfinished');
      expect(leftovers(), isEmpty);
      expect(ffmpeg.runs, hasLength(2), reason: 'the third was never started');

      ffmpeg.onRun = null;
      final status = <String>[];
      final r = await exporter(onStatus: status.add).runSeparate(pr, settings, resume: e);
      expect(r.folder, e.folder);
      expect(names(r.folder), ['01 - Al-Fatiha.mp3', '02 - Al-Fatiha.mp3', '03 - Part 3.mp3']);
      expect([for (final t in r.tracks) t.number], [1, 2, 3]);
      expect(status.first, 'Part 2 of 3 · Al-Fatiha');
      expect(ffmpeg.runs, hasLength(4), reason: 'the first is not made again');
      expect(first.readAsStringSync(), made);
      expect(leftovers(), isEmpty);

      // Or from the beginning, apart from the unfinished set.
      final fresh = await exporter().runSeparate(pr, settings);
      expect(p.basename(fresh.folder), 'Al-Mulk (2)');
      expect(fresh.tracks, hasLength(3));
    });

    test('resume rejects a different timeline, audio settings or recording and retains finished files', () async {
      final pr = project(threeParts());
      final cancel = CancelHandle();
      cancelDuring(2, cancel);
      final first = await stopped(exporter(cancel: cancel).runSeparate(pr, ExportSettings()));
      for (final settings in [
        ExportSettings(format: AudioFormat.wav),
        ExportSettings(normalize: true),
        ExportSettings(bitrateKbps: 128),
        ExportSettings(masjidReverb: true),
      ]) {
        final retry = await stopped(exporter().runSeparate(pr, settings, resume: first));
        expect(retry.cause, isA<BatchChanged>());
        expect(retry.tracks.single.path, first.tracks.single.path);
      }
      pr.segments = pr.segments.reversed.toList();
      expect((await stopped(exporter().runSeparate(pr, ExportSettings(), resume: first))).cause, isA<BatchChanged>());
      pr.segments = threeParts();
      File(audio).writeAsStringSync('different recording');
      expect((await stopped(exporter().runSeparate(pr, ExportSettings(), resume: first))).cause, isA<BatchChanged>());
      expect(ffmpeg.runs, hasLength(2));
    });

    test('a replacement with identical size and timestamp survives and is not reused', () async {
      final pr = project(threeParts());
      final cancel = CancelHandle();
      cancelDuring(3, cancel);
      final first = await stopped(exporter(cancel: cancel).runSeparate(pr, ExportSettings()));
      final track = first.tracks.first;
      final file = File(track.path)..writeAsStringSync('x' * track.size)..setLastModifiedSync(track.modified);
      final result = await exporter().runSeparate(pr, ExportSettings(), resume: first);
      expect(result.tracks.first.path, endsWith('01 - Al-Fatiha (2).mp3'));
      expect(file.readAsStringSync(), 'x' * track.size);
      expect(result.tracks[1].path, first.tracks[1].path);
    });

    test('the running batch owns its source, cuts and settings', () async {
      final pr = project(threeParts());
      final settings = ExportSettings();
      final running = exporter().runSeparate(pr, settings);
      pr.audioPath = 'another.wav';
      pr.segments.clear();
      settings.format = AudioFormat.wav;
      final result = await running;
      expect(result.tracks, hasLength(3));
      for (final args in ffmpeg.runs) {
        expect(args, contains(audio));
        expect(args.last, endsWith('.mp3'));
      }
      result.batch.tracks.first.segment.start = 99;
      expect(result.batch.tracks.first.segment.start, 1);
    });

    test('trying again and cancelling at once still has the first', () async {
      final cancel = CancelHandle();
      cancelDuring(2, cancel);
      final pr = project(threeParts());
      final e = await stopped(exporter(cancel: cancel).runSeparate(pr, ExportSettings()));
      final again = await stopped(exporter(cancel: CancelHandle()..cancelled = true).runSeparate(pr, ExportSettings(), resume: e));
      expect([for (final t in again.tracks) t.number], [1]);
      expect(File(again.tracks.single.path).existsSync(), isTrue);
    });

    test('trying again after the finished ones were moved away makes a whole new set', () async {
      final cancel = CancelHandle();
      cancelDuring(2, cancel);
      final pr = project(threeParts());
      final e = await stopped(exporter(cancel: cancel).runSeparate(pr, ExportSettings()));
      Directory(e.folder).deleteSync(recursive: true);
      ffmpeg.onRun = null;
      final r = await exporter().runSeparate(pr, ExportSettings(), resume: e);
      expect(names(r.folder), hasLength(3));
    });

    test('a failure part-way keeps the finished ones and says why', () async {
      ffmpeg.onRun = (args, _) async {
        if (ffmpeg.runs.length == 3) throw FfmpegException('No space left on device');
      };
      final e = await stopped(exporter().runSeparate(project(threeParts()), ExportSettings()));
      expect(e.cancelled, isFalse);
      expect('$e', allOf(contains('Only 2 of 3'), contains('No space left')));
      expect(names(e.folder), ['01 - Al-Fatiha.mp3', '02 - Al-Fatiha.mp3']);
      expect(leftovers(), isEmpty);
    });

    test('stopping before the first is finished leaves nothing at all', () async {
      final cancel = CancelHandle();
      cancelDuring(1, cancel);
      await expectLater(exporter(cancel: cancel).runSeparate(project(threeParts()), ExportSettings()), throwsA(isA<CancelledException>()));
      expect(outDir().listSync(), isEmpty);
      ffmpeg.onRun = (_, _) async => throw FfmpegException('broken');
      await expectLater(exporter().runSeparate(project(threeParts()), ExportSettings()), throwsA(isA<FfmpegException>()));
      expect(outDir().listSync(), isEmpty);
    });

    test('an ffmpeg given up on cleans up after itself only', () async {
      final done = Completer<void>();
      String? late;
      ffmpeg.onRun = (args, _) async {
        if (ffmpeg.runs.length != 2) return;
        late = args.last;
        throw FfmpegAbandoned(done.future);
      };
      final e = await stopped(exporter().runSeparate(project(threeParts()), ExportSettings()));
      expect(e.cancelled, isTrue);
      File(late!).writeAsStringSync('late');
      done.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(leftovers(), isEmpty);
      expect(names(e.folder), ['01 - Al-Fatiha.mp3']);
    });

    test('parts that cannot be cut are refused before anything is made', () async {
      final parts = threeParts()..add(Segment(id: 'd', start: 59.99, end: 60.3));
      await expectLater(exporter().runSeparate(project(parts), ExportSettings()),
          throwsA(isA<FfmpegException>().having((e) => e.message, 'message', contains('Part 4'))));
      expect(ffmpeg.runs, isEmpty);
    });

    group('on the export screen', () {
      Future<void> show(WidgetTester t, Project pr) async {
        t.view.physicalSize = const Size(1000, 3200);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        await t.pumpWidget(MaterialApp(home: ExportScreen(project: pr)));
        await t.pump();
      }

      /// Taps [button] and lets real file work happen until [found] shows up.
      /// All outside the test's own clock: exports queue for their names across
      /// tests, and work started on one test's clock stops with that test.
      Future<void> tapUntil(WidgetTester t, String button, Finder found) async {
        await t.runAsync(() async {
          await t.tap(find.text(button));
          for (var i = 0; i < 500; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
            await t.pump(const Duration(milliseconds: 20));
            if (found.evaluate().isNotEmpty) break;
          }
        });
        expect(found, findsWidgets);
      }

      testWidgets('one joined file is the default, whatever was saved before', (t) async {
        await show(t, project(threeParts()));
        expect(find.text('Export MP3'), findsOneWidget);
        expect(find.text('Between parts'), findsOneWidget);
        expect(find.text('Video'), findsOneWidget);
        expect(find.textContaining('01 - '), findsNothing);
        await t.tap(find.text('Separate files'));
        await t.pump();
        await t.tap(find.text('Make these my defaults'));
        await t.pump();
        expect(find.textContaining('still start as one joined file'), findsOneWidget);
        await t.pumpWidget(const SizedBox());
        await show(t, project(threeParts()));
        expect(find.text('Export MP3'), findsOneWidget);

        await tapUntil(t, 'Export MP3', find.text('Al-Mulk.mp3'));
        expect(names(outDir().path), ['Al-Mulk.mp3']);
        expect(ffmpeg.runs.single.join(' '), contains('concat=n=3'));
      });

      testWidgets('the names, order and effects are shown first, and what does not apply is not', (t) async {
        SettingsStore.instance.exportDefaults =
            ExportSettings(join: JoinMode.gap, joinSeconds: 2, video: VideoMode.stillImage, normalize: true);
        await show(t, project(threeParts()));
        expect(find.text('3 parts → 0:14 long'), findsOneWidget);
        await t.tap(find.text('Separate files'));
        await t.pump();
        expect(find.text('3 parts → 3 separate files, 0:10 in all'), findsOneWidget, reason: 'no gaps');
        final shown = ['01 - Al-Fatiha.mp3', '02 - Al-Fatiha.mp3', '03 - Part 3.mp3'];
        final ys = [for (final n in shown) t.getTopLeft(find.text(n)).dy];
        expect([...ys]..sort(), ys);
        expect(find.text('Every file: MP3 at 192 kbps, volume evened out.'), findsOneWidget);
        for (final gone in ['Between parts', 'Silent gap', 'Gap: 2.0s', 'Video', 'Resolution', 'Choose picture', 'Export and upload to YouTube']) {
          expect(find.text(gone), findsNothing, reason: gone);
        }
        expect(find.textContaining('Transitions between parts'), findsOneWidget);
        expect(find.text('Extras for every file'), findsOneWidget);

        await t.tap(find.text('Masjid reverb'));
        await t.tap(find.text('WAV'));
        await t.pump();
        expect(find.text('Every file: WAV, volume evened out, masjid reverb (9 seconds longer).'), findsOneWidget);
        expect(find.text('3 parts → 3 separate files, 0:37 in all'), findsOneWidget);
        expect(find.text('03 - Part 3.wav'), findsOneWidget);
        expect(find.textContaining('"Al-Mulk (masjid reverb)"'), findsOneWidget);
        expect(find.text('Export 3 WAV files'), findsOneWidget);

        // Back to one file, everything is as it was.
        await t.tap(find.text('One joined file'));
        await t.pump();
        expect(find.text('Gap: 2.0s'), findsOneWidget);
        expect(find.text('Choose picture'), findsOneWidget);
      });

      testWidgets('preview uses only part one and defaults keep hidden video and join choices', (t) async {
        final saved = ExportSettings(video: VideoMode.original, imagePath: 'missing.jpg', videoHeight: 720,
            join: JoinMode.gap, joinSeconds: 2, masjidReverb: true, fadeEdges: true);
        SettingsStore.instance.exportDefaults = saved;
        await show(t, project(threeParts()));
        final joined = t.state(find.byType(ReverbPreview));
        await t.tap(find.text('Separate files'));
        await t.pump();
        expect(joined.mounted, isFalse);
        final preview = t.widget<ReverbPreview>(find.byType(ReverbPreview));
        expect(preview.project.segments.single.id, 'a');
        expect(preview.settings.join, JoinMode.hardCut);
        expect(preview.settings.video, VideoMode.none);
        expect(find.textContaining('faded in and out on files longer than one second'), findsOneWidget);
        await t.tap(find.text('WAV'));
        await t.pump();
        await t.tap(find.text('Make these my defaults'));
        await t.pump();
        saved.format = AudioFormat.wav;
        expect(SettingsStore.instance.exportDefaults.toJson(), saved.toJson());
      });

      testWidgets('a narrow screen with double text size builds long track names lazily', (t) async {
        t.view.physicalSize = const Size(360, 3000);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        final pr = project([for (var i = 0; i < 500; i++)
          Segment(id: '$i', start: 1, end: 4, label: 'سورة الملك 🕌 English ' * 10)]);
        await t.pumpWidget(MaterialApp(home: MediaQuery(
          data: const MediaQueryData(size: Size(360, 3000), textScaler: TextScaler.linear(2)),
          child: ExportScreen(project: pr),
        )));
        await t.tap(find.text('Separate files'));
        await t.pumpAndSettle();
        expect(find.textContaining('001 - '), findsOneWidget);
        expect(find.textContaining('500 - '), findsNothing);
        expect(t.takeException(), isNull);
      });

      testWidgets('cancelled during the second, the first is there to use, and the rest can be made', (t) async {
        ffmpeg.onRun = (args, cancel) async {
          if (ffmpeg.runs.length != 2) return;
          final hold = Completer<void>();
          cancel!.onCancel = () {
            if (!hold.isCompleted) hold.completeError(CancelledException());
          };
          if (cancel.cancelled) throw CancelledException();
          await hold.future;
        };
        await show(t, project(threeParts()));
        await t.tap(find.text('Separate files'));
        await t.pump();
        await tapUntil(t, 'Export 3 MP3 files', find.text('Part 2 of 3 · Al-Fatiha'));
        final bar = t.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator));
        expect(bar.value, inInclusiveRange(3 / 9.5, 5.5 / 9.5));
        await tapUntil(t, 'Cancel', find.textContaining('Export cancelled'));
        expect(find.text('Export cancelled. 1 of 3 files is finished and kept in "Al-Mulk".'), findsOneWidget);
        expect(find.text('Open folder'), findsOneWidget);
        expect(find.text('Share all'), findsOneWidget);
        expect(find.descendant(of: find.byType(TrackSet), matching: find.text('01 - Al-Fatiha.mp3')), findsOneWidget);
        expect(names(p.join(outDir().path, 'Al-Mulk')), ['01 - Al-Fatiha.mp3']);
        expect(leftovers(), isEmpty);

        await t.tap(find.text('WAV'));
        await t.pump();
        final source = File(audio);
        source.renameSync('$audio.moved');
        await tapUntil(t, 'Make the 2 missing files', find.textContaining('The export stopped'));
        expect(find.text('Share all'), findsOneWidget);
        expect(find.byType(TrackSet), findsOneWidget);
        File('$audio.moved').renameSync(audio);
        await tapUntil(t, 'Make the 2 missing files', find.textContaining('Done: 3 separate files in "Al-Mulk"'));
        for (final name in ['01 - Al-Fatiha.mp3', '02 - Al-Fatiha.mp3', '03 - Part 3.mp3']) {
          expect(find.descendant(of: find.byType(TrackSet), matching: find.text(name)), findsOneWidget);
        }
        expect(names(p.join(outDir().path, 'Al-Mulk')), hasLength(3));
      });
    });
  });

  group('saving a whole set on Android', () {
    const channel = MethodChannel('quran_clipper/file_save');
    final calls = <MethodCall>[];
    Object? Function()? answer;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    setUp(() {
      calls.clear();
      answer = () => {'status': 'saved', 'folder': 'Al-Mulk (2)'};
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return answer!();
      });
    });
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final paths = ['/app/exports/Al-Mulk/01 - Al-Fatiha.mp3', '/app/exports/Al-Mulk/02 - Al-Fatiha.mp3', '/app/exports/Al-Mulk/03 - Part 3.mp3'];

    Future<void> show(WidgetTester t) => t.pumpWidget(MaterialApp(
        home: Scaffold(body: TrackSet(folder: '/app/exports/Al-Mulk', folderName: 'Al-Mulk', paths: paths, desktop: false))));

    test('asks once for all of it', () async {
      expect(await NativeFileSave().saveAll(paths, folderName: 'Al-Mulk'), 'Al-Mulk (2)');
      expect(calls.single.method, 'saveFiles');
      expect(calls.single.arguments, {'sourcePaths': paths, 'folderName': 'Al-Mulk'});
      answer = () => {'status': 'cancelled'};
      expect(await NativeFileSave().saveAll(paths, folderName: 'Al-Mulk'), isNull);
    });

    testWidgets('one button saves every file with one picker', (t) async {
      await show(t);
      expect(find.text('Open folder'), findsNothing);
      await t.tap(find.text('Save all to a folder'));
      await t.pumpAndSettle();
      expect(calls, hasLength(1));
      expect(find.text('Saved 3 files in "Al-Mulk (2)"'), findsOneWidget);
    });

    testWidgets('backing out says nothing, and a failure can be tried again', (t) async {
      await show(t);
      answer = () => {'status': 'cancelled'};
      await t.tap(find.text('Save all to a folder'));
      await t.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      answer = () => throw PlatformException(code: 'save_failed', message: 'No space left');
      await t.tap(find.text('Save all to a folder'));
      await t.pumpAndSettle();
      expect(find.text('Could not save them, so none were: No space left'), findsOneWidget);
      expect(find.text('Save all to a folder'), findsOneWidget);
    });

    testWidgets('failed cleanup identifies the actual folder and unfinished copy', (t) async {
      await show(t);
      answer = () => throw PlatformException(code: 'partly_saved', message: 'Full',
          details: {'folder': 'Provider folder', 'files': ['one.mp3']});
      await t.tap(find.text('Save all to a folder'));
      await t.pumpAndSettle();
      expect(find.textContaining('"one.mp3" may have been left in the new folder "Provider folder"'), findsOneWidget);
      expect(find.textContaining('none were'), findsNothing);
    });

    testWidgets('sharing hands every file over together', (t) async {
      const share = MethodChannel('dev.fluttercommunity.plus/share');
      final shared = <MethodCall>[];
      messenger.setMockMethodCallHandler(share, (call) async {
        shared.add(call);
        return 'dev.fluttercommunity.plus/share/unavailable';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(share, null));
      await show(t);
      await t.tap(find.text('Share all'));
      await t.pumpAndSettle();
      expect((shared.single.arguments as Map)['paths'], paths);
      expect((shared.single.arguments as Map)['mimeTypes'], List.filled(3, 'audio/mpeg'));
    });
  });

  group('with real ffmpeg', skip: _ffmpeg.isEmpty ? 'ffmpeg not installed' : null, () {
    const rate = 48000;
    late ProcessFfmpegRunner runner;

    /// The tone the source plays at [t]: a different one every ten seconds.
    double toneAt(double t) => 300 + 100.0 * (t ~/ 10);

    setUpAll(() async {
      await useFolder('qc real separate ');
      FfmpegRunner.instance = runner =
          ProcessFfmpegRunner(ffmpeg: _ffmpeg, ffprobe: p.join(p.dirname(_ffmpeg), 'ffprobe'));
      audio = p.join(dir.path, 'source.m4a');
      await runner.run([
        '-y', '-f', 'lavfi', '-i', 'aevalsrc=0.3*sin(2*PI*(300+100*floor(t/10))*t):s=$rate:d=300',
        '-c:a', 'aac', '-b:a', '128k', audio,
      ]);
    });
    tearDownAll(cleanUp);

    Future<Float32List> samples(String path) async {
      final r = await Process.run(_ffmpeg, ['-v', 'error', '-i', path, '-ac', '1', '-ar', '$rate', '-f', 'f32le', '-'], stdoutEncoding: null);
      return Uint8List.fromList(r.stdout as List<int>).buffer.asFloat32List();
    }

    /// The tone in [s] from [from] for a tenth of a second, in Hz.
    double tone(Float32List s, double from) {
      final at = (from * rate).round();
      var crossings = 0;
      for (var i = at + 1; i < at + rate ~/ 10; i++) {
        if (s[i - 1] < 0 && s[i] >= 0) crossings++;
      }
      return crossings * 10;
    }

    double loudest(Float32List s, double from, double to) =>
        s.sublist((from * rate).round(), min(s.length, (to * rate).round())).fold(0.0, (m, v) => max(m, v.abs()));

    /// Out of order, up against where the tone changes on both sides, one
    /// late enough to be read from a seek point, with labels to match.
    List<Segment> parts() => [
          Segment(id: 'a', start: 120.05, end: 124.55, label: 'سورة الملك 🕌'),
          Segment(id: 'b', start: 10.05, end: 19.95, label: 'Al-Fatiha'),
          Segment(id: 'c', start: 20.05, end: 21.05, label: 'Al-Fatiha'),
          Segment(id: 'd', start: 5, end: 9.95),
        ];

    /// Every file holds its own part from edge to edge and nothing else.
    Future<void> check(Project pr, SeparateResult r, {double tail = 0}) async {
      expect(r.tracks, hasLength(pr.segments.length));
      for (final (i, seg) in pr.segments.indexed) {
        final name = p.basename(r.tracks[i].path);
        final expected = seg.length + tail;
        expect(r.tracks[i].duration, closeTo(expected, 1e-6));
        expect((await runner.probe(r.tracks[i].path)).duration, closeTo(expected, 0.1), reason: name);
        final s = await samples(r.tracks[i].path);
        expect(s.length / rate, closeTo(expected, 0.1), reason: name);
        for (final at in [0.05, seg.length / 2, seg.length - 0.2]) {
          expect(tone(s, at), closeTo(toneAt(seg.start), 25), reason: '$name at $at');
        }
      }
    }

    for (final format in AudioFormat.values) {
      test('each ${format.label} file is its own passage, exactly as long', () async {
        final pr = project(parts(), title: 'Real ${format.name}', duration: 300);
        // A join that would add or take away length if it were used.
        final r = await exporter().runSeparate(pr, ExportSettings(format: format, join: JoinMode.gap, joinSeconds: 3));
        await check(pr, r);
        expect(names(r.folder), [
          '01 - سورة الملك 🕌.${format.extension}', '02 - Al-Fatiha.${format.extension}',
          '03 - Al-Fatiha.${format.extension}', '04 - Part 4.${format.extension}',
        ]);
        expect(leftovers(), isEmpty);
      });
    }

    test('the volume and fades are done to each file', () async {
      final pr = project(parts(), title: 'Real extras', duration: 300);
      final r = await exporter().runSeparate(pr, ExportSettings(format: AudioFormat.wav, normalize: true, fadeEdges: true));
      for (final (i, t) in r.tracks.indexed) {
        final length = pr.segments[i].length;
        final s = await samples(t.path);
        expect(s.length / rate, closeTo(length, 0.1));
        final middle = loudest(s, length / 2 - 0.1, length / 2 + 0.1);
        // One second or less is too short to fade.
        final faded = length > 1 ? lessThan(middle / 4) : greaterThan(middle / 2);
        expect(loudest(s, 0, 0.02), faded, reason: 'start of $i');
        expect(loudest(s, length - 0.03, length - 0.01), faded, reason: 'end of $i');
      }
    });

    test('short files can have their volume evened out in every format', () async {
      final lengths = [0.2, 1.0, 1.36, 1.37, 2.0, 2.99, 3.0, 3.6];
      final pr = project([
        for (final (i, l) in lengths.indexed) Segment(id: '$i', start: 10.05 + i * 10, end: 10.05 + i * 10 + l),
      ], title: 'Real short', duration: 300);
      for (final format in AudioFormat.values) {
        final r = await exporter().runSeparate(pr, ExportSettings(format: format, normalize: true));
        for (final (i, l) in lengths.indexed) {
          expect((await samples(r.tracks[i].path)).length / rate, closeTo(l, 0.06), reason: '${format.name} $l');
        }
      }
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('masjid reverb adds its nine seconds to each file', () async {
      final pr = project(parts().sublist(1), title: 'Real reverb', duration: 300);
      final s = ExportSettings(format: AudioFormat.flac, masjidReverb: true, join: JoinMode.crossfade);
      final r = await exporter().runSeparate(pr, s);
      expect(p.basename(r.folder), 'Real reverb (masjid reverb)');
      await check(pr, r, tail: reverbTailSeconds);
      for (final (i, t) in r.tracks.indexed) {
        final length = pr.segments[i].length;
        final sound = await samples(t.path);
        final voice = loudest(sound, 0, length);
        expect(loudest(sound, length + 0.5, length + 2), inExclusiveRange(voice * 0.001, voice / 2), reason: 'rings on after $i');
        expect(loudest(sound, length + reverbTailSeconds - 0.01, length + reverbTailSeconds), lessThan(0.002), reason: 'and dies away');
      }
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('cancelled while ffmpeg is on the second, then finished', () async {
      final pr = project([
        Segment(id: 'a', start: 10.05, end: 12.05, label: 'Same'),
        // Long and slow enough to be caught in the middle.
        Segment(id: 'b', start: 0, end: 290, label: 'Same'),
        Segment(id: 'c', start: 40.05, end: 43.05),
      ], title: 'Real cancel', duration: 300);
      final settings = ExportSettings(format: AudioFormat.flac, normalize: true);
      final cancel = CancelHandle();
      var caught = false;
      final e = await stopped(exporter(
        cancel: cancel,
        onProgress: (f) {
          // Into the second, and its file is being written.
          if (f > 4 / 295 && !caught) {
            caught = leftovers().any((n) => n.startsWith('.staging-'));
            if (caught) cancel.cancel();
          }
        },
      ).runSeparate(pr, settings));
      expect(caught, isTrue);
      expect(e.cancelled, isTrue);
      expect(names(e.folder), ['01 - Same.flac']);
      expect(leftovers(), isEmpty);
      expect((await runner.probe(e.tracks.single.path)).duration, closeTo(2, 0.1));

      final r = await exporter().runSeparate(pr, settings, resume: e);
      expect(names(r.folder), ['01 - Same.flac', '02 - Same.flac', '03 - Part 3.flac']);
      for (final (i, length) in [2.0, 290.0, 3.0].indexed) {
        expect((await runner.probe(r.tracks[i].path)).duration, closeTo(length, 0.1));
      }
      expect(tone(await samples(r.tracks[2].path), 1), closeTo(toneAt(40.05), 25));
    }, timeout: const Timeout(Duration(minutes: 3)));
  });
}
