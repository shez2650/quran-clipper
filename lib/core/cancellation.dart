import 'dart:async';

class CancelledException implements Exception {
  @override
  String toString() => 'Cancelled';
}

/// Lets a caller stop a running job (ffmpeg, a download, a copy).
class CancelHandle {
  bool cancelled = false;

  /// Set by whatever is running right now, and cleared when it stops.
  FutureOr<void> Function()? onCancel;

  Future<void> cancel() async {
    cancelled = true;
    await onCancel?.call();
  }

  void throwIfCancelled() {
    if (cancelled) throw CancelledException();
  }
}
