import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/platform/ffmpeg_runner.dart';
import 'package:quran_clipper/services/downloader.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:quran_clipper/ui/choose_screen.dart';
import 'package:quran_clipper/ui/home_screen.dart';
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

  group('shared from another Android app', () {
    const channel = MethodChannel('quran_clipper/share');
    late ShareSide android;
    late CountingProbe probe;

    setUp(() {
      android = ShareSide(Directory(p.join(dir.path, 'staging'))..createSync());
      FfmpegRunner.instance = probe = CountingProbe();
    });
    tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    Future<void> settle(WidgetTester t, bool Function() done) async {
      for (var i = 0; i < 200 && !done(); i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await t.pump(const Duration(milliseconds: 20));
      }
      expect(done(), isTrue);
      await t.pump(const Duration(milliseconds: 500));
      await t.pump(const Duration(milliseconds: 500));
    }

    Future<void> start(WidgetTester t) async {
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, android.handle);
      await t.pumpWidget(MaterialApp(home: HomeScreen(receiveShares: true, downloader: Downloads())));
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
    }

    Future<void> send(WidgetTester t, String method, [Object? arguments]) async {
      await t.binding.defaultBinaryMessenger.handlePlatformMessage(
          channel.name, const StandardMethodCodec().encodeMethodCall(MethodCall(method, arguments)), (_) {});
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
    }

    Future<void> share(WidgetTester t, {String? uri, String? text}) {
      android.pending = {'uri': uri, 'text': text};
      return send(t, 'shared');
    }

    bool imported() => ProjectStore.instance.projects.isNotEmpty;
    List<FileSystemEntity> folders() => ProjectStore.instance.root.listSync();

    testWidgets('a share that started the app becomes one project with one copy', (t) async {
      android.pending = {'uri': 'content://media/1', 'text': null};
      await start(t);
      android.finish(name: 'Sūrat al-Mulk/../clip 1.AVI');
      await settle(t, imported);
      expect(find.byType(ChooseScreen), findsOneWidget);
      final project = ProjectStore.instance.projects.single;
      expect(project.title, 'clip 1');
      expect(p.basename(project.audioPath), 'source.avi');
      expect(ProjectStore.instance.ownsFile(project, project.audioPath), isTrue);
      expect(File(project.audioPath).readAsStringSync(), 'shared media');
      expect(android.staging.listSync(), isEmpty, reason: 'moved, not copied again');
      expect(probe.count, 1);
      expect(android.copies, 1);
    });

    testWidgets('shows progress, and copes without a size or a name', (t) async {
      await start(t);
      await share(t, uri: 'content://media/1');
      final bar = find.byType(LinearProgressIndicator);
      expect(t.widget<LinearProgressIndicator>(bar).value, isNull);
      await send(t, 'progress', {'requestId': android.requestId, 'name': 'a.wav', 'copied': 25, 'size': 100});
      expect(find.text('25%'), findsOneWidget);
      expect(find.textContaining('a.wav'), findsOneWidget);
      await send(t, 'progress', {'requestId': android.requestId, 'name': null, 'copied': 2500000, 'size': -1});
      expect(find.textContaining('2.5 MB'), findsOneWidget);
      expect(t.widget<LinearProgressIndicator>(bar).value, isNull);
      android.finish(name: null);
      await settle(t, imported);
      expect(ProjectStore.instance.projects.single.title, 'Shared recording');
      expect(p.basename(ProjectStore.instance.projects.single.audioPath), 'source.media');
    });

    testWidgets('cancel, then share again: one project and nothing left over', (t) async {
      await start(t);
      await share(t, uri: 'content://slow/1');
      final first = android.requestId;
      await t.tap(find.text('Cancel'));
      await settle(t, () => find.byType(ImportScreen).evaluate().isEmpty);
      expect(android.cancelled, [first]);
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(folders(), isEmpty);

      await share(t, uri: 'content://slow/1');
      expect(android.requestId, isNot(first));
      android.finish(name: 'again.mp4');
      await settle(t, imported);
      expect(ProjectStore.instance.projects.single.title, 'again');
      expect(folders(), hasLength(1));
      expect(android.staging.listSync(), isEmpty);
    });

    testWidgets('going back stops the copy and stays on the home screen', (t) async {
      await start(t);
      await share(t, uri: 'content://slow/1');
      await t.binding.handlePopRoute();
      await t.pump();
      expect(android.cancelled, [android.requestId], reason: 'at once');
      await settle(t, () => find.byType(ImportScreen).evaluate().isEmpty);
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(folders(), isEmpty);
    });

    testWidgets('cancelling just as the copy finishes keeps nothing', (t) async {
      await start(t);
      await share(t, uri: 'content://media/1');
      android.ignoreCancel = true;
      await t.tap(find.text('Cancel'));
      android.finish(name: 'late.mp4');
      await settle(t, () => find.byType(ImportScreen).evaluate().isEmpty);
      expect(android.staging.listSync(), isEmpty);
      expect(folders(), isEmpty);
      expect(probe.count, 0);
    });

    testWidgets('a second share waits its turn', (t) async {
      await start(t);
      await share(t, uri: 'content://slow/1');
      await share(t, uri: 'content://media/2');
      expect(find.textContaining('Finish or cancel the current import'), findsWidgets);
      expect(android.copies, 1);
      android.finish(name: 'one.mp3');
      await settle(t, imported);
      expect(ProjectStore.instance.projects.single.title, 'one');
      await t.pump(const Duration(seconds: 10));
    });

    testWidgets('unavailable media is explained, and can be tried again or replaced', (t) async {
      await start(t);
      await share(t, uri: 'content://gone/1');
      android.fail('unavailable', 'No content provider');
      await settle(t, () => find.text('Try again').evaluate().isNotEmpty);
      expect(find.textContaining('could not open this file'), findsOneWidget);
      expect(folders(), isEmpty);

      await t.tap(find.text('Try again'));
      await t.pump();
      expect(android.copies, 2);
      android.fail('incomplete', 'cut short');
      await settle(t, () => find.textContaining('whole file').evaluate().isNotEmpty);

      // Another share takes the failed one's place.
      await share(t, uri: 'content://media/2');
      expect(android.copies, 3);
      android.finish(name: 'two.mp3');
      await settle(t, imported);
      expect(ProjectStore.instance.projects.single.title, 'two');
      expect(find.byType(ImportScreen, skipOffstage: false), findsNothing);
    });

    testWidgets('media that cannot be read leaves no copy', (t) async {
      probe.fail = true;
      await start(t);
      await share(t, uri: 'content://media/1');
      android.finish(name: 'broken.avi');
      await settle(t, () => find.text('Try again').evaluate().isNotEmpty);
      expect(android.staging.listSync(), isEmpty);
      expect(folders(), isEmpty);
    });

    testWidgets('cancelling while probing cleans up even if the probe fails', (t) async {
      await start(t);
      for (final fail in [true, false]) {
        probe
          ..fail = fail
          ..gate = Completer<void>();
        await share(t, uri: 'content://media/1');
        android.finish(name: 'probed.avi');
        for (var i = 0; i < 200 && find.text('Reading file…').evaluate().isEmpty; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await t.pump(const Duration(milliseconds: 20));
        }
        expect(find.text('Reading file…'), findsOneWidget);
        await t.tap(find.text('Cancel'));
        await t.pump();
        probe.gate!.complete();
        await settle(t, () => find.byType(ImportScreen).evaluate().isEmpty);
        expect(find.byType(HomeScreen), findsOneWidget);
        expect(android.staging.listSync(), isEmpty, reason: 'fail=$fail');
        expect(folders(), isEmpty, reason: 'fail=$fail');
      }
    });

    testWidgets('a YouTube link is imported; other text is turned away', (t) async {
      await start(t);
      await share(t, text: 'just some words');
      expect(find.textContaining('Only YouTube links'), findsOneWidget);
      expect(find.byType(ImportScreen), findsNothing);

      await share(t, text: 'Watch https://youtu.be/BaW_jenozKc?si=x');
      await settle(t, imported);
      expect(find.byType(ChooseScreen), findsOneWidget);
      expect(ProjectStore.instance.projects.single.sourceUrl, 'https://www.youtube.com/watch?v=BaW_jenozKc');
      expect(android.copies, 0);
      await t.pump(const Duration(seconds: 10));
    });
  });
}

/// The Android side of sharing, with copies the test finishes by hand.
class ShareSide {
  ShareSide(this.staging);
  final Directory staging;
  Map<String, String?>? pending;
  String? requestId;
  int copies = 0;
  final cancelled = <String>[];
  bool ignoreCancel = false;
  Completer<Object?>? _copy;

  Future<Object?> handle(MethodCall call) async {
    switch (call.method) {
      case 'take':
        final share = pending;
        pending = null;
        return share;
      case 'copy':
        copies++;
        requestId = (call.arguments as Map)['requestId'] as String;
        return (_copy = Completer<Object?>()).future;
      case 'cancel':
        cancelled.add((call.arguments as Map)['requestId'] as String);
        if (!ignoreCancel) fail('cancelled', 'Cancelled');
        return null;
    }
    throw MissingPluginException();
  }

  void finish({required String? name}) {
    final file = File(p.join(staging.path, '$requestId.part'))..writeAsStringSync('shared media');
    _copy!.complete({'path': file.path, 'name': name});
  }

  void fail(String code, String message) => _copy!.completeError(PlatformException(code: code, message: message));
}

class CountingProbe extends Probe {
  int count = 0;
  bool fail = false;
  Completer<void>? gate;
  @override
  Future<MediaInfo> probe(String path) async {
    count++;
    await gate?.future;
    if (fail) throw FfmpegException('Could not read this file.');
    return super.probe(path);
  }
}
