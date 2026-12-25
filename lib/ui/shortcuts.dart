import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Keys that may auto-repeat while held.
final _repeatable = {
  LogicalKeyboardKey.arrowLeft,
  LogicalKeyboardKey.arrowRight,
  LogicalKeyboardKey.comma,
  LogicalKeyboardKey.period,
  LogicalKeyboardKey.bracketLeft,
  LogicalKeyboardKey.bracketRight,
};

/// Runs the shortcut [e] stands for, if the screen of [context] is in front.
/// Text fields keep their keys.
///
/// True if it stands for one, including when it is only being held down.
bool runShortcut(BuildContext context, KeyEvent e, Map<SingleActivator, VoidCallback> shortcuts) {
  if (ModalRoute.of(context)?.isCurrent != true) return false;
  if (e is KeyUpEvent) return false;
  final focused = FocusManager.instance.primaryFocus?.context?.widget;
  if (focused is EditableText) return false;
  for (final entry in shortcuts.entries) {
    if (entry.key.accepts(e, HardwareKeyboard.instance)) {
      if (e is! KeyRepeatEvent || _repeatable.contains(e.logicalKey)) entry.value();
      return true;
    }
  }
  return false;
}
