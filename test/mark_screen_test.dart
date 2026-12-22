import 'dart:io';
import 'dart:typed_data';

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
}
