import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/export_receipt.dart';
import '../core/mime.dart';
import 'storage.dart';

/// What has become of an exported file since.
enum ExportFileState {
  ready,

  /// Moved, renamed or deleted.
  missing,

  /// There is a file with its name, but not the one that was exported: it was
  /// edited, or something else (such as another project's export) took the
  /// name after it was gone.
  replaced,
}

/// A finished export and whether its file can still be used.
class PastExport {
  const PastExport(this.receipt, {this.state = ExportFileState.ready});
  final ExportReceipt receipt;
  final ExportFileState state;
}

Future<ExportFileState> exportFileState(ExportReceipt r) async {
  if (await FileSystemEntity.type(r.path, followLinks: false) != FileSystemEntityType.file) return ExportFileState.missing;
  if (r.inProject) return ExportFileState.ready;
  final now = await FileStat.stat(r.path);
  return now.size == r.size && now.modified.isAtSameMomentAs(r.modified) ? ExportFileState.ready : ExportFileState.replaced;
}

/// Every finished export of project [id], newest first: those with a
/// receipt, wherever they went, and any others in the project's own exports
/// folder, made before there were receipts. Only reads.
///
/// Files in the shared Downloads folder without a receipt are never guessed
/// at: their names can't tell which project they came from.
Future<List<PastExport>> previousExports(String id) async {
  // The folder before the receipts, so an export finishing in between isn't
  // taken for one without a receipt.
  final found = await _inExportsFolder(id);
  final receipts = await ProjectStore.instance.receipts(id);
  final recorded = {for (final r in receipts) r.path};
  final all = [...receipts, ...found.where((r) => !recorded.contains(r.path))]
    ..sort((a, b) => b.created.compareTo(a.created));
  final taken = <String>{};
  return [
    for (final r in all)
      // Only the newest export that had this name can be the file there now.
      PastExport(r, state: r.inProject && !taken.add(r.path) ? ExportFileState.replaced : await exportFileState(r)),
  ];
}

const _unfinished = {'.tmp', '.part', '.partial', '.download', '.crdownload', '.ytdl'};
final _originalName = RegExp(r' \(original( video)?\)( \(\d+\))?$');

/// Finished files in the project's own exports folder. Hidden files are
/// still being made or were left by an export that was killed, and an empty
/// one is only a name claimed by an export about to finish.
Future<List<ExportReceipt>> _inExportsFolder(String id) async {
  final dir = ProjectStore.instance.exportsDirFor(id);
  if (await FileSystemEntity.type(dir.path, followLinks: false) != FileSystemEntityType.directory) return [];
  final found = <ExportReceipt>[];
  await for (final e in dir.list(followLinks: false)) {
    final name = p.basename(e.path);
    if (e is! File || name.startsWith('.') || _unfinished.contains(p.extension(name).toLowerCase())) continue;
    final stat = await e.stat();
    if (stat.type != FileSystemEntityType.file || stat.size == 0) continue;
    found.add(ExportReceipt(
      projectId: id,
      kind: _originalName.hasMatch(p.basenameWithoutExtension(name))
          ? ExportKind.original
          : mimeTypeFor(name).startsWith('video/')
              ? ExportKind.video
              : ExportKind.audio,
      path: p.join(dir.path, name),
      inProject: true,
      size: stat.size,
      modified: stat.modified,
      created: stat.modified,
    ));
  }
  return found;
}
