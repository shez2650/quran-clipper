import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../core/cancellation.dart';
import 'yt_dlp.dart';

/// The packaged Android downloader itself couldn't run (as opposed to
/// YouTube refusing a request).
class AndroidRuntimeException extends DownloadException {
  AndroidRuntimeException(super.message, {super.detail}) : super(problem: DownloadProblem.runtime);
}

/// How long a cancelled native download gets to stop before it's given up on.
const androidCancelGiveUpAfter = Duration(seconds: 5);

typedef _Listener = ({void Function(double)? progress, void Function(String)? metadata});

/// Android's packaged Python/QuickJS yt-dlp runtime runs through a native channel.
class AndroidYouTube {
  AndroidYouTube({MethodChannel? channel, this.cancelGiveUpAfter = androidCancelGiveUpAfter})
      : channel = channel ?? const MethodChannel('quran_clipper/youtube');
  final MethodChannel channel;
  final Duration cancelGiveUpAfter;

  /// Progress listeners by channel, then by request. Each channel gets one
  /// handler for its whole life, so concurrent requests never replace each
  /// other's listener.
  static final _listeners = <String, Map<String, _Listener>>{};
  static var _sequence = 0;

  /// Request ids are checked natively against `^[A-Za-z0-9_-]{1,64}$`.
  static String newRequestId() =>
      'r${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}_${(_sequence++).toRadixString(36)}';

  Map<String, _Listener> _dispatcher() => _listeners.putIfAbsent(channel.name, () {
        final listeners = <String, _Listener>{};
        channel.setMethodCallHandler((call) async {
          final args = call.arguments;
          if (args is Map) {
            final listener = listeners[args['requestId']];
            final fraction = args['fraction'];
            final json = args['json'];
            if (call.method == 'progress' && fraction is num) {
              listener?.progress?.call(fraction.toDouble().clamp(0.0, 1.0));
            } else if (call.method == 'metadata' && json is String) {
              listener?.metadata?.call(json);
            }
          }
          return null;
        });
        return listeners;
      });

  Future<T> _call<T>(String method, Map<String, Object?> args,
      {CancelHandle? cancel, void Function(double)? onProgress, void Function(String)? onMetadata,
      void Function()? onAbandoned}) async {
    cancel?.throwIfCancelled();
    final listeners = _dispatcher();
    final requestId = newRequestId();
    listeners[requestId] = (progress: onProgress, metadata: onMetadata);
    final call = channel.invokeMethod<T>(method, {...args, 'requestId': requestId});
    final gaveUp = Completer<T?>();
    var abandoned = false;
    Timer? giveUp;
    void stop() {
      // Sent once; the native side remembers it even if the download hasn't
      // started yet.
      unawaited(channel.invokeMethod<bool>('cancel', {'requestId': requestId}).then((_) {}, onError: (Object _) {}));
      giveUp ??= Timer(cancelGiveUpAfter, () {
        if (gaveUp.isCompleted) return;
        abandoned = true;
        gaveUp.completeError(CancelledException());
      });
    }

    final FutureOr<void> Function() handler = stop;
    if (cancel != null) {
      cancel.onCancel = handler;
      if (cancel.cancelled) stop();
    }
    try {
      final result = await Future.any<T?>([call, gaveUp.future]);
      cancel?.throwIfCancelled();
      if (result == null) throw DownloadException('YouTube returned no usable media.');
      return result;
    } on PlatformException catch (e) {
      if (cancel?.cancelled ?? false) throw CancelledException();
      final detail = [e.message ?? e.code, if (e.details != null) '${e.details}'].join('\n');
      if (e.code == 'youtube_runtime') {
        throw AndroidRuntimeException('The packaged Android downloader could not start: ${e.message ?? e.code}',
            detail: detail);
      }
      if (e.code == 'invalid_request') throw DownloadException('That request could not be sent.', detail: detail);
      throw youTubeFailure(detail);
    } finally {
      giveUp?.cancel();
      listeners.remove(requestId);
      if (cancel != null && identical(cancel.onCancel, handler)) cancel.onCancel = null;
      if (abandoned && onAbandoned != null) {
        unawaited(call.then((_) {}, onError: (Object _) {}).whenComplete(onAbandoned));
      }
    }
  }

  Future<Map<String, dynamic>> metadata(String id, {CancelHandle? cancel}) async {
    final text = await _call<String>('metadata', {'videoId': id}, cancel: cancel);
    try {
      return jsonDecode(text) as Map<String, dynamic>;
    } on FormatException catch (e) {
      throw DownloadException('YouTube sent back details the app could not read.', detail: '$e');
    }
  }

  /// What the packaged runtime reports about itself: yt-dlp version, whether
  /// QuickJS runs, whether the challenge solver imports, and whether
  /// [projectDir] (if given) is accepted as a download folder.
  /// [legacyProcessWait] checks QuickJS the way Android 7 (API 24-25), which
  /// lacks newer process methods, has to.
  Future<Map<String, Object?>> runtimeCheck({String? projectDir, @visibleForTesting bool legacyProcessWait = false}) async {
    final result = await channel.invokeMapMethod<String, Object?>(
        'runtimeCheck', {'projectDir': ?projectDir, if (legacyProcessWait) 'legacyProcessWait': true});
    return result ?? const {};
  }

  /// Whether the native side accepts [directory] as a download folder.
  Future<bool> acceptsFolder(String directory) async =>
      await channel.invokeMethod<bool>('validateDownloadFolder', {'directory': directory}) ?? false;

  Future<String> download(String id, Directory directory, {required bool video,
      int maxHeight = 1080, CancelHandle? cancel, void Function(double)? onProgress,
      void Function(String)? onMetadata, VideoFormats? formats}) async {
    // Try direct M4A first for audio-only imports. With video we need the
    // complete format list. A retry must never resume a different stream's
    // partial file, so each attempt has its own folder and request ID.
    Future<String> attempt(bool direct) => _download(id, directory, video: video, direct: direct,
        maxHeight: maxHeight, cancel: cancel, onProgress: onProgress, onMetadata: onMetadata, formats: formats);
    if (!video && formats == null) {
      try {
        return await attempt(true);
      } on DownloadException catch (e) {
        cancel?.throwIfCancelled();
        if (e.problem != DownloadProblem.other ||
            !RegExp(r'requested format (?:is )?not available|no (?:video )?formats|HTTP Error 403',
                caseSensitive: false).hasMatch(e.detail ?? e.message)) {
          rethrow;
        }
      }
    }
    return attempt(false);
  }

  Future<String> _download(String id, Directory directory, {required bool video, required bool direct,
      required int maxHeight, CancelHandle? cancel, void Function(double)? onProgress,
      void Function(String)? onMetadata, VideoFormats? formats}) async {
    cancel?.throwIfCancelled();
    await directory.create(recursive: true);
    final temp = await directory.createTemp('.youtube-');
    Future<void> removeTemp() async {
      try {
        if (await temp.exists()) await temp.delete(recursive: true);
      } catch (_) {}
    }

    try {
      final info = video ? await formats?.take(id, temp) : null;
      final output = await _call<String>('download', {'videoId': id, 'directory': temp.path,
        'video': video, 'maxHeight': maxHeight, 'directAudio': direct,
        'writeInfo': !video && formats != null, 'loadInfo': info != null},
          cancel: cancel, onProgress: onProgress, onMetadata: onMetadata,
          // A download given up on may still write here when it finally stops.
          onAbandoned: () => unawaited(removeTemp()));
      final path = p.normalize(p.absolute(output));
      final file = File(path);
      if (!await file.exists() || await file.length() == 0) {
        throw DownloadException('YouTube returned no usable media.', detail: output);
      }
      // The native side reports canonical paths (/data/data/…), while the
      // folder may have been given through a link (/data/user/0/…).
      if (!p.isWithin(await temp.resolveSymbolicLinks(), await file.resolveSymbolicLinks())) {
        throw DownloadException('YouTube returned no usable media.', detail: output);
      }
      if (!video) await formats?.capture(id, temp);
      cancel?.throwIfCancelled();
      final target = p.join(directory.path, '${video ? 'video' : 'audio'}${p.extension(path)}');
      if (await File(target).exists()) await File(target).delete();
      await File(path).rename(target);
      onProgress?.call(1);
      return target;
    } finally {
      await removeTemp();
    }
  }
}
