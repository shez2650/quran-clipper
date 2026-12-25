import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../core/models.dart';
import '../core/render.dart';
import 'storage.dart';

/// One file of a separate-files export, as it is going to be made. The screen
/// shows these before starting and the exporter renders the very same ones,
/// so the names and order checked are the ones that come out.
class Track {
  Track({required this.number, required Segment segment, required this.label, required this.baseName, required this.duration})
      : _segment = segment.copy();

  /// Its place among the project's parts, from 1.
  final int number;

  /// The part exactly as it's cut (see [exportSegments]).
  Segment get segment => _segment.copy();
  final Segment _segment;

  /// The part's label as it appears in the file name, or empty if it has none.
  final String label;

  /// File name without the extension.
  final String baseName;

  /// Length of the finished file in seconds, reverb tail included.
  final double duration;

  String fileName(AudioFormat format) => '$baseName.${format.extension}';
}

/// The files a separate-files export of [project] makes, in the parts' order.
List<Track> planTracks(Project project, ExportSettings settings) {
  final s = settings.forSeparateFiles();
  final segs = exportSegments(project.segments, project.duration);
  Track track(int i, Segment seg) {
    final label = trackLabel(seg.label);
    return Track(
      number: i + 1,
      segment: seg,
      label: label,
      baseName: _baseName(i + 1, segs.length, label),
      duration: stitchedDuration([seg], s),
    );
  }

  return List.unmodifiable([for (final (i, seg) in segs.indexed) track(i, seg)]);
}

/// What exports of [project] made with [s] are called, before the extension
/// or, for separate files, the name of their folder.
String exportBaseName(Project project, ExportSettings s) =>
    '${safeFileName(project.title)}${s.masjidReverb ? ' (masjid reverb)' : ''}';

/// Exactly what a separate-files export set out to make, fixed when it
/// starts. One that stopped part-way is only finished with a batch that would
/// make the very same files, never with a mix of two.
class SeparateBatch {
  SeparateBatch._({
    required this.folderName,
    required this.tracks,
    required this._settings,
    required this._source,
    required this._parts,
  });

  /// The batch [project] and [settings] make as they are now.
  static Future<SeparateBatch> of(Project project, ExportSettings settings) async {
    final s = settings.forSeparateFiles();
    final tracks = planTracks(project, s);
    final file = await FileStat.stat(project.audioPath);
    return SeparateBatch._(
      folderName: exportBaseName(project, s),
      tracks: tracks,
      settings: s,
      source: jsonEncode([project.id, project.audioPath, project.duration, file.size, file.modified.millisecondsSinceEpoch]),
      parts: jsonEncode([for (final t in tracks) t.segment.toJson()]),
    );
  }

  /// What its folder is called, before any number.
  final String folderName;
  final List<Track> tracks;
  final ExportSettings _settings;

  /// The recording and the parts, in a form that can be compared.
  final String _source;
  final String _parts;

  /// A copy of the settings it was started with.
  ExportSettings get settings => _settings.copy();

  /// Only the settings that change what the files sound like.
  String get _sound => jsonEncode([
        _settings.format.name,
        if (_settings.format.lossy) _settings.bitrateKbps,
        _settings.normalize,
        _settings.fadeEdges,
        _settings.masjidReverb,
        if (_settings.masjidReverb) ...[_settings.reverbAmount.name, _settings.reverbSparkle],
      ]);

  /// Throws [BatchChanged] if [now] would make other files than this.
  void checkSame(SeparateBatch now) {
    if (_source != now._source) throw BatchChanged('The recording has');
    if (_parts != now._parts) throw BatchChanged('The parts have');
    if (_sound != now._sound) throw BatchChanged('The export settings have');
  }
}

/// A batch can't be finished because what it's made from is different now.
class BatchChanged implements Exception {
  BatchChanged(this._what);
  final String _what;

  @override
  String toString() => '$_what changed since the finished files were made, so the missing ones would not match them. '
      'Export them all again instead.';
}

/// "03 - Al-Fatiha": the number first, padded so files sort in order (at
/// least two digits, more from 100 parts), then the [label] as [trackLabel]
/// left it, or "Part 3" when it left nothing.
///
/// The number alone already makes every name in a set different, so repeated
/// labels stay as they were written, on file systems that ignore case or
/// Unicode normalisation too.
String _baseName(int number, int count, String label) {
  final digits = max(2, '$count'.length);
  return '${'$number'.padLeft(digits, '0')} - ${label.isEmpty ? 'Part $number' : label}';
}

/// Characters with no shape of their own that can hide in pasted text and
/// make a file name show in the wrong order (or not at all): old control
/// codes, direction marks, overrides and isolates. U+FFFD is what is left of
/// broken text. The joiners (U+200C and U+200D) are not among them, because
/// Persian, Urdu and many emoji need them.
final _hidden = RegExp(r'[\x80-\x9F\u061C\u200B\u200E\u200F\u202A-\u202E\u2060-\u206F\uFEFF\uFFFD]');
final _onlyJoiners = RegExp(r'^[\s\u200C\u200D\uFE00-\uFE0F]*$');

/// [label] as it can be used in a file name on every platform, or empty when
/// nothing of it can be. Long labels end after a whole character.
String trackLabel(String label) {
  // Encoding turns half a surrogate pair, which no file system can store,
  // into U+FFFD.
  final clean = cleanFileName(utf8.decode(utf8.encode(label)).replaceAll(_hidden, ''));
  return _onlyJoiners.hasMatch(clean) ? '' : clean;
}
