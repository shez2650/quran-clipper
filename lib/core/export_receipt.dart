import 'package:path/path.dart' as p;

import 'models.dart';

enum ExportKind {
  audio('Audio'),
  video('Video'),

  /// The recording itself, byte for byte.
  original('Original copy');

  const ExportKind(this.label);
  final String label;
}

/// One finished file: where it went, what it is and how it was made.
///
/// Kept as a small JSON file of its own in the project's `receipts` folder
/// (see ProjectStore.addReceipt), apart from project.json, so that saving
/// edits and finishing exports can never undo each other.
class ExportReceipt {
  ExportReceipt({
    required this.projectId,
    required this.kind,
    required this.path,
    required this.inProject,
    required this.size,
    required this.modified,
    required this.created,
    this.duration = 0,
    this.parts,
    this.videoHeight,
    this.settings,
  });

  /// The project it was made from. Receipts naming another are ignored.
  final String projectId;
  final ExportKind kind;

  /// Where the file was put.
  final String path;

  /// In the project's own exports folder, where nothing else is ever put, as
  /// on a phone. Otherwise it's in a folder shared with other projects.
  final bool inProject;

  /// The file's size and modification time once finished. In a shared folder
  /// these tell it from another file that has its name now.
  final int size;
  final DateTime modified;

  /// When the export finished.
  final DateTime created;

  /// Length in seconds, 0 when unknown.
  final double duration;

  /// How many parts were joined. Null for a whole file.
  final int? parts;

  /// Height of the finished picture.
  final int? videoHeight;

  /// How it was made. Null for an original copy, and for a file found
  /// without a receipt.
  final ExportSettings? settings;

  /// Files in the project are named relative to it, so they are still found
  /// if the app's folder moves; others by their full path.
  Map<String, dynamic> toJson() => {
        'project': projectId,
        'kind': kind.name,
        if (inProject) 'file': p.basename(path) else 'path': path,
        'size': size,
        'modified': modified.toUtc().toIso8601String(),
        'created': created.toUtc().toIso8601String(),
        'duration': duration,
        'parts': parts,
        'videoHeight': videoHeight,
        'settings': settings?.toJson(),
      };

  /// [exportsDir] is the project's own exports folder. Throws if [j] isn't a
  /// usable receipt, or names a file in the project that isn't in there.
  factory ExportReceipt.fromJson(Map<String, dynamic> j, {required String exportsDir}) {
    final file = j['file'] as String?;
    final path = file == null ? j['path'] as String : p.join(exportsDir, file);
    if (file != null && !p.equals(p.dirname(p.normalize(path)), exportsDir)) {
      throw FormatException('Not in the exports folder', file);
    }
    final settings = j['settings'] as Map?;
    return ExportReceipt(
      projectId: j['project'] as String,
      kind: ExportKind.values.byName(j['kind'] as String),
      path: path,
      inProject: file != null,
      size: (j['size'] as num).toInt(),
      modified: DateTime.parse(j['modified'] as String),
      created: DateTime.parse(j['created'] as String),
      duration: (j['duration'] as num?)?.toDouble() ?? 0,
      parts: (j['parts'] as num?)?.toInt(),
      videoHeight: (j['videoHeight'] as num?)?.toInt(),
      settings: settings == null ? null : ExportSettings.fromJson(Map<String, dynamic>.from(settings)),
    );
  }
}

/// How an export was made, to tell it from others of the same project:
/// "MP3 192 kbps · 3 parts, crossfade 0.5s · Masjid reverb (strong)". Null
/// when that isn't known.
String? exportSummary(ExportReceipt r) {
  if (r.kind == ExportKind.original) return 'Exact copy of the recording';
  final s = r.settings;
  if (s == null) return null;
  final parts = r.parts;
  return [
    if (r.kind == ExportKind.video)
      '${r.videoHeight ?? s.videoHeight}p ${s.video.label.toLowerCase()}'
    else if (s.format.lossy)
      '${s.format.label} ${s.bitrateKbps} kbps'
    else
      s.format.label,
    if (parts == null)
      'Whole file'
    else if (parts == 1)
      '1 part'
    else
      '$parts parts, ${s.join.label.toLowerCase()}'
          '${s.join == JoinMode.hardCut ? '' : ' ${s.joinSeconds.toStringAsFixed(1)}s'}',
    if (s.masjidReverb) 'Masjid reverb (${s.reverbAmount.label.toLowerCase()}${s.reverbSparkle ? ', sparkle' : ''})',
    if (s.normalize) 'Volume evened out',
    if (s.fadeEdges) 'Faded in and out',
  ].join(' · ');
}
