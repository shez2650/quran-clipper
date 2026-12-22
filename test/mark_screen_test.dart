import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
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

  testWidgets('a narrow phone fits the transport controls', (t) async {
    t.view.physicalSize = const Size(320, 700);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(home: MarkScreen(project: project([]), playback: false, waveform: wave)));
    await t.pump();
    expect(t.takeException(), isNull);
    expect(find.byTooltip('Back 5s'), findsNothing);
    expect(find.byTooltip('Back 1s'), findsOneWidget);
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

  group('saving', () {
    const notSaved = 'Your latest edits are not saved';
    const full = FileSystemException('Cannot write', '/x', OSError('No space left on device', 28));
    late _Saves saves;
    setUp(() => saves = _Saves());

    /// Opens the editor from another screen, so there is somewhere to go back to.
    Future<void> open(WidgetTester t, Project pr,
        {Size size = const Size(1400, 900), Future<void> Function(Project)? save}) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => MarkScreen(project: pr, playback: false, waveform: wave, save: save ?? saves.call))),
            child: const Text('Home'),
          ),
        ),
      ));
      await t.tap(find.text('Home'));
      await t.pumpAndSettle();
    }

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
