import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:quran_clipper/core/ayah_timing.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:quran_clipper/services/timing_sheet_file.dart';
import 'package:quran_clipper/services/waveform.dart';
import 'package:quran_clipper/ui/ayah_timing_screen.dart';
import 'package:quran_clipper/ui/mark_screen.dart';
import 'package:quran_clipper/ui/part_playback.dart';
import 'package:quran_clipper/ui/project_saver.dart';
import 'package:quran_clipper/ui/timing_sheet_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ayah_fixture.dart';

class _Paths extends Fake with MockPlatformInterfaceMixin implements PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getDownloadsPath() async => p.join(path, 'Downloads');
}

/// The app's real playback logic on a pretend player, with a clock the test
/// moves by hand and seeks that are carried out at once.
class _Rig {
  _Rig({double at = 0}) {
    playback = PartPlayback(
      seek: (t) async => seeks.add(t),
      play: () => _setPlaying(true),
      pause: () => _setPlaying(false),
      // As the editor does it.
      onPart: (s) {
        position.value = playback.position;
        part.value = s.id;
      },
      onStopped: () => position.value = playback.position,
      clock: () => now,
    );
    if (at > 0) seek(at);
  }

  late final PartPlayback playback;
  var now = DateTime(2026);
  final seeks = <double>[];
  final position = ValueNotifier<double>(0);
  final playing = ValueNotifier<bool>(false);
  final part = ValueNotifier<String?>(null);

  void _setPlaying(bool v) {
    playback.onPlaying(v);
    playing.value = v;
  }

  /// The player says where it is, between two frames.
  void report(double at) {
    playback.onPosition(at);
    if (!playing.value) position.value = playback.position;
  }

  void seek(double t) {
    playback.userSeek(t);
    position.value = playback.position;
  }

  TimingPlayer get player => TimingPlayer(
        position: position,
        playing: playing,
        part: part,
        play: (parts) {
          playback.playQueue(parts);
          position.value = playback.position;
        },
        pause: () {
          _setPlaying(false);
          playback.stop();
        },
        seek: seek,
        tick: () => position.value = playback.tick(),
      );
}

void main() {
  late Directory dir;
  final saves = <String>[];

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('qc ayah ');
    PathProviderPlatform.instance = _Paths(dir.path);
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    await ProjectStore.init();
    saves.clear();
  });
  tearDown(() => dir.delete(recursive: true));

  void size(WidgetTester t, Size s) {
    t.view.physicalSize = s;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
  }

  Future<void> show(
    WidgetTester t,
    Project project,
    _Rig rig, {
    Size at = const Size(1400, 900),
    ExportSettings? settings,
    SaveSheet? saveSheet,
    ProjectSaver? saver,
  }) async {
    size(t, at);
    await t.pumpWidget(MaterialApp(
      home: AyahTimingScreen(
        project: project,
        player: rig.player,
        saver: saver ?? ProjectSaver(() async => saves.add(jsonEncode(project.toJson()))),
        settings: settings ?? ExportSettings(),
        saveSheet: saveSheet ?? (_, _) async => null,
      ),
    ));
    await t.pump();
  }

  /// Plays on for [seconds], a tenth at a time.
  Future<void> listen(WidgetTester t, _Rig rig, double seconds) async {
    for (var i = 0; i < (seconds * 10).round(); i++) {
      rig.now = rig.now.add(const Duration(milliseconds: 100));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// Taps what is in view already, as a finger would, without scrolling.
  Future<void> press(WidgetTester t, Finder what) async {
    expect(what.hitTestable(), findsOneWidget);
    await t.tap(what);
    await t.pump();
  }

  Future<void> tap(WidgetTester t, String text) => press(t, find.text(text));

  Future<void> key(WidgetTester t, LogicalKeyboardKey k, {LogicalKeyboardKey? hold}) async {
    if (hold != null) await t.sendKeyDownEvent(hold);
    await t.sendKeyEvent(k);
    if (hold != null) await t.sendKeyUpEvent(hold);
    await t.pump();
  }

  Finder field(String label) => find.widgetWithText(TextField, label);

  Future<void> enter(WidgetTester t, String surah, String ayah) async {
    await t.enterText(field('Surah'), surah);
    await t.enterText(field('Ayah'), ayah);
    await t.tap(find.text('Set'));
    await t.pumpAndSettle();
  }

  String now(WidgetTester t) => t.widget<Text>(find.byKey(const ValueKey('now'))).data!;
  String selected(WidgetTester t) => t.widget<Text>(find.byKey(const ValueKey('selected'))).data!;

  List<String> marks(Project project) => [
        for (final s in project.segments)
          for (final c in cuesIn(project.cues, s.id))
            '${s.id} ${c.sourceTime.toStringAsFixed(1)} ${c.ref ?? 'blank'}',
      ];

  /// Two marked parts and nothing timed yet.
  Project untimed() => ayahFixture()..cues = [];

  /// What the fixture's reciter does: an ayah, twice more with a pause
  /// between, then the next ayah in the second part.
  const recited = ['a 10.0 2:255', 'a 16.0 2:255', 'a 22.0 blank', 'a 28.0 2:255', 'b 101.0 2:256'];

  testWidgets('touch: times a repeat, a pause and a second part while listening', (t) async {
    final project = untimed();
    final parts = jsonEncode([for (final s in project.segments) s.toJson()]);
    final rig = _Rig();
    await show(t, project, rig, at: const Size(390, 844));
    expect(now(t), 'Not marked');

    await tap(t, 'Choose reference');
    await t.pumpAndSettle();
    expect(find.text('Starting reference'), findsOneWidget);
    await enter(t, '2', '255');
    expect(now(t), '2:255');

    await t.tap(find.byTooltip('Play (Space)'));
    await t.pump();
    expect(rig.playing.value, isTrue);
    await listen(t, rig, 6);
    await tap(t, 'Repeat');
    expect(now(t), '2:255 · 2nd time');
    await listen(t, rig, 6);
    await tap(t, 'Blank');
    expect(now(t), 'Blank');
    await listen(t, rig, 6);
    await tap(t, 'Repeat');
    expect(now(t), '2:255 · 3rd time');
    // On into the second part, which starts unmarked.
    await listen(t, rig, 12);
    expect(rig.part.value, 'b');
    expect(now(t), 'Not marked');
    await listen(t, rig, 1);
    await tap(t, 'Next ayah');
    expect(now(t), '2:256');
    expect(rig.playing.value, isTrue, reason: 'marking never stops the audio');
    expect(marks(project), recited);
    expect({for (final c in project.cues) c.id}, hasLength(5));
    expect(jsonEncode([for (final s in project.segments) s.toJson()]), parts);

    await t.tap(find.byTooltip('Pause (Space)'));
    await t.pump(const Duration(seconds: 1));
    expect(Project.fromJson(jsonDecode(saves.last) as Map<String, dynamic>).cues, hasLength(5));
  });

  testWidgets('keyboard: the same, without touching anything', (t) async {
    final project = untimed();
    final rig = _Rig();
    await show(t, project, rig);
    await key(t, LogicalKeyboardKey.keyS);
    await t.pumpAndSettle();
    await enter(t, '2', '255');
    await key(t, LogicalKeyboardKey.space);
    expect(rig.playing.value, isTrue);
    await listen(t, rig, 6);
    await key(t, LogicalKeyboardKey.keyR);
    await listen(t, rig, 6);
    await key(t, LogicalKeyboardKey.keyB);
    await listen(t, rig, 6);
    await key(t, LogicalKeyboardKey.keyR);
    await listen(t, rig, 13);
    await key(t, LogicalKeyboardKey.keyN);
    await key(t, LogicalKeyboardKey.space);
    expect(rig.playing.value, isFalse);
    expect(marks(project), recited);

    // Back to the third time and correct it: nothing else moves.
    await key(t, LogicalKeyboardKey.arrowUp);
    expect(selected(t), '2:255 · 3rd time');
    expect(rig.position.value, closeTo(28, 1e-6));
    await key(t, LogicalKeyboardKey.bracketLeft);
    await key(t, LogicalKeyboardKey.bracketLeft);
    expect(marks(project), [...recited]..[3] = 'a 27.8 2:255');
    await key(t, LogicalKeyboardKey.arrowRight, hold: LogicalKeyboardKey.shiftLeft);
    await key(t, LogicalKeyboardKey.keyM);
    expect(marks(project), [...recited]..[3] = 'a 32.8 2:255');

    await key(t, LogicalKeyboardKey.keyT);
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), '0:28.5');
    await t.tap(find.text('Set'));
    await t.pumpAndSettle();
    expect(marks(project), [...recited]..[3] = 'a 28.5 2:255');

    // Undo and redo, one correction at a time.
    await key(t, LogicalKeyboardKey.keyZ, hold: LogicalKeyboardKey.controlLeft);
    expect(marks(project)[3], 'a 32.8 2:255');
    await key(t, LogicalKeyboardKey.keyY, hold: LogicalKeyboardKey.controlLeft);
    expect(marks(project)[3], 'a 28.5 2:255');
    await key(t, LogicalKeyboardKey.delete);
    expect(marks(project), hasLength(4));
    await t.pump(const Duration(seconds: 1));
  });

  testWidgets('touch: goes back and corrects one boundary', (t) async {
    final project = ayahFixture();
    final rig = _Rig(at: 30);
    await show(t, project, rig, at: const Size(390, 844));
    final before = marks(project);
    expect(now(t), '2:255 · 3rd time');

    await press(t, find.byTooltip('Previous cue (↑)'));
    expect(selected(t), '2:255 · 3rd time', reason: 'the last one heard');
    await press(t, find.byTooltip('Previous cue (↑)'));
    await press(t, find.byTooltip('Previous cue (↑)'));
    expect(selected(t), '2:255 · 2nd time · again');
    await press(t, find.byTooltip('0.1s later (])'));
    expect(marks(project), [...before]..[1] = 'a 16.1 2:255');
    await press(t, find.byTooltip('Forward 1s'));
    await tap(t, 'Set to playhead');
    expect(marks(project), [...before]..[1] = 'a 17.1 2:255');

    // Past the cue after it: refused, with where it can go.
    await tap(t, 'Starts 0:17.10');
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), '23');
    await t.tap(find.text('Set'));
    await t.pumpAndSettle();
    expect(find.textContaining('It can go from 0:10.05 to 0:21.95'), findsOneWidget);
    expect(marks(project)[1], 'a 17.1 2:255');

    await tap(t, 'Change reference');
    await t.pumpAndSettle();
    await enter(t, '2', '256');
    expect(marks(project), [...before]..[1] = 'a 17.1 2:256');
    expect(cueOf(project, 'two').label, 'again');
    await t.pump(const Duration(seconds: 5));
  });

  testWidgets('hears a boundary by playing two seconds either side', (t) async {
    final rig = _Rig(at: 30);
    await show(t, ayahFixture(), rig);
    await key(t, LogicalKeyboardKey.arrowUp);
    await key(t, LogicalKeyboardKey.keyH);
    expect(rig.playing.value, isTrue);
    expect(rig.position.value, 26);
    await listen(t, rig, 4.2);
    expect(rig.playing.value, isFalse);
    expect(rig.position.value, 30);
  });

  testWidgets('seeking while playing still stops at the end of the parts', (t) async {
    final rig = _Rig();
    await show(t, ayahFixture(), rig);
    await key(t, LogicalKeyboardKey.space);
    await key(t, LogicalKeyboardKey.pageDown);
    expect(rig.position.value, 100);
    for (var i = 0; i < 3; i++) {
      await key(t, LogicalKeyboardKey.arrowRight, hold: LogicalKeyboardKey.shiftLeft);
    }
    expect(rig.playing.value, isTrue);
    await listen(t, rig, 5.2);
    expect(rig.playing.value, isFalse);
    expect(rig.position.value, 120);
    expect(rig.seeks.where((s) => s > 120), isEmpty);
  });

  group('a tap as one part gives way to the next', () {
    // Reordered, so the next part is earlier in the recording.
    Project reordered() => untimed()..segments = ayahFixture().segments.reversed.toList();

    testWidgets('counts for the new part, in the very frame it starts', (t) async {
      final project = reordered();
      final rig = _Rig();
      await show(t, project, rig);
      await key(t, LogicalKeyboardKey.keyS);
      await t.pumpAndSettle();
      await enter(t, '1', '1');
      await key(t, LogicalKeyboardKey.space);
      await listen(t, rig, 19.9);
      expect(rig.part.value, 'b');
      rig.now = rig.now.add(const Duration(milliseconds: 100));
      await t.pump(const Duration(milliseconds: 100));
      expect(rig.part.value, 'a');
      expect(rig.position.value, 10);
      await key(t, LogicalKeyboardKey.keyN);
      expect(marks(project), ['b 100.0 1:1', 'a 10.0 1:2']);
      expect(now(t), '1:2');
      await t.pump(const Duration(seconds: 1));
    });

    testWidgets('also when the player says so between two frames', (t) async {
      final project = reordered();
      final rig = _Rig();
      await show(t, project, rig);
      await key(t, LogicalKeyboardKey.space);
      await listen(t, rig, 19.9);
      rig.now = rig.now.add(const Duration(milliseconds: 100));
      rig.report(120);
      // No frame has been drawn since.
      await t.sendKeyEvent(LogicalKeyboardKey.keyB);
      await t.pump();
      expect(marks(project), ['a 10.0 blank']);
      await t.pump(const Duration(seconds: 1));
    });
  });

  testWidgets('playing on into a part played before marks that part', (t) async {
    final project = untimed();
    final rig = _Rig();
    await show(t, project, rig);
    await key(t, LogicalKeyboardKey.pageDown);
    await key(t, LogicalKeyboardKey.space);
    await listen(t, rig, 1);
    await key(t, LogicalKeyboardKey.space);
    expect(rig.part.value, 'b');
    // Back by hand to the end of the first part, then play on into the second:
    // the same part as was last played, so the player has nothing new to say.
    await key(t, LogicalKeyboardKey.pageUp);
    for (var i = 0; i < 6; i++) {
      await key(t, LogicalKeyboardKey.arrowRight, hold: LogicalKeyboardKey.shiftLeft);
    }
    expect(rig.position.value, 40);
    await key(t, LogicalKeyboardKey.space);
    expect(rig.position.value, 100);
    await key(t, LogicalKeyboardKey.keyB);
    expect(marks(project), ['b 100.0 blank']);
    await t.pump(const Duration(seconds: 1));
  });

  testWidgets('a part running past the end of the recording can still be played and marked', (t) async {
    final project = untimed()..duration = 30;
    project.segments = [partOf(project, 'a')..end = 30.3];
    final rig = _Rig(at: 30);
    await show(t, project, rig);
    await key(t, LogicalKeyboardKey.keyB);
    expect(project.cues, isEmpty);
    expect(find.textContaining('This is the end of the part'), findsOneWidget);
    await key(t, LogicalKeyboardKey.space);
    expect(rig.position.value, 10, reason: 'from the end, it starts again');
    await t.pump(const Duration(seconds: 5));
  });

  testWidgets('cues saved with the same id are corrected and deleted one at a time', (t) async {
    final json = ayahFixture().toJson();
    for (final c in json['cues'] as List) {
      (c as Map)['id'] = 'same';
    }
    final project = Project.fromJson(json);
    final before = marks(project);
    await show(t, project, _Rig(at: 30));
    expect(t.takeException(), isNull);
    await key(t, LogicalKeyboardKey.arrowUp);
    await key(t, LogicalKeyboardKey.bracketLeft);
    expect(marks(project), [...before]..[3] = 'a 27.9 2:255');
    await key(t, LogicalKeyboardKey.arrowUp);
    await key(t, LogicalKeyboardKey.arrowUp);
    expect(selected(t), '2:255 · 2nd time · again');
    await key(t, LogicalKeyboardKey.delete);
    expect(marks(project), ['a 10.0 2:255', 'a 22.0 blank', 'a 27.9 2:255', 'b 100.0 2:256']);
    await t.pump(const Duration(seconds: 1));
  });

  testWidgets('shows saved timings it could not read until they are removed', (t) async {
    final project = Project.fromJson({
      ...ayahFixture().toJson(),
      'cues': [
        ...ayahFixture().toJson()['cues'] as List,
        {'id': 'x', 'segmentId': 'a', 'sourceTime': 33, 'surah': 2, 'ayah': null},
      ],
    });
    await show(t, project, _Rig(at: 30), at: const Size(390, 844));
    expect(find.text('1 saved timing could not be read. The rest are fine.'), findsOneWidget);
    expect(find.textContaining('"sourceTime":33'), findsOneWidget, reason: 'so it can be marked again');
    await tap(t, 'Sheet');
    await t.pumpAndSettle();
    expect(find.textContaining('1 saved timing could not be read.'), findsOneWidget);
    expect(find.textContaining('Nothing left'), findsNothing);
    await t.pageBack();
    await t.pumpAndSettle();

    await tap(t, 'Remove');
    expect(project.damagedCues, isEmpty);
    expect(project.cues, hasLength(5));
    await t.tap(find.byTooltip('Undo'));
    await t.pump();
    expect(project.damagedCues, hasLength(1));
    await t.tap(find.byTooltip('Redo'));
    await t.pump(const Duration(seconds: 1));
    expect(jsonDecode(saves.last), isNot(containsPair('cues', hasLength(6))));
  });

  testWidgets('a shortcut does nothing else: no pressing the focused button, no key repeat', (t) async {
    final project = ayahFixture();
    final rig = _Rig(at: 30);
    await show(t, project, rig);
    final blank = find.descendant(of: find.byType(FilledButton), matching: find.text('Blank'));
    Focus.of(t.element(blank)).requestFocus();
    await t.pump();
    await t.sendKeyDownEvent(LogicalKeyboardKey.space);
    await t.sendKeyRepeatEvent(LogicalKeyboardKey.space);
    await t.sendKeyUpEvent(LogicalKeyboardKey.space);
    await t.pump();
    expect(rig.playing.value, isTrue, reason: 'held Space plays once');
    expect(project.cues, hasLength(5), reason: 'and leaves Blank alone');
    await key(t, LogicalKeyboardKey.space);
    await key(t, LogicalKeyboardKey.enter);
    expect(project.cues, hasLength(6), reason: 'Enter still presses it');
    await t.pump(const Duration(seconds: 1));
  });

  testWidgets('does not guess: no reference yet, the same spot, and wrong numbers', (t) async {
    final project = untimed();
    await show(t, project, _Rig());
    await tap(t, 'Next ayah');
    await t.pumpAndSettle();
    expect(find.text('Starting reference'), findsOneWidget);
    for (final (surah, ayah) in [('115', '1'), ('0', '1'), ('2', '0'), ('2', '')]) {
      await enter(t, surah, ayah);
      expect(find.text('Enter a surah from 1 to 114 and an ayah from 1.'), findsOneWidget, reason: '$surah:$ayah');
    }
    await enter(t, '114', '1');
    expect(marks(project), ['a 10.0 114:1']);

    await tap(t, 'Next ayah');
    expect(marks(project), hasLength(1), reason: 'two cannot start together');
    expect(find.textContaining('A cue already starts here'), findsOneWidget);
    await t.pump(const Duration(seconds: 5));
  });

  testWidgets('a reference starts where it was asked for, however long typing it takes', (t) async {
    final project = untimed();
    final rig = _Rig();
    await show(t, project, rig);
    await key(t, LogicalKeyboardKey.space);
    await listen(t, rig, 25);
    await key(t, LogicalKeyboardKey.keyS);
    await listen(t, rig, 10);
    expect(rig.part.value, 'b');
    await t.enterText(field('Surah'), '1');
    await t.enterText(field('Ayah'), '5');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pump();
    expect(marks(project), ['a 35.0 1:5']);
    await key(t, LogicalKeyboardKey.space);
    await t.pump(const Duration(seconds: 1));
  });

  testWidgets('cues that lost their place can be checked, moved or deleted', (t) async {
    final project = ayahFixture();
    partOf(project, 'a').end = 25;
    // Marked again after being deleted: a new part over the same audio.
    project.segments[1] = Segment(id: 'c', start: 95, end: 110);
    await show(t, project, _Rig(), at: const Size(1400, 1800));
    expect(cuesToReview(project), 3);
    expect(find.text('Not on the final timeline'), findsOneWidget);
    expect(find.textContaining('was cut differently'), findsOneWidget);
    expect(find.textContaining('no longer includes this'), findsOneWidget);
    expect(find.text('The part this belongs to was deleted.'), findsOneWidget);

    await tap(t, "It's right");
    expect(cuesToReview(project), 2);
    expect(cueOf(project, 'pause').sourceTime, 22);

    await tap(t, 'The part this belongs to was deleted.');
    await tap(t, 'Move to part 2');
    expect(cueOf(project, 'next').segmentId, 'c');
    expect(cueOf(project, 'next').sourceTime, 100);
    expect(cuesToReview(project), 1);

    await t.tap(find.textContaining('no longer includes this'));
    await t.pump();
    await tap(t, 'Delete');
    expect(cuesToReview(project), 0);
    expect([for (final c in project.cues) c.id], ['one', 'two', 'pause', 'next']);
    await t.pump(const Duration(seconds: 1));
  });

  testWidgets('says when edits are not saved', (t) async {
    final saver = ProjectSaver(() async => throw const FileSystemException('Cannot write', '/x'));
    await show(t, ayahFixture(), _Rig(at: 30), saver: saver);
    await key(t, LogicalKeyboardKey.keyN);
    await t.pump(const Duration(seconds: 1));
    await t.pump();
    expect(find.text('Your latest edits are not saved'), findsOneWidget);
  });

  testWidgets('a small phone fits it all, also with large text', (t) async {
    t.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    final project = ayahFixture();
    partOf(project, 'a').end = 35;
    await show(t, project, _Rig(at: 30), at: const Size(320, 568));
    expect(t.takeException(), isNull);
    for (final name in ['Next ayah', 'Repeat', 'Choose reference', 'Blank']) {
      expect(find.text(name).hitTestable(), findsOneWidget);
    }
    await key(t, LogicalKeyboardKey.arrowUp);
    expect(t.takeException(), isNull);
    await t.tap(find.text('Choose reference'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    await t.tap(find.text('Sheet'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.text('Save as text').hitTestable(), findsOneWidget);
  });

  group('timing sheet', () {
    testWidgets('shows final times for the chosen joins, then copies and saves them', (t) async {
      final project = ayahFixture();
      final saved = <String>[];
      String? copied;
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      project.segments = [project.segments[1], project.segments[0]];

      final rig = _Rig();
      await show(t, project, rig, settings: ExportSettings(joinSeconds: 2), saveSheet: (_, text) async {
        saved.add(text);
        return '/x/Fixture.txt';
      });
      await key(t, LogicalKeyboardKey.space);
      await key(t, LogicalKeyboardKey.keyE, hold: LogicalKeyboardKey.controlLeft);
      await t.pumpAndSettle();
      expect(rig.playing.value, isFalse);
      expect(find.byType(TimingSheetScreen), findsOneWidget);
      expect(find.text('Nothing left to review.'), findsOneWidget);
      expect(find.textContaining('0:20.00 – 0:26.00'), findsOneWidget, reason: 'the first part now comes second');

      await t.tap(find.text('Hard cut'));
      await t.pumpAndSettle();
      await t.tap(find.text('Crossfade').last);
      await t.pumpAndSettle();
      expect(find.textContaining('2 lines to review'), findsOneWidget);
      expect(find.textContaining('Parts 1 and 2 are both heard from 0:18.00 – 0:20.00'), findsNWidgets(2));
      expect(find.textContaining('0:18.00 – 0:24.00'), findsOneWidget);

      await t.tap(find.text('Copy'));
      await t.pump();
      final expected = timingSheetText(project, ExportSettings(join: JoinMode.crossfade, joinSeconds: 2));
      expect(copied, expected);
      expect(expected, contains('0:00.00\t0:20.00\t2:256\t1\t-\t1\t1:40.00\t2:00.00\tParts 1 and 2'));
      await key(t, LogicalKeyboardKey.keyS, hold: LogicalKeyboardKey.controlLeft);
      await t.pump();
      expect(saved, [expected]);
      expect(find.text('Saved: /x/Fixture.txt'), findsOneWidget);

      // The warnings follow the joins back to the editor.
      await key(t, LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(find.byType(TimingSheetScreen), findsNothing);
      expect(find.textContaining('are both heard'), findsNWidgets(2));
      await t.pump(const Duration(seconds: 5));
    });

    testWidgets('says why it could not be saved', (t) async {
      await show(t, ayahFixture(), _Rig(),
          saveSheet: (_, _) => throw PlatformException(code: 'save_failed', message: 'No space left'));
      await t.tap(find.text('Sheet'));
      await t.pumpAndSettle();
      await t.tap(find.text('Save as text'));
      await t.pump();
      expect(find.text('Could not save: No space left'), findsOneWidget);
      await t.pump(const Duration(seconds: 5));
    });

    test('is saved next to the exports, never over another file', () async {
      final project = ayahFixture()..title = 'Night / prayer';
      final first = await saveTimingSheet(project, 'one');
      final second = await saveTimingSheet(project, 'two');
      expect(p.basename(first!), 'Night prayer (ayah timings).txt');
      expect(p.basename(second!), 'Night prayer (ayah timings) (2).txt');
      expect(p.dirname(first), p.join(dir.path, 'Downloads', 'Quran Clipper'));
      expect(await File(first).readAsString(), 'one');
      expect(await File(second).readAsString(), 'two');
    }, skip: !isDesktop);
  });

  group('from the editor', () {
    final wave = Waveform(Float32List(300 * 50)..fillRange(0, 300 * 50, 0.5), 50);

    Future<void> edit(WidgetTester t, Project project, {Size at = const Size(1400, 900)}) async {
      size(t, at);
      await t.pumpWidget(MaterialApp(
        home: MarkScreen(
          project: project,
          playback: false,
          waveform: wave,
          save: (p) async => saves.add(jsonEncode(p.toJson())),
        ),
      ));
      await t.pump();
    }

    testWidgets('opens by touch or key, shares its playhead and saves with it', (t) async {
      final project = untimed();
      final before = jsonEncode([for (final s in project.segments) s.toJson()]);
      await edit(t, project);
      await t.tap(find.text('Part 2'));
      await t.pump();
      await t.tap(find.byTooltip('Ayah timings'));
      await t.pumpAndSettle();
      expect(find.textContaining('1:40.0 in the recording'), findsOneWidget, reason: 'where the editor was');
      await tap(t, 'Next ayah');
      await t.pumpAndSettle();
      await enter(t, '1', '1');
      expect(marks(project), ['b 100.0 1:1']);
      await t.tap(find.byTooltip('Forward 5s'));
      await t.pump();
      await key(t, LogicalKeyboardKey.keyN);
      expect(marks(project), ['b 100.0 1:1', 'b 105.0 1:2']);

      await t.pageBack();
      await t.pumpAndSettle();
      expect(find.byType(AyahTimingScreen), findsNothing);
      expect(find.textContaining('1:45.0 / 5:00'), findsOneWidget, reason: 'the playhead carries on from there');
      await t.pump(const Duration(seconds: 1));
      final reopened = Project.fromJson(jsonDecode(saves.last) as Map<String, dynamic>);
      expect(marks(reopened), marks(project));
      expect(jsonEncode([for (final s in reopened.segments) s.toJson()]), before);

      await key(t, LogicalKeyboardKey.keyT);
      await t.pumpAndSettle();
      expect(find.byType(AyahTimingScreen), findsOneWidget);
    });

    testWidgets('trimming and deleting parts there never touches the cues', (t) async {
      final project = ayahFixture();
      final cues = jsonEncode([for (final c in project.cues) c.toJson()]);
      void untouched() => expect(jsonEncode([for (final c in project.cues) c.toJson()]), cues);
      await edit(t, project);
      expect(find.byTooltip('Ayah timings'), findsOneWidget);

      // The first part's end, a tenth earlier.
      await t.tap(
        find.byWidgetPredicate((w) => w is Tooltip && (w.message?.endsWith('end, -0.1 s') ?? false)).first,
      );
      await t.pump();
      expect(partOf(project, 'a').end, closeTo(39.9, 1e-9));
      expect(find.byTooltip('Ayah timings (1 to review)'), findsOneWidget);
      untouched();
      await t.tap(find.byTooltip('Undo'));
      await t.pump();
      expect(find.byTooltip('Ayah timings'), findsOneWidget);

      await t.tap(find.byType(PopupMenuButton<String>).first);
      await t.pumpAndSettle();
      await t.tap(find.text('Delete'));
      await t.pumpAndSettle();
      expect(find.byTooltip('Ayah timings (4 to review)'), findsOneWidget);
      untouched();
      await t.tap(find.byTooltip('Undo'));
      await t.pump();
      expect(cuesToReview(project), 0);

      await t.pump(const Duration(seconds: 5));
    });

    group('reordering', () {
      /// The same ayah in both parts, so its count shows the final order.
      Project both() {
        final project = ayahFixture();
        project.cues = [
          for (final c in project.cues) c.id == 'next' ? c.withRef(const AyahRef(2, 255), label: 'last') : c,
        ];
        return project;
      }

      List<String> order(Project project) => [for (final s in project.segments) s.id];

      /// Part and occurrence of every time the ayah is exported, in order.
      List<String> exported(Project project) => [
            for (final l in const LineSplitter().convert(timingSheetText(project, ExportSettings())))
              if (l.split('\t') case [_, _, '2:255', final count, final label, final part, ...]) '$part #$count $label',
          ];
      const first = ['1 #1 -', '1 #2 again', '1 #3 -', '2 #4 last'];
      const swapped = ['1 #1 last', '2 #2 -', '2 #3 again', '2 #4 -'];

      Future<void> undoes(WidgetTester t, Project project) async {
        await t.pump(const Duration(seconds: 1));
        final reopened = Project.fromJson(jsonDecode(saves.last) as Map<String, dynamic>);
        expect(exported(reopened), swapped, reason: 'saved by itself');
        await key(t, LogicalKeyboardKey.keyZ, hold: LogicalKeyboardKey.controlLeft);
        expect(order(project), ['a', 'b']);
        expect(exported(project), first);
        await t.pump(const Duration(seconds: 1));
      }

      testWidgets('by dragging the handle takes the timings along', (t) async {
        final project = both();
        await edit(t, project);
        expect(exported(project), first);
        final handles = find.byIcon(Icons.drag_indicator);
        final by = t.getCenter(handles.at(1)).dy - t.getCenter(handles.at(0)).dy;
        final drag = await t.startGesture(t.getCenter(handles.first), kind: PointerDeviceKind.mouse);
        await t.pump(const Duration(milliseconds: 100));
        for (var i = 1; i <= 12; i++) {
          await drag.moveBy(Offset(0, by / 10));
          await t.pump(const Duration(milliseconds: 20));
        }
        await drag.up();
        await t.pumpAndSettle();
        expect(order(project), ['b', 'a']);
        expect(exported(project), swapped);
        expect(cuesToReview(project), 0);
        await undoes(t, project);
      });

      testWidgets('by keyboard, from the menu of a part', (t) async {
        final project = both();
        await edit(t, project);
        Focus.of(t.element(find.byIcon(Icons.more_vert).first)).requestFocus();
        await t.pump();
        await key(t, LogicalKeyboardKey.enter);
        await t.pumpAndSettle();
        final up = find.widgetWithText(PopupMenuItem<String>, 'Move up');
        expect(t.widget<PopupMenuItem<String>>(up).enabled, isFalse, reason: 'it is the first already');
        final down = find.text('Move down');
        for (var i = 0; i < 10 && !Focus.of(t.element(down)).hasPrimaryFocus; i++) {
          await key(t, LogicalKeyboardKey.arrowDown);
        }
        expect(order(project), ['a', 'b'], reason: 'the arrows only move through the menu');
        await key(t, LogicalKeyboardKey.enter);
        await t.pumpAndSettle();
        expect(order(project), ['b', 'a']);
        expect(exported(project), swapped);
        await undoes(t, project);
      });

      testWidgets('by keyboard, with a shortcut for the selected part', (t) async {
        final project = both();
        await edit(t, project);
        await key(t, LogicalKeyboardKey.arrowDown, hold: LogicalKeyboardKey.altLeft);
        expect(order(project), ['a', 'b']);
        expect(find.text('Choose a part to move first.'), findsOneWidget);
        await t.tap(find.text('First'));
        await t.pump();
        await key(t, LogicalKeyboardKey.arrowUp, hold: LogicalKeyboardKey.altLeft);
        expect(order(project), ['a', 'b'], reason: 'it is the first already');
        await key(t, LogicalKeyboardKey.arrowDown, hold: LogicalKeyboardKey.altLeft);
        expect(order(project), ['b', 'a']);
        await key(t, LogicalKeyboardKey.arrowUp, hold: LogicalKeyboardKey.altLeft);
        expect(order(project), ['a', 'b'], reason: 'the same part stays selected');
        await key(t, LogicalKeyboardKey.arrowDown, hold: LogicalKeyboardKey.altLeft);
        expect(exported(project), swapped);
        await undoes(t, project);
        await t.pump(const Duration(seconds: 5));
      });
    });

    testWidgets('needs a part, and fits a small phone', (t) async {
      final project = untimed()..segments = [];
      await edit(t, project, at: const Size(320, 700));
      expect(t.takeException(), isNull);
      await key(t, LogicalKeyboardKey.keyT);
      expect(find.byType(AyahTimingScreen), findsNothing);
      expect(find.text('Mark at least one part first.'), findsOneWidget);
      await t.pump(const Duration(seconds: 5));

      final full = ayahFixture()..segments = ayahFixture().segments.reversed.toList();
      partOf(full, 'a').end = 25;
      await t.pumpWidget(const SizedBox());
      await edit(t, full, at: const Size(320, 700));
      expect(find.byTooltip('Sort by time'), findsOneWidget);
      expect(find.byTooltip('Ayah timings (2 to review)'), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  });
}
