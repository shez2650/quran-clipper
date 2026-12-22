import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:quran_clipper/services/yt_dlp.dart';

/// Whether [e] is YouTube refusing the request (bot check, rate limit, an
/// unavailable video, or another error from YouTube itself) rather than the
/// packaged downloader failing to run.
bool isYouTubeRefusal(Object e) {
  if (e is! DownloadException) return false;
  switch (e.problem) {
    case DownloadProblem.signIn:
    case DownloadProblem.rateLimited:
    case DownloadProblem.unavailable:
      return true;
    case DownloadProblem.runtime:
      return false;
    case DownloadProblem.other:
      // YouTube's own errors, or a connection that timed out or went quiet.
      return RegExp(r'ERROR: \[youtube\]|HTTP Error \d{3}', caseSensitive: false).hasMatch(e.detail ?? '') ||
          e.message.contains('did not respond in time') ||
          e.message.contains('stopped arriving');
  }
}

Future<void> main(List<String> args) async {
  final exe = await findYtDlp();
  final expected = bundledYtDlpPath(Platform.resolvedExecutable);
  if (exe == null || !p.equals(exe, expected)) {
    throw StateError('Did not resolve the packaged executable: $exe (expected $expected)');
  }
  final dl = YtDlp(exe);
  final version = await dl.version();
  if (version != '2026.10.26') throw StateError('Unexpected version: $version');
  final deno = await Process.run(p.join(p.dirname(exe), 'deno.exe'), ['--version']);
  if (deno.exitCode != 0 || !(deno.stdout as String).startsWith('deno 2.9.8')) {
    throw StateError('Bundled JavaScript runtime failed: ${deno.stderr}');
  }
  final report = <String, Object?>{
    'packagedDownloader': exe, 'version': version, 'systemPath': Platform.environment['PATH'],
    'bundledRuntime': true, 'liveDownload': 'not requested',
  };
  if (args.contains('--live')) {
    final dir = await Directory.systemTemp.createTemp('Quran Clipper live smoke ');
    try {
      final id = Platform.environment['LIVE_YOUTUBE_ID'] ?? 'dzLTlrwvuKs'; // Existing repository live-test video.
      report['title'] = (await dl.metadata(id))['title'];
      final audio = await dl.download(id, dir, video: false);
      final video = await dl.download(id, dir, video: true, maxHeight: 360);
      report['audioBytes'] = await File(audio).length();
      report['videoBytes'] = await File(video).length();
      report['liveDownload'] = 'passed';
    } catch (e) {
      // Hosted runners are often blocked by YouTube: that's YouTube's answer,
      // and the packaged tools worked to get it. Anything else (a tool that
      // won't start, a missing runtime, a crash) is a real failure.
      final youtube = isYouTubeRefusal(e);
      report['liveDownload'] = youtube ? 'refused by YouTube' : 'failed';
      report['liveError'] = e.toString();
      if (e is DownloadException && e.detail != null) report['liveDetail'] = e.detail;
      if (!youtube) exitCode = 1;
    } finally {
      await dir.delete(recursive: true);
    }
  }
  await File('windows-downloader-smoke.json').writeAsString(
      const JsonEncoder.withIndent('  ').convert(report));
  stdout.writeln(const JsonEncoder.withIndent('  ').convert(report));
}
