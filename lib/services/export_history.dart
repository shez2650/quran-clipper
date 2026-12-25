import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/export_receipt.dart';
import '../core/mime.dart';
import 'file_digest.dart';
import 'storage.dart';

/// What has become of an exported file since.
enum ExportFileState {
  ready,

  /// Moved, renamed or deleted, or no longer somewhere it can be trusted to
  /// be this project's (see [exportIsInPlace]).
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

/// Whether [r] points into a folder this app puts exports in: the project's
/// own exports folder, really inside the project with no link on the way,
/// or on a computer also the shared one in Downloads. [desktop] is by
/// platform by default.
Future<bool> exportIsInPlace(ExportReceipt r, {bool? desktop}) async {
  final folder = p.dirname(r.path);
  if (r.inProject) {
    final own = await ProjectStore.instance.ownExportsDir(r.projectId);
    return own != null && p.equals(folder, own.path);
  }
  if (!(desktop ?? isDesktop)) return false;
  final shared = (await desktopExportDir(create: false)).path;
  if (p.equals(folder, shared)) return true;
  try {
    // The same folder by another name, such as through a link to it.
    return p.equals(await Directory(folder).resolveSymbolicLinks(), await Directory(shared).resolveSymbolicLinks());
  } on FileSystemException {
    return false;
  }
}

/// Whether the file of [r] is still there and still the one exported.
///
/// Its size and modification time answer that at a glance. They aren't proof:
/// a disk with coarse times can show the same ones for another file. So with
/// [verify], for anything about to use the file, what's in it is compared
/// too. That also settles it when only the time differs, as after moving to
/// a new phone or copying the file away and back.
Future<ExportFileState> exportFileState(ExportReceipt r, {bool verify = false, bool? desktop}) async {
  if (!await exportIsInPlace(r, desktop: desktop) ||
      await FileSystemEntity.type(r.path, followLinks: false) != FileSystemEntityType.file) {
    return ExportFileState.missing;
  }
  final now = await FileStat.stat(r.path);
  if (now.type != FileSystemEntityType.file) return ExportFileState.missing;
  // An empty one is only a name claimed by an export about to finish.
  if (now.size == 0 || now.size != r.size) return ExportFileState.replaced;
  final sameTime = now.modified.isAtSameMomentAs(r.modified);
  final expected = r.sha256;
  if (expected == null ? sameTime : sameTime && !verify) return ExportFileState.ready;
  if (expected == null) return ExportFileState.replaced;
  final seen = (r.path, now.size, now.modified, now.changed);
  final digest = (verify ? null : _digests[seen]) ?? await fileDigest(r.path);
  _digests[seen] = digest;
  return digest == expected ? ExportFileState.ready : ExportFileState.replaced;
}

/// Digests of files whose time isn't the recorded one, so that listing them
/// again doesn't read them all again.
final _digests = <(String, int, DateTime, DateTime), String>{};

/// Every finished export of project [id], newest first: those with a
/// receipt, wherever they went, and any others in the project's own exports
/// folder, made before there were receipts. Only reads.
///
/// Files in the shared Downloads folder without a receipt are never guessed
/// at, as their names can't tell which project they came from. Receipts for
/// files anywhere else are ignored.
Future<List<PastExport>> previousExports(String id, {bool? desktop}) async {
  // The folder before the receipts, so an export finishing in between isn't
  // taken for one without a receipt.
  final found = await _inExportsFolder(id);
  final receipts = <ExportReceipt>[];
  final said = <String>{};
  for (final r in (await ProjectStore.instance.receipts(id))..sort((a, b) => a.id.compareTo(b.id))) {
    // A copy of a receipt isn't another export.
    if (!said.add(jsonEncode(r.toJson()))) continue;
    if (r.inProject || await exportIsInPlace(r, desktop: desktop)) receipts.add(r);
  }
  final all = [
    for (final r in receipts) PastExport(r, state: await exportFileState(r, desktop: desktop)),
    for (final f in await _unrecorded(found, receipts))
      // Gone again if the export was undone meanwhile.
      if (await exportFileState(f, desktop: desktop) == ExportFileState.ready) PastExport(f),
  ];
  return all..sort((a, b) => b.receipt.created.compareTo(a.receipt.created));
}

/// Those of [found] that none of [receipts] is about.
Future<List<ExportReceipt>> _unrecorded(List<ExportReceipt> found, List<ExportReceipt> receipts) async {
  final recorded = {for (final r in receipts) if (r.inProject) r.path};
  // A recorded name that isn't listed as such can still be a listed file, on
  // a disk that ignores case or writes accents its own way.
  final others = recorded.difference({for (final f in found) f.path});
  Future<bool> isRecorded(String path) async {
    if (recorded.contains(path)) return true;
    for (final other in others) {
      try {
        if (await FileSystemEntity.identical(path, other)) return true;
      } on FileSystemException {
        // One of them isn't there.
      }
    }
    return false;
  }

  return [
    for (final f in found)
      if (!await isRecorded(f.path)) f,
  ];
}

const _unfinished = {'.tmp', '.part', '.partial', '.download', '.crdownload', '.ytdl'};
final _originalName = RegExp(r' \(original( video)?\)( \(\d+\))?$');

/// Finished files in the project's own exports folder. Hidden files are
/// still being made or were left by an export that was killed, and an empty
/// one is only a name claimed by an export about to finish.
Future<List<ExportReceipt>> _inExportsFolder(String id) async {
  final dir = await ProjectStore.instance.ownExportsDir(id);
  if (dir == null) return [];
  final found = <ExportReceipt>[];
  await for (final e in dir.list(followLinks: false)) {
    final name = p.basename(e.path);
    if (e is! File || name.startsWith('.') || _unfinished.contains(p.extension(name).toLowerCase())) continue;
    final stat = await e.stat();
    if (stat.type != FileSystemEntityType.file || stat.size == 0) continue;
    found.add(ExportReceipt(
      id: 'found $name',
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
  final incomplete = await _incomplete(id, dir);
  return [...found.where((f) => !incomplete.contains(p.basename(f.path)))];
}

/// Names of files in [dir] that only count together with others that aren't
/// all there: their export is still putting them there, or was killed
/// while it did.
Future<Set<String>> _incomplete(String id, Directory dir) async {
  final names = <String>{};
  for (final files in await ProjectStore.instance.pending(id)) {
    for (final e in files.entries) {
      final stat = await FileStat.stat(p.join(dir.path, e.key));
      if (stat.type == FileSystemEntityType.file && stat.size == e.value) continue;
      names.addAll(files.keys);
      break;
    }
  }
  return names;
}
