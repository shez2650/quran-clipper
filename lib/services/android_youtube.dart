import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../core/cancellation.dart';
import 'yt_dlp.dart';

class AndroidRuntimeException extends DownloadException {
  AndroidRuntimeException(super.message);
}

/// Android's packaged Python/QuickJS yt-dlp runtime runs through a native channel.
class AndroidYouTube {
  AndroidYouTube({MethodChannel? channel}) : channel = channel ?? const MethodChannel('quran_clipper/youtube');
  final MethodChannel channel;

  Future<T> _call<T>(String method, Map<String, Object?> args,
      {CancelHandle? cancel, void Function(double)? onProgress}) async {
    if (cancel?.cancelled ?? false) throw CancelledException();
    final requestId = '${DateTime.now().microsecondsSinceEpoch}-${method.hashCode}';
    channel.setMethodCallHandler((call) async {
      if (call.method == 'progress' && call.arguments is Map) {
        final values = call.arguments as Map;
        if (values['requestId'] == requestId && values['fraction'] is num) {
          onProgress?.call((values['fraction'] as num).toDouble());
        }
      }
    });
    final timer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      // Initialization may still be unpacking Python when cancellation arrives.
      if (cancel?.cancelled ?? false) {
        unawaited(channel.invokeMethod<bool>('cancel', {'requestId': requestId})
            .catchError((_) => false));
      }
    });
    try {
      final result = await channel.invokeMethod<T>(method, {...args, 'requestId': requestId});
      if (cancel?.cancelled ?? false) throw CancelledException();
      if (result == null) throw DownloadException('YouTube returned no usable media.');
      return result;
    } on PlatformException catch (e) {
      if (cancel?.cancelled ?? false) throw CancelledException();
      if (e.code == 'youtube_runtime') {
        throw AndroidRuntimeException('The packaged Android downloader could not start: ${e.message ?? e.code}');
      }
      final detail = e.message ?? e.code;
      if (RegExp(r'confirm you.re not a bot|sign in|login required|authentication', caseSensitive: false)
          .hasMatch(detail)) {
        throw DownloadException('YouTube requires sign-in or bot verification for this video or connection. '
            'Quran Clipper cannot authenticate this request. Try a public video later or open a local file.');
      }
      if (RegExp(r'http error 429|rate.limit|too many requests', caseSensitive: false)
          .hasMatch(detail)) {
        throw DownloadException('YouTube is limiting this connection. Wait and try again later.');
      }
      throw DownloadException('YouTube could not download this video. It may be unavailable, private, '
          'restricted, or blocked by YouTube. $detail');
    } finally {
      timer.cancel();
      channel.setMethodCallHandler(null);
    }
  }

  Future<Map<String, dynamic>> metadata(String id, {CancelHandle? cancel}) async =>
      jsonDecode(await _call<String>('metadata', {'videoId': id}, cancel: cancel)) as Map<String, dynamic>;

  Future<String> download(String id, Directory directory, {required bool video,
      int maxHeight = 1080, CancelHandle? cancel, void Function(double)? onProgress}) async {
    if (cancel?.cancelled ?? false) throw CancelledException();
    await directory.create(recursive: true);
    final temp = await directory.createTemp('.youtube-');
    try {
      final output = await _call<String>('download', {'videoId': id, 'directory': temp.path,
        'video': video, 'maxHeight': maxHeight}, cancel: cancel, onProgress: onProgress);
      final path = p.normalize(p.absolute(output));
      if (!p.isWithin(p.absolute(temp.path), path) || !await File(path).exists() ||
          await File(path).length() == 0) {
        throw DownloadException('YouTube returned no usable media.');
      }
      if (cancel?.cancelled ?? false) throw CancelledException();
      final target = p.join(directory.path, '${video ? 'video' : 'audio'}${p.extension(path)}');
      await File(path).rename(target);
      onProgress?.call(1);
      return target;
    } finally {
      if (await temp.exists()) await temp.delete(recursive: true);
    }
  }
}
