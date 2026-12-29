import 'package:flutter/foundation.dart';

/// Lets only one of a screen's previews play at a time: whichever takes its
/// turn last. The others listen, and stop when it isn't theirs any more.
class PreviewTurn extends ChangeNotifier {
  Object? _holder;

  bool isHeldBy(Object preview) => identical(_holder, preview);

  void take(Object preview) {
    if (isHeldBy(preview)) return;
    _holder = preview;
    notifyListeners();
  }
}
