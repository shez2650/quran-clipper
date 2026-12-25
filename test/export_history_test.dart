import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:quran_clipper/core/export_receipt.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/platform/ffmpeg_runner.dart';
import 'package:quran_clipper/services/export_history.dart';
import 'package:quran_clipper/services/exporter.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:quran_clipper/ui/export_results.dart';
import 'package:quran_clipper/ui/export_screen.dart';
import 'package:quran_clipper/ui/home_screen.dart';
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

/// Stands in for ffmpeg. Every render writes the same number of bytes, as
/// real ones of the same length can.
class _FakeFfmpeg extends FfmpegRunner {
  int runs = 0;
  Future<void> Function(List<String> args)? onRun;

  @override
  Future<void> run(List<String> args, {void Function(double seconds)? onProgress, CancelHandle? cancel}) async {
    final n = ++runs;
    await onRun?.call(args);
    await File(args.last).writeAsString('render ${'$n'.padLeft(4, '0')}');
  }

  @override
  Future<MediaInfo> probe(String path) async =>
      const MediaInfo(duration: 3600, hasAudio: true, hasVideo: true, videoDuration: 3600, videoHeight: 480);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late FfmpegRunner previous;
  late _FakeFfmpeg ffmpeg;
  late String audio;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('qc history ');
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

  Project project(String id, {String title = 'Al-Mulk', String? video}) => Project(
        id: id,
        title: title,
        audioPath: audio,
        videoPath: video,
        duration: 60,
        segments: [Segment(id: 'a', start: 1, end: 4), Segment(id: 'b', start: 10, end: 12)],
      );

  Exporter exporter({bool? intoProject, CancelHandle? cancel}) =>
      Exporter(onStatus: (_) {}, onProgress: (_) {}, intoProject: intoProject, cancel: cancel);

  Directory receiptsDir(String id) => Directory(p.join(ProjectStore.instance.dirFor(id).path, 'receipts'));

  /// "Al-Mulk.mp3 audio ready" for each, sorted by name.
  Future<List<String>> listed(String id) async => [
        for (final e in await previousExports(id)) '${p.basename(e.receipt.path)} ${e.receipt.kind.name} ${e.state.name}',
      ]..sort();

  /// An exports folder as an earlier version on Android left it: no receipts.
  Future<Directory> olderExports(String id, Map<String, String> files) async {
    await ProjectStore.instance.save(project(id));
    final exports = await ProjectStore.instance.createExportsDir(id);
    for (final e in files.entries) {
      await File(p.join(exports.path, e.key)).writeAsString(e.value);
    }
    return exports;
  }

  group('previous exports', () {
    test('are found again after a restart, with what they are and how they were made', () async {
      final pr = project('p1', video: audio);
      await ProjectStore.instance.save(pr);
      final settings = ExportSettings(video: VideoMode.original, videoHeight: 1080, join: JoinMode.crossfade,
          joinSeconds: 0.5, masjidReverb: false, normalize: true);
      final before = DateTime.now().subtract(const Duration(seconds: 1));
      final r = await exporter().run(pr, settings);
      // Changing the settings later doesn't change what was recorded.
      settings.format = AudioFormat.wav;

      await ProjectStore.init();
      final found = await previousExports('p1');
      expect(found.map((e) => e.state), everyElement(ExportFileState.ready));
      final sound = found.map((e) => e.receipt).singleWhere((e) => e.kind == ExportKind.audio);
      final video = found.map((e) => e.receipt).singleWhere((e) => e.kind == ExportKind.video);
      expect([sound.path, video.path], [r.audioPath, r.videoPath]);
      expect(sound.duration, closeTo(4.5, 0.1));
      expect(sound.created.isAfter(before), isTrue);
      expect(sound.size, File(r.audioPath).lengthSync());
      expect(exportSummary(sound), 'MP3 192 kbps · 2 parts, crossfade 0.5s · Volume evened out');
      expect(exportSummary(video), '480p original footage · 2 parts, crossfade 0.5s · Volume evened out',
          reason: 'the height it really came out at');
    });

    test('of an older project without receipts are the finished files in its own exports folder', () async {
      final exports = await olderExports('old', {
        'Al-Mulk.mp3': 'sound',
        'Al-Mulk (2).mp3': 'sound again',
        'Al-Mulk.mp4': 'picture',
        'Al-Mulk (original).m4a': 'copy',
        'Al-Mulk (original video) (2).webm': 'copy',
        // Not finished, or not an export.
        '.staging-abc-0.mp3': 'half',
        '.staging-abc-1.mp4': 'half',
        '.DS_Store': 'x',
        'Al-Mulk (3).mp3.part': 'half',
        'Al-Mulk (3).TMP': 'half',
        'Al-Mulk (4).mp3': '',
      });
      await Directory(p.join(exports.path, 'folder.mp3')).create();
      // Working files outside the exports folder aren't exports either.
      await File(p.join(p.dirname(exports.path), 'video.mp4')).writeAsString('footage');
      final before = exports.listSync().map((e) => e.path).toSet();

      await ProjectStore.init();
      expect(await listed('old'), [
        'Al-Mulk (2).mp3 audio ready',
        'Al-Mulk (original video) (2).webm original ready',
        'Al-Mulk (original).m4a original ready',
        'Al-Mulk.mp3 audio ready',
        'Al-Mulk.mp4 video ready',
      ]);
      expect(exports.listSync().map((e) => e.path).toSet(), before, reason: 'only looked at');
      expect(receiptsDir('old').existsSync(), isFalse);
      final sound = (await previousExports('old')).firstWhere((e) => e.receipt.path.endsWith('Al-Mulk.mp3')).receipt;
      expect(sound.settings, isNull);
      expect(sound.created, File(sound.path).statSync().modified);
    });

    test('mix files with and without receipts, each once', () async {
      await olderExports('p1', {'Al-Mulk.mp3': 'from an earlier version'});
      final r = await exporter(intoProject: true).run(project('p1'), ExportSettings());
      expect(p.basename(r.audioPath), 'Al-Mulk (2).mp3');
      final found = await previousExports('p1');
      expect([for (final e in found) (p.basename(e.receipt.path), e.receipt.settings != null)],
          [('Al-Mulk (2).mp3', true), ('Al-Mulk.mp3', false)], reason: 'newest first');
    });

    test('inside the project are found after the app folder has moved', () async {
      final pr = project('p1');
      await ProjectStore.instance.save(pr);
      final r = await exporter(intoProject: true).run(pr, ExportSettings());
      expect(p.isWithin(ProjectStore.instance.dirFor('p1').path, r.audioPath), isTrue);
      final moved = await ProjectStore.instance.root.rename(p.join(dir.path, 'elsewhere'));
      await ProjectStore.initAt(moved);
      final found = (await previousExports('p1')).single;
      expect(found.state, ExportFileState.ready);
      expect(found.receipt.path, p.join(moved.path, 'p1', 'exports', 'Al-Mulk.mp3'));
      expect(found.receipt.settings, isNotNull);
    });

    for (final cancelled in [false, true]) {
      for (final intoProject in [false, true]) {
        test('include the audio kept when its video ${cancelled ? 'is cancelled' : 'fails'}, '
            '${intoProject ? 'in the project' : 'in Downloads'}', () async {
          ffmpeg.onRun = (args) async {
            if (args.last.endsWith('.mp4')) throw cancelled ? CancelledException() : FfmpegException('x264 failed');
          };
          await expectLater(
              exporter(intoProject: intoProject).run(project('p1'), ExportSettings(video: VideoMode.stillImage, format: AudioFormat.wav)),
              throwsA(isA<ExportIncomplete>().having((e) => e.audio.kind, 'kept', ExportKind.audio)));
          await ProjectStore.init();
          expect(await listed('p1'), ['Al-Mulk.wav audio ready']);
        });
      }
    }

    test('leave out an export that is still being made', () async {
      final started = Completer<void>(), go = Completer<void>();
      ffmpeg.onRun = (args) async {
        await File(args.last).writeAsString('half');
        started.complete();
        await go.future;
      };
      final running = exporter(intoProject: true).run(project('p1'), ExportSettings());
      await started.future;
      expect(await listed('p1'), isEmpty);
      go.complete();
      await running;
      expect(await listed('p1'), ['Al-Mulk.mp3 audio ready']);
    });

    test('include original copies, but nothing of a pair that was undone', () async {
      final video = p.join(dir.path, 'clip.mp4');
      await File(video).writeAsBytes(List.filled(200000, 7));
      final pr = project('p1', video: video)..useOriginal();
      final cancel = CancelHandle();
      await expectLater(
          Exporter(onStatus: (_) {}, onProgress: (_) => cancel.cancel(), cancel: cancel).run(pr, ExportSettings()),
          throwsA(isA<CancelledException>()));
      expect(await previousExports('p1'), isEmpty);
      final r = await exporter().run(pr, ExportSettings());
      expect(r.files.map((f) => f.path), [r.audioPath, r.videoPath]);
      expect(await listed('p1'), ['Al-Mulk (original video).mp4 original ready', 'Al-Mulk (original).m4a original ready']);
      expect(exportSummary(r.files.first), 'Exact copy of the recording');
    });

    test('a file moved out of Downloads is listed as missing, and as ready once it is back', () async {
      final r = await exporter().run(project('p1'), ExportSettings());
      final moved = await File(r.audioPath).rename(p.join(dir.path, 'mine.mp3'));
      expect(await listed('p1'), ['Al-Mulk.mp3 audio missing']);
      await moved.rename(r.audioPath);
      expect(await listed('p1'), ['Al-Mulk.mp3 audio ready']);
    });

    test('projects with the same name never get each other\'s files', () async {
      final a = project('a'), b = project('b');
      await ProjectStore.instance.save(a);
      await ProjectStore.instance.save(b);
      final fromA = await exporter().run(a, ExportSettings());
      expect(await previousExports('b'), isEmpty);
      final fromB = await exporter().run(b, ExportSettings());
      expect(p.basename(fromB.audioPath), 'Al-Mulk (2).mp3');
      expect(await listed('a'), ['Al-Mulk.mp3 audio ready']);
      expect(await listed('b'), ['Al-Mulk (2).mp3 audio ready']);

      // A's file goes, and B's next export takes exactly its name and size.
      await File(fromA.audioPath).delete();
      final again = await exporter().run(b, ExportSettings());
      expect(again.audioPath, fromA.audioPath);
      expect(again.files.single.size, fromA.files.single.size);
      expect(await listed('a'), ['Al-Mulk.mp3 audio replaced']);
      expect(await listed('b'), ['Al-Mulk (2).mp3 audio ready', 'Al-Mulk.mp3 audio ready']);

      // The same inside their folders.
      await exporter(intoProject: true).run(a, ExportSettings(format: AudioFormat.wav));
      expect(await listed('a'), ['Al-Mulk.mp3 audio replaced', 'Al-Mulk.wav audio ready']);
      expect(await listed('b'), hasLength(2));
    });

    test('an unrecorded file in Downloads is never guessed at', () async {
      await ProjectStore.instance.save(project('p1'));
      await File(p.join((await desktopExportDir()).path, 'Al-Mulk.mp3')).writeAsString('whose?');
      expect(await previousExports('p1'), isEmpty);
    });

    test('only the newest of two exports that had the same name in the project is ready', () async {
      final first = await exporter(intoProject: true).run(project('p1'), ExportSettings());
      await File(first.audioPath).delete();
      await exporter(intoProject: true).run(project('p1'), ExportSettings(format: AudioFormat.mp3, bitrateKbps: 320));
      final found = await previousExports('p1');
      expect([for (final e in found) (e.state, e.receipt.settings!.bitrateKbps)],
          [(ExportFileState.ready, 320), (ExportFileState.replaced, 192)]);
    });
  });

  group('receipts', () {
    test('are all kept when exports finish together while edits are being saved', () async {
      const jobs = 8;
      final pr = project('p1');
      await ProjectStore.instance.save(pr);
      final started = [for (var i = 0; i < jobs; i++) Completer<void>()];
      final go = Completer<void>();
      var n = 0;
      ffmpeg.onRun = (_) async {
        started[n++].complete();
        await go.future;
      };
      final exports = [
        for (var i = 0; i < jobs; i++)
          exporter(intoProject: i.isEven).run(pr, ExportSettings(format: AudioFormat.wav)),
      ];
      await Future.wait(started.map((c) => c.future));
      go.complete();
      final saves = [for (var i = 0; i < 20; i++) ProjectStore.instance.save(pr..title = 'Title $i')];
      final results = await Future.wait(exports);
      await Future.wait(saves);

      final folder = ProjectStore.instance.dirFor('p1');
      final saved = jsonDecode(File(p.join(folder.path, 'project.json')).readAsStringSync()) as Map;
      expect(saved['title'], 'Title 19');
      await ProjectStore.init();
      expect(ProjectStore.instance.projects.single.segments, hasLength(2));
      final found = await previousExports('p1');
      expect(found.map((e) => e.receipt.path).toSet(), results.map((r) => r.audioPath).toSet());
      expect(found, hasLength(jobs));
      expect(found.map((e) => e.state), everyElement(ExportFileState.ready));
      expect(folder.listSync(recursive: true).where((e) => e.path.endsWith('.tmp')), isEmpty);
    });

    test('do not change the project itself, and older projects load as before', () async {
      final pr = project('p1');
      await ProjectStore.instance.save(pr);
      final json = File(p.join(ProjectStore.instance.dirFor('p1').path, 'project.json'));
      final before = json.readAsStringSync();
      await exporter().run(pr, ExportSettings());
      expect(json.readAsStringSync(), before);
      await ProjectStore.init();
      expect(ProjectStore.instance.projects.single.title, 'Al-Mulk');
    });

    test('that are broken, another project\'s, or point outside the exports folder are skipped', () async {
      final r = await exporter(intoProject: true).run(project('p1'), ExportSettings());
      final folder = receiptsDir('p1');
      final good = jsonDecode(folder.listSync().whereType<File>().single.readAsStringSync()) as Map<String, dynamic>;
      expect(good['file'], p.basename(r.audioPath));
      expect(good, isNot(contains('path')));
      void put(String name, Object? json) => File(p.join(folder.path, name)).writeAsStringSync(jsonEncode(json));
      File(p.join(folder.path, 'broken.json')).writeAsStringSync('{"project": "p1"');
      put('list.json', [1, 2]);
      put('foreign.json', {...good, 'project': 'p2', 'file': 'theirs.mp3'});
      put('outside.json', {...good, 'file': '../project.json'});
      put('nested.json', {...good, 'file': 'a/b.mp3'});
      put('parent.json', {...good, 'file': '..'});
      put('unknown.json', {...good, 'kind': 'hologram'});
      put('half.tmp', good);
      expect(await listed('p1'), ['Al-Mulk.mp3 audio ready']);
    });

    test('go with a deleted project, while files outside it stay', () async {
      final pr = project('p1');
      await ProjectStore.instance.save(pr);
      final outside = await exporter().run(pr, ExportSettings());
      final inside = await exporter(intoProject: true).run(pr, ExportSettings());
      await ProjectStore.instance.delete(pr);
      expect(File(outside.audioPath).existsSync(), isTrue);
      expect(File(inside.audioPath).existsSync(), isFalse);
      // One arriving late doesn't bring the project back.
      await ProjectStore.instance.addReceipt(outside.files.single);
      expect(ProjectStore.instance.dirFor('p1').existsSync(), isFalse);
      expect(await previousExports('p1'), isEmpty);
    });

    test('that cannot be written never fail the export', () async {
      await ProjectStore.instance.createDir('p1');
      File(receiptsDir('p1').path).writeAsStringSync('in the way');
      final r = await exporter().run(project('p1'), ExportSettings());
      expect(File(r.audioPath).existsSync(), isTrue);
      expect(r.notice, contains('could not be added'));
      // Inside the project it's found anyway.
      final inside = await exporter(intoProject: true).run(project('p1'), ExportSettings());
      expect(inside.notice, isNull);
      expect(await listed('p1'), ['Al-Mulk.mp3 audio ready']);
    });

    test('are not read or written through a link', () async {
      await exporter(intoProject: true).run(project('p1'), ExportSettings());
      final elsewhere = await receiptsDir('p1').rename(p.join(dir.path, 'receipts elsewhere'));
      await Link(receiptsDir('p1').path).create(elsewhere.path);
      expect(await ProjectStore.instance.receipts('p1'), isEmpty);
      await exporter(intoProject: true).run(project('p1'), ExportSettings());
      expect(elsewhere.listSync(), hasLength(1));
    }, skip: Platform.isWindows ? 'symbolic links need extra rights on Windows' : null);
  });

  test('the summary tells versions apart', () {
    ExportReceipt of(ExportSettings? s, {int? parts, ExportKind kind = ExportKind.audio}) => ExportReceipt(
        projectId: 'p', kind: kind, path: '/x/a', inProject: false, size: 1, modified: DateTime(2026),
        created: DateTime(2026), parts: parts, settings: s);
    expect(exportSummary(of(ExportSettings(format: AudioFormat.flac), parts: 1)), 'FLAC · 1 part');
    expect(exportSummary(of(ExportSettings(), parts: 3)), 'MP3 192 kbps · 3 parts, hard cut');
    expect(
        exportSummary(of(ExportSettings(format: AudioFormat.opus, bitrateKbps: 96, masjidReverb: true,
            reverbAmount: ReverbAmount.strong, fadeEdges: true))),
        'Opus 96 kbps · Whole file · Masjid reverb (strong, sparkle) · Faded in and out');
    expect(exportSummary(of(ExportSettings(video: VideoMode.stillImage, reverbSparkle: false, masjidReverb: true),
        kind: ExportKind.video, parts: 2)), '720p still image · 2 parts, hard cut · Masjid reverb (normal)');
    expect(exportSummary(of(null)), isNull);
  });

  group('screens', () {
    /// Lets file work finish, one step at a time, without moving the test's
    /// clock.
    Future<void> settle(WidgetTester t) async {
      for (var i = 0; i < 80; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 4)));
        await t.pump();
      }
    }

    Future<void> show(WidgetTester t, Widget screen) async {
      t.view.physicalSize = const Size(1000, 3200);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      // Starts afresh, without screens left open before.
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(MaterialApp(home: screen));
      await settle(t);
    }

    /// Answers a plugin's calls and remembers them.
    List<MethodCall> answer(WidgetTester t, String channel, Object? reply) {
      final calls = <MethodCall>[];
      final c = MethodChannel(channel);
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(c, (call) async {
        calls.add(call);
        return reply;
      });
      addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(c, null));
      return calls;
    }

    testWidgets("a project's menu leads to its exports, which can be saved and shared on a phone", (t) async {
      final saves = answer(t, 'quran_clipper/file_save', {'status': 'saved'});
      final shares = answer(t, 'dev.fluttercommunity.plus/share', 'done');
      late Directory exports;
      await t.runAsync(() async => exports = await olderExports('old', {'Al-Mulk.mp3': 'sound'}));
      final file = p.join(exports.path, 'Al-Mulk.mp3');
      await show(t, HomeScreen(receiveShares: false));
      await t.tap(find.byType(PopupMenuButton<String>));
      await t.pumpAndSettle();
      expect(find.text('Delete'), findsOneWidget);
      await t.tap(find.text('Previous exports'));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      await settle(t);
      expect(find.byType(PreviousExportsScreen), findsOneWidget);
      expect(find.text('Al-Mulk.mp3'), findsOneWidget);
      expect(find.text('The settings used were not recorded'), findsOneWidget);

      await show(t, PreviousExportsScreen(project: project('old'), desktop: false));
      await t.tap(find.text('Save'));
      await settle(t);
      expect((saves.single.arguments as Map)['sourcePath'], file);
      expect(find.text('Saved'), findsOneWidget);
      await t.tap(find.text('Share'));
      await settle(t);
      expect((shares.single.arguments as Map)['paths'], [file]);
      expect(ffmpeg.runs, 0);
      await t.pumpAndSettle(const Duration(seconds: 5));
    });

    testWidgets('a missing or replaced file is explained, with no way to save or share it', (t) async {
      late ExportResult gone, replaced;
      await t.runAsync(() async {
        gone = await exporter().run(project('p1'), ExportSettings());
        replaced = await exporter().run(project('p1'), ExportSettings(format: AudioFormat.wav));
        await exporter().run(project('p1'), ExportSettings(format: AudioFormat.flac));
        await File(gone.audioPath).delete();
        await File(replaced.audioPath).writeAsString('something else entirely');
      });
      await show(t, PreviousExportsScreen(project: project('p1'), desktop: true));
      expect(find.textContaining('no longer in ${p.dirname(gone.audioPath)}'), findsOneWidget);
      expect(find.textContaining('not the one exported here'), findsOneWidget);
      expect(find.text('Al-Mulk.mp3'), findsOneWidget);
      expect(find.text('Open folder'), findsNWidgets(2));
      expect(find.text('Open'), findsOneWidget, reason: 'only the one still there');
      expect(find.text('Share'), findsOneWidget);
    });

    testWidgets('a file that goes while the list is open is explained instead of failing', (t) async {
      final saves = answer(t, 'quran_clipper/file_save', {'status': 'saved'});
      late ExportResult r;
      await t.runAsync(() async => r = await exporter(intoProject: true).run(project('p1'), ExportSettings()));
      await show(t, PreviousExportsScreen(project: project('p1'), desktop: false));
      await t.runAsync(() => File(r.audioPath).delete());
      await t.tap(find.text('Save'));
      await settle(t);
      expect(saves, isEmpty);
      expect(find.textContaining('no longer in the app'), findsOneWidget);
      expect(find.text('Save'), findsNothing);
      expect(find.text('Share'), findsNothing);
      expect(find.text('Open folder'), findsNothing);
    });

    testWidgets('a save that fails says why', (t) async {
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('quran_clipper/file_save'),
          (_) async => throw PlatformException(code: 'save_failed', message: 'No space left'));
      addTearDown(() => t.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('quran_clipper/file_save'), null));
      await t.runAsync(() => exporter(intoProject: true).run(project('p1'), ExportSettings()));
      await show(t, PreviousExportsScreen(project: project('p1'), desktop: false));
      await t.tap(find.text('Save'));
      await settle(t);
      expect(find.text('Could not save: No space left'), findsOneWidget);
      expect(find.text('Save'), findsOneWidget, reason: 'to try again');
    });

    testWidgets('a project with no exports says so, and what a computer cannot list', (t) async {
      await show(t, PreviousExportsScreen(project: project('none'), desktop: true));
      expect(find.textContaining('No previous exports of "Al-Mulk" yet'), findsOneWidget);
      expect(find.textContaining('earlier versions'), findsOneWidget);
      await show(t, PreviousExportsScreen(project: project('none'), desktop: false));
      expect(find.textContaining('earlier versions'), findsNothing);
    });

    testWidgets('the export screen shows them on reopening, and as soon as there is a first one', (t) async {
      final pr = project('p1');
      await show(t, ExportScreen(project: pr));
      expect(find.text('Previous exports'), findsNothing);
      await t.tap(find.text('Export MP3'));
      await settle(t);
      await t.pump(const Duration(seconds: 1));
      expect(find.textContaining('Done: 0:05 long'), findsOneWidget);
      expect(find.text('Al-Mulk.mp3'), findsOneWidget, reason: 'the result, with its actions');
      expect(find.text('Share'), findsOneWidget);
      expect(find.textContaining('1 file · latest'), findsOneWidget);

      await show(t, ExportScreen(project: pr));
      expect(find.textContaining('Done'), findsNothing);
      await t.tap(find.text('Previous exports'));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      await settle(t);
      expect(find.byType(PreviousExportsScreen), findsOneWidget);
      expect(find.text('Al-Mulk.mp3'), findsOneWidget);
      expect(find.text('MP3 192 kbps · 2 parts, hard cut'), findsOneWidget);
      expect(find.textContaining('Audio · 5s · '), findsOneWidget);
    });
  });
}
