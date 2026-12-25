import 'dart:convert';
import 'dart:math';

import '../core/models.dart';
import '../core/render.dart';
import 'storage.dart';

/// One file of a separate-files export, as it is going to be made. The screen
/// shows these before starting and the exporter renders the very same ones,
/// so the names and order checked are the ones that come out.
class Track {
  const Track({required this.number, required this.segment, required this.label, required this.baseName, required this.duration});

  /// Its place among the project's parts, from 1.
  final int number;

  /// The part exactly as it's cut (see [exportSegments]).
  final Segment segment;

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
  return [
    for (final (i, seg) in segs.indexed)
      Track(
        number: i + 1,
        segment: seg,
        label: trackLabel(seg.label),
        baseName: trackBaseName(i + 1, segs.length, seg.label),
        duration: stitchedDuration([seg], s),
      ),
  ];
}

/// "03 - Al-Fatiha": the number first, padded so files sort in order (at
/// least two digits, more from 100 parts), then the label, or "Part 3" when
/// there is none that can be used.
///
/// The number alone already makes every name in a set different, so repeated
/// labels stay as they were written, on file systems that ignore case or
/// Unicode normalisation too.
String trackBaseName(int number, int count, String label) {
  final digits = max(2, '$count'.length);
  final name = trackLabel(label);
  return '${'$number'.padLeft(digits, '0')} - ${name.isEmpty ? 'Part $number' : name}';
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
