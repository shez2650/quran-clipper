import 'package:flutter/material.dart';

import '../core/time_format.dart';

/// Owns the text being edited in a dialog, for as long as the dialog is shown:
/// it is still on screen, closing, after it has given its answer.
class TextDialog extends StatefulWidget {
  const TextDialog({super.key, required this.text, required this.builder});
  final String text;
  final Widget Function(BuildContext context, TextEditingController text) builder;

  @override
  State<TextDialog> createState() => _TextDialogState();
}

class _TextDialogState extends State<TextDialog> {
  late final _text = TextEditingController(text: widget.text);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _text);
}

/// Asks for a time in the recording, starting from [time]. "Use playhead"
/// answers with wherever [playhead] says it is by then. Null if cancelled or
/// not a time.
Future<double?> askForTime(
  BuildContext context, {
  required String title,
  required double time,
  required double Function() playhead,
}) =>
    showDialog<double>(
      context: context,
      builder: (_) => TextDialog(
        text: formatTime(time, decimals: 2),
        builder: (c, ctrl) => AlertDialog(
          // A phone on its side has little room above the keyboard.
          scrollable: true,
          title: Text(title),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(helperText: 'e.g. 1:23.5 or 83.5'),
            onSubmitted: (v) => Navigator.pop(c, parseTime(v)),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, playhead()), child: const Text('Use playhead')),
            TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(c, parseTime(ctrl.text)), child: const Text('Set')),
          ],
        ),
      ),
    );
