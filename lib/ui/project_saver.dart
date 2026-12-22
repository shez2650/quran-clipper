import 'dart:async';

import 'package:flutter/foundation.dart';

/// Saves a project a moment after each change, and knows whether the latest
/// change has really been saved.
///
/// Every change is a new revision. A revision only counts as saved once the
/// write that included it has succeeded, so a failed write, or an earlier one
/// that finishes late, never makes newer changes look safe.
class ProjectSaver extends ChangeNotifier {
  ProjectSaver(this._write, {this.delay = const Duration(milliseconds: 600)});

  /// Writes the project as it is when called. May throw or fail.
  final Future<void> Function() _write;
  final Duration delay;

  int _revision = 0, _saved = 0;
  Timer? _timer;
  Future<bool>? _running;

  /// The latest change isn't known to be saved.
  bool get unsaved => _saved < _revision;
  bool get saving => _running != null;

  /// Why the last write failed. Kept until one succeeds.
  Object? get error => _error;
  Object? _error;

  /// Notes a change, saved after [delay] unless another one follows.
  void changed() {
    _revision++;
    _timer?.cancel();
    _timer = Timer(delay, () => unawaited(flush()));
    notifyListeners();
  }

  /// Saves now, along with anything changed before that finishes. True when
  /// everything is saved, false when a write failed (see [error]). Never
  /// throws, and also tries again after a failure.
  Future<bool> flush() {
    _timer?.cancel();
    if (_running case final running?) return running;
    if (!unsaved) return Future.value(true);
    final run = _running = _run().whenComplete(() {
      _running = null;
      notifyListeners();
    });
    notifyListeners();
    return run;
  }

  Future<bool> _run() async {
    try {
      while (unsaved) {
        final revision = _revision;
        await _write();
        _saved = revision;
        _error = null;
      }
      return true;
    } catch (e) {
      debugPrint('Could not save the project: $e');
      _error = e;
      return false;
    }
  }
}
