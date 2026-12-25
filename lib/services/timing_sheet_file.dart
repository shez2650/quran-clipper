import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/models.dart';
import '../platform/file_save.dart';
import 'storage.dart';

/// Saves a timing sheet as a text file: next to the exports on a computer,
/// or wherever the user picks on a phone. Says where it went, or null if the
/// user backed out.
Future<String?> saveTimingSheet(Project project, String text) async {
  final name = '${safeFileName(project.title)} (ayah timings)';
  if (isDesktop) return (await _writeNew(await desktopExportDir(), name, text)).path;
  // Android only saves copies of the app's own files.
  final dir = await ProjectStore.instance.createDir(project.id);
  final copy = await _writeNew(dir, '.timings-${newId()}', text);
  try {
    return await NativeFileSave().save(copy.path, fileName: '$name.txt') ? '$name.txt' : null;
  } finally {
    try {
      await copy.delete();
    } catch (_) {}
  }
}

/// Writes "[name].txt" in [dir], or "[name] (2).txt" and so on, never over a
/// file that's already there.
Future<File> _writeNew(Directory dir, String name, String text) async {
  for (var i = 1; i <= 1000; i++) {
    final file = File(p.join(dir.path, i == 1 ? '$name.txt' : '$name ($i).txt'));
    try {
      await file.create(exclusive: true);
    } on FileSystemException {
      if (await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.notFound) continue;
      rethrow;
    }
    try {
      return await file.writeAsString(text, flush: true);
    } catch (_) {
      try {
        await file.delete();
      } catch (_) {}
      rethrow;
    }
  }
  throw FileSystemException('Could not find a free name for the timing sheet', p.join(dir.path, '$name.txt'));
}
