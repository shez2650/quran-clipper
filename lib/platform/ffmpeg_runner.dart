import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit_config.dart';
import 'package:ffmpeg_kit_flutter_new/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import '../core/cancellation.dart';
import '../core/render.dart' show filterScriptOptionClassic, filterScriptOptionModern, readsExactlyFromSeek;
export '../core/cancellation.dart';

class MediaInfo {
  const MediaInfo({
    required this.duration,
    required this.hasAudio,
    required this.hasVideo,
    this.videoDuration,
    this.videoHeight,
    this.seeksExactly = false,
  });
  final double duration;
  final bool hasAudio;
  final bool hasVideo;

  /// Length and height of the picture (not cover art), when known.
  final double? videoDuration;
  final int? videoHeight;

  /// Whether a part of the sound can be read from a seek point without
  /// changing a sample (see [readsExactlyFromSeek]).
  final bool seeksExactly;
}

/// Asks [cancel] to stop an FFmpegKit session without letting a failure to
/// do so (thrown at once or later) go unhandled: [onError] hears about it,
/// and the caller's give-up timer still ends the wait.
void cancelQuietly(Future<void> Function() cancel, {void Function(Object error)? onError}) {
  void report(Object e) => onError != null ? onError(e) : debugPrint('Could not cancel ffmpeg: $e');
  try {
    unawaited(cancel().then<void>((_) {}, onError: (Object e) => report(e)));
  } catch (e) {
    report(e);
  }
}

class FfmpegException implements Exception {
  FfmpegException(this.message, [this.log = '']);
  final String message;
  final String log;

  /// The last few meaningful lines of ffmpeg's output.
  String get tail {
    final lines = log.split('\n').where((l) => l.trim().isNotEmpty).toList();
    return lines.skip(lines.length > 6 ? lines.length - 6 : 0).join('\n');
  }

  @override
  String toString() => '$message\n$tail';
}

/// How long a cancelled ffmpeg job gets to stop before it's given up on.
const cancelGiveUpAfter = Duration(seconds: 3);

/// A cancelled ffmpeg job that didn't stop in time and was given up on. It
/// may still be running, and may still write its output until [stopped]
/// completes. Whoever owns that output cleans it up then: the runner never
/// deletes files, so a late finish can't remove a later export's file.
class FfmpegAbandoned extends CancelledException {
  FfmpegAbandoned(this.stopped);
  final Future<void> stopped;
}

abstract class FfmpegRunner {
  /// Swapped for [ProcessFfmpegRunner] in tests.
  static FfmpegRunner instance = KitFfmpegRunner();

  /// Runs ffmpeg. [onProgress] gets seconds of output written so far.
  /// Throws [CancelledException] (or [FfmpegAbandoned]) when [cancel] is used.
  Future<void> run(List<String> args, {void Function(double seconds)? onProgress, CancelHandle? cancel});

  Future<MediaInfo> probe(String path);

  /// The option that reads a filter graph from a file on this ffmpeg.
  String get filterScriptOption => filterScriptOptionClassic;
}

/// FFmpegKit plugin: the same ffmpeg build on Android, macOS and Windows.
class KitFfmpegRunner extends FfmpegRunner {
  bool _configured = false;

  Future<void> _configure() async {
    if (_configured) return;
    _configured = true;
    try {
      await FFmpegKitConfig.enableLogs();
    } catch (_) {}
  }

  @override
  Future<void> run(List<String> args, {void Function(double seconds)? onProgress, CancelHandle? cancel}) async {
    await _configure();
    if (cancel?.cancelled ?? false) throw CancelledException();
    final done = Completer<void>();
    final stopped = Completer<void>();
    var abandoned = false;
    void finish([Object? error]) {
      if (done.isCompleted) return;
      if (error == null) {
        done.complete();
      } else {
        done.completeError(error);
      }
    }

    final session = await FFmpegKit.executeWithArgumentsAsync(
      args,
      (session) async {
        try {
          // Given up on, and has only now stopped: nothing is waiting for it.
          if (abandoned) return;
          final code = await session.getReturnCode();
          if (ReturnCode.isSuccess(code)) {
            finish();
          } else if (ReturnCode.isCancel(code) || (cancel?.cancelled ?? false)) {
            finish(CancelledException());
          } else {
            final log = await session.getAllLogsAsString() ?? '';
            finish(FfmpegException('ffmpeg failed (code ${code?.getValue()})', log));
          }
        } catch (e) {
          finish(e);
        } finally {
          if (!stopped.isCompleted) stopped.complete();
        }
      },
      null,
      onProgress == null ? null : (stats) => done.isCompleted ? null : onProgress(stats.getTime() / 1000.0),
    );
    Timer? giveUp;
    void stop() {
      if (done.isCompleted) return;
      cancelQuietly(() => FFmpegKit.cancel(session.getSessionId()));
      // FFmpeg can't stop while the system is holding up a file it's opening,
      // for instance behind a macOS privacy prompt. Don't make the user wait.
      giveUp ??= Timer(cancelGiveUpAfter, () {
        if (done.isCompleted) return;
        abandoned = true;
        finish(FfmpegAbandoned(stopped.future));
      });
    }

    final FutureOr<void> Function() handler = stop;
    if (cancel != null) {
      cancel.onCancel = handler;
      // Cancelled while the session was starting.
      if (cancel.cancelled) stop();
    }
    try {
      return await done.future;
    } finally {
      giveUp?.cancel();
      if (cancel != null && identical(cancel.onCancel, handler)) cancel.onCancel = null;
    }
  }

  @override
  Future<MediaInfo> probe(String path) async {
    await _configure();
    final session = await FFprobeKit.getMediaInformation(path);
    final info = session.getMediaInformation();
    if (info == null) {
      final log = await session.getAllLogsAsString() ?? '';
      throw FfmpegException('Could not read this file. Is it an audio or video file?', log);
    }
    final streams = info.getStreams();
    // Cover art in MP3/M4A shows up as a one-frame video stream.
    final picture = streams.where((s) {
      if (s.getType() != 'video') return false;
      final disposition = s.getProperty('disposition');
      return !(disposition is Map && disposition['attached_pic'] == 1);
    }).firstOrNull;
    final sound = streams.where((s) => s.getType() == 'audio').firstOrNull;
    return MediaInfo(
      duration: double.tryParse(info.getDuration() ?? '') ?? 0,
      hasAudio: sound != null,
      hasVideo: picture != null,
      videoDuration: picture == null ? null : double.tryParse('${picture.getProperty('duration')}'),
      videoHeight: picture?.getHeight(),
      seeksExactly: readsExactlyFromSeek(
        format: info.getFormat(),
        codec: sound?.getCodec(),
        timeBase: sound?.getTimeBase(),
        sampleRate: int.tryParse(sound?.getSampleRate() ?? ''),
        hasPicture: picture != null,
      ),
    );
  }
}

/// Uses ffmpeg/ffprobe executables. Used by tests and as a fallback.
class ProcessFfmpegRunner extends FfmpegRunner {
  ProcessFfmpegRunner({this.ffmpeg = 'ffmpeg', this.ffprobe = 'ffprobe'});
  final String ffmpeg;
  final String ffprobe;

  String? _scriptOption;

  /// FFmpeg 8 removed `-filter_complex_script` in favour of `-/filter_complex`.
  @override
  String get filterScriptOption => _scriptOption ??= () {
        try {
          final out = Process.runSync(ffmpeg, ['-hide_banner', '-version']).stdout as String;
          final major = int.tryParse(RegExp(r'version n?(\d+)').firstMatch(out)?.group(1) ?? '') ?? 0;
          return major >= 8 ? filterScriptOptionModern : filterScriptOptionClassic;
        } catch (_) {
          return filterScriptOptionClassic;
        }
      }();

  @override
  Future<void> run(List<String> args, {void Function(double seconds)? onProgress, CancelHandle? cancel}) async {
    if (cancel?.cancelled ?? false) throw CancelledException();
    final p = await Process.start(ffmpeg, ['-progress', 'pipe:1', '-nostats', ...args]);
    final err = StringBuffer();
    final errDone = p.stderr.transform(const Utf8Decoder(allowMalformed: true)).forEach(err.write);
    final outDone = p.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .forEach((line) {
      if (line.startsWith('out_time_us=') && onProgress != null) {
        final us = int.tryParse(line.substring(12));
        if (us != null) onProgress(us / 1e6);
      }
    });
    Timer? escalate;
    void stop() {
      p.kill();
      // ffmpeg finishes writing on SIGTERM; if it's stuck, stop it outright.
      if (!Platform.isWindows) escalate ??= Timer(const Duration(seconds: 2), () => p.kill(ProcessSignal.sigkill));
    }

    final FutureOr<void> Function() handler = stop;
    if (cancel != null) {
      cancel.onCancel = handler;
      if (cancel.cancelled) stop();
    }
    try {
      final code = await p.exitCode;
      // Read the rest of the log, but don't wait on pipes held open elsewhere.
      await Future.wait([outDone, errDone]).timeout(const Duration(seconds: 5), onTimeout: () => const []);
      if (cancel?.cancelled ?? false) throw CancelledException();
      if (code != 0) throw FfmpegException('ffmpeg failed (code $code)', err.toString());
    } finally {
      escalate?.cancel();
      if (cancel != null && identical(cancel.onCancel, handler)) cancel.onCancel = null;
    }
  }

  @override
  Future<MediaInfo> probe(String path) async {
    final r = await Process.run(ffprobe, [
      '-v', 'error', '-show_entries',
      'format=duration,format_name:stream=codec_type,codec_name,time_base,sample_rate,duration,height:stream_disposition=attached_pic', '-of', 'json', path,
    ]);
    if (r.exitCode != 0) throw FfmpegException('Could not read this file.', r.stderr as String);
    final j = jsonDecode(r.stdout as String) as Map<String, dynamic>;
    final streams = ((j['streams'] as List?) ?? []).cast<Map>();
    final picture = streams
        .where((s) => s['codec_type'] == 'video' && (s['disposition'] as Map?)?['attached_pic'] != 1)
        .firstOrNull;
    final sound = streams.where((s) => s['codec_type'] == 'audio').firstOrNull;
    return MediaInfo(
      duration: double.tryParse(((j['format'] as Map?)?['duration'] ?? '').toString()) ?? 0,
      hasAudio: sound != null,
      hasVideo: picture != null,
      videoDuration: picture == null ? null : double.tryParse('${picture['duration']}'),
      videoHeight: (picture?['height'] as num?)?.toInt(),
      seeksExactly: readsExactlyFromSeek(
        format: (j['format'] as Map?)?['format_name'] as String?,
        codec: sound?['codec_name'] as String?,
        timeBase: sound?['time_base'] as String?,
        sampleRate: int.tryParse('${sound?['sample_rate']}'),
        hasPicture: picture != null,
      ),
    );
  }
}
