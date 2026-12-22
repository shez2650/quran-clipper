import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import '../core/cancellation.dart';
import '../core/models.dart' show newId;

/// Something another Android app shared: a file ([uri]), or [text].
class IncomingShare {
  const IncomingShare({this.uri, this.text});
  final String? uri;
  final String? text;
}

/// Why a shared file could not be brought in, worded for the user.
class ShareException implements Exception {
  ShareException(this.message, [this.details = '']);

  factory ShareException.from(PlatformException e) => ShareException(
      switch (e.code) {
        'unavailable' => 'Quran Clipper could not open this file. It may have been moved or deleted, or the other '
            'app no longer allows it to be read. Try sharing it again.',
        'incomplete' => 'The other app stopped before sending the whole file. Open the file there to check it is '
            'fully downloaded, then try again.',
        'no_space' => 'There is not enough free space on this device to copy the file.',
        _ => 'The shared file could not be copied. Try again, or save it to this device and choose it from here.',
      },
      '${e.code}: ${e.message ?? ''}');

  final String message;

  /// The original problem, for diagnostics.
  final String details;

  @override
  String toString() => message;
}

/// Receives what other Android apps share, and copies shared files into the
/// app's own storage (see ShareChannel.kt).
class ShareInbox {
  ShareInbox._() {
    _channel.setMethodCallHandler(_onCall);
  }
  static final instance = ShareInbox._();
  static const _channel = MethodChannel('quran_clipper/share');

  /// Told that a share is waiting to be collected with [take].
  void Function()? onShared;

  final _progress = <String, void Function(String? name, int copied, int? size)>{};

  Future<void> _onCall(MethodCall call) async {
    switch (call.method) {
      case 'shared':
        onShared?.call();
      case 'progress':
        final a = call.arguments as Map;
        final size = a['size'] as int;
        _progress[a['requestId']]?.call(a['name'] as String?, a['copied'] as int, size > 0 ? size : null);
    }
  }

  /// The share waiting to be handled, if any. Each is only given out once.
  Future<IncomingShare?> take() async {
    final m = await _channel.invokeMapMethod<String, String?>('take');
    return m == null ? null : IncomingShare(uri: m['uri'], text: m['text']);
  }

  /// Copies the shared file [uri] into app storage, under a generated name.
  /// The caller owns the copy. When cancelled or failed, nothing is left
  /// behind.
  Future<({File file, String? name})> copy(String uri,
      {required CancelHandle cancel, void Function(String? name, int copied, int? size)? onProgress}) async {
    cancel.throwIfCancelled();
    final requestId = newId();
    if (onProgress != null) _progress[requestId] = onProgress;
    Future<void> stop() => _channel.invokeMethod<void>('cancel', {'requestId': requestId});
    cancel.onCancel = stop;
    try {
      final m = await _channel.invokeMapMethod<String, String?>('copy', {'requestId': requestId, 'uri': uri});
      final file = File(m!['path']!);
      if (cancel.cancelled) {
        // Cancelled just as it finished.
        if (await file.exists()) await file.delete();
        throw CancelledException();
      }
      return (file: file, name: m['name']);
    } on PlatformException catch (e) {
      if (cancel.cancelled || e.code == 'cancelled') throw CancelledException();
      throw ShareException.from(e);
    } finally {
      _progress.remove(requestId);
      if (identical(cancel.onCancel, stop)) cancel.onCancel = null;
    }
  }
}
