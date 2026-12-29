import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'project_saver.dart';

/// Shown until the latest edits are saved, once saving them has failed.
class SaveProblem extends StatelessWidget {
  const SaveProblem({super.key, required this.saver, required this.error});
  final ProjectSaver saver;
  final Object error;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final on = t.colorScheme.onErrorContainer;
    final e = error;
    final reason = e is FileSystemException ? e.osError?.message ?? e.message : '$e';
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
        decoration: BoxDecoration(color: t.colorScheme.errorContainer, borderRadius: BorderRadius.circular(12)),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Your latest edits are not saved', style: t.textTheme.titleSmall?.copyWith(color: on)),
                  Text(
                    'Check there is free space, then retry. ($reason)',
                    maxLines: MediaQuery.sizeOf(context).height < 600 ? 1 : 2,
                    overflow: TextOverflow.ellipsis,
                    style: t.textTheme.bodySmall?.copyWith(color: on),
                  ),
                ],
              ),
            ),
            TextButton(
              onPressed: saver.saving ? null : () => unawaited(saver.flush()),
              child: Text(saver.saving ? 'Saving…' : 'Retry'),
            ),
          ],
        ),
      ),
    );
  }
}
