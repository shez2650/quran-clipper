import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/platform/ffmpeg_runner.dart';
import 'package:quran_clipper/ui/reverb_preview.dart';

class _Paths extends Fake with MockPlatformInterfaceMixin implements PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

void main() {
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('qc preview ');
    PathProviderPlatform.instance = _Paths(dir.path);
  });
  tearDown(() => dir.delete(recursive: true));

  testWidgets('a preview still being made when an export starts never starts playing', (t) async {
    final rendering = Completer<String>();
    CancelHandle? asked;
    Future<String> render({
      required Project project,
      required ExportSettings settings,
      required bool withReverb,
      required Directory dir,
      double seconds = 20,
      CancelHandle? cancel,
    }) {
      asked = cancel;
      return rendering.future;
    }

    final project = Project(id: 'p', title: 't', audioPath: '/x.m4a', duration: 60, segments: [Segment(id: 'a', start: 1, end: 5)]);
    Widget build(bool enabled) => MaterialApp(
          home: Scaffold(
            body: ReverbPreview(project: project, settings: ExportSettings(masjidReverb: true), enabled: enabled, render: render),
          ),
        );
    await t.pumpWidget(build(true));
    await t.tap(find.text('Hear a 20-second preview'));
    // Its own folder is made on disk first.
    for (var i = 0; i < 20 && asked == null; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    expect(find.text('Making a preview…'), findsOneWidget);
    expect(asked, isNotNull);

    // The export starts.
    await t.pumpWidget(build(false));
    await t.pump();
    expect(asked!.cancelled, isTrue, reason: 'the render is told to stop');
    // It finishes anyway.
    rendering.complete('${dir.path}/preview.wav');
    await t.pump();
    await t.pump();
    // Nothing was opened to play (which here would have failed and shown an
    // error, as there is no media player in tests).
    expect(find.byType(SelectableText), findsNothing);
    expect(find.text('Hear a 20-second preview'), findsOneWidget);
    expect(find.text('Making a preview…'), findsNothing);
  });
}
