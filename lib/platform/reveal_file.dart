import 'dart:io';

import 'package:flutter/foundation.dart';

/// Shows the file at [path] selected in Finder or Explorer. False when that
/// can't be done here, and its folder has to be opened instead. Throws when
/// Finder couldn't show it.
Future<bool> revealFile(
  String path, {
  @visibleForTesting Future<ProcessResult> Function(String, List<String>) run = Process.run,
  @visibleForTesting bool? macOS,
  @visibleForTesting bool? windows,
}) async {
  if (macOS ?? Platform.isMacOS) {
    final result = await run('open', ['-R', path]);
    if (result.exitCode != 0) {
      final why = '${result.stderr}'.trim();
      throw FileSystemException(why.isEmpty ? 'Finder could not show it' : why, path);
    }
    return true;
  }
  if (windows ?? Platform.isWindows) {
    // explorer splits "/select," arguments at commas unless the path is
    // quoted, which only happens when it contains a space.
    if (path.contains(',') && !path.contains(RegExp(r'\s'))) return false;
    // Its exit code says nothing: it's 1 even when the folder opens.
    await run('explorer', ['/select,', path]);
    return true;
  }
  return false;
}
