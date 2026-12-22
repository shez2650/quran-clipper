import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/platform/ffmpeg_runner.dart';
import 'package:quran_clipper/services/downloader.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:quran_clipper/ui/choose_screen.dart';
import 'package:quran_clipper/ui/import_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class Paths extends Fake with MockPlatformInterfaceMixin implements PathProviderPlatform {
  Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

class Probe extends Fake implements FfmpegRunner {
  @override
  Future<MediaInfo> probe(String path) async =>
      const MediaInfo(duration: 120, hasAudio: true, hasVideo: false);
}

class Downloads extends YouTubeDownloader {
  bool fail = false;
  bool videoFails = false;
  Completer<String?>? preview;
  Completer<void>? transfer;
  bool started = false;
  @override
  Future<String> downloadVideo(String id, Directory dir,
      {int maxHeight = 1080, void Function(double)? onProgress, CancelHandle? cancel, VideoFormats? formats}) async {
    if (videoFails) throw DownloadException('Requested format is not available');
    final file = File(p.join(dir.path, 'video.mp4'));
    await file.writeAsString('test video');
    return file.path;
  }

  @override
  Future<String?> previewTitle(String id) => preview?.future ?? Future.value('Preview');
  @override
  Future<VideoMeta> fetchMeta(String id, {CancelHandle? cancel}) =>
      throw StateError('Import must not run a separate extraction');
  @override
  Future<String> downloadAudio(String id, Directory dir,
      {void Function(double)? onProgress, CancelHandle? cancel,
      void Function(VideoMeta)? onMetadata, VideoFormats? formats}) async {
    if (fail) throw DownloadException('Private video');
    started = true;
    onMetadata?.call(VideoMeta(id: id, title: 'Recitation', author: ''));
    await transfer?.future;
    final file = File(p.join(dir.path, 'audio.m4a'));
    await file.writeAsString('test audio');
    onProgress?.call(1);
    return file.path;
  }
}

void main() {
  late Directory dir;
  late FfmpegRunner previousRunner;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('qc import ');
    PathProviderPlatform.instance = Paths(dir.path);
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    await ProjectStore.init();
    previousRunner = FfmpegRunner.instance;
    FfmpegRunner.instance = Probe();
  });
  tearDown(() async {
    FfmpegRunner.instance = previousRunner;
    await dir.delete(recursive: true);
  });

  testWidgets('pasted URL imports to ordinary saved project and choice screen', (t) async {
    await t.pumpWidget(MaterialApp(home: ImportScreen(
        link: 'https://youtu.be/BaW_jenozKc', editLink: true, downloader: Downloads())));
    expect(find.text('Import'), findsOneWidget);
    await t.tap(find.text('Import'));
    for (var i = 0; i < 30 && ProjectStore.instance.projects.isEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    await t.pumpAndSettle();
    expect(find.byType(ChooseScreen), findsOneWidget);
    final project = ProjectStore.instance.projects.single;
    expect(project.title, 'Recitation');
    expect(project.duration, 120);
    expect(project.videoPath, isNull);
    expect(project.sourceUrl, 'https://www.youtube.com/watch?v=BaW_jenozKc');
    await t.runAsync(ProjectStore.instance.load);
    final reopened = ProjectStore.instance.projects.single;
    expect(reopened.audioPath, project.audioPath);
    expect(reopened.sourceUrl, project.sourceUrl);
    reopened.segments.add(Segment(id: 's', start: 10, end: 20));
    expect(reopened.stitchedLength, 10);
    reopened.useWholeFile();
    expect(reopened.reverbOnly, isTrue);
    expect(reopened.stitchedLength, 120);
  });

  testWidgets('a late title preview neither blocks nor overwrites the real download', (t) async {
    final dl = Downloads()
      ..preview = Completer<String?>()
      ..transfer = Completer<void>();
    await t.pumpWidget(MaterialApp(home: ImportScreen(
        link: 'https://youtu.be/FW8F6w8_Sj4?is=nwvx6TzSw-zhoK7y', downloader: dl)));
    for (var i = 0; i < 30 && !dl.started; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    expect(dl.started, isTrue);
    dl.preview!.complete('Stale title');
    await t.pump();
    expect(find.textContaining('Recitation'), findsOneWidget);
    expect(find.textContaining('Stale title'), findsNothing);
    dl.transfer!.complete();
    for (var i = 0; i < 30 && ProjectStore.instance.projects.isEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    await t.pumpAndSettle();
    expect(ProjectStore.instance.projects.single.title, 'Recitation');
  });

  testWidgets('failed import leaves no saved project or partial folder', (t) async {
    final dl = Downloads()..fail = true;
    await t.pumpWidget(MaterialApp(home: ImportScreen(
        link: 'https://youtu.be/BaW_jenozKc', editLink: true, downloader: dl)));
    await t.tap(find.text('Import'));
    for (var i = 0; i < 30; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    expect(find.text('Private video'), findsOneWidget);
    expect(find.text('Copy diagnostics'), findsOneWidget);
    expect(ProjectStore.instance.projects, isEmpty);
    expect(await t.runAsync(() => ProjectStore.instance.root.list().toList()), isEmpty);
  });

  testWidgets('when the optional video fails, the audio is kept and the user is told', (t) async {
    SettingsStore.instance.downloadVideoByDefault = true;
    await t.pumpWidget(MaterialApp(home: ImportScreen(
        link: 'https://youtu.be/BaW_jenozKc', editLink: true, downloader: Downloads()..videoFails = true)));
    await t.tap(find.text('Import'));
    for (var i = 0; i < 30 && ProjectStore.instance.projects.isEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    await t.pumpAndSettle();
    expect(find.byType(ChooseScreen), findsOneWidget);
    final project = ProjectStore.instance.projects.single;
    expect(project.videoPath, isNull);
    expect(File(project.audioPath).existsSync(), isTrue);
    expect(find.textContaining('The audio was imported, but the video could not be downloaded'), findsOneWidget);
    await t.pump(const Duration(seconds: 10));
  });

  testWidgets('a shared file is copied into its own project', (t) async {
    final shared = File(p.join(dir.path, 'shared recording.m4a'));
    final bytes = List<int>.generate(200000, (i) => i % 256);
    shared.writeAsBytesSync(bytes); // Real file I/O can't be awaited in fake time.
    await t.pumpWidget(MaterialApp(home: ImportScreen(filePath: shared.path)));
    for (var i = 0; i < 300 && ProjectStore.instance.projects.isEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 20));
    }
    await t.pump(const Duration(milliseconds: 500));
    expect(find.byType(ChooseScreen), findsOneWidget);
    final project = ProjectStore.instance.projects.single;
    expect(project.title, 'shared recording');
    expect(project.audioPath, isNot(shared.path));
    expect(ProjectStore.instance.ownsFile(project, project.audioPath), isTrue);
    expect(File(project.audioPath).readAsBytesSync(), bytes);
    expect(shared.readAsBytesSync(), bytes, reason: 'the original is left alone');
  });
}
