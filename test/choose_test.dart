import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/platform/ffmpeg_runner.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:quran_clipper/services/exporter.dart';
import 'package:quran_clipper/ui/choose_screen.dart';
import 'package:quran_clipper/ui/export_screen.dart';
import 'package:quran_clipper/ui/mark_screen.dart';
import 'package:quran_clipper/ui/stall_hint.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePaths extends Fake with MockPlatformInterfaceMixin implements PathProviderPlatform {
  _FakePaths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getDownloadsPath() async => path;
}

/// An ffmpeg that sits there until told otherwise.
class _HeldRunner extends FfmpegRunner {
  final finish = Completer<void>();
  void Function(double seconds)? progress;

  @override
  Future<void> run(List<String> args, {void Function(double seconds)? onProgress, CancelHandle? cancel}) {
    progress = onProgress;
    return finish.future;
  }

  @override
  Future<MediaInfo> probe(String path) async => const MediaInfo(duration: 1, hasAudio: true, hasVideo: false);
}

Project sample({double duration = 600, List<Segment>? segments, bool reverbOnly = false, String? audioPath}) => Project(
      id: 'p',
      title: 'Surah Ar-Rahman',
      audioPath: audioPath ?? '/nowhere/source.mp3',
      duration: duration,
      segments: segments,
      reverbOnly: reverbOnly,
    );

void main() {
  late Directory dir;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('qc_choose');
    PathProviderPlatform.instance = _FakePaths(dir.path);
    await ProjectStore.init();
  });
  tearDownAll(() => dir.delete(recursive: true));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
  });

  /// Tall enough that the whole screen is built, not just what's scrolled to.
  Future<void> show(WidgetTester t, Widget screen) async {
    t.view.physicalSize = const Size(1000, 3000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(home: screen));
    await t.pump();
  }

  /// Lets the export's file work finish, without moving the test's clock.
  Future<void> reachFfmpeg(WidgetTester t, _HeldRunner held) async {
    for (var i = 0; i < 100 && held.progress == null; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    expect(held.progress, isNotNull);
  }

  group('project', () {
    test('using the whole file makes one part covering all of it', () {
      final p = sample()..useWholeFile();
      expect(p.reverbOnly, isTrue);
      expect(p.segments.single.start, 0);
      expect(p.segments.single.end, 600);
    });

    test('switching to clipping starts with no parts', () {
      final p = sample()
        ..useWholeFile()
        ..useForClipping();
      expect(p.reverbOnly, isFalse);
      expect(p.segments, isEmpty);
    });

    test('reverb-only survives saving, and older projects load as clips', () {
      final p = sample()..useWholeFile();
      final back = Project.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
      expect(back.reverbOnly, isTrue);
      expect(back.segments, hasLength(1));

      final old = p.toJson()..remove('reverbOnly');
      expect(Project.fromJson(old).reverbOnly, isFalse);
    });

    test('the right screen opens for each kind of project', () {
      expect(screenFor(sample()), isA<ChooseScreen>());
      expect(screenFor(sample(segments: [Segment(id: 'a', start: 1, end: 2)])), isA<MarkScreen>());
      expect(screenFor(sample()..useWholeFile()), isA<ExportScreen>());
    });
  });

  group('keep recording as is', () {
    test('mode survives saving, reopens directly, and resets for editing', () {
      final project = sample(duration: 0)..useOriginal();
      final restored = Project.fromJson(jsonDecode(jsonEncode(project.toJson())) as Map<String, dynamic>);
      expect(restored.keepOriginal, isTrue);
      expect(restored.reverbOnly, isFalse);
      expect(restored.segments, isEmpty);
      expect(screenFor(restored), isA<ExportScreen>());
      final old = project.toJson()..remove('keepOriginal');
      expect(Project.fromJson(old).keepOriginal, isFalse);
      restored.useWholeFile();
      expect(restored.keepOriginal, isFalse);
      expect(restored.reverbOnly, isTrue);
      restored.useOriginal();
      restored.useForClipping();
      expect(restored.keepOriginal, isFalse);
      expect(restored.reverbOnly, isFalse);
    });

    testWidgets('third choice saves mode and hides all sound/format settings', (t) async {
      SettingsStore.instance.exportDefaults = ExportSettings(
          masjidReverb: true, normalize: true, fadeEdges: true, join: JoinMode.crossfade);
      final project = sample(duration: 0);
      await show(t, ChooseScreen(project: project));
      await t.runAsync(() async {
        await t.tap(find.text('Keep recording as is'));
        await t.pump();
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await t.pumpAndSettle();
      expect(find.byType(ExportScreen), findsOneWidget);
      expect(project.keepOriginal, isTrue);
      expect(find.text('Save unchanged copy'), findsOneWidget);
      expect(find.text('Audio format'), findsNothing);
      expect(find.text('Normalise final audio'), findsNothing);
      expect(find.text('Masjid reverb'), findsNothing);
      expect(find.text('Between parts'), findsNothing);
      expect(find.text('Export and upload to YouTube'), findsNothing);
      expect(SettingsStore.instance.exportDefaults.masjidReverb, isTrue);
      final saved = await t.runAsync(() => File('${dir.path}/Quran Clipper/projects/p/project.json').readAsString());
      expect((jsonDecode(saved!) as Map)['keepOriginal'], isTrue);
    });

    test('copies exact bytes and ignores editing defaults without calling FFmpeg', () async {
      final source = File('${dir.path}/untouched.wav');
      final bytes = List<int>.generate(180000, (i) => i % 256);
      await source.writeAsBytes(bytes);
      final project = Project(id: 'original', title: 'Unchanged', audioPath: source.path, duration: 13.75)
        ..useOriginal();
      final prior = FfmpegRunner.instance;
      final held = _HeldRunner();
      FfmpegRunner.instance = held;
      addTearDown(() => FfmpegRunner.instance = prior);
      final settings = ExportSettings(masjidReverb: true, normalize: true,
          fadeEdges: true, join: JoinMode.crossfade, video: VideoMode.stillImage);
      Future<ExportResult> copy() => Exporter(onStatus: (_) {}, onProgress: (_) {}).run(project, settings);
      final first = await copy();
      final second = await copy();
      expect(first.audioPath, endsWith('.wav'));
      expect(first.audioPath, isNot(source.path));
      expect(second.audioPath, isNot(first.audioPath));
      expect(await File(first.audioPath).readAsBytes(), bytes);
      expect(await File(second.audioPath).readAsBytes(), bytes);
      expect(await source.readAsBytes(), bytes);
      expect(first.duration, 13.75);
      expect(first.videoPath, isNull);
      expect(held.progress, isNull);
    });

    test('a local video is copied once with picture and sound intact', () async {
      final source = File('${dir.path}/untouched.mp4');
      await source.writeAsBytes([1, 2, 3, 4]);
      final project = Project(id: 'original-video', title: 'Original video',
          audioPath: source.path, videoPath: source.path)..useOriginal();
      final result = await Exporter(onStatus: (_) {}, onProgress: (_) {}).run(project, ExportSettings());
      expect(result.videoPath, result.audioPath);
      expect(result.videoPath, endsWith('.mp4'));
      expect(await File(result.videoPath!).readAsBytes(), [1, 2, 3, 4]);
    });

    test('cancel removes partial copies and leaves source and previous exports intact', () async {
      final source = File('${dir.path}/cancel-original.wav');
      final bytes = List<int>.filled(250000, 7);
      await source.writeAsBytes(bytes);
      final project = Project(id: 'cancel-original', title: 'Cancel original', audioPath: source.path)..useOriginal();
      final outputDir = await desktopExportDir();
      final before = outputDir.listSync().map((e) => e.path).toSet();
      final cancel = CancelHandle();
      await expectLater(Exporter(onStatus: (_) {}, onProgress: (_) => cancel.cancel(), cancel: cancel)
          .run(project, ExportSettings()), throwsA(isA<CancelledException>()));
      expect(await source.readAsBytes(), bytes);
      expect(outputDir.listSync().map((e) => e.path).toSet(), before);
    });
  });

  group('settings', () {
    test('a whole file forces the reverb on and needs no join', () {
      final s = ExportSettings(join: JoinMode.crossfade, reverbAmount: ReverbAmount.strong).forWholeFile();
      expect(s.masjidReverb, isTrue);
      expect(s.join, JoinMode.hardCut);
      expect(s.reverbAmount, ReverbAmount.strong);
    });

    test('defaults saved from the reverb screen leave ordinary exports alone', () {
      final saved = ExportSettings(join: JoinMode.gap, joinSeconds: 2);
      final chosen = saved.forWholeFile()
        ..reverbAmount = ReverbAmount.light
        ..reverbSparkle = false
        ..format = AudioFormat.flac;
      final next = chosen.defaultsKeeping(saved);
      expect(next.masjidReverb, isFalse);
      expect(next.join, JoinMode.gap);
      expect(next.joinSeconds, 2);
      expect(next.reverbAmount, ReverbAmount.light);
      expect(next.reverbSparkle, isFalse);
      expect(next.format, AudioFormat.flac);
    });
  });

  group('choice screen', () {
    testWidgets('offers all three choices and shows the length', (t) async {
      await show(t, ChooseScreen(project: sample()));
      expect(find.text('Mark and clip'), findsOneWidget);
      expect(find.text('Just add reverb'), findsOneWidget);
      expect(find.text('Keep recording as is'), findsOneWidget);
      expect(find.text('10m 0s'), findsOneWidget);
    });

    testWidgets('Just add reverb goes straight to the reverb screen', (t) async {
      final p = sample();
      await show(t, ChooseScreen(project: p));
      await t.runAsync(() async {
        await t.tap(find.text('Just add reverb'));
        await t.pump();
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await t.pumpAndSettle();
      expect(find.byType(ExportScreen), findsOneWidget);
      expect(p.reverbOnly, isTrue);
      expect(p.segments, hasLength(1));
      expect(File('${dir.path}/Quran Clipper/projects/p/project.json').existsSync(), isTrue);
    });

    testWidgets("can't go straight to reverb when the length is unknown", (t) async {
      final p = sample(duration: 0);
      await show(t, ChooseScreen(project: p));
      await t.tap(find.text('Just add reverb'), warnIfMissed: false);
      await t.pump();
      expect(find.byType(ChooseScreen), findsOneWidget);
      expect(p.reverbOnly, isFalse);
      expect(find.textContaining("couldn't be read"), findsOneWidget);
    });
  });

  group('delete warning', () {
    test('on a phone it says exports inside the app go too', () {
      final w = deleteWarning('Surah', exportsInProject: true);
      expect(w, contains('any exports inside the app'));
      expect(w, contains('saved or shared elsewhere are kept'));
      expect(w, isNot(contains('Files you exported are kept')));
    });

    test('on a computer exports are safe', () {
      expect(deleteWarning('Surah', exportsInProject: false), contains('Files you exported are kept'));
    });
  });

  group('waiting to start', () {
    test('only macOS talks about a permission request', () {
      expect(stallHintText(macOS: true), contains('choose Allow'));
      expect(stallHintText(macOS: false), isNot(contains('Allow')));
    });

    testWidgets('explains after a while at 0%, and goes once it gets moving', (t) async {
      final held = _HeldRunner();
      final before = FfmpegRunner.instance;
      FfmpegRunner.instance = held;
      addTearDown(() => FfmpegRunner.instance = before);

      // The export checks the recording is there before starting ffmpeg.
      final source = File('${dir.path}/source.mp3')..writeAsStringSync('sound');
      await show(t, ExportScreen(project: sample(segments: [Segment(id: 'a', start: 1, end: 2)], audioPath: source.path)));
      await t.tap(find.text('Export MP3'));
      await reachFfmpeg(t, held);
      expect(find.byType(StallHint), findsNothing);

      await t.pump(stallHintAfter + const Duration(seconds: 1));
      expect(find.byType(StallHint), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);

      held.progress!(0.5);
      await t.pump();
      expect(find.byType(StallHint), findsNothing);

      held.finish.completeError(CancelledException());
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await t.pump(const Duration(seconds: 1));
      // Cancelling is said plainly, instead of the card just disappearing.
      expect(find.text('Export cancelled. Nothing was saved.'), findsOneWidget);
    });

    testWidgets('stays quiet when an export gets going straight away', (t) async {
      final held = _HeldRunner();
      final before = FfmpegRunner.instance;
      FfmpegRunner.instance = held;
      addTearDown(() => FfmpegRunner.instance = before);

      // The export checks the recording is there before starting ffmpeg.
      final source = File('${dir.path}/source.mp3')..writeAsStringSync('sound');
      await show(t, ExportScreen(project: sample(segments: [Segment(id: 'a', start: 1, end: 2)], audioPath: source.path)));
      await t.tap(find.text('Export MP3'));
      await reachFfmpeg(t, held);
      held.progress!(0.5);
      await t.pump(stallHintAfter + const Duration(seconds: 1));
      expect(find.byType(StallHint), findsNothing);

      held.finish.completeError(CancelledException());
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await t.pump(const Duration(seconds: 1));
    });
  });

  group('reverb screen', () {
    testWidgets('leads with the reverb and hides what a whole file does not need', (t) async {
      await show(t, ExportScreen(project: sample()..useWholeFile()));
      expect(find.text('Masjid reverb'), findsOneWidget); // The title, not a switch.
      expect(find.text('Clip instead'), findsOneWidget);
      expect(find.text('Whole file → 10:09 long'), findsOneWidget);
      expect(find.text('Between parts'), findsNothing);
      expect(find.text('Amount'), findsOneWidget);
      expect(find.text('Sparkle'), findsOneWidget);
      expect(find.text('Hear a 20-second preview'), findsOneWidget);
      expect(find.text('Export MP3'), findsOneWidget);
      expect(find.text('Export and upload to YouTube'), findsOneWidget);
      expect(t.getTopLeft(find.text('Amount')).dy, lessThan(t.getTopLeft(find.text('Audio format')).dy));
    });

    testWidgets('the normal export screen is as it was', (t) async {
      final p = sample(segments: [Segment(id: 'a', start: 1, end: 2)]);
      await show(t, ExportScreen(project: p));
      expect(find.text('Export'), findsOneWidget);
      expect(find.text('Clip instead'), findsNothing);
      expect(find.text('Between parts'), findsOneWidget);
      expect(find.text('Masjid reverb'), findsOneWidget); // The switch.
      expect(find.text('Amount'), findsNothing);
      expect(find.text('1 part → 0:01 long'), findsOneWidget);
    });
  });

  group('normalise final audio', () {
    final screens = <String, Project Function()>{
      'clipping': () => sample(segments: [Segment(id: 'a', start: 1, end: 2), Segment(id: 'b', start: 5, end: 9)]),
      'reverb-only': () => sample()..useWholeFile(),
    };
    final tile = find.widgetWithText(SwitchListTile, 'Normalise final audio');

    /// Opens the screen afresh, with the defaults read back from storage.
    Future<void> reopen(WidgetTester t, Project p) async {
      await t.pumpWidget(const SizedBox());
      await SettingsStore.init();
      await show(t, ExportScreen(project: p));
    }

    for (final MapEntry(key: name, value: project) in screens.entries) {
      testWidgets('the $name screen says it adjusts the whole export, not each part', (t) async {
        await show(t, ExportScreen(project: project()));
        expect(tile, findsOneWidget);
        expect(
          find.descendant(of: tile, matching: find.text('Adjusts overall loudness. Quiet parts may still sound quieter.')),
          findsOneWidget,
        );
        expect(find.textContaining('Even out'), findsNothing);
        expect(find.textContaining('different levels'), findsNothing);
      });

      testWidgets('the $name screen toggles it, saves it as a default and reopens with it', (t) async {
        await show(t, ExportScreen(project: project()));
        expect(t.widget<SwitchListTile>(tile).value, isFalse, reason: 'off unless chosen');

        for (final on in [true, false]) {
          await t.tap(tile);
          await t.pump();
          expect(t.widget<SwitchListTile>(tile).value, on);
          expect(SettingsStore.instance.exportDefaults.normalize, !on, reason: 'only saved when asked');

          await t.tap(find.text('Make these my defaults'));
          await t.pump();
          await reopen(t, project());
          expect(t.widget<SwitchListTile>(tile).value, on);
        }
      });

      testWidgets('the $name screen still reads defaults saved before the switch was renamed', (t) async {
        SharedPreferences.setMockInitialValues({'exportDefaults': '{"format":"flac","normalize":true}'});
        await reopen(t, project());
        expect(t.widget<SwitchListTile>(tile).value, isTrue);
        expect(find.text('Export FLAC'), findsOneWidget);
      });
    }
  });
}
