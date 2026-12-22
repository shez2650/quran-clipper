import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../core/cancellation.dart' show CancelHandle, CancelledException;

/// The release ZIP keeps these next to QuranClipper.exe, independent of cwd.
String bundledYtDlpPath(String executable) =>
    p.join(p.dirname(executable), 'tools', 'yt-dlp.exe');

String bundledMacYtDlpPath(String executable) => p.normalize(p.join(
    p.dirname(executable), '..', 'Resources', 'tools', 'yt-dlp_macos'));

/// Folders checked after PATH on macOS and Linux (Homebrew).
const defaultUnixFallbackFolders = ['/opt/homebrew/bin', '/usr/local/bin'];

/// Candidate yt-dlp paths in priority order: bundled copy first, then (on
/// Windows) the WinGet link, then PATH, then [fallbackFolders].
List<String> ytDlpCandidates({String? executable, bool? windows, bool? macos,
    Map<String, String>? environment, List<String>? fallbackFolders, p.Context? pathContext}) {
  final win = windows ?? Platform.isWindows;
  final mac = macos ?? (!win && Platform.isMacOS);
  if (!win && !mac && !Platform.isLinux) return const [];
  final ctx = pathContext ?? p.context;
  final env = environment ?? Platform.environment;
  final name = win ? 'yt-dlp.exe' : 'yt-dlp';
  final exe = executable ?? Platform.resolvedExecutable;
  return <String>[
    if (win) ctx.join(ctx.dirname(exe), 'tools', 'yt-dlp.exe'),
    if (mac) ctx.normalize(ctx.join(ctx.dirname(exe), '..', 'Resources', 'tools', 'yt-dlp_macos')),
    if (win && env['LOCALAPPDATA'] != null)
      ctx.join(env['LOCALAPPDATA']!, 'Microsoft', 'WinGet', 'Links', 'yt-dlp.exe'),
    for (final folder in (env['PATH'] ?? env['Path'] ?? '').split(win ? ';' : ':'))
      if (folder.trim().isNotEmpty) ctx.join(folder.replaceAll('"', ''), name),
    if (!win)
      for (final folder in fallbackFolders ?? defaultUnixFallbackFolders) ctx.join(folder, name),
  ];
}

/// Finds yt-dlp: the copy bundled with the app first, then (on Windows) the
/// WinGet link, then PATH, then [fallbackFolders]. The bundled copy always
/// wins, whatever else is installed.
Future<String?> findYtDlp({String? executable, bool? windows, bool? macos,
    Map<String, String>? environment, List<String>? fallbackFolders}) async {
  final candidates = ytDlpCandidates(
    executable: executable,
    windows: windows,
    macos: macos,
    environment: environment,
    fallbackFolders: fallbackFolders,
  );
  for (final candidate in candidates) {
    if (await File(candidate).exists()) return p.absolute(candidate);
  }
  return null;
}

/// What kind of problem stopped a download, for choosing what to do next.
enum DownloadProblem {
  /// YouTube asked for sign-in or bot verification.
  signIn,

  /// YouTube is limiting this connection.
  rateLimited,

  /// Private, removed, restricted or otherwise not available.
  unavailable,

  /// The downloader itself couldn't run.
  runtime,
  other,
}

class DownloadException implements Exception {
  DownloadException(this.message, {this.detail, this.problem = DownloadProblem.other});

  /// What to tell the user.
  final String message;

  /// What the downloader actually said, for diagnostics.
  final String? detail;
  final DownloadProblem problem;

  /// YouTube's own answer, which trying again another way won't change.
  bool get definitive => problem == DownloadProblem.signIn || problem == DownloadProblem.rateLimited;

  @override
  String toString() => message;
}

class YtDlpException extends DownloadException {
  YtDlpException(super.message, {super.detail, super.problem});
}

const signInMessage = 'YouTube requires sign-in or bot verification for this video or connection. '
    'Quran Clipper cannot authenticate this request. Try a public video later or open a local file.';

const limitedMessage = 'YouTube is limiting this connection. Wait and try again later.';

/// The most useful line of a downloader's error output.
String _keyLine(String detail) {
  final lines = detail.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
  return lines.lastWhere((l) => l.contains('ERROR'), orElse: () => lines.isEmpty ? '' : lines.last);
}

/// A plain explanation of a failed YouTube request, keeping what the
/// downloader said in [DownloadException.detail] and at the end of the message.
DownloadException youTubeFailure(String detail, {String? fallback}) {
  final said = _keyLine(detail);
  final tail = said.isEmpty ? '' : '\n\nYouTube said: $said';
  if (RegExp(r"confirm you.re not a bot|sign in|login required|authentication", caseSensitive: false)
      .hasMatch(detail)) {
    return YtDlpException('$signInMessage$tail', detail: detail, problem: DownloadProblem.signIn);
  }
  if (RegExp(r'http error 429|rate.limit|too many requests', caseSensitive: false).hasMatch(detail)) {
    return YtDlpException('$limitedMessage$tail', detail: detail, problem: DownloadProblem.rateLimited);
  }
  final unavailable = _unavailable.hasMatch(detail);
  return YtDlpException(
    '${fallback ?? 'YouTube could not download this video. It may be unavailable, private, restricted, or blocked by '
        'YouTube. Try again later or open a local file.'}${detail.trim().isEmpty ? '' : '\n${detail.trim()}'}',
    detail: detail,
    problem: unavailable ? DownloadProblem.unavailable : DownloadProblem.other,
  );
}

/// YouTube saying this video can't be had: private, removed, restricted or
/// blocked where the request comes from. Not "Requested format is not
/// available", which is the downloader's own format choice failing.
final _unavailable = RegExp(
    r'private video|video unavailable|this video is (?:not|no longer) available|'
    r'available in your country|blocked (?:it )?in your country|geo.?restrict|'
    r'has been removed|removed by the uploader|account associated with this video has been terminated|'
    r'members.only|age.restricted|inappropriate for some users|copyright',
    caseSensitive: false);

/// YouTube itself refusing, in what the downloader said: a bot check or
/// sign-in, a rate limit or a refused stream, or [_unavailable].
final _remoteRefusal = RegExp(
    r"confirm you.re not a bot|sign in to confirm|login required|HTTP Error (?:403|429)|too many requests|rate.limit",
    caseSensitive: false);

/// The downloader itself failing, even when the message names YouTube: no
/// usable format, a page it could not read, no JavaScript runtime, or a
/// request that never got an answer.
final _downloaderFault = RegExp(
    r'requested format is not available|unable to extract|unsupported url|no supported javascript runtime|'
    r'js runtime|jsc? challenge|nsig|signature extraction|did not respond in time|stopped arriving|timed out',
    caseSensitive: false);

/// Whether [e] is YouTube refusing the request (a bot check or sign-in, a
/// rate limit, a private, removed or blocked video) rather than the
/// downloader failing to run or to understand YouTube's answer. Only
/// explicit refusals count: an extractor or format error, a missing
/// JavaScript runtime and a timeout are all failures of the downloader.
bool isYouTubeRefusal(Object e) {
  if (e is! DownloadException) return false;
  final said = '${e.detail ?? ''}\n${e.message}';
  if (e.problem == DownloadProblem.runtime || _downloaderFault.hasMatch(said)) return false;
  switch (e.problem) {
    case DownloadProblem.signIn:
    case DownloadProblem.rateLimited:
    case DownloadProblem.unavailable:
      return true;
    case DownloadProblem.runtime:
      return false;
    case DownloadProblem.other:
      return _remoteRefusal.hasMatch(said) || _unavailable.hasMatch(said);
  }
}

/// yt-dlp's format choice for audio, with any single file as a last resort.
const audioFormatSelector = 'ba[ext=m4a]/ba/b';

// A JSON object on one line, even with newlines or quotes in the title.
const metadataPrefix = 'qc-meta:';
const metadataTemplate = 'before_dl:$metadataPrefix%(.{title,uploader,duration})j';

/// A one-use handoff from the audio extraction to the optional video.
/// The info contains expiring URLs. Only use the file from this download's
/// fresh scratch folder, never a project file or a path from the user.
class VideoFormats {
  String? _id;
  Uint8List? _data;

  Future<void> capture(String id, Directory temp) async {
    _data = null;
    final file = File(p.join(temp.path, 'audio.info.json'));
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.file ||
          await file.length() > 8 * 1024 * 1024) {
        return;
      }
      _data = await file.readAsBytes();
      _id = id;
    } on FileSystemException {
      // The video can always be extracted normally.
    }
  }

  Future<File?> take(String id, Directory temp) async {
    final bytes = _data;
    _data = null;
    if (id != _id || bytes == null || bytes.isEmpty) return null;
    try {
      return await File(p.join(temp.path, 'audio.info.json')).writeAsBytes(bytes);
    } on FileSystemException {
      return null;
    }
  }
}

/// yt-dlp's format choice for video up to [maxHeight]: H.264 MP4 first, then
/// any MP4, then any video, then any single file.
String videoFormatSelector(int maxHeight) =>
    'bv*[height<=$maxHeight][ext=mp4][vcodec^=avc1]/bv*[height<=$maxHeight][ext=mp4]/bv*[height<=$maxHeight]/b';

/// How long a download may go without any output before it's stopped.
const downloadIdleTimeout = Duration(seconds: 60);

typedef StartDownloader = Future<Process> Function(String executable, List<String> arguments);

/// Uses separate arguments throughout; never invokes a shell.
class YtDlp {
  YtDlp(this.executable, {StartDownloader? start, this.idleTimeout = downloadIdleTimeout, String? cacheDir})
      : _start = start ?? ((exe, args) => Process.start(exe, args)),
        cacheDir = cacheDir ?? p.join(Directory.systemTemp.path, 'quran_clipper_yt_dlp_cache');
  final String executable;
  final StartDownloader _start;
  final Duration idleTimeout;

  /// yt-dlp keeps what it learns about YouTube's player here between runs.
  final String cacheDir;

  List<String> get _common {
    final deno = p.join(p.dirname(executable), Platform.isWindows ? 'deno.exe' : 'deno');
    return [
      '--ignore-config', '--no-playlist', '--no-plugin-dirs',
      '--no-remote-components', '--cache-dir', cacheDir, '--encoding', 'utf-8',
      '--socket-timeout', '20', '--retries', '2', '--fragment-retries', '2',
      '--abort-on-unavailable-fragments',
      if (File(deno).existsSync())
        ...['--no-js-runtimes', '--js-runtimes', 'deno:$deno'],
    ];
  }

  Future<String> version() async {
    final lines = <String>[];
    await _run(['--ignore-config', '--version'], onLine: lines.add, timeout: const Duration(seconds: 30));
    return lines.join('\n').trim();
  }

  Future<Map<String, dynamic>> metadata(String id, {CancelHandle? cancel}) async {
    final lines = <String>[];
    await _run([..._common, '--skip-download', '--dump-single-json',
      '--', 'https://www.youtube.com/watch?v=$id'],
      cancel: cancel, onLine: lines.add, timeout: const Duration(seconds: 90));
    try {
      return jsonDecode(lines.join('\n')) as Map<String, dynamic>;
    } on FormatException catch (e) {
      throw YtDlpException('YouTube sent back details the app could not read.', detail: '$e');
    }
  }

  Future<String> download(String id, Directory directory, {required bool video,
      int maxHeight = 1080, CancelHandle? cancel, void Function(double)? onProgress,
      void Function(String)? onMetadata, VideoFormats? formats}) async {
    if (cancel?.cancelled ?? false) throw CancelledException();
    await directory.create(recursive: true);
    // A failed/cancelled late footage download must never delete saved audio.
    final temp = await directory.createTemp('.youtube-');
    try {
      final base = video ? 'video' : 'audio';
      final info = video ? await formats?.take(id, temp) : null;
      String? downloaded;
      await _run([
        ..._common, '--newline', '--progress', '--no-simulate',
        '-f', video ? videoFormatSelector(maxHeight) : audioFormatSelector,
        '-o', p.join(temp.path, '$base.%(ext)s'),
        '--progress-template', 'download:progress:%(progress._percent_str)s',
        if (onMetadata != null) ...['--print', metadataTemplate],
        if (!video && formats != null) '--write-info-json',
        '--print', 'after_move:filepath',
        if (info != null) ...['--load-info-json', info.path]
        else ...['--', 'https://www.youtube.com/watch?v=$id'],
      ], cancel: cancel, idleTimeout: idleTimeout, onLine: (line) {
        if (line.startsWith(metadataPrefix)) {
          onMetadata?.call(line.substring(metadataPrefix.length));
          return;
        }
        final match = RegExp(r'^progress:\s*([\d.]+)%').firstMatch(line);
        if (match != null) {
          final v = double.tryParse(match.group(1)!);
          if (v != null) onProgress?.call((v / 100).clamp(0, 1));
        } else if (line.trim().isNotEmpty) {
          final candidate = p.normalize(p.absolute(line.trim()));
          if (p.isWithin(p.absolute(temp.path), candidate) && File(candidate).existsSync()) {
            downloaded = candidate;
          }
        }
      });
      if (!video) await formats?.capture(id, temp);
      cancel?.throwIfCancelled();
      if (downloaded == null || await File(downloaded!).length() == 0) {
        throw YtDlpException('YouTube returned no usable media. Try another video or open a local file.');
      }
      final target = p.join(directory.path, '$base${p.extension(downloaded!)}');
      if (await File(target).exists()) await File(target).delete();
      await File(downloaded!).rename(target);
      onProgress?.call(1);
      return target;
    } finally {
      // Windows can hold a just-killed process's files for a moment. A
      // leftover temporary folder must not hide why the download stopped.
      try {
        if (await temp.exists()) await temp.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// Runs yt-dlp. Cancelling sends SIGTERM first (so the one-file launcher
  /// can stop Python and Deno and clean up after itself), then SIGKILL if it
  /// hasn't stopped after 1.5 seconds; on Windows the whole process tree is
  /// ended. It never waits forever on output pipes that a leftover child
  /// process still holds open.
  Future<void> _run(List<String> arguments, {CancelHandle? cancel,
      required void Function(String) onLine, Duration? timeout, Duration? idleTimeout}) async {
    if (cancel?.cancelled ?? false) throw CancelledException();
    final Process process;
    try {
      process = await _start(executable, arguments);
    } on ProcessException catch (e) {
      throw YtDlpException('Could not start the YouTube downloader. Reinstall the complete app package. ${e.message}',
          detail: '$e', problem: DownloadProblem.runtime);
    }
    var stopping = false;
    var exited = false;
    var timedOut = false;
    var stalled = false;
    Timer? forceKill;
    Future<void> stop() async {
      if (stopping || exited) return;
      stopping = true;
      if (Platform.isWindows) {
        // yt-dlp's one-file launcher and JavaScript runtime are child processes.
        try {
          final result = await Process.run(p.join(Platform.environment['SystemRoot'] ?? r'C:\Windows',
              'System32', 'taskkill.exe'), ['/PID', '${process.pid}', '/T', '/F']);
          if (result.exitCode != 0) process.kill();
        } catch (_) {
          process.kill();
        }
      } else {
        process.kill(ProcessSignal.sigterm);
        forceKill = Timer(const Duration(milliseconds: 1500), () {
          if (!exited) process.kill(ProcessSignal.sigkill);
        });
      }
    }

    var lastActivity = DateTime.now();
    final errors = <String>[];
    final outDone = Completer<void>();
    final errDone = Completer<void>();
    final outSub = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
      lastActivity = DateTime.now();
      onLine(line);
    }, onDone: () => outDone.isCompleted ? null : outDone.complete(),
        onError: (Object _) => outDone.isCompleted ? null : outDone.complete());
    final errSub = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
      lastActivity = DateTime.now();
      errors.add(line);
      if (errors.length > 12) errors.removeAt(0);
    }, onDone: () => errDone.isCompleted ? null : errDone.complete(),
        onError: (Object _) => errDone.isCompleted ? null : errDone.complete());

    final watch = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (cancel?.cancelled ?? false) unawaited(stop());
      if (idleTimeout != null && DateTime.now().difference(lastActivity) > idleTimeout) {
        stalled = true;
        unawaited(stop());
      }
    });
    final deadline = timeout == null ? null : Timer(timeout, () {
      timedOut = true;
      unawaited(stop());
    });
    try {
      final code = await process.exitCode;
      exited = true;
      // Read what's left, but a child still holding the pipes can't hold us.
      await Future.wait([outDone.future, errDone.future])
          .timeout(Duration(seconds: stopping ? 1 : 5), onTimeout: () => const []);
      if (cancel?.cancelled ?? false) throw CancelledException();
      final said = errors.join('\n');
      if (timedOut) throw YtDlpException('YouTube did not respond in time. Try again later.', detail: said);
      if (stalled) {
        throw YtDlpException('The download stopped arriving for over ${idleTimeout!.inSeconds} seconds. '
            'Check the connection and try again.', detail: said);
      }
      if (code != 0) throw youTubeFailure(said);
    } finally {
      exited = true;
      watch.cancel();
      deadline?.cancel();
      forceKill?.cancel();
      await outSub.cancel();
      await errSub.cancel();
    }
  }
}
