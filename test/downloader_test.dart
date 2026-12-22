import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:quran_clipper/core/cancellation.dart';
import 'package:quran_clipper/services/downloader.dart';
import 'package:quran_clipper/services/android_youtube.dart';
import 'package:quran_clipper/services/yt_dlp.dart';

class FakeProcess extends Fake implements Process {
  FakeProcess(String output, {String error = '', int code = 0})
      : stdout = Stream.value(utf8.encode(output)),
        stderr = Stream.value(utf8.encode(error)), exitCode = Future.value(code);
  FakeProcess.held({this.ignoreSigterm = false, Stream<List<int>>? stdout})
      : stdout = stdout ?? const Stream.empty(), stderr = const Stream.empty() {
    exitCode = finished.future;
  }
  final finished = Completer<int>();
  bool killed = false;
  bool ignoreSigterm = false;
  final signals = <ProcessSignal>[];
  @override
  final Stream<List<int>> stdout;
  @override
  final Stream<List<int>> stderr;
  @override
  late final Future<int> exitCode;
  @override
  int get pid => 2147483647;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    signals.add(signal);
    killed = true;
    if (ignoreSigterm && signal == ProcessSignal.sigterm) return true;
    if (!finished.isCompleted) finished.complete(1);
    return true;
  }
}

/// Lets a mocked native channel send calls to Dart, as the platform would.
Future<void> fromPlatform(MethodChannel channel, String method, Object? arguments) async {
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  await messenger.handlePlatformMessage(
      channel.name, const StandardMethodCodec().encodeMethodCall(MethodCall(method, arguments)), (_) {});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('qc downloader spaces '));
  tearDown(() async => dir.delete(recursive: true));

  test('bundled executable wins, then WinGet and PATH; cwd is irrelevant', () async {
    final app = p.join(dir.path, 'app', 'QuranClipper.exe');
    final bundled = File(bundledYtDlpPath(app));
    await bundled.parent.create(recursive: true);
    await bundled.writeAsString('');
    final system = File(p.join(dir.path, 'system', 'yt-dlp.exe'));
    await system.parent.create();
    await system.writeAsString('');
    final winget = File(p.join(dir.path, 'local', 'Microsoft', 'WinGet', 'Links', 'yt-dlp.exe'));
    await winget.parent.create(recursive: true);
    await winget.writeAsString('');
    final env = {'PATH': system.parent.path, 'LOCALAPPDATA': p.join(dir.path, 'local')};
    Future<String?> find() => findYtDlp(executable: app, windows: true, environment: env);
    expect(await find(), bundled.path);
    await bundled.delete();
    expect(await find(), winget.path);
    await winget.delete();
    expect(await find(), system.path);
    await system.delete();
    expect(await find(), isNull);
  });

  test('macOS app bundle takes priority over PATH and Homebrew', () async {
    final app = p.join(dir.path, 'Quran Clipper.app', 'Contents', 'MacOS', 'Quran Clipper');
    final bundled = File(bundledMacYtDlpPath(app));
    await bundled.parent.create(recursive: true);
    await bundled.writeAsString('');
    final system = File(p.join(dir.path, 'system', 'yt-dlp'));
    await system.parent.create();
    await system.writeAsString('');
    final brew = File(p.join(dir.path, 'homebrew', 'bin', 'yt-dlp'));
    await brew.parent.create(recursive: true);
    await brew.writeAsString('');
    // Candidate ordering always places bundle -> PATH -> Homebrew on POSIX paths,
    // even when this test runs on a Windows host whose temp paths contain "C:".
    expect(
      ytDlpCandidates(
        executable: '/Applications/Quran Clipper.app/Contents/MacOS/Quran Clipper',
        windows: false,
        macos: true,
        environment: {'PATH': '/usr/local/custom:/usr/bin'},
        fallbackFolders: ['/opt/homebrew/bin'],
        pathContext: p.posix,
      ),
      [
        '/Applications/Quran Clipper.app/Contents/Resources/tools/yt-dlp_macos',
        '/usr/local/custom/yt-dlp',
        '/usr/bin/yt-dlp',
        '/opt/homebrew/bin/yt-dlp',
      ],
    );
    final env = {'PATH': system.parent.path};
    Future<String?> find({List<String>? fallback}) =>
        findYtDlp(executable: app, windows: false, macos: true, environment: env, fallbackFolders: fallback ?? [brew.parent.path]);
    expect(await find(), bundled.path);
    // Whatever this machine has in /opt/homebrew, the bundle still wins.
    expect(await findYtDlp(executable: app, windows: false, macos: true, environment: env), bundled.path);
    await bundled.delete();
    if (!system.parent.path.contains(':')) {
      expect(await find(), system.path, reason: 'PATH comes before the Homebrew folders');
      await system.delete();
    }
    expect(await find(), brew.path);
    expect(await find(fallback: []), isNull);
  });

  test('PATH is split the way the target platform splits it', () async {
    // Pure platform-path checks work identically on Windows, macOS and Linux.
    expect(
      ytDlpCandidates(
        executable: r'C:\App\QuranClipper.exe',
        windows: true,
        environment: {'Path': r'C:\a;"C:\b"'},
        pathContext: p.windows,
      ),
      [r'C:\App\tools\yt-dlp.exe', r'C:\a\yt-dlp.exe', r'C:\b\yt-dlp.exe'],
    );
    expect(
      ytDlpCandidates(
        executable: '/nowhere/QuranClipper',
        windows: false,
        macos: true,
        environment: {'PATH': '/a:/b'},
        fallbackFolders: [],
        pathContext: p.posix,
      ),
      ['/Resources/tools/yt-dlp_macos', '/a/yt-dlp', '/b/yt-dlp'],
    );
    // A ';' list isn't split on a Mac, and a ':' list isn't split on Windows.
    expect(
      ytDlpCandidates(
        executable: '/nowhere/QuranClipper',
        windows: false,
        macos: true,
        environment: {'PATH': '/a;/b'},
        fallbackFolders: [],
        pathContext: p.posix,
      ),
      ['/Resources/tools/yt-dlp_macos', '/a;/b/yt-dlp'],
    );
    expect(
      ytDlpCandidates(
        executable: r'C:\App\QuranClipper.exe',
        windows: true,
        environment: {'Path': r'C:\a:C:\b'},
        pathContext: p.windows,
      ),
      [r'C:\App\tools\yt-dlp.exe', r'C:\a:C:\b\yt-dlp.exe'],
    );

    final a = Directory(p.join(dir.path, 'a'))..createSync();
    final b = Directory(p.join(dir.path, 'b'))..createSync();
    File(p.join(b.path, 'yt-dlp.exe')).writeAsStringSync('');
    File(p.join(b.path, 'yt-dlp')).writeAsStringSync('');
    final app = p.join(dir.path, 'nowhere', 'QuranClipper.exe');
    expect(await findYtDlp(executable: app, windows: true, environment: {'Path': '${a.path};"${b.path}"'}),
        p.join(b.path, 'yt-dlp.exe'));
    if (!a.path.contains(':') && !b.path.contains(':')) {
      expect(await findYtDlp(executable: app, windows: false, macos: true,
          environment: {'PATH': '${a.path}:${b.path}'}, fallbackFolders: []), p.join(b.path, 'yt-dlp'));
      expect(await findYtDlp(executable: app, windows: false, macos: true,
          environment: {'PATH': '${a.path};${b.path}'}, fallbackFolders: []), isNull);
    }
  });

  test('Android native channel hands metadata and media to the existing importer', () async {
    const channel = MethodChannel('quran_clipper/youtube-test');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      expect(args['videoId'], 'BaW_jenozKc');
      if (call.method == 'metadata') {
        return '{"title":"Recitation","uploader":"Reader","duration":8}';
      }
      final path = p.join(args['directory'] as String, 'audio.m4a');
      await File(path).writeAsString('media');
      return path;
    });
    try {
      final dl = YouTubeDownloader(windows: false, macos: false, android: true,
          androidDownloader: AndroidYouTube(channel: channel));
      expect((await dl.fetchMeta('BaW_jenozKc')).title, 'Recitation');
      final path = await dl.downloadAudio('BaW_jenozKc', dir);
      expect(await File(path).readAsString(), 'media');
      expect((await dir.list().where((e) => e is Directory).toList()), isEmpty);
    } finally {
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  test('Android bot verification is reported without a second downloader attempt', () async {
    const channel = MethodChannel('quran_clipper/youtube-bot-test');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls++;
      throw PlatformException(code: 'youtube_failed',
          message: "Sign in to confirm you're not a bot");
    });
    try {
      final dl = YouTubeDownloader(windows: false, macos: false, android: true,
          androidDownloader: AndroidYouTube(channel: channel));
      await expectLater(dl.downloadAudio('BaW_jenozKc', dir),
          throwsA(isA<DownloadException>().having((e) => e.message, 'message',
              contains('bot verification'))));
      expect(calls, 1);
      expect(await dir.list().toList(), isEmpty);
    } finally {
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  test('short links pass only the video ID to the downloader, regardless of share parameters', () {
    for (final query in ['', '?is=1', '?is=some-share_value', '?si=some-share_value']) {
      expect(YouTubeDownloader.parseUrlId('https://youtu.be/FW8F6w8_Sj4$query'), 'FW8F6w8_Sj4');
    }
  });

  test('accepts video URLs and shared text, rejects foreign hosts and playlists', () {
    for (final url in [
      'https://www.youtube.com/watch?v=BaW_jenozKc&list=abc',
      'https://youtu.be/BaW_jenozKc?t=4',
      'https://m.youtube.com/shorts/BaW_jenozKc',
      'https://youtube.com/live/BaW_jenozKc',
      'Watch this https://youtu.be/BaW_jenozKc',
      'BaW_jenozKc',
      'Listen: https://youtu.be/BaW_jenozKc.',
      'https://www.youtube.com/watch?v=BaW_jenozKc, beautiful',
      '(https://youtu.be/BaW_jenozKc)',
      '"https://youtu.be/BaW_jenozKc"!',
      "'https://youtu.be/BaW_jenozKc'?",
      'https://youtu.be/BaW_jenozKc/',
      'https://www.youtube.com/shorts/BaW_jenozKc/',
      'https://www.youtube.com/watch/?v=BaW_jenozKc',
      'https://www.youtube-nocookie.com/embed/BaW_jenozKc?rel=0',
      'https://youtube-nocookie.com/embed/BaW_jenozKc',
    ]) {
      expect(YouTubeDownloader.parseId(url), 'BaW_jenozKc', reason: url);
    }
    // From the clipboard, only a link counts: not an ordinary 11-letter word.
    for (final word in ['recitations', 'downloading', 'BaW_jenozKc']) {
      expect(YouTubeDownloader.parseUrlId(word), isNull, reason: word);
    }
    expect(YouTubeDownloader.parseUrlId('https://youtu.be/BaW_jenozKc'), 'BaW_jenozKc');
    expect(YouTubeDownloader.parseId('https://youtube-nocookie.com.evil.test/embed/BaW_jenozKc'), isNull);
    for (final url in [
      '', 'https://evil.test/watch?v=BaW_jenozKc',
      'https://youtube.com.evil.test/watch?v=BaW_jenozKc',
      'https://youtube.com/playlist?list=abc', '--exec whoami',
      'https://youtube.com@evil.test/watch?v=BaW_jenozKc',
    ]) {
      expect(YouTubeDownloader.parseId(url), isNull, reason: url);
    }
  });

  test('preview only requests a canonical YouTube URL and tolerates an unavailable title', () async {
    final dl = YouTubeDownloader();
    var calls = 0;
    await http.runWithClient(() async {
      expect(await dl.previewTitle('not a link!'), isNull);
      expect(await dl.previewTitle('FW8F6w8_Sj4'), 'تلاوة');
      expect(await dl.previewTitle('FW8F6w8_Sj4'), isNull);
      expect(calls, 2);
    }, () => MockClient((request) async {
      calls++;
      expect(request.url.host, 'www.youtube.com');
      expect(request.url.path, '/oembed');
      expect(request.url.queryParameters, {'url': 'https://www.youtube.com/watch?v=FW8F6w8_Sj4', 'format': 'json'});
      return calls == 1 ? http.Response.bytes(utf8.encode('{"title":"تلاوة"}'), 200) : http.Response('refused', 403);
    }));
  });

  test('desktop imports metadata in one pass, reuses video formats once and leaves no info file', () async {
    const id = 'FW8F6w8_Sj4';
    final calls = <List<String>>[];
    final native = YtDlp('fake', start: (_, args) async {
      calls.add(args);
      expect(args, isNot(contains('--dump-single-json')));
      final audio = args.contains(audioFormatSelector);
      final output = args[args.indexOf('-o') + 1].replaceAll('%(ext)s', audio ? 'm4a' : 'mp4');
      if (audio) {
        expect(args, containsAll(['--write-info-json', metadataTemplate, '--progress', '--no-simulate']));
        await File(p.join(p.dirname(output), 'audio.info.json')).writeAsString('{"id":"$id"}');
      } else if (calls.length == 2) {
        expect(args, containsAll(['--load-info-json', videoFormatSelector(720)]));
        expect(args, isNot(contains('https://www.youtube.com/watch?v=$id')));
        expect(await File(args[args.indexOf('--load-info-json') + 1]).readAsString(), '{"id":"$id"}');
      } else {
        expect(args, isNot(contains('--load-info-json')));
      }
      await File(output).writeAsString('data');
      const title = 'تلاوة\n"live"';
      final meta = jsonEncode({'title': title, 'duration': 879.92, 'uploader': 'Reader'});
      return FakeProcess('${metadataPrefix}bad json\n$metadataPrefix$meta\nprogress: 10.0%\n$output\n');
    });
    final dl = YouTubeDownloader(windows: true, ytDlp: native);
    final formats = VideoFormats();
    final details = <VideoMeta>[];
    await dl.downloadAudio(id, dir, formats: formats, onMetadata: details.add);
    expect(calls, hasLength(1));
    expect(details.single.title, 'تلاوة\n"live"');
    expect(details.single.duration, const Duration(milliseconds: 879920));
    expect(details.single.author, 'Reader');
    expect(dir.listSync().map((e) => p.basename(e.path)), ['audio.m4a']);
    await dl.downloadVideo(id, dir, formats: formats, maxHeight: 720);
    await dl.downloadVideo(id, dir, formats: formats);
    expect(calls, hasLength(3));
    expect(dir.listSync().map((e) => p.basename(e.path)), unorderedEquals(['audio.m4a', 'video.mp4']));
  });

  test('missing or unrelated format lists cannot be loaded for video', () async {
    final formats = VideoFormats();
    await formats.capture('FW8F6w8_Sj4', dir);
    expect(await formats.take('FW8F6w8_Sj4', dir), isNull);
    await File(p.join(dir.path, 'audio.info.json')).writeAsString('data');
    await formats.capture('FW8F6w8_Sj4', dir);
    expect(await formats.take('BaW_jenozKc', dir), isNull);
  });

  test('Windows metadata failure does not block a viable audio/video download', () async {
    final calls = <List<String>>[];
    final progress = <double>[];
    final native = YtDlp('bundled downloader.exe', start: (exe, args) async {
      calls.add(args);
      if (args.contains('--dump-single-json')) return FakeProcess('', code: 1, error: 'metadata refused');
      final output = args[args.indexOf('-o') + 1].replaceAll('%(ext)s', args.contains(audioFormatSelector) ? 'm4a' : 'mp4');
      await File(output).writeAsString('media');
      return FakeProcess('progress: 50.0%\n$output\n');
    });
    final dl = YouTubeDownloader(windows: true, ytDlp: native);
    expect((await dl.fetchMeta('BaW_jenozKc')).title, 'YouTube BaW_jenozKc');
    final audio = await dl.downloadAudio('BaW_jenozKc', dir, onProgress: progress.add);
    final video = await dl.downloadVideo('BaW_jenozKc', dir, maxHeight: 720);
    expect(await File(audio).readAsString(), 'media');
    expect(p.extension(video), '.mp4');
    expect(progress, containsAllInOrder([0.5, 1.0]));
    expect(calls.last, contains('--progress'));
    expect(calls.last[calls.last.indexOf('-f') + 1], videoFormatSelector(720));
    expect(calls[1][calls[1].indexOf('-f') + 1], 'ba[ext=m4a]/ba/b');
    expect(videoFormatSelector(720), endsWith('/bv*[height<=720]/b'));
    for (final args in calls) {
      expect(args, containsAll(['--abort-on-unavailable-fragments', '--cache-dir']));
      expect(args, isNot(contains('--no-cache-dir')));
    }
    for (final args in calls) {
      expect(args.last, 'https://www.youtube.com/watch?v=BaW_jenozKc');
      expect(args[args.length - 2], '--');
      expect(args, contains('--ignore-config'));
    }
    expect(await dir.list().where((e) => e is Directory).toList(), isEmpty);
  });

  test('metadata uses native title and duration on Windows', () async {
    final native = YtDlp('fake', start: (_, args) async {
      expect(args, contains('--dump-single-json'));
      return FakeProcess('{"title":"Recitation","uploader":"Reader","duration":12.5}');
    });
    final meta = await YouTubeDownloader(windows: true, ytDlp: native).fetchMeta('BaW_jenozKc');
    expect(meta.title, 'Recitation');
    expect(meta.author, 'Reader');
    expect(meta.duration, const Duration(milliseconds: 12500));
  });

  test('success without media and paths outside the work folder are rejected', () async {
    final saved = File(p.join(dir.path, 'saved.m4a'));
    await saved.writeAsString('saved');
    final dl = YtDlp('fake', start: (_, _) async => FakeProcess('${saved.path}\n'));
    await expectLater(dl.download('BaW_jenozKc', dir, video: false),
        throwsA(isA<DownloadException>()));
    expect(await saved.readAsString(), 'saved');
    expect((await dir.list().toList()).length, 1);
  });

  test('process startup failure is clear and cleans temporary work', () async {
    final dl = YtDlp('missing.exe', start: (exe, args) async {
      throw ProcessException(exe, args, 'Not found');
    });
    await expectLater(dl.download('BaW_jenozKc', dir, video: false),
        throwsA(isA<DownloadException>().having((e) => e.message, 'message', contains('Reinstall'))));
    expect(await dir.list().toList(), isEmpty);
  });

  test('failure cleans only temporary downloads and preserves saved audio', () async {
    final saved = File(p.join(dir.path, 'audio.m4a'));
    await saved.writeAsString('saved');
    final dl = YtDlp('fake', start: (_, args) async {
      await File(args[args.indexOf('-o') + 1].replaceAll('%(ext)s', 'mp4.part')).writeAsString('partial');
      return FakeProcess('', code: 1, error: 'Private video');
    });
    await expectLater(dl.download('BaW_jenozKc', dir, video: true),
        throwsA(isA<YtDlpException>().having((e) => e.message, 'message', contains('Private video'))));
    expect(await saved.readAsString(), 'saved');
    expect((await dir.list().toList()).length, 1);
  });

  test('pre-cancelled download does not start a process or create files', () async {
    final cancel = CancelHandle()..cancel();
    final dl = YtDlp('fake', start: (_, _) => throw StateError('must not start'));
    await expectLater(dl.download('BaW_jenozKc', dir, video: false, cancel: cancel),
        throwsA(isA<CancelledException>()));
    expect(await dir.list().toList(), isEmpty);
  });

  test('in-flight cancellation stops the process and cleans temporary files', () async {
    final cancel = CancelHandle();
    final proc = FakeProcess.held();
    final dl = YtDlp('fake', start: (_, _) async {
      Timer(const Duration(milliseconds: 10), cancel.cancel);
      return proc;
    });
    await expectLater(dl.download('BaW_jenozKc', dir, video: true, cancel: cancel),
        throwsA(isA<CancelledException>()));
    expect(proc.killed, isTrue);
    expect(await dir.list().toList(), isEmpty);
  });

  test('cancel asks politely first, then forces a process that ignores it', () async {
    final cancel = CancelHandle();
    final proc = FakeProcess.held(ignoreSigterm: true);
    final dl = YtDlp('fake', start: (_, _) async {
      Timer(const Duration(milliseconds: 10), cancel.cancel);
      return proc;
    });
    final clock = Stopwatch()..start();
    await expectLater(dl.download('BaW_jenozKc', dir, video: false, cancel: cancel), throwsA(isA<CancelledException>()));
    expect(proc.signals, [ProcessSignal.sigterm, ProcessSignal.sigkill]);
    expect(clock.elapsed, lessThan(const Duration(seconds: 4)));
    expect(await dir.list().toList(), isEmpty);
  }, skip: Platform.isWindows ? 'Windows ends the whole process tree with taskkill' : null);

  test('a child process still holding the output open cannot hold up a cancel', () async {
    final cancel = CancelHandle();
    final held = StreamController<List<int>>(); // Never closed, like a pipe a child inherited.
    addTearDown(held.close);
    final proc = FakeProcess.held(stdout: held.stream);
    final dl = YtDlp('fake', start: (_, _) async {
      Timer(const Duration(milliseconds: 10), cancel.cancel);
      return proc;
    });
    final clock = Stopwatch()..start();
    await expectLater(dl.download('BaW_jenozKc', dir, video: false, cancel: cancel), throwsA(isA<CancelledException>()));
    expect(clock.elapsed, lessThan(const Duration(seconds: 3)));
  }, skip: Platform.isWindows ? 'Windows ends the whole process tree with taskkill' : null);

  test('a download that goes quiet is stopped and explained', () async {
    final proc = FakeProcess.held();
    final dl = YtDlp('fake', idleTimeout: const Duration(milliseconds: 300), start: (_, _) async => proc);
    await expectLater(dl.download('BaW_jenozKc', dir, video: false),
        throwsA(isA<YtDlpException>().having((e) => e.message, 'message', contains('stopped arriving'))));
    expect(proc.killed, isTrue);
    expect(await dir.list().toList(), isEmpty);
  }, skip: Platform.isWindows ? 'Windows ends the whole process tree with taskkill' : null);

  test('a broken link on the clipboard is skipped, never stopping the search', () {
    // These parse, but reading their path or query throws (%FF is not UTF-8).
    for (final broken in ['https://example.org/%FF', 'https://youtu.be/%F0', 'https://www.youtube.com/watch?v=%FF',
        'https://www.youtube.com/shorts/%E2%82', 'https://youtube.com/%C3%28/x']) {
      expect(YouTubeDownloader.parseId(broken), isNull, reason: broken);
      expect(YouTubeDownloader.parseUrlId(broken), isNull, reason: broken);
    }
    expect(YouTubeDownloader.parseUrlId('see https://example.org/%FF then https://youtu.be/BaW_jenozKc'), 'BaW_jenozKc');
    expect(YouTubeDownloader.parseUrlId('https://youtu.be/%F0 https://www.youtube.com/watch?v=BaW_jenozKc'), 'BaW_jenozKc');
  });

  group('what counts as YouTube refusing', () {
    DownloadException said(String detail) => youTubeFailure(detail);

    test('explicit refusals from YouTube', () {
      for (final detail in [
        "ERROR: [youtube] x: Sign in to confirm you're not a bot",
        'ERROR: HTTP Error 429: Too Many Requests',
        'ERROR: [youtube] x: Private video. Sign in if you\'ve been granted access to this video',
        'ERROR: [youtube] x: Video unavailable. This video has been removed by the uploader',
        'ERROR: [youtube] x: The uploader has not made this video available in your country',
        'ERROR: [youtube] x: Join this channel to get access to members-only content',
        'ERROR: unable to download video data: HTTP Error 403: Forbidden',
      ]) {
        expect(isYouTubeRefusal(said(detail)), isTrue, reason: detail);
      }
      expect(isYouTubeRefusal(DownloadException(rateLimitedMessage, problem: DownloadProblem.rateLimited)), isTrue);
    });

    test('never the downloader itself failing, even when the message names YouTube', () {
      for (final detail in [
        'ERROR: [youtube] x: Requested format is not available. Use --list-formats for a list of available formats',
        'ERROR: [youtube] x: Unable to extract initial data; please report this issue',
        'WARNING: [youtube] No supported JavaScript runtime could be found. ERROR: [youtube] x: Signature extraction failed',
        'ERROR: [youtube] x: nsig extraction failed: Some formats may be missing',
        'ERROR: Unsupported URL: https://www.youtube.com/x',
        'ERROR: [youtube] x: Something unexpected happened',
      ]) {
        final e = said(detail);
        expect(e.problem, isNot(DownloadProblem.unavailable), reason: detail);
        expect(isYouTubeRefusal(e), isFalse, reason: detail);
      }
      // A download that never answered, a runtime that won't start, and
      // anything that isn't a download problem at all.
      expect(isYouTubeRefusal(YtDlpException('The YouTube downloader did not respond in time.')), isFalse);
      expect(isYouTubeRefusal(YtDlpException('The download stopped arriving.')), isFalse);
      expect(isYouTubeRefusal(DownloadException('x', detail: 'ERROR: HTTP Error 429', problem: DownloadProblem.runtime)), isFalse);
      expect(isYouTubeRefusal(const SocketException('offline')), isFalse);
      expect(isYouTubeRefusal(StateError('crash')), isFalse);
    });
  });

  test('YouTube refusals keep what yt-dlp said', () async {
    final dl = YtDlp('fake', start: (_, _) async => FakeProcess('', code: 1,
        error: "WARNING: something\nERROR: [youtube] BaW_jenozKc: Sign in to confirm you're not a bot"));
    await expectLater(dl.download('BaW_jenozKc', dir, video: false), throwsA(isA<DownloadException>()
        .having((e) => e.problem, 'problem', DownloadProblem.signIn)
        .having((e) => e.message, 'message', allOf(contains('bot verification'), contains('YouTube said: ERROR: [youtube]')))
        .having((e) => e.detail, 'detail', contains('WARNING: something'))));
    final limited = YtDlp('fake', start: (_, _) async => FakeProcess('', code: 1, error: 'ERROR: HTTP Error 429: Too Many Requests'));
    await expectLater(limited.download('BaW_jenozKc', dir, video: false),
        throwsA(isA<DownloadException>().having((e) => e.problem, 'problem', DownloadProblem.rateLimited)));
  });

  test('a definite refusal during the title lookup is reported, not hidden behind a fallback title', () async {
    final refused = YtDlp('fake', start: (_, _) async =>
        FakeProcess('', code: 1, error: "ERROR: [youtube] x: Sign in to confirm you're not a bot"));
    await expectLater(YouTubeDownloader(windows: true, ytDlp: refused).fetchMeta('BaW_jenozKc'),
        throwsA(isA<DownloadException>().having((e) => e.definitive, 'definitive', isTrue)));
    final other = YtDlp('fake', start: (_, _) async => FakeProcess('', code: 1, error: 'ERROR: something odd'));
    final meta = await YouTubeDownloader(windows: true, ytDlp: other).fetchMeta('BaW_jenozKc');
    expect(meta.title, 'YouTube BaW_jenozKc');
    expect(meta.problem, contains('something odd'));
  });

  group('Android channel', () {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late MethodChannel channel;
    var seq = 0;
    setUp(() => channel = MethodChannel('quran_clipper/youtube-test-${seq++}'));
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    test('one direct audio request delivers only its own metadata, then real progress', () async {
      final events = <String>[];
      final requests = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        requests.add(call.method);
        final args = call.arguments as Map;
        expect(args['directAudio'], true);
        expect(args['writeInfo'], false);
        for (final request in ['unrelated', args['requestId']]) {
          await fromPlatform(channel, 'metadata', {'requestId': request,
            'json': '{"title":"Recitation","duration":879.92,"uploader":"Reader"}'});
        }
        await fromPlatform(channel, 'progress', {'requestId': args['requestId'], 'fraction': 0.3});
        return (await File(p.join(args['directory'] as String, 'audio.m4a')).writeAsString('media')).path;
      });
      final dl = YouTubeDownloader(android: true, androidDownloader: AndroidYouTube(channel: channel));
      await dl.downloadAudio('FW8F6w8_Sj4', dir, onMetadata: (meta) => events.add(meta.title),
          onProgress: (progress) => events.add('$progress'));
      expect(requests, ['download']);
      expect(events, ['Recitation', '0.3', '1.0']);
    });

    for (final reason in ['Requested format is not available', 'HTTP Error 403: Forbidden']) {
      test('direct audio retries $reason once in a fresh folder using full extraction', () async {
        final attempts = <bool>[];
        String? previousFolder;
        messenger.setMockMethodCallHandler(channel, (call) async {
          final args = call.arguments as Map;
          attempts.add(args['directAudio'] as bool);
          final folder = args['directory'] as String;
          if (attempts.length == 1) {
            previousFolder = folder;
            await File(p.join(folder, 'audio.m4a.part')).writeAsString('partial');
            throw PlatformException(code: 'youtube_failed', message: reason);
          }
          expect(folder, isNot(previousFolder));
          expect(Directory(previousFolder!).existsSync(), false);
          return (await File(p.join(folder, 'audio.mp4')).writeAsString('muxed')).path;
        });
        final path = await AndroidYouTube(channel: channel).download('FW8F6w8_Sj4', dir, video: false);
        expect(attempts, [true, false]);
        expect(await File(path).readAsString(), 'muxed');
        expect(dir.listSync(), hasLength(1));
      });
    }

    test('cancellation before a failed direct request returns blocks the retry and late metadata', () async {
      final cancel = CancelHandle();
      final calls = <String>[];
      final titles = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'cancel') return true;
        final args = call.arguments as Map;
        await cancel.cancel();
        await fromPlatform(channel, 'metadata', {'requestId': args['requestId'], 'json': '{"title":"Late"}'});
        throw PlatformException(code: 'youtube_failed', message: 'Requested format is not available');
      });
      final dl = YouTubeDownloader(android: true, androidDownloader: AndroidYouTube(channel: channel));
      await expectLater(dl.downloadAudio('FW8F6w8_Sj4', dir, cancel: cancel, onMetadata: (m) => titles.add(m.title)),
          throwsA(isA<CancelledException>()));
      expect(calls, ['download', 'cancel']);
      expect(titles, isEmpty);
      expect(dir.listSync(), isEmpty);
    });

    test('optional video uses full extraction and only temporary info files', () async {
      final formats = VideoFormats();
      final dl = YouTubeDownloader(android: true, androidDownloader: AndroidYouTube(channel: channel));
      messenger.setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        final video = args['video'] == true;
        expect(args['directAudio'], false);
        expect(args['writeInfo'], !video);
        expect(args['loadInfo'], video);
        final folder = args['directory'] as String;
        final info = File(p.join(folder, 'audio.info.json'));
        if (video) {
          expect(await info.readAsString(), 'info');
          throw PlatformException(code: 'youtube_failed', message: 'Requested format is not available');
        }
        await info.writeAsString('info');
        return (await File(p.join(folder, 'audio.m4a')).writeAsString('audio')).path;
      });
      await dl.downloadAudio('FW8F6w8_Sj4', dir, formats: formats);
      await expectLater(dl.downloadVideo('FW8F6w8_Sj4', dir, formats: formats), throwsA(isA<DownloadException>()));
      expect(dir.listSync().map((e) => p.basename(e.path)), ['audio.m4a']);
    });

    test('progress reaches only the request it belongs to, with downloads running together', () async {
      final ids = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        final id = args['requestId'] as String;
        expect(RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(id), isTrue);
        ids.add(id);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await fromPlatform(channel, 'progress', {'requestId': id, 'fraction': args['video'] == true ? 0.25 : 0.75});
        await fromPlatform(channel, 'progress', {'requestId': 'someone-else', 'fraction': 0.5});
        final path = p.join(args['directory'] as String, args['video'] == true ? 'video.mp4' : 'audio.m4a');
        await File(path).writeAsString('media');
        return path;
      });
      final android = AndroidYouTube(channel: channel);
      final audioProgress = <double>[], videoProgress = <double>[];
      final results = await Future.wait([
        android.download('BaW_jenozKc', dir, video: false, onProgress: audioProgress.add),
        android.download('BaW_jenozKc', Directory(p.join(dir.path, 'v')), video: true, onProgress: videoProgress.add),
      ]);
      expect(ids.toSet(), hasLength(2));
      expect(audioProgress, [0.75, 1]);
      expect(videoProgress, [0.25, 1]);
      expect(p.basename(results[0]), 'audio.m4a');
      expect(p.basename(results[1]), 'video.mp4');
    });

    test('cancelling sends one cancel for the request and cleans up', () async {
      final running = Completer<Object?>();
      final cancels = <String>[];
      String? downloadId;
      messenger.setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        if (call.method == 'cancel') {
          cancels.add(args['requestId'] as String);
          running.completeError(PlatformException(code: 'youtube_cancelled', message: 'Cancelled'));
          return true;
        }
        downloadId = args['requestId'] as String;
        await File(p.join(args['directory'] as String, 'audio.m4a.part')).writeAsString('partial');
        return running.future;
      });
      final cancel = CancelHandle();
      final download = AndroidYouTube(channel: channel).download('BaW_jenozKc', dir, video: false, cancel: cancel);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await cancel.cancel();
      await expectLater(download, throwsA(isA<CancelledException>()));
      expect(cancels, [downloadId]);
      expect(cancel.onCancel, isNull);
      expect(await dir.list().toList(), isEmpty);
    });

    test('a native download that never stops is given up on, and cleaned up when it does', () async {
      final started = Completer<String>();
      final stuck = Completer<void>();
      final lateWritten = Completer<String>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancel') return false; // The native thread is wedged.
        final folder = (call.arguments as Map)['directory'] as String;
        started.complete(folder);
        await stuck.future;
        // The wedged download finally writes its file, long after the app
        // gave up on it and removed its folder: it makes the folder again.
        await Directory(folder).create(recursive: true);
        final path = p.join(folder, 'audio.m4a');
        await File(path).writeAsString('late');
        lateWritten.complete(path);
        return path;
      });
      final cancel = CancelHandle();
      final android = AndroidYouTube(channel: channel, cancelGiveUpAfter: const Duration(milliseconds: 200));
      final download = android.download('BaW_jenozKc', dir, video: false, cancel: cancel);
      final folder = await started.future;
      expect(p.isWithin(dir.path, folder), isTrue);
      final clock = Stopwatch()..start();
      await cancel.cancel();
      await expectLater(download, throwsA(isA<CancelledException>()));
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
      expect(Directory(folder).existsSync(), isFalse, reason: 'its folder went straight away');
      stuck.complete();
      final late = await lateWritten.future;
      // Removed again once the late call has really finished.
      await _eventually(() => !File(late).existsSync() && !Directory(folder).existsSync());
      expect(await dir.list().toList(), isEmpty, reason: 'the late file is removed with its folder');
    });

    test('a file reported by its canonical path is accepted', () async {
      // Android reports /data/data/… for a folder given as /data/user/0/…;
      // the macOS temp folder (/var → /private/var) has the same shape.
      messenger.setMockMethodCallHandler(channel, (call) async {
        final folder = Directory((call.arguments as Map)['directory'] as String).resolveSymbolicLinksSync();
        final path = p.join(folder, 'audio.m4a');
        await File(path).writeAsString('media');
        return path;
      });
      final path = await AndroidYouTube(channel: channel).download('BaW_jenozKc', dir, video: false);
      expect(p.basename(path), 'audio.m4a');
      expect(await File(path).readAsString(), 'media');
      // A real file outside the folder is still refused.
      messenger.setMockMethodCallHandler(channel, (call) async {
        final outside = File(p.join(dir.path, 'elsewhere.m4a'))..writeAsStringSync('x');
        return outside.resolveSymbolicLinksSync();
      });
      await expectLater(AndroidYouTube(channel: channel).download('BaW_jenozKc', Directory(p.join(dir.path, 'n')), video: false),
          throwsA(isA<DownloadException>()));
    });

    test('cancel before the call never reaches the native side', () async {
      var calls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async => calls++);
      await expectLater(AndroidYouTube(channel: channel).download('BaW_jenozKc', dir, video: false,
          cancel: CancelHandle()..cancelled = true), throwsA(isA<CancelledException>()));
      expect(calls, 0);
    });

    test('when the native runtime and the fallback both fail, both reasons are given', () async {
      final saved = [...YouTubeDownloader.clients];
      YouTubeDownloader.clients.clear(); // No network: the fallback fails at once.
      addTearDown(() => YouTubeDownloader.clients
        ..clear()
        ..addAll(saved));
      messenger.setMockMethodCallHandler(channel, (call) async =>
          throw PlatformException(code: 'youtube_runtime', message: 'CANNOT LINK EXECUTABLE libpython.so'));
      final dl = YouTubeDownloader(windows: false, macos: false, android: true, androidDownloader: AndroidYouTube(channel: channel));
      await expectLater(dl.downloadAudio('BaW_jenozKc', dir), throwsA(isA<AndroidRuntimeException>()
          .having((e) => e.message, 'message', allOf(contains('packaged Android downloader could not start'),
              contains('CANNOT LINK EXECUTABLE'), contains('fallback downloader also failed')))
          .having((e) => e.detail, 'detail', allOf(contains('libpython.so'), contains('Fallback:')))));
    });

    // Exercise youtube_explode's actual manifest parser and HEAD probe.
    Future<String> fallbackAudio(List<Map<String, Object>> formats) {
      messenger.setMockMethodCallHandler(channel, (call) async =>
          throw PlatformException(code: 'youtube_runtime', message: 'Python failed to start'));
      final dl = YouTubeDownloader(android: true, androidDownloader: AndroidYouTube(channel: channel));
      return http.runWithClient(() => dl.downloadAudio('FW8F6w8_Sj4', dir), () => MockClient((request) async {
        if (request.method == 'POST') {
          return http.Response(jsonEncode({
            'playabilityStatus': {'status': 'OK'},
            'streamingData': {'adaptiveFormats': formats},
          }), 200, request: request);
        }
        if (request.url.host.isEmpty) throw ArgumentError('No host specified in URI ${request.url}');
        expect(request.url.host, 'media.example');
        return http.Response(request.method == 'HEAD' ? '' : 'data', 200, request: request);
      }));
    }

    const missingUrl = {
      'itag': 140, 'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'bitrate': 128000, 'contentLength': '4',
    };

    test('a missing URL during the manifest probe stays in diagnostics', () async {
      await expectLater(fallbackAudio([missingUrl]), throwsA(isA<AndroidRuntimeException>()
          .having((e) => e.message, 'message', allOf(contains('Python failed to start'),
              contains('unusable stream information'), isNot(contains('Invalid argument'))))
          .having((e) => e.detail, 'detail', contains('No host specified in URI'))));
      expect(await dir.list().toList(), isEmpty);
    });

    test('the fallback skips higher bitrate audio with no stream URL', () async {
      final path = await fallbackAudio([
        {...missingUrl, 'itag': 139, 'bitrate': 64000, 'url': 'https://media.example/audio'},
        missingUrl,
      ]);
      expect(await File(path).readAsString(), 'data');
    });

    test('YouTube refusals keep the native detail', () async {
      messenger.setMockMethodCallHandler(channel, (call) async =>
          throw PlatformException(code: 'youtube_failed', message: 'ERROR: [youtube] BaW_jenozKc: Private video'));
      final dl = YouTubeDownloader(windows: false, macos: false, android: true, androidDownloader: AndroidYouTube(channel: channel));
      await expectLater(dl.downloadAudio('BaW_jenozKc', dir), throwsA(isA<DownloadException>()
          .having((e) => e.problem, 'problem', DownloadProblem.unavailable)
          .having((e) => e.message, 'message', contains('Private video'))
          .having((e) => e.detail, 'detail', contains('ERROR: [youtube]'))));
    });

    test('the title lookup reports a sign-in refusal instead of a fallback title', () async {
      messenger.setMockMethodCallHandler(channel, (call) async =>
          throw PlatformException(code: 'youtube_failed', message: "Sign in to confirm you're not a bot"));
      final dl = YouTubeDownloader(windows: false, macos: false, android: true, androidDownloader: AndroidYouTube(channel: channel));
      await expectLater(dl.fetchMeta('BaW_jenozKc'), throwsA(isA<DownloadException>()));
    });

    test('native options match the desktop downloader', () {
      final kotlin = File('android/app/src/main/kotlin/app/quranclipper/quran_clipper/YouTubeChannel.kt').readAsStringSync();
      expect(kotlin, contains('"$audioFormatSelector"'));
      expect(kotlin, contains(r'"bv*[height<=$height][ext=mp4][vcodec^=avc1]/bv*[height<=$height][ext=mp4]/bv*[height<=$height]/b"'));
      for (final option in ['"--progress"', '"--newline"', '"--abort-on-unavailable-fragments"', '"--socket-timeout", "20"',
        '"--retries", "2"', '"--fragment-retries", "2"', '"--cache-dir"', 'listOf("--")']) {
        expect(kotlin, contains(option));
      }
    });
  });

  test('cancelled metadata is not converted into fallback title', () async {
    final dl = YouTubeDownloader(windows: true, ytDlp: YtDlp('fake'));
    await expectLater(dl.fetchMeta('BaW_jenozKc', cancel: CancelHandle()..cancel()),
        throwsA(isA<CancelledException>()));
  });
}

/// Waits until [done] holds, checking after each turn of the event loop, and
/// fails if it never does: for clean-up that runs once a call has finished,
/// with no fixed guess at how long that takes.
Future<void> _eventually(bool Function() done, {Duration within = const Duration(seconds: 5)}) async {
  final clock = Stopwatch()..start();
  while (!done()) {
    if (clock.elapsed > within) fail('did not happen within $within');
    await Future<void>.delayed(Duration.zero);
  }
}
