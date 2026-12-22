import 'dart:async';
import 'dart:io';

import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;

import '../platform/share_inbox.dart';
import 'android_youtube.dart';
import 'yt_dlp.dart';

/// CI overrides the build number, so report the installed package's version.
Future<String> installedAppVersion() async {
  try {
    final info = await PackageInfo.fromPlatform();
    if (info.version.isNotEmpty) {
      return info.buildNumber.isEmpty ? info.version : '${info.version} (build ${info.buildNumber})';
    }
  } catch (_) {
    // A package lookup failure must not prevent copying the original error.
  }
  return 'version unavailable';
}

/// What the downloader check found, as label: value lines.
typedef DiagnosticLines = List<(String, String)>;

/// Checks the YouTube downloader this platform uses: the packaged Android
/// runtime (yt-dlp, QuickJS, the challenge solver and the projects folder),
/// or the yt-dlp and Deno bundled with the desktop app.
Future<DiagnosticLines> checkDownloader({String? projectsFolder, AndroidYouTube? android}) async {
  final out = <(String, String)>[];
  try {
    if (Platform.isAndroid) {
      final r = await (android ?? AndroidYouTube()).runtimeCheck(projectDir: projectsFolder);
      out
        ..add(('yt-dlp', '${r['version']} (expected ${'2026.10.26'})'))
        ..add(('QuickJS', r['quickjs'] == true ? 'runs' : 'FAILED'))
        ..add(('Challenge solver', r['ejsImport'] == true ? 'yt-dlp-ejs ${r['ejsVersion']}' : 'NOT IMPORTABLE'))
        ..add(('JS runtimes', '${r['jsRuntimes'] ?? 'unknown'}'))
        ..add(('Projects folder', r['projectDirAccepted'] == true ? 'accepted' : 'REJECTED'))
        ..add(('ABIs', '${r['abis'] ?? ''}'));
    } else {
      final exe = await findYtDlp();
      if (exe == null) {
        out.add(('yt-dlp', 'MISSING'));
      } else {
        out.add(('yt-dlp', exe));
        out.add(('yt-dlp version', await YtDlp(exe).version()));
        final deno = File(p.join(p.dirname(exe), Platform.isWindows ? 'deno.exe' : 'deno'));
        if (await deno.exists()) {
          final r = await Process.run(deno.path, ['--version']).timeout(const Duration(seconds: 20));
          out.add(('Deno', '${r.stdout}'.split('\n').first.trim()));
        } else {
          out.add(('Deno', 'not bundled'));
        }
      }
    }
  } catch (e) {
    out.add(('Downloader check failed', e is DownloadException ? '${e.message}\n${e.detail ?? ''}'.trim() : '$e'));
  }
  return out;
}

final _secretPatterns = [
  RegExp(r'ya29\.[A-Za-z0-9._-]+'), // access tokens
  RegExp(r'1//[A-Za-z0-9._-]{10,}'), // refresh tokens
  RegExp(r'GOCSPX-[A-Za-z0-9._-]+'), // client secrets
  RegExp(r'''("?(?:access_token|refresh_token|id_token|client_secret|token)"?\s*[:=]\s*)"?[^"\s,}]+"?''',
      caseSensitive: false),
];

/// [text] with anything that looks like a Google token or secret removed,
/// and the user's home folder shortened to `~`.
String sanitizeDiagnostics(String text, {String? home}) {
  var out = text;
  for (final pattern in _secretPatterns) {
    out = out.replaceAllMapped(pattern, (m) => m.groupCount >= 1 && m.group(1) != null ? '${m.group(1)}[removed]' : '[removed]');
  }
  final h = home ?? Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
  if (h != null && h.length > 3) out = out.replaceAll(h, '~');
  return out;
}

/// A plain-text report to paste into a bug report. Never includes sign-in
/// tokens or the Google client secret.
Future<String> diagnosticsReport({Object? error, String? context, DiagnosticLines? downloader}) async {
  final b = StringBuffer()
    ..writeln('Quran Clipper ${await installedAppVersion()}')
    ..writeln('System: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}')
    ..writeln('Dart: ${Platform.version.split(' ').first}');
  if (context != null) b.writeln('While: $context');
  if (error != null) {
    b.writeln('\nProblem:');
    b.writeln(error is DownloadException ? error.message : '$error');
    if (error is DownloadException && error.detail != null && error.detail!.trim().isNotEmpty) {
      b.writeln('\nDetails:\n${error.detail!.trim()}');
    }
    if (error is ShareException && error.details.isNotEmpty) b.writeln('\nDetails:\n${error.details}');
  }
  if (downloader != null) {
    b.writeln('\nDownloader:');
    for (final (label, value) in downloader) {
      b.writeln('$label: $value');
    }
  }
  return sanitizeDiagnostics(b.toString().trimRight());
}
