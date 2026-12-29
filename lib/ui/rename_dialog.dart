import 'package:flutter/material.dart';

/// Asks for a new title for a project now called [current]. Gives back the
/// title, trimmed and never blank, or null if it was cancelled. Saving it is
/// up to the caller.
Future<String?> askProjectTitle(BuildContext context, String current) =>
    showDialog<String>(context: context, builder: (_) => _RenameDialog(current));

class _RenameDialog extends StatefulWidget {
  const _RenameDialog(this.current);
  final String current;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final _text = TextEditingController(text: widget.current);

  bool get _blank => _text.text.trim().isEmpty;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _save() {
    if (!_blank) Navigator.pop(context, _text.text.trim());
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        title: const Text('Rename project'),
        content: TextField(
          controller: _text,
          autofocus: true,
          decoration: InputDecoration(labelText: 'Title', errorText: _blank ? 'Enter a title' : null),
          onChanged: (_) => setState(() {}),
          // Instead of onSubmitted, which would also leave the field when the
          // title is blank.
          onEditingComplete: _save,
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(onPressed: _blank ? null : _save, child: const Text('Save')),
        ],
      );
}
