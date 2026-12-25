import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:quran_clipper/core/join_excerpt.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/platform/ffmpeg_runner.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:quran_clipper/ui/export_screen.dart';
import 'package:quran_clipper/ui/join_preview.dart';
import 'package:quran_clipper/ui/preview_player.dart';
import 'package:quran_clipper/ui/preview_turn.dart';
import 'package:quran_clipper/ui/reverb_preview.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Paths extends Fake with MockPlatformInterfaceMixin implements PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getTemporaryPath() async => path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getDownloadsPath() async => path;
}

/// One render asked for, finished only when the test says so.
class _Job {
  _Job(this.excerpt, this.dir, this.cancel);
  final JoinExcerpt excerpt;
  final Directory dir;
  final CancelHandle cancel;
  final done = Completer<String>();
  late final path = '${dir.path}/${identityHashCode(this)}.wav';

  void finish() {
    if (dir.existsSync()) File(path).writeAsStringSync('sound');
    done.complete(path);
  }
}

class _Renderer {
  final jobs = <_Job>[];

  Future<String> call({
    required Project project,
    required JoinExcerpt excerpt,
    required Directory dir,
    CancelHandle? cancel,
  }) {
    final job = _Job(excerpt, dir, cancel!);
    jobs.add(job);
    return job.done.future;
  }
}

class _Player implements PreviewPlayer {
  final positions = StreamController<double>.broadcast(sync: true);
  final durations = StreamController<double>.broadcast(sync: true);
  final ends = StreamController<void>.broadcast(sync: true);
  final opened = <(String path, double start)>[];
  bool repeat = false;
  bool playing = false;
  bool disposed = false;

  /// When set, files open only once it completes.
  Completer<void>? opening;
  Object? failure;

  /// When set, a pause only takes hold once it completes.
  Completer<void>? pausing;

  @override
  Stream<double> get position => positions.stream;
  @override
  Stream<double> get duration => durations.stream;
  @override
  Stream<void> get finished => ends.stream;

  @override
  Future<void> open(String path, {double start = 0}) async {
    opened.add((path, start));
    final wait = opening;
    if (wait != null) await wait.future;
    if (failure case final e?) throw e;
    playing = true;
  }

  @override
  Future<void> play() async => playing = true;
  @override
  Future<void> pause() async {
    final wait = pausing;
    if (wait != null) await wait.future;
    playing = false;
  }

  @override
  Future<void> seek(double seconds) async => positions.add(seconds);
  @override
  Future<void> setRepeat(bool v) async => repeat = v;
  @override
  Future<void> stop() async {
    // Done after an open that is still under way, like the real one.
    final wait = opening;
    if (wait != null) await wait.future;
    playing = false;
  }

  @override
  Future<void> dispose() async {
    playing = false;
    disposed = true;
  }
}

void main() {
  late Directory dir;
  late _Renderer renderer;
  late _Player player;
  late Project project;
  late ExportSettings settings;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('qc join ');
    PathProviderPlatform.instance = _Paths(dir.path);
    renderer = _Renderer();
    player = _Player();
    project = Project(id: 'p', title: 't', audioPath: '/x.wav', duration: 600, segments: [
      Segment(id: 'a', start: 10, end: 60, label: 'Al-Fatihah'),
      Segment(id: 'b', start: 100, end: 150),
      Segment(id: 'c', start: 200, end: 250),
    ]);
    settings = ExportSettings(join: JoinMode.gap, joinSeconds: 2);
  });
  tearDown(() => dir.delete(recursive: true));

  Future<void> show(WidgetTester t, {bool enabled = true, PreviewTurn? turn, double width = 600}) async {
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: width,
            child: JoinPreview(
              project: project,
              settings: settings,
              enabled: enabled,
              turn: turn,
              render: renderer.call,
              player: () => player,
            ),
          ),
        ),
      ),
    ));
  }

  /// Lets real file work finish, until [ready].
  Future<void> until(WidgetTester t, bool Function() ready) async {
    for (var i = 0; i < 100 && !ready(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump();
    }
    expect(ready(), isTrue);
  }

  /// Waits for render number [n] (from 1) to be asked for.
  Future<_Job> job(WidgetTester t, int n) async {
    await t.pump();
    await until(t, () => renderer.jobs.length >= n);
    expect(renderer.jobs, hasLength(n));
    return renderer.jobs.last;
  }

  Future<void> finish(WidgetTester t, _Job job) async {
    job.finish();
    await t.pump();
    await t.pump();
  }

  /// Plays a join that has to be made first.
  Future<_Job> play(WidgetTester t) async {
    final n = renderer.jobs.length + 1;
    await t.tap(find.byTooltip('Play this join'));
    final first = await job(t, n);
    await finish(t, first);
    expect(player.playing, isTrue);
    return first;
  }

  List<String> ids(_Job j) => [for (final p in j.excerpt.parts) p.id];
  bool leftovers() => dir.listSync().isNotEmpty;

  testWidgets('plays the chosen join, and moves to the next and back', (t) async {
    await show(t);
    expect(find.text('1. Al-Fatihah → Part 2'), findsOneWidget);
    expect(renderer.jobs, isEmpty, reason: 'nothing is made until asked for');
    IconButton button(String tip) =>
        t.widget<IconButton>(find.ancestor(of: find.byTooltip(tip), matching: find.byType(IconButton)).first);
    expect(button('Previous join').onPressed, isNull);

    final first = await play(t);
    expect(ids(first), ['a', 'b']);
    expect(first.excerpt.dry, isFalse);
    expect(player.opened.single, (first.path, 0));

    // Moving on while playing plays the next one; the old one stops at once.
    await t.tap(find.byTooltip('Next join'));
    await t.pump();
    expect(player.playing, isFalse);
    final second = await job(t, 2);
    expect(ids(second), ['b', 'c']);
    await finish(t, second);
    expect(player.opened.last, (second.path, 0));
    expect(button('Next join').onPressed, isNull);

    // Back again: already made.
    await t.tap(find.byTooltip('Previous join'));
    await until(t, () => player.opened.length == 3);
    expect(player.opened.last, (first.path, 0));
    expect(renderer.jobs, hasLength(2));

    // Stopped: choosing a join only chooses it.
    await t.tap(find.byTooltip('Stop'));
    await t.pump();
    expect(player.playing, isFalse);
    await t.tap(find.byType(DropdownButton<int>));
    await t.pumpAndSettle();
    await t.tap(find.text('Part 2 → Part 3').last);
    await t.pumpAndSettle();
    expect(player.playing, isFalse);
    expect(find.byTooltip('Play this join'), findsOneWidget);
    await t.tap(find.byTooltip('Play this join'));
    await until(t, () => player.opened.length == 4);
    expect(player.opened.last, (second.path, 0));
  });

  testWidgets('moving on while one is being made drops that one', (t) async {
    await show(t);
    await t.tap(find.byTooltip('Play this join'));
    final first = await job(t, 1);
    await t.tap(find.byTooltip('Next join'));
    final second = await job(t, 2);
    expect(first.cancel.cancelled, isTrue);
    await finish(t, second);
    await finish(t, first); // Too late.
    expect(player.opened.single.$1, second.path);
  });

  testWidgets('repeats when asked, for every join, and stops by itself otherwise', (t) async {
    await show(t);
    await play(t);
    expect(player.repeat, isFalse);
    player.positions.add(7);
    await t.pump();
    expect(find.text('0:07 / 0:08'), findsOneWidget);
    player.ends.add(null);
    await t.pump();
    expect(find.byTooltip('Play this join'), findsOneWidget);
    expect(player.playing, isFalse);

    await t.tap(find.byTooltip('Repeat'));
    await t.pump();
    expect(player.repeat, isTrue);
    await t.tap(find.byTooltip('Play this join'));
    await until(t, () => player.playing);
    await t.tap(find.byTooltip('Next join'));
    await finish(t, await job(t, 2));
    expect(player.repeat, isTrue);
    await t.tap(find.byTooltip('Repeat'));
    await t.pump();
    expect(player.repeat, isFalse);
    expect(player.playing, isTrue, reason: 'it plays on to the end');
  });

  testWidgets('repeat chosen before anything plays is used from the start', (t) async {
    await show(t);
    await t.tap(find.byTooltip('Repeat'));
    await t.pump();
    await play(t);
    expect(player.repeat, isTrue);
  });

  testWidgets('switches to the dry sound and back at the same spot', (t) async {
    await show(t);
    final wet = await play(t);
    // One second into the part after the gap: 3 s, the 2 s gap, then 1 s.
    player.positions.add(6);
    await t.tap(find.text('Dry'));
    await t.pump();
    expect(find.textContaining('nothing added'), findsOneWidget);
    final dry = await job(t, 2);
    expect(dry.excerpt.dry, isTrue);
    expect(player.playing, isTrue, reason: 'the exported sound plays until the dry one is ready');
    player.positions.add(6.5);
    await finish(t, dry);
    expect(player.opened.last, (dry.path, 4.5));

    // Reports from before it got there don't count.
    player.positions.add(0);
    await t.pump();
    expect(find.text('0:05 / 0:06'), findsOneWidget);
    await t.tap(find.text('As exported'));
    await until(t, () => player.opened.length == 3);
    expect(player.opened.last, (wet.path, 6.5));
    expect(renderer.jobs, hasLength(2), reason: 'both are kept');
  });

  testWidgets('switches in the gap or the second of two very short parts without starting over', (t) async {
    project.segments = [Segment(id: 'a', start: 10, end: 10.2), Segment(id: 'b', start: 100, end: 100.2)];
    await show(t);
    final wet = await play(t);
    player.positions.add(1); // In the 2 second gap.
    await t.tap(find.text('Dry'));
    final dry = await job(t, 2);
    await finish(t, dry);
    expect(player.opened.last.$1, dry.path);
    expect(player.opened.last.$2, closeTo(0.2, 1e-9), reason: 'where the second part starts');

    await t.tap(find.text('As exported'));
    await until(t, () => player.opened.length == 3);
    expect(player.opened.last.$1, wet.path);
    expect(player.opened.last.$2, closeTo(2.2, 1e-9));
    player.positions.add(2.3); // Half way through the second part.
    await t.pump();
    await t.tap(find.text('Dry'));
    await until(t, () => player.opened.length == 4);
    expect(player.opened.last.$2, closeTo(0.3, 1e-9));
  });

  testWidgets('switching back before the dry sound is ready just carries on', (t) async {
    await show(t);
    await play(t);
    await t.tap(find.text('Dry'));
    final dry = await job(t, 2);
    await t.tap(find.text('As exported'));
    await t.pump();
    expect(dry.cancel.cancelled, isTrue);
    await finish(t, dry);
    expect(player.opened, hasLength(1));
    expect(player.playing, isTrue);
    expect(find.byTooltip('Stop'), findsOneWidget);
  });

  testWidgets('switching back while the dry sound is opening ends up on the exported one', (t) async {
    await show(t);
    final wet = await play(t);
    await t.tap(find.text('Dry'));
    final dry = await job(t, 2);
    final opening = player.opening = Completer<void>();
    await finish(t, dry);
    expect(player.opened.last.$1, dry.path);
    await t.tap(find.text('As exported'));
    player.opening = null;
    opening.complete();
    await until(t, () => player.opened.length == 3);
    expect(player.opened.last.$1, wet.path);
    expect(player.playing, isTrue);
  });

  testWidgets('a hard cut with nothing added is made once', (t) async {
    settings = ExportSettings();
    await show(t);
    await play(t);
    await t.tap(find.text('Dry'));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(renderer.jobs, hasLength(1));
    expect(player.opened, hasLength(1));
    expect(player.playing, isTrue);
  });

  testWidgets('stop while it is being made or opened means it never plays', (t) async {
    await show(t);
    await t.tap(find.byTooltip('Play this join'));
    final first = await job(t, 1);
    await t.tap(find.byTooltip('Stop'));
    await t.pump();
    expect(first.cancel.cancelled, isTrue);
    await finish(t, first);
    expect(player.opened, isEmpty);
    expect(find.byTooltip('Play this join'), findsOneWidget);

    await t.tap(find.byTooltip('Play this join'));
    final second = await job(t, 2);
    final opening = player.opening = Completer<void>();
    await finish(t, second);
    await t.tap(find.byTooltip('Stop'));
    await t.pump();
    opening.complete();
    await t.pump();
    await t.pump();
    expect(player.playing, isFalse);
    expect(find.byTooltip('Play this join'), findsOneWidget);
  });

  testWidgets('a change to the settings stops what no longer matches', (t) async {
    await show(t);
    final changes = <void Function()>[
      () => settings.joinSeconds = 1,
      () => settings.join = JoinMode.crossfade,
      () => settings.normalize = true,
      () => settings.masjidReverb = true,
      () => settings.reverbAmount = ReverbAmount.strong,
      () => settings.reverbSparkle = false,
      // Edits to the parts: an edge moved, then the order.
      () => project.segments[0].end = 59,
      () => project.segments.insert(0, project.segments.removeAt(1)),
    ];
    for (final change in changes) {
      final before = await play(t);
      change();
      await show(t);
      await t.pump();
      expect(player.playing, isFalse);
      expect(find.textContaining('Something changed'), findsOneWidget);

      // The same while one is being made.
      final n = renderer.jobs.length + 1;
      await t.tap(find.byTooltip('Play this join'));
      final making = await job(t, n);
      expect(making.excerpt.key, isNot(before.excerpt.key));
      settings.joinSeconds += 0.1;
      await show(t);
      expect(making.cancel.cancelled, isTrue);
      final opened = player.opened.length;
      await finish(t, making);
      expect(player.opened, hasLength(opened));
      expect(find.byTooltip('Play this join'), findsOneWidget);
    }
  });

  testWidgets('a change that does not reach the join leaves it playing', (t) async {
    await show(t);
    await play(t);
    settings
      ..format = AudioFormat.flac
      ..reverbAmount = ReverbAmount.light
      ..video = VideoMode.stillImage;
    project.segments[2].end = 240;
    await show(t);
    expect(player.playing, isTrue);
    expect(find.textContaining('Something changed'), findsNothing);
  });

  testWidgets('removing parts moves to a join there still is, then shows none', (t) async {
    await show(t);
    await t.tap(find.byTooltip('Next join'));
    await t.pump();
    await play(t);
    project.segments.removeLast();
    await show(t);
    expect(player.playing, isFalse);
    expect(find.text('1. Al-Fatihah → Part 2'), findsOneWidget);
    project.segments.removeLast();
    await show(t);
    expect(find.byType(IconButton), findsNothing);
    expect(find.text('Hear a join'), findsNothing);
  });

  testWidgets('an export starting stops it and removes its files', (t) async {
    await show(t);
    await play(t);
    await t.tap(find.text('Dry'));
    final making = await job(t, 2);
    expect(leftovers(), isTrue);
    await show(t, enabled: false);
    expect(player.playing, isFalse);
    expect(making.cancel.cancelled, isTrue);
    // A cancelled ffmpeg may still finish writing its file.
    making.dir.createSync(recursive: true);
    await finish(t, making);
    await until(t, () => !leftovers());
    expect(player.opened, hasLength(1));
    // Afterwards it can be played again.
    await show(t);
    await t.tap(find.text('As exported'));
    await t.pump();
    await play(t);
  });

  testWidgets('leaving stops it and removes its files, even one ffmpeg was given up on', (t) async {
    await show(t);
    await play(t);
    await t.tap(find.text('Dry'));
    final making = await job(t, 2);
    await t.pumpWidget(const SizedBox());
    expect(player.disposed, isTrue);
    expect(making.cancel.cancelled, isTrue);
    await until(t, () => !leftovers());

    final stopped = Completer<void>();
    making.done.completeError(FfmpegAbandoned(stopped.future));
    await t.pump();
    // It writes once more, long after.
    making.dir.createSync(recursive: true);
    File(making.path).writeAsStringSync('late');
    stopped.complete();
    await until(t, () => !leftovers());
  });

  testWidgets('leaving before anything is ready leaves nothing behind', (t) async {
    await show(t);
    await t.tap(find.byTooltip('Play this join'));
    await t.pumpWidget(const SizedBox());
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await t.pump();
    expect(renderer.jobs.every((j) => j.cancel.cancelled), isTrue);
    for (final j in renderer.jobs) {
      j.finish();
    }
    await until(t, () => !leftovers());
    expect(player.opened, isEmpty);
  });

  testWidgets('only the last few previews are kept', (t) async {
    await show(t);
    for (var i = 0; i < 10; i++) {
      settings.joinSeconds = 1 + i / 10;
      await show(t);
      await play(t);
    }
    int files() => dir.listSync(recursive: true).whereType<File>().length;
    await until(t, () => files() <= 6);
    expect(files(), 6);
  });

  testWidgets('a failed render says why, and what was playing carries on', (t) async {
    await show(t);
    await play(t);
    await t.tap(find.text('Dry'));
    final dry = await job(t, 2);
    dry.done.completeError(FfmpegException('ffmpeg failed'));
    await t.pump();
    await t.pump();
    expect(find.textContaining('ffmpeg failed'), findsOneWidget);
    expect(player.playing, isTrue);
    expect(t.widget<SegmentedButton<bool>>(find.byType(SegmentedButton<bool>)).selected, {false});

    // And when the player can't open it, nothing claims to be playing.
    await t.tap(find.byTooltip('Next join'));
    player.failure = 'no sound device';
    await finish(t, await job(t, 3));
    expect(find.textContaining('no sound device'), findsOneWidget);
    expect(find.byTooltip('Play this join'), findsOneWidget);
  });

  testWidgets('says when the volume is only approximate', (t) async {
    await show(t);
    expect(find.textContaining('Volume is approximate'), findsNothing);
    settings.normalize = true;
    await show(t);
    expect(find.textContaining('Volume is approximate'), findsOneWidget);
  });

  testWidgets('gives way to another preview', (t) async {
    final turn = PreviewTurn();
    addTearDown(turn.dispose);
    await show(t, turn: turn);
    await play(t);
    expect(player.playing, isTrue, reason: 'its own turn does not stop it');
    turn.take(Object());
    await t.pump();
    expect(player.playing, isFalse);
    expect(find.byTooltip('Play this join'), findsOneWidget);
  });

  testWidgets('the time is beside the bar while there is room', (t) async {
    await show(t);
    await play(t);
    final time = t.getRect(find.text('0:00 / 0:08'));
    expect(time.center.dy, closeTo(t.getCenter(find.byTooltip('Stop')).dy, 1));
    expect(time.left, greaterThan(t.getRect(find.byType(LinearProgressIndicator)).right));
  });

  for (final scale in [1.0, 2.0, 3.0]) {
    testWidgets('fits a small phone with text at $scale times its size', (t) async {
      project.segments[1].label = 'A very long name for a part that never fits on one line';
      settings.normalize = true;
      t.view.physicalSize = const Size(320, 640);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        builder: (context, child) =>
            MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: JoinPreview(project: project, settings: settings, enabled: true, render: renderer.call, player: () => player),
          ),
        ),
      ));
      expect(t.getSize(find.byType(JoinPreview)).width, 288);
      expect(t.takeException(), isNull);
      await t.ensureVisible(find.byTooltip('Play this join'));
      await play(t);
      player.positions.add(4);
      await t.pump();
      expect(t.takeException(), isNull);
      final time = t.getRect(find.text('0:04 / 0:08'));
      final bar = t.getRect(find.byType(LinearProgressIndicator));
      expect(bar.width, greaterThan(70));
      expect(time.right, lessThanOrEqualTo(320 - 16 - 12));
      // Letters are twice as wide in tests, so even at 1 there's no room beside.
      expect(time.top, greaterThanOrEqualTo(t.getRect(find.byTooltip('Stop')).bottom));
      // On one line, not broken mid-word.
      final label = t.renderObject<RenderParagraph>(find.text('As exported'));
      expect(label.size.height, lessThan(label.getMaxIntrinsicHeight(double.infinity) * 1.5));

      await t.ensureVisible(find.byType(DropdownButton<int>));
      await t.pump();
      await t.tap(find.byType(DropdownButton<int>));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(find.textContaining('Part 3'), findsWidgets);
      expect(t.takeException(), isNull);
    });
  }

  group('beside the reverb preview', () {
    late PreviewTurn turn;
    late _Player reverb;
    late List<ReverbAmount> made;

    setUp(() {
      turn = PreviewTurn();
      reverb = _Player();
      made = [];
      settings = ExportSettings(join: JoinMode.gap, joinSeconds: 2, masjidReverb: true);
    });
    tearDown(() => turn.dispose());

    Widget both({bool enabled = true}) => MaterialApp(
          home: Scaffold(
            body: ListView(
              children: [
                JoinPreview(
                  project: project,
                  settings: settings,
                  enabled: enabled,
                  turn: turn,
                  render: renderer.call,
                  player: () => player,
                ),
                ReverbPreview(
                  project: project,
                  settings: settings,
                  enabled: enabled,
                  turn: turn,
                  player: () => reverb,
                  render: ({
                    required Project project,
                    required ExportSettings settings,
                    required bool withReverb,
                    required Directory dir,
                    double seconds = 20,
                    CancelHandle? cancel,
                  }) async {
                    made.add(settings.reverbAmount);
                    final file = File('${dir.path}/${made.length}.wav')..writeAsStringSync('sound');
                    return file.path;
                  },
                ),
              ],
            ),
          ),
        );

    Future<void> playReverb(WidgetTester t) async {
      await t.pumpWidget(both());
      await t.tap(find.text('Hear a 20-second preview'));
      await until(t, () => reverb.playing);
      await t.pump();
      expect(find.byTooltip('Pause'), findsOneWidget);
    }

    testWidgets('a slow pause and a change of amount do not take the turn back', (t) async {
      await playReverb(t);
      final pausing = reverb.pausing = Completer<void>();
      // Dry, which the amount of reverb doesn't change.
      await t.tap(find.text('Dry'));
      await t.pump();
      await play(t);
      expect(reverb.playing, isTrue, reason: 'told to pause, but not there yet');
      expect(find.byTooltip('Pause'), findsNothing, reason: 'it no longer counts as playing');

      settings.reverbAmount = ReverbAmount.strong;
      await t.pumpWidget(both());
      await t.pump();
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await t.pump();
      expect(player.playing, isTrue);
      expect(find.byTooltip('Stop'), findsOneWidget);
      expect(made, [ReverbAmount.normal], reason: 'nothing was made again');
      expect(reverb.opened, hasLength(1));

      // Playing it again takes the turn, even though the pause is only just done.
      await t.tap(find.byTooltip('Play'));
      pausing.complete();
      reverb.pausing = null;
      await t.pump();
      expect(player.playing, isFalse);
      expect(find.byTooltip('Pause'), findsOneWidget);
      await t.tap(find.byTooltip('Pause'));
      await t.pump();
      expect(reverb.playing, isFalse);
      expect(find.byTooltip('Play'), findsOneWidget);
    });

    testWidgets('a reload already queued is dropped when the turn is lost first', (t) async {
      await playReverb(t);
      final other = Object();
      settings.reverbAmount = ReverbAmount.light;
      // Runs after the frame that queues the reload, but before the reload.
      t.binding.addPostFrameCallback((_) => turn.take(other));
      await t.pumpWidget(both());
      await t.pump();
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await t.pump();
      expect(turn.isHeldBy(other), isTrue);
      expect(made, [ReverbAmount.normal]);
      expect(reverb.playing, isFalse);
    });

    testWidgets('a change of amount still reloads what is playing, at the same moment', (t) async {
      await playReverb(t);
      reverb.positions.add(7);
      settings.reverbAmount = ReverbAmount.light;
      await t.pumpWidget(both());
      await until(t, () => reverb.opened.length == 2);
      await t.pump();
      expect(made, [ReverbAmount.normal, ReverbAmount.light]);
      expect(reverb.opened.last.$2, 7);
      expect(find.byTooltip('Pause'), findsOneWidget);

      // Paused, it waits to be asked.
      await t.tap(find.byTooltip('Pause'));
      settings.reverbAmount = ReverbAmount.strong;
      await t.pumpWidget(both());
      await t.pump();
      expect(made, hasLength(2));
      expect(find.text('Settings changed: update the preview'), findsOneWidget);
    });

    testWidgets('losing the turn while a file is opening leaves it paused', (t) async {
      await t.pumpWidget(both());
      final opening = reverb.opening = Completer<void>();
      await t.tap(find.text('Hear a 20-second preview'));
      await until(t, () => reverb.opened.isNotEmpty);
      final pausing = reverb.pausing = Completer<void>(); // Queued behind the opening.
      turn.take(Object());
      opening.complete();
      await t.pump();
      pausing.complete();
      await t.pump();
      expect(reverb.playing, isFalse);
      expect(find.byTooltip('Play'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    testWidgets('playing the reverb preview stops the join', (t) async {
      await t.pumpWidget(both());
      await play(t);
      await t.tap(find.text('Hear a 20-second preview'));
      await until(t, () => reverb.playing);
      expect(player.playing, isFalse);
      expect(find.byTooltip('Play this join'), findsOneWidget);
    });
  });

  group('on the export screen', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await SettingsStore.init();
      await ProjectStore.init();
      SettingsStore.instance.exportDefaults = settings;
    });

    Future<void> open(WidgetTester t, {Size size = const Size(1000, 3400)}) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(home: ExportScreen(project: project, joinRender: renderer.call, joinPlayer: () => player)));
      await t.pump();
    }

    testWidgets('is there only when parts are joined', (t) async {
      await open(t);
      expect(find.text('Hear a join'), findsOneWidget);
      for (final change in [
        () => project.segments.removeRange(1, 3),
        () => project.useWholeFile(),
        () => project.useOriginal(),
      ]) {
        change();
        await t.pumpWidget(const SizedBox());
        await open(t);
        expect(find.text('Hear a join'), findsNothing);
      }
    });

    testWidgets('stays on the chosen join and leaves the project and settings alone', (t) async {
      final before = project.toJson();
      await open(t);
      await t.tap(find.byTooltip('Next join'));
      await t.tap(find.byTooltip('Repeat'));
      await t.pump();
      await play(t);
      // The length slider above it goes away.
      await t.tap(find.text('Hard cut'));
      await t.pump();
      expect(player.playing, isFalse);
      expect(find.text('Part 2 → Part 3'), findsOneWidget);
      expect(ids(await play(t)), ['b', 'c']);
      expect(player.repeat, isTrue);
      expect(project.toJson(), before);
      expect(find.text('Export MP3'), findsOneWidget);
    });

    testWidgets('keeps playing when scrolled out of sight, and stops when an export starts there', (t) async {
      await open(t, size: const Size(620, 420));
      await t.scrollUntilVisible(find.byTooltip('Play this join'), 200, scrollable: find.byType(Scrollable).first);
      await t.pumpAndSettle();
      await play(t);
      // The button's ripple would keep it alive for a moment by itself.
      await t.pump(const Duration(seconds: 1));
      final export = find.text('Export MP3');
      await t.scrollUntilVisible(export, 300, scrollable: find.byType(Scrollable).first);
      expect(find.byTooltip('Stop'), findsNothing, reason: 'out of sight');
      expect(player.playing, isTrue);
      await t.ensureVisible(export);
      await t.pump();
      await t.tap(export);
      await t.pump();
      expect(player.playing, isFalse);
      await until(t, () => !dir.listSync().any((e) => e.path.contains('quran_clipper_join_')));
      await t.pump(const Duration(seconds: 1));
    });

    testWidgets('going back stops it and removes its files', (t) async {
      await open(t);
      await play(t);
      await t.pumpWidget(const MaterialApp(home: SizedBox()));
      await t.pumpAndSettle();
      expect(player.disposed, isTrue);
      await until(t, () => !dir.listSync().any((e) => e.path.contains('quran_clipper_join_')));
    });
  });
}
