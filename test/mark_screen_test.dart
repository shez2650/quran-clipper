import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' show Playable, Player, PlayerStream;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:quran_clipper/services/waveform.dart';
import 'package:quran_clipper/ui/export_screen.dart';
import 'package:quran_clipper/ui/mark_screen.dart';
import 'package:quran_clipper/ui/waveform_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Paths extends Fake with MockPlatformInterfaceMixin implements PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

/// Saves the test finishes by hand, in the order they were asked for.
class _Saves {
  final asked = <({String json, Completer<void> done})>[];
  String? onDisk;

  Future<void> call(Project project) {
    final save = (json: jsonEncode(project.toJson()), done: Completer<void>());
    asked.add(save);
    return save.done.future.then((_) => onDisk = save.json);
  }

  Project reopen() => Project.fromJson(jsonDecode(onDisk!) as Map<String, dynamic>);
}

/// Does what it is told at once, and reports only what the test sends.
class _Player extends Fake implements Player {
  final playing = StreamController<bool>.broadcast(sync: true);
  final position = StreamController<Duration>.broadcast(sync: true);
  final seeks = <double>[];
  int plays = 0, pauses = 0;

  void at(double seconds) => position.add(Duration(microseconds: (seconds * 1e6).round()));

  @override
  late final PlayerStream stream = _Streams(this);
  @override
  Future<void> open(Playable playable, {bool play = true}) async {}
  @override
  Future<void> seek(Duration duration) async => seeks.add(duration.inMicroseconds / 1e6);
  @override
  Future<void> play() async {
    plays++;
    playing.add(true);
  }

  @override
  Future<void> pause() async {
    pauses++;
    playing.add(false);
  }

  @override
  Future<void> dispose() async {}
}

class _Streams extends Fake implements PlayerStream {
  _Streams(this.player);
  final _Player player;
  @override
  Stream<bool> get playing => player.playing.stream;
  @override
  Stream<Duration> get position => player.position.stream;
  @override
  Stream<Duration> get duration => const Stream.empty();
  @override
  Stream<bool> get completed => const Stream.empty();
  @override
  Stream<String> get error => const Stream.empty();
}

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('qc mark ');
    PathProviderPlatform.instance = _Paths(dir.path);
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    await ProjectStore.init();
  });
  tearDown(() => dir.delete(recursive: true));

  // 120 s of waveform, so the view shows the first 60 s.
  final wave = Waveform(Float32List(120 * 50)..fillRange(0, 120 * 50, 0.5), 50);

  Project project(List<Segment> parts) =>
      Project(id: 'mark', title: 'Marking', audioPath: '${dir.path}/none.m4a', duration: 120, segments: parts);

  Future<void> show(WidgetTester t, Project pr) async {
    t.view.physicalSize = const Size(1400, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(home: MarkScreen(project: pr, playback: false, waveform: wave)));
    await t.pump();
  }

  /// Opens the editor from another screen, so there is somewhere to go back to.
  Future<void> openFromHome(WidgetTester t, Project pr,
      {Size size = const Size(1400, 900), required Future<void> Function(Project) save}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => MarkScreen(project: pr, playback: false, waveform: wave, save: save))),
            child: const Text('Home'),
          ),
        ),
      ),
    ));
    await t.tap(find.text('Home'));
    await t.pumpAndSettle();
  }

  /// Drags the start edge of a part at [seconds] by [dx] pixels.
  Future<void> dragEdge(WidgetTester t, double seconds, double dx) async {
    final view = t.getRect(find.byType(WaveformView));
    // The waveform takes the view's width, above the 28 px overview strip.
    final at = Offset(view.left + seconds / 60 * view.width, view.top + (view.height - 28) / 2);
    final g = await t.startGesture(at);
    for (var i = 1; i <= 10; i++) {
      await g.moveTo(at + Offset(dx * i / 10, 0));
      await t.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await t.pump();
  }

  testWidgets('a dragged edge can be undone and redone', (t) async {
    final pr = project([Segment(id: 'a', start: 10, end: 20), Segment(id: 'b', start: 30, end: 40)]);
    await show(t, pr);
    final view = t.getRect(find.byType(WaveformView));
    await dragEdge(t, 10, view.width / 60 * 3); // About 3 s later.
    final moved = pr.segments.first.start;
    expect(moved, closeTo(13, 0.3));

    await t.tap(find.byTooltip('Undo'));
    await t.pump();
    expect(pr.segments.first.start, 10, reason: 'undo goes back to before the drag');
    expect(pr.segments.first.end, 20);

    await t.tap(find.byTooltip('Redo'));
    await t.pump();
    expect(pr.segments.first.start, moved);

    // Keyboard: Ctrl/⌘+Z undoes, Ctrl/⌘+Shift+Z redoes.
    final mod = Platform.isMacOS ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft;
    await t.sendKeyDownEvent(mod);
    await t.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await t.sendKeyUpEvent(mod);
    await t.pump();
    expect(pr.segments.first.start, 10);
    await t.sendKeyDownEvent(mod);
    await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyUpEvent(mod);
    await t.pump();
    expect(pr.segments.first.start, moved);

    // A new change clears what could be redone.
    await t.tap(find.byTooltip('Undo'));
    await t.pump();
    await dragEdge(t, 30, view.width / 60 * 2);
    expect(find.byWidgetPredicate((w) => w is IconButton && w.tooltip == 'Redo' && w.onPressed == null), findsOneWidget);
    await t.pump(const Duration(seconds: 1)); // Let the autosave run.
  });

  testWidgets('the export shortcut does nothing without parts', (t) async {
    final pr = project([]);
    await show(t, pr);
    final mod = Platform.isMacOS ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft;
    await t.sendKeyDownEvent(mod);
    await t.sendKeyEvent(LogicalKeyboardKey.keyE);
    await t.sendKeyUpEvent(mod);
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.byType(ExportScreen), findsNothing);
    expect(find.text('Mark at least one part first.'), findsOneWidget);
    await t.pump(const Duration(seconds: 5));
  });

  testWidgets('a narrow phone keeps every skip', (t) async {
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    for (final width in [320.0, 280.0]) {
      t.view.physicalSize = Size(width, 700);
      await t.pumpWidget(MaterialApp(
          home: MarkScreen(key: ValueKey(width), project: project([]), playback: false, waveform: wave)));
      await t.pump();
      expect(t.takeException(), isNull);
      for (final (button, time) in [
        ('Forward 5s', '0:05.0'),
        ('Forward 1s', '0:06.0'),
        ('Back 5s', '0:01.0'),
        ('Back 1s', '0:00.0'),
      ]) {
        final target = find.byTooltip(button);
        final size = t.getSize(find.ancestor(of: target, matching: find.byType(IconButton)));
        expect(size.shortestSide, greaterThanOrEqualTo(kMinInteractiveDimension), reason: button);
        await t.tap(target);
        await t.pump();
        expect(find.text('$time / 2:00'), findsOneWidget, reason: button);
      }
      expect(find.byTooltip('More').hitTestable(), findsOneWidget);
    }
  });

  testWidgets('the waveform asks to keep the old state once, before the first change of a drag', (t) async {
    final parts = [Segment(id: 'a', start: 10, end: 20)];
    final events = <String>[];
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 600,
          height: 200,
          child: WaveformView(
            waveform: wave,
            duration: 120,
            position: ValueNotifier(0),
            segments: parts,
            pendingStart: null,
            selectedId: null,
            onSeek: (_) {},
            onSegmentEdited: () => events.add('edit ${parts.first.start.toStringAsFixed(1)}'),
            onEditStart: () => events.add('start ${parts.first.start.toStringAsFixed(1)}'),
            onEditEnd: () => events.add('end'),
            follow: false,
          ),
        ),
      ),
    ));
    await dragEdge(t, 10, 30);
    expect(events.first, 'start 10.0', reason: 'before anything moved');
    expect(events.where((e) => e.startsWith('start')), hasLength(1));
    expect(events.last, 'end');
  });

  group('the Undo in "Part deleted"', () {
    final message = find.text('Part deleted');
    final messageUndo = find.widgetWithText(SnackBarAction, 'Undo');
    const autosave = Duration(milliseconds: 700);

    /// What was last saved.
    String? onDisk;
    var saves = 0;
    setUp(() {
      onDisk = null;
      saves = 0;
    });
    Future<void> open(WidgetTester t, Project pr) => openFromHome(t, pr, save: (p) async {
          saves++;
          onDisk = jsonEncode(p.segments);
        });

    List<Segment> parts() => [
          Segment(id: 'a', start: 10, end: 20, label: 'Al-Mulk'),
          Segment(id: 'b', start: 35.43, end: 45),
          Segment(id: 'c', start: 50, end: 55),
        ];
    List<String> ids(Project pr) => [for (final s in pr.segments) s.id];
    Segment b(Project pr) => pr.segments.singleWhere((s) => s.id == 'b');

    Future<void> chooseDelete(WidgetTester t, int index) async {
      await t.tap(find.byType(PopupMenuButton<String>).at(index));
      await t.pumpAndSettle();
      await t.tap(find.text('Delete'));
    }

    /// Deletes a part, and gives back what the Undo in its message does.
    Future<VoidCallback> delete(WidgetTester t, int index) async {
      await chooseDelete(t, index);
      await t.pumpAndSettle();
      expect(message, findsOneWidget);
      return t.widget<SnackBarAction>(messageUndo).onPressed;
    }

    /// Moves the start of the first part in the list by 0.1 s.
    Future<void> nudge(WidgetTester t) => t.tap(
          find.byWidgetPredicate((w) => w is Tooltip && (w.message?.endsWith('start, +0.1 s') ?? false)).first,
        );

    Future<void> press(WidgetTester t, String tooltip) async {
      await t.tap(find.byTooltip(tooltip));
      await t.pumpAndSettle();
    }

    Future<void> pressZ(WidgetTester t, {bool shift = false}) async {
      final mod = Platform.isMacOS ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft;
      await t.sendKeyDownEvent(mod);
      if (shift) await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyZ);
      if (shift) await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await t.sendKeyUpEvent(mod);
      await t.pumpAndSettle();
    }

    testWidgets('restores the same part in the same place', (t) async {
      // Not in time order, so its place can't come from its start.
      final pr = project([parts()[2], parts()[0], parts()[1]]);
      final before = jsonEncode(pr.segments);
      await open(t, pr);
      await delete(t, 1);
      expect(ids(pr), ['c', 'b']);
      await t.pump(autosave);
      expect(onDisk, jsonEncode(pr.segments));

      await t.tap(messageUndo);
      await t.pumpAndSettle();
      expect(jsonEncode(pr.segments), before);
      expect(message, findsNothing);
      await t.pump(autosave);
      expect(onDisk, before, reason: 'the restored part is saved');

      await press(t, 'Redo');
      expect(ids(pr), ['c', 'b']);
      await t.pump(autosave);
    });

    testWidgets('cannot reverse a nudge made after the deletion', (t) async {
      final pr = project(parts());
      await open(t, pr);
      final stale = await delete(t, 0);
      await nudge(t);
      await t.pump();
      expect(b(pr).start, closeTo(35.53, 1e-9));

      // Pressed while the message is still on its way out.
      await t.tap(messageUndo);
      await t.pumpAndSettle();
      expect(b(pr).start, closeTo(35.53, 1e-9));
      expect(ids(pr), ['b', 'c']);
      expect(message, findsNothing);
      stale();
      expect(b(pr).start, closeTo(35.53, 1e-9));

      // The toolbar and keyboard still go through both changes in order.
      await press(t, 'Undo');
      expect(b(pr).start, 35.43);
      expect(ids(pr), ['b', 'c']);
      stale();
      expect(ids(pr), ['b', 'c'], reason: 'it does not come back to life');
      await pressZ(t);
      expect(ids(pr), ['a', 'b', 'c']);
      await pressZ(t, shift: true);
      expect(ids(pr), ['b', 'c']);
      expect(b(pr).start, 35.43);
      await press(t, 'Redo');
      expect(b(pr).start, closeTo(35.53, 1e-9));
      expect(message, findsNothing);
      await t.pump(autosave);
    });

    testWidgets('cannot reverse a drag, even before it ends', (t) async {
      final pr = project(parts());
      await open(t, pr);
      final stale = await delete(t, 0);
      final view = t.getRect(find.byType(WaveformView));
      final at = Offset(view.left + 35.43 / 60 * view.width, view.top + (view.height - 28) / 2);
      final g = await t.startGesture(at);
      for (var i = 1; i <= 5; i++) {
        await g.moveTo(at + Offset(view.width / 60 * i / 2, 0));
        await t.pump(const Duration(milliseconds: 16));
      }
      final dragged = b(pr).start;
      expect(dragged, greaterThan(36));
      stale();
      expect(b(pr).start, dragged);
      await g.up();
      await t.pumpAndSettle();
      expect(message, findsNothing);
      stale();
      expect(b(pr).start, dragged);
      expect(ids(pr), ['b', 'c']);

      await press(t, 'Undo');
      expect(b(pr).start, 35.43);
      await press(t, 'Undo');
      expect(ids(pr), ['a', 'b', 'c']);
      await t.pump(autosave);
    });

    testWidgets('only restores its own part after a second deletion', (t) async {
      final pr = project(parts());
      await open(t, pr);
      final stale = await delete(t, 0);
      await delete(t, 0);
      expect(ids(pr), ['c']);
      stale();
      expect(ids(pr), ['c']);
      await t.tap(messageUndo);
      await t.pumpAndSettle();
      expect(ids(pr), ['b', 'c']);
      expect(message, findsNothing);
      stale();
      expect(ids(pr), ['b', 'c']);
      await press(t, 'Undo');
      expect(ids(pr), ['a', 'b', 'c']);
      await t.pump(autosave);
    });

    testWidgets('ends when the parts change while messages are coming and going', (t) async {
      final pr = project(parts());
      await open(t, pr);
      await delete(t, 0);
      await chooseDelete(t, 0);
      await t.pump();
      await t.pump(const Duration(milliseconds: 50));
      await nudge(t); // While the second message is still coming into view.
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(message, findsNothing);
      expect(pr.segments.single.start, closeTo(50.1, 1e-9));

      await press(t, 'Undo');
      await press(t, 'Undo');
      await delete(t, 0);
      await t.sendKeyEvent(LogicalKeyboardKey.keyO); // Another message takes over.
      await t.pump(const Duration(milliseconds: 50));
      await nudge(t);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(message, findsNothing);
      expect(find.textContaining('Press "Mark start"'), findsOneWidget);
      await nudge(t);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(find.textContaining('Press "Mark start"'), findsOneWidget, reason: 'only its own message is closed');
      await t.pump(const Duration(seconds: 5));
    });

    testWidgets('ends when the toolbar or keyboard undoes the deletion', (t) async {
      final pr = project(parts());
      await open(t, pr);
      await nudge(t);
      await t.pumpAndSettle();
      final nudged = jsonEncode(pr.segments);
      for (final (undo, redo) in [
        (() => press(t, 'Undo'), () => press(t, 'Redo')),
        (() => pressZ(t), () => pressZ(t, shift: true)),
      ]) {
        final stale = await delete(t, 0);
        await undo();
        expect(message, findsNothing);
        stale();
        expect(jsonEncode(pr.segments), nudged, reason: 'the nudge before the deletion stays');
        await redo();
        expect(ids(pr), ['b', 'c']);
        expect(message, findsNothing);
        stale();
        expect(ids(pr), ['b', 'c']);
        await undo();
        expect(jsonEncode(pr.segments), nudged);
      }
      await t.pump(autosave);
    });

    testWidgets('works the same with a screen reader', (t) async {
      t.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(accessibleNavigation: true);
      addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final pr = project(parts());
      await open(t, pr);
      await delete(t, 0);
      await t.tap(messageUndo);
      await t.pumpAndSettle();
      expect(ids(pr), ['a', 'b', 'c']);
      expect(message, findsNothing);
      await delete(t, 0);
      final stale = await delete(t, 0);
      await nudge(t);
      await t.pump();
      expect(message, findsNothing);
      stale();
      expect(ids(pr), ['c']);
      expect(t.takeException(), isNull);
      await t.pump(autosave);
    });

    testWidgets('ends when leaving the screen', (t) async {
      final pr = project(parts());
      await open(t, pr);
      final stale = await delete(t, 0);
      await t.pageBack();
      await t.pumpAndSettle();
      expect(find.byType(MarkScreen), findsNothing);
      expect(find.text('Home'), findsOneWidget);
      expect(message, findsNothing);
      final saved = saves;
      stale();
      await t.pump(autosave);
      expect(ids(pr), ['b', 'c']);
      expect(saves, saved);
    });

    testWidgets('ends when going on to export', (t) async {
      final pr = project(parts());
      await open(t, pr);
      final stale = await delete(t, 0);
      await t.tap(find.text('Export'));
      await t.pumpAndSettle();
      expect(find.byType(ExportScreen), findsOneWidget);
      expect(message, findsNothing);
      stale();
      expect(ids(pr), ['b', 'c']);
      await t.pageBack();
      await t.pumpAndSettle();
      expect(message, findsNothing);
      await press(t, 'Undo');
      expect(ids(pr), ['a', 'b', 'c']);
      await t.pump(autosave);
    });
  });

  group('short and rotated screens', () {
    const portrait = Size(390, 844), landscape = Size(844, 390);
    late _Player player;

    /// With a video, and a player that does what it's told.
    Future<void> open(
      WidgetTester t,
      Project pr, {
      Size size = landscape,
      double textScale = 1,
      TextDirection direction = TextDirection.ltr,
      bool video = true,
      bool loading = false,
      double sideInsets = 0,
      Future<void> Function(Project)? save,
    }) async {
      player = _Player();
      File(pr.audioPath).writeAsStringSync('');
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      final insets = FakeViewPadding(left: sideInsets, right: sideInsets);
      t.view.padding = insets;
      t.view.viewPadding = insets;
      t.platformDispatcher.textScaleFactorTestValue = textScale;
      addTearDown(t.view.reset);
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      await t.pumpWidget(MaterialApp(
        builder: (context, child) => Directionality(textDirection: direction, child: child!),
        home: MarkScreen(
          project: pr,
          player: player,
          video: video ? const ColoredBox(key: Key('video'), color: Colors.black) : null,
          // Files are never read in a test's own time, so this keeps loading.
          waveform: loading ? null : wave,
          save: save ?? (_) async {},
        ),
      ));
      await t.pump();
      await t.pump();
    }

    /// Lets the pending mark slide in or out. Playing never settles.
    Future<void> settle(WidgetTester t) async {
      for (var i = 0; i < 5; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> rotate(WidgetTester t, Size size) async {
      t.view.physicalSize = size;
      await settle(t);
      expect(t.takeException(), isNull);
    }

    WaveformView waveform(WidgetTester t) => t.widget(find.byType(WaveformView));
    ScrollPosition list(WidgetTester t) => t
        .state<ScrollableState>(
            find.descendant(of: find.byType(ReorderableListView), matching: find.byType(Scrollable)).first)
        .position;

    /// The part at the top of the list, how much of its card is above the top
    /// edge, and how tall the card is.
    ({String id, double above, double height}) topPart(WidgetTester t, Project pr) {
      final top = t.getRect(find.byType(ReorderableListView)).top;
      for (final s in pr.segments) {
        final card = find.byKey(ValueKey(s.id));
        if (card.evaluate().isEmpty) continue;
        final rect = t.getRect(card);
        if (rect.bottom > top + 0.01) return (id: s.id, above: (top - rect.top) / rect.height, height: rect.height);
      }
      throw StateError('No part in view');
    }

    /// Checks the place in the list is [before], whatever the cards' height.
    void expectPlace(WidgetTester t, Project pr, ({String id, double above, double height}) before) {
      final now = topPart(t, pr);
      expect(now.id, before.id);
      expect(now.above, closeTo(before.above, 0.02));
    }

    List<Segment> many(int n) => [for (var i = 0; i < n; i++) Segment(id: '$i', start: i * 8.0, end: i * 8.0 + 5)];

    for (final size in [landscape, const Size(960, 400), const Size(900, 380), const Size(640, 360)]) {
      testWidgets('a part can be marked, edited, previewed and exported at ${size.width} × ${size.height}', (t) async {
        final pr = project([Segment(id: 'a', start: 30, end: 40)]);
        await open(t, pr, size: size);
        expect(t.takeException(), isNull);
        expect(find.byKey(const Key('video')).hitTestable(), findsOneWidget);

        await t.tap(find.byTooltip('Forward 5s'));
        await t.tap(find.text('Mark start'));
        await settle(t);
        expect(t.takeException(), isNull);
        expect(find.textContaining('Started at 0:05.0').hitTestable(), findsOneWidget);
        // Everything stays in reach while the part is unfinished.
        for (final f in [
          find.byKey(const Key('video')),
          find.byType(WaveformView),
          find.byTooltip('Play (Space)'),
          find.byTooltip('Back 5s'),
          find.byTooltip('Preview all').evaluate().isEmpty ? find.text('Preview all') : find.byTooltip('Preview all'),
          find.text('Export'),
          find.text('Part 1'),
        ]) {
          expect(f.hitTestable(), findsOneWidget, reason: '$f');
        }
        expect(t.getSize(find.byType(WaveformView)).height, greaterThanOrEqualTo(90));
        await t.tap(find.byTooltip('Forward 5s'));
        await t.tap(find.text('Mark end'));
        await settle(t);
        expect((pr.segments.first.start, pr.segments.first.end), (5, 10));
        expect(waveform(t).selectedId, pr.segments.first.id);

        // Typing both times, above the phone's keyboard.
        for (final (edge, typed) in [('start', '0:06.5'), ('end', '12')]) {
          final time = find.bySemanticsLabel(RegExp('Part 1 $edge time'));
          await t.ensureVisible(time);
          await t.pump();
          await t.tap(time);
          t.view.viewInsets = const FakeViewPadding(bottom: 190);
          await settle(t);
          expect(t.takeException(), isNull);
          await t.enterText(find.byType(TextField), typed);
          await t.pump();
          expect(find.byType(TextField).hitTestable(), findsOneWidget);
          await t.tap(find.text('Set'));
          t.view.viewInsets = FakeViewPadding.zero;
          await settle(t);
          expect(t.takeException(), isNull);
        }
        expect((pr.segments.first.start, pr.segments.first.end), (6.5, 12));

        // Both parts are played, one after the other.
        player.seeks.clear();
        final previewAll = find.byIcon(Icons.playlist_play);
        await t.tap(previewAll);
        await t.pump();
        expect(player.seeks, [6.5]);
        expect(find.byTooltip('Pause (Space)').hitTestable(), findsOneWidget);
        player.at(6.5);
        player.at(12);
        await t.pump();
        expect(player.seeks, [6.5, 30]);
        expect(waveform(t).selectedId, 'a');
        player.at(30);
        player.at(40);
        await t.pump();
        expect(find.byTooltip('Play (Space)').hitTestable(), findsOneWidget);

        await t.tap(find.text('Export'));
        await settle(t);
        expect(find.byType(ExportScreen), findsOneWidget);
      });
    }

    for (final scale in [1.0, 2.0]) {
      testWidgets('rotating while editing changes nothing but the layout, with text at $scale×', (t) async {
        final pr = project(many(12));
        await open(t, pr, size: portrait, textScale: scale);
        list(t).jumpTo(700);
        await t.pump();
        final selected = find.text('Part ${int.parse(topPart(t, pr).id) + 1}');
        await t.ensureVisible(selected);
        await t.pump();
        await t.tap(selected);
        await t.tap(find.text('Mark start'));
        await settle(t);
        await t.tap(find.byTooltip('Play (Space)'));
        await t.pump();
        final selectedId = waveform(t).selectedId;
        expect(selectedId, isNotNull);
        final started = waveform(t).pendingStart!;
        // Reported by the player, so the playhead is known to have moved on.
        player.at(started);
        player.at(started + 4);
        expect(list(t).pixels, greaterThan(400));
        final place = topPart(t, pr);
        final zoom = t.state<WaveformViewState>(find.byType(WaveformView))..zoom(0.5);
        final (viewStart, viewSeconds) = (zoom.viewStart, zoom.viewSeconds);
        final (seeks, plays, pauses) = (player.seeks.length, player.plays, player.pauses);

        for (final size in [landscape, portrait]) {
          await rotate(t, size);
          expect(waveform(t).selectedId, selectedId);
          expect(waveform(t).pendingStart, started);
          expect(find.textContaining('Started at'), findsOneWidget);
          expect(find.byTooltip('Pause (Space)').hitTestable(), findsOneWidget, reason: 'still playing');
          expect(waveform(t).position.value, inInclusiveRange(started + 4, started + 10));
          expect((player.seeks.length, player.plays, player.pauses), (seeks, plays, pauses));
          final view = t.state<WaveformViewState>(find.byType(WaveformView));
          expect((view.viewStart, view.viewSeconds), (viewStart, viewSeconds));
          expectPlace(t, pr, place);
        }
      });
    }

    for (final (name, scale, sizes) in [
      // Start and End are next to each other in the wider cards.
      ('widening', 1.0, [const Size(620, 1000), const Size(860, 1000), const Size(620, 1000)]),
      ('narrowing', 1.0, [const Size(860, 1000), const Size(620, 1000), const Size(860, 1000)]),
      // The buttons take more lines in the narrower pane.
      ('rotating into narrower panes', 1.5, [const Size(480, 800), const Size(640, 360), const Size(480, 800)]),
      ('rotating a small tablet', 2.0, [const Size(600, 960), const Size(960, 600), const Size(600, 960)]),
    ]) {
      testWidgets('$name keeps the place in the list though the cards change height', (t) async {
        final pr = project(many(14));
        await open(t, pr, size: sizes.first, textScale: scale, video: false);
        for (final part in ['4', '9']) {
          await t.scrollUntilVisible(find.byKey(ValueKey(part)), 100,
              scrollable: find
                  .descendant(of: find.byType(ReorderableListView), matching: find.byType(Scrollable))
                  .first);
          await t.pump();
          final place = topPart(t, pr);
          expect(place.id, isNot('0'));
          for (final size in sizes.skip(1)) {
            final height = topPart(t, pr).height;
            await rotate(t, size);
            expect(topPart(t, pr).height, isNot(closeTo(height, 10)), reason: 'the cards change height');
            expectPlace(t, pr, place);
          }
        }
      });
    }

    testWidgets('the end of the list is still the place after a taller screen cannot scroll that far', (t) async {
      final pr = project(many(5));
      await open(t, pr, video: false);
      list(t).jumpTo(list(t).maxScrollExtent);
      await t.pump();
      list(t).jumpTo(list(t).maxScrollExtent);
      await t.pump();
      final place = topPart(t, pr);
      await rotate(t, const Size(390, 1200));
      expect(topPart(t, pr).id, isNot(place.id));
      await rotate(t, landscape);
      expectPlace(t, pr, place);
    });

    testWidgets('side insets never leave too little room for the controls', (t) async {
      final pr = project(many(2));
      await open(t, pr, size: const Size(568, 320), sideInsets: 24);
      await t.tap(find.text('Mark start'));
      await settle(t);
      expect(t.takeException(), isNull);
      for (final control in ['Back 5s', 'Back 1s', 'Play (Space)', 'Forward 1s', 'Forward 5s', 'More', 'Preview all']) {
        expect(find.byTooltip(control).hitTestable(), findsOneWidget, reason: control);
      }
      expect(t.getTopLeft(find.byTooltip('Back 5s')).dy, t.getTopLeft(find.byTooltip('Forward 5s')).dy);
      expect(find.text('Part 1').hitTestable(), findsOneWidget);
      // Every width around where the layout changes, and well below it.
      for (var width = 280.0; width <= 960; width += 10) {
        for (final height in [320.0, 560.0, 700.0]) {
          t.view.physicalSize = Size(width, height);
          await t.pump();
          expect(t.takeException(), isNull, reason: '$width × $height');
          await t.ensureVisible(find.byTooltip('Forward 5s'));
          await t.pump();
          expect(find.byTooltip('Forward 5s').hitTestable(), findsOneWidget, reason: '$width × $height');
        }
      }
    });

    for (final size in [const Size(568, 320), const Size(640, 360), landscape, portrait, const Size(320, 568)]) {
      for (final scale in [1.0, 2.0]) {
        testWidgets('the waveform loads beside a video with text at $scale× on ${size.width} × ${size.height}', (t) async {
          final semantics = t.ensureSemantics();
          await open(t, project(many(2)), size: size, textScale: scale, loading: true);
          await t.tap(find.text('Mark start'));
          await settle(t);
          expect(t.takeException(), isNull);
          expect(find.byKey(const Key('video')), findsOneWidget);
          await t.ensureVisible(find.byType(CircularProgressIndicator));
          await t.pump();
          expect(find.byType(CircularProgressIndicator).hitTestable(), findsOneWidget);
          expect(find.bySemanticsLabel('Drawing waveform…'), findsOneWidget);
          semantics.dispose();
        });
      }
    }

    for (final (size, scale) in [
      (const Size(320, 568), 1.0),
      (const Size(360, 640), 2.0),
      (const Size(568, 320), 1.0),
      (const Size(568, 320), 2.0),
      (landscape, 2.0),
    ]) {
      testWidgets('a failed save shows above a scrolled editor with text at $scale× on ${size.width} × ${size.height}',
          (t) async {
        final saves = _Saves();
        final pr = project(many(3));
        await open(t, pr, size: size, textScale: scale, save: saves.call);
        await t.tap(find.text('Mark start'));
        await settle(t);
        final nudge = find.byTooltip('Part 1 end, +1 s');
        await t.ensureVisible(nudge);
        await t.pump();
        await t.tap(nudge);
        await t.pump();
        // Down to the waveform, away from the video, as far as it goes.
        final editor = Scrollable.of(t.element(find.byType(WaveformView))).position;
        editor.jumpTo(editor.maxScrollExtent);
        await t.pump(const Duration(milliseconds: 700));
        saves.asked.single.done.completeError(const FileSystemException('Cannot write', '/x'));
        await settle(t);
        expect(t.takeException(), isNull);
        expect(find.text('Your latest edits are not saved').hitTestable(), findsOneWidget);
        expect(find.text('Retry').hitTestable(), findsOneWidget);
        expect(find.byType(ReorderableListView).hitTestable(), findsOneWidget);
        editor.jumpTo(editor.maxScrollExtent);
        await t.pump();
        expect(find.text('Retry').hitTestable(), findsOneWidget);

        // Retry saves the latest edits, including any made since.
        await t.ensureVisible(nudge);
        await t.pump();
        await t.tap(nudge);
        await t.pump();
        await t.tap(find.text('Retry'));
        saves.asked.last.done.complete();
        await settle(t);
        expect(find.text('Retry'), findsNothing);
        expect(saves.reopen().segments.first.end, 7);
        await t.pump(const Duration(seconds: 1));
        expect(saves.asked, hasLength(2));
      });
    }

    testWidgets('a time being typed survives rotating', (t) async {
      final pr = project(many(2));
      await open(t, pr, size: portrait);
      await t.tap(find.bySemanticsLabel(RegExp('Part 1 end time')));
      await settle(t);
      await t.enterText(find.byType(TextField), '6.25');
      await rotate(t, landscape);
      expect(find.text('6.25'), findsOneWidget);
      await t.tap(find.text('Set'));
      await settle(t);
      expect(pr.segments.first.end, 6.25);
    });

    for (final size in [landscape, portrait, const Size(360, 640), const Size(568, 320), const Size(400, 400)]) {
      for (final scale in [1.5, 2.0]) {
        testWidgets('every part can be reached with text at $scale× on ${size.width} × ${size.height}', (t) async {
          final pr = project(many(4));
          await open(t, pr, size: size, textScale: scale);
          await t.tap(find.text('Mark start').hitTestable());
          await settle(t);
          expect(t.takeException(), isNull);
          expect(MediaQuery.textScalerOf(t.element(find.text('Parts'))).scale(10), 10 * scale);
          expect(find.byIcon(Icons.playlist_play).hitTestable(), findsOneWidget);
          expect(find.byIcon(Icons.ios_share).hitTestable(), findsOneWidget);
          for (final control in ['Play (Space)', 'Back 5s', 'More']) {
            await t.ensureVisible(find.byTooltip(control));
            await t.pump();
            expect(find.byTooltip(control).hitTestable(), findsOneWidget, reason: control);
          }
          final last = find.byTooltip('Part 4 end, +1 s');
          await t.scrollUntilVisible(last, 100,
              scrollable: find
                  .descendant(of: find.byType(ReorderableListView), matching: find.byType(Scrollable))
                  .first);
          await t.pump();
          expect(t.takeException(), isNull);
          await t.tap(last);
          await settle(t);
          expect(pr.segments.last.end, 30);
        });
      }
    }

    testWidgets('edge buttons are big enough to tap and say what they move', (t) async {
      final semantics = t.ensureSemantics();
      final pr = project([
        Segment(id: 'a', start: 10, end: 20),
        Segment(id: 'b', start: 30, end: 40, label: 'Al-Mulk'),
      ]);
      for (final size in [const Size(320, 1000), landscape]) {
        await open(t, pr, size: size);
        list(t).jumpTo(0);
        await t.pump();
        final time = find.ancestor(of: find.text('0:10.00'), matching: find.byType(TextButton));
        expect(t.getSemantics(time), isSemantics(label: 'Part 1 start time, 0:10.00', isButton: true, hasTapAction: true));
        expect(t.getSize(time).shortestSide, greaterThanOrEqualTo(kMinInteractiveDimension));
        for (final part in ['Part 1', 'Part 2 (Al-Mulk)']) {
          for (final edge in ['start', 'end']) {
            for (final (step, by) in [('-1 s', -1.0), ('-0.1 s', -0.1), ('+0.1 s', 0.1), ('+1 s', 1.0)]) {
              final name = '$part $edge, $step';
              final button = find.bySemanticsLabel(name);
              await t.ensureVisible(find.byTooltip(name));
              await t.pump();
              expect(button, findsOneWidget, reason: name);
              expect(
                t.getSemantics(button),
                matchesSemantics(
                  label: name,
                  isButton: true,
                  isEnabled: true,
                  hasEnabledState: true,
                  isFocusable: true,
                  hasTapAction: true,
                  hasFocusAction: true,
                  hasLongPressAction: by.abs() < 1,
                ),
              );
              final target = t.getSize(find.byTooltip(name));
              expect(target.width, greaterThanOrEqualTo(kMinInteractiveDimension), reason: name);
              expect(target.height, greaterThanOrEqualTo(kMinInteractiveDimension), reason: name);

              final s = pr.segments[part == 'Part 1' ? 0 : 1];
              final before = edge == 'start' ? s.start : s.end;
              // The corner, not just the middle, of the target.
              await t.tapAt(t.getTopLeft(find.byTooltip(name)) + const Offset(2, 2));
              await t.pump();
              expect((edge == 'start' ? s.start : s.end) - before, closeTo(by, 1e-9), reason: name);
            }
          }
        }
        await t.pump(const Duration(seconds: 1)); // Let the autosave run.
      }
      semantics.dispose();
    });

    testWidgets('holding a 0.1 s button still moves by a second', (t) async {
      final pr = project([Segment(id: 'a', start: 10, end: 20)]);
      await open(t, pr);
      await t.longPress(find.byTooltip('Part 1 start, +0.1 s'));
      await settle(t);
      expect(pr.segments.first.start, closeTo(11, 1e-9));
    });

    for (final size in [landscape, portrait, const Size(320, 700)]) {
      testWidgets('over an hour in a right-to-left layout at ${size.width} × ${size.height}', (t) async {
        final pr = Project(
          id: 'long',
          title: 'Long',
          audioPath: '${dir.path}/none.m4a',
          duration: 3912,
          segments: [Segment(id: 'a', start: 3605.5, end: 3725.25)],
        );
        await open(t, pr, size: size, direction: TextDirection.rtl, video: false);
        expect(t.takeException(), isNull);
        await t.tap(find.text('Part 1'));
        await t.pump();

        void legible(String text) {
          final f = find.text(text);
          expect(f.hitTestable(), findsOneWidget, reason: text);
          final p = t.renderObject<RenderParagraph>(find.descendant(of: f, matching: find.byType(RichText)));
          expect(p.didExceedMaxLines, isFalse, reason: text);
          expect(p.size.width, greaterThanOrEqualTo(p.getMaxIntrinsicWidth(double.infinity) - 0.01), reason: text);
          final lefts = [
            for (var i = 0; i < text.length; i++)
              p.getBoxesForSelection(TextSelection(baseOffset: i, extentOffset: i + 1)).single.left,
          ];
          expect(lefts, [...lefts]..sort(), reason: '$text reads left to right');
        }

        legible('1:00:05.5 / 1:05:12');
        legible('1:00:05.50');
        legible('1:02:05.25');

        // Later is still to the right on the waveform and the strip under it.
        final view = t.getRect(find.byType(WaveformView));
        final state = t.state<WaveformViewState>(find.byType(WaveformView));
        for (final x in [0.25, 0.75]) {
          await t.tapAt(Offset(view.left + view.width * x, view.top + (view.height - 28) / 2));
          await t.pump();
          expect(waveform(t).position.value, closeTo(state.viewStart + state.viewSeconds * x, 0.5));
        }
        await t.tapAt(Offset(view.left + view.width * 0.25, view.bottom - 11));
        await t.pump();
        expect(state.viewStart, closeTo(3912 * 0.25 - state.viewSeconds * 0.2, 5));

        // So are the later skips and steps.
        for (final row in [
          ['Back 5s', 'Back 1s', 'Play (Space)', 'Forward 1s', 'Forward 5s'],
          [for (final step in ['-1', '-0.1', '+0.1', '+1']) 'Part 1 start, $step s'],
        ]) {
          final lefts = [for (final tip in row) t.getTopLeft(find.byTooltip(tip)).dx];
          expect(lefts, [...lefts]..sort());
        }
      });
    }

    testWidgets('the wheel over the waveform scrolls it, not the cramped editor around it', (t) async {
      await open(t, project(many(2)), size: const Size(568, 320), textScale: 2);
      await t.tap(find.text('Mark start'));
      await settle(t);
      final editor = Scrollable.of(t.element(find.byType(WaveformView)));
      expect(editor.position.maxScrollExtent, greaterThan(0));
      final state = t.state<WaveformViewState>(find.byType(WaveformView));
      final mouse = TestPointer(1, PointerDeviceKind.mouse)..hover(t.getCenter(find.byType(WaveformView).hitTestable()));
      await t.sendEventToBinding(mouse.scroll(const Offset(0, 40)));
      await t.pump();
      expect(state.viewStart, greaterThan(0));
      expect(editor.position.pixels, 0);
    });
  });

  group('saving', () {
    const notSaved = 'Your latest edits are not saved';
    const full = FileSystemException('Cannot write', '/x', OSError('No space left on device', 28));
    late _Saves saves;
    setUp(() => saves = _Saves());

    Future<void> open(WidgetTester t, Project pr,
            {Size size = const Size(1400, 900), Future<void> Function(Project)? save}) =>
        openFromHome(t, pr, size: size, save: save ?? saves.call);

    Future<void> rename(WidgetTester t, String title) async {
      // Called directly: the narrowest screen has no room for the title.
      (t.widget<AppBar>(find.byType(AppBar)).title! as GestureDetector).onTap!();
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField), title);
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();
    }

    /// Lets a save that was just completed be noticed, then shown.
    Future<void> finish(WidgetTester t) async {
      await t.pump();
      await t.pump();
    }

    const autosave = Duration(milliseconds: 700);
    List<Segment> two() => [Segment(id: 'a', start: 10, end: 20), Segment(id: 'b', start: 30, end: 40)];

    testWidgets('an earlier save that finishes late does not make a newer edit look saved', (t) async {
      await open(t, project(two()));
      await rename(t, 'First');
      await t.pump(autosave);
      expect(saves.asked, hasLength(1));
      await rename(t, 'Second');
      await t.pump(autosave);
      saves.asked[0].done.complete();
      await finish(t);
      expect(saves.reopen().title, 'First');
      expect(saves.asked, hasLength(2), reason: 'the newer edit is still saved');
      expect(t.widget<PopScope<Object?>>(find.byType(PopScope<Object?>)).canPop, isFalse);
      saves.asked[1].done.complete();
      await finish(t);
      expect(saves.reopen().title, 'Second');
      expect(t.widget<PopScope<Object?>>(find.byType(PopScope<Object?>)).canPop, isTrue);
      expect(find.text(notSaved), findsNothing);
    });

    testWidgets('failure, another edit, then Retry saves the latest edit', (t) async {
      await open(t, project(two()));
      await rename(t, 'First');
      await t.pump(autosave);
      saves.asked[0].done.complete();
      await finish(t);

      await rename(t, 'Second');
      await t.pump(autosave);
      saves.asked[1].done.completeError(full);
      await finish(t);
      expect(t.takeException(), isNull);
      expect(find.text(notSaved), findsOneWidget);
      expect(find.textContaining('No space left on device'), findsOneWidget);
      expect(saves.reopen().title, 'First', reason: 'the last good save is untouched');

      await rename(t, 'Third');
      expect(find.text(notSaved), findsOneWidget);
      await t.tap(find.text('Retry'));
      await t.pump();
      expect(find.text(notSaved), findsOneWidget, reason: 'until it is really saved');
      saves.asked.last.done.complete();
      await finish(t);
      expect(find.text(notSaved), findsNothing);
      await t.pump(autosave);
      expect(saves.asked, hasLength(3), reason: 'nothing left to save');

      final reopened = saves.reopen();
      expect(reopened.title, 'Third');
      await t.pageBack();
      await t.pumpAndSettle();
      await open(t, reopened);
      expect(find.text('Third'), findsOneWidget);
    });

    testWidgets('a save that throws at once is reported too', (t) async {
      await open(t, project(two()), save: (_) => throw full);
      await rename(t, 'New');
      await t.pump(autosave);
      expect(t.takeException(), isNull);
      expect(find.text(notSaved), findsOneWidget);
    });

    testWidgets('Back waits for the save, including edits made meanwhile', (t) async {
      await open(t, project(two()));
      await rename(t, 'First');
      await t.pageBack();
      await t.pump();
      expect(saves.asked, hasLength(1), reason: 'saved at once, not after the usual delay');
      await t.pump(const Duration(seconds: 1));
      expect(find.byType(MarkScreen), findsOneWidget);
      expect(find.text('Saving…'), findsOneWidget);
      await dragEdge(t, 10, t.getSize(find.byType(WaveformView)).width / 60 * 3);
      saves.asked[0].done.complete();
      await finish(t);
      expect(find.byType(MarkScreen), findsOneWidget);
      saves.asked[1].done.complete();
      await t.pumpAndSettle();
      expect(find.byType(MarkScreen), findsNothing);
      expect(saves.reopen().segments.first.start, closeTo(13, 0.3));
    });

    testWidgets('Back stays when the save fails, and leaves once it works', (t) async {
      await open(t, project(two()));
      await rename(t, 'First');
      await t.binding.handlePopRoute();
      await t.pump();
      saves.asked[0].done.completeError(full);
      await t.pumpAndSettle();
      expect(find.byType(MarkScreen), findsOneWidget);
      expect(find.text(notSaved), findsOneWidget);
      expect(find.text('Still here, because your latest edits are not saved.'), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pump();
      saves.asked[1].done.complete();
      await t.pumpAndSettle();
      expect(find.byType(MarkScreen), findsNothing);
      expect(saves.reopen().title, 'First');
    });

    testWidgets('Export waits for the save, and stays when it fails', (t) async {
      await open(t, project(two()));
      await rename(t, 'First');
      await t.tap(find.text('Export'));
      await t.pump(const Duration(seconds: 1));
      await t.tap(find.text('Export')); // Pressing again changes nothing.
      await t.pump(const Duration(seconds: 1));
      expect(find.byType(ExportScreen), findsNothing);
      saves.asked[0].done.completeError(full);
      await t.pumpAndSettle();
      expect(find.byType(ExportScreen), findsNothing);
      expect(find.text(notSaved), findsOneWidget);
      await t.tap(find.text('Export'));
      await t.pump();
      saves.asked[1].done.complete();
      await t.pumpAndSettle();
      expect(find.byType(ExportScreen), findsOneWidget);
      expect(saves.asked, hasLength(2));
    });

    testWidgets('going to the background saves at once, and tries again after a failure', (t) async {
      addTearDown(() => t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      await open(t, project(two()));
      await rename(t, 'First');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      expect(saves.asked, hasLength(1));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      expect(saves.asked, hasLength(1), reason: 'already being saved');
      saves.asked[0].done.completeError(full);
      await finish(t);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      expect(saves.asked, hasLength(2));
      saves.asked[1].done.complete();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(saves.reopen().title, 'First');
      expect(find.text(notSaved), findsNothing);
    });

    testWidgets('quitting waits for the save, and asks before losing edits', (t) async {
      await open(t, project(two()));
      await rename(t, 'First');
      AppExitResponse? response;
      Future<void> quit() async {
        response = null;
        unawaited(t.binding.handleRequestAppExit().then((r) => response = r));
        await t.pump();
      }

      for (final (button, expected) in [
        ('Keep open', AppExitResponse.cancel),
        ('Quit without saving', AppExitResponse.exit),
      ]) {
        await quit();
        expect(response, isNull);
        saves.asked.last.done.completeError(full);
        await t.pumpAndSettle();
        await t.tap(find.text(button));
        await t.pumpAndSettle();
        expect(response, expected);
      }
      await quit();
      saves.asked.last.done.complete();
      await t.pumpAndSettle();
      expect(response, AppExitResponse.exit);
      expect(find.text('Quit without saving?'), findsNothing);
    });

    testWidgets('Export says a part without an end is left out, and lets it be finished', (t) async {
      final pr = project(two());
      await open(t, pr);
      await t.tap(find.text('Mark start'));
      await t.pump();
      await t.tap(find.text('Export'));
      await t.pumpAndSettle();
      expect(find.text('One part is not finished'), findsOneWidget);
      expect(find.textContaining('Only 2 parts will be'), findsOneWidget);
      expect(find.textContaining('1. 0:10'), findsOneWidget);
      expect(find.textContaining('2. 0:30'), findsOneWidget);
      await t.tap(find.text('Go back and finish'));
      await t.pumpAndSettle();
      expect(find.byType(ExportScreen), findsNothing);

      // The start is still there to be ended.
      await t.tap(find.byTooltip('Forward 5s'));
      await t.pump();
      await t.tap(find.text('Mark end'));
      await t.pump();
      expect(pr.segments, hasLength(3));
      await t.tap(find.text('Mark start'));
      await t.pump();
      await t.tap(find.text('Export'));
      await t.pump();
      saves.asked.last.done.complete();
      await t.pumpAndSettle();
      await t.tap(find.text('Export 3 parts'));
      await t.pumpAndSettle();
      expect(find.byType(ExportScreen), findsOneWidget);
    });

    testWidgets('a small phone fits the save problem and an unfinished part', (t) async {
      await open(t, project(two()), size: const Size(320, 568));
      await rename(t, 'First');
      await t.tap(find.text('Mark start'));
      await t.pump(autosave);
      saves.asked[0].done.completeError(full);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(find.text('Retry').hitTestable(), findsOneWidget);
      await t.tap(find.text('Export'));
      await t.pump();
      saves.asked[1].done.complete();
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(find.text('Go back and finish').hitTestable(), findsOneWidget);
    });
  });
}
