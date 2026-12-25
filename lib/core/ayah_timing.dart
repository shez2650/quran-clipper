import 'dart:math';

import 'models.dart';
import 'render.dart';
import 'time_format.dart';

/// Where the ayah references of a project land on the final timeline, and
/// what about them needs a person to look. Everything here is pure: problems
/// are worked out from the cues and the parts as they are now, so no way of
/// editing a part can get past them, and undoing the edit clears them.

/// The closest two cues can be, in seconds.
const double minCueGap = 0.05;

/// Times closer than this are the same moment.
const double _same = 0.001;

enum CueIssue {
  /// The part it belongs to was deleted.
  partDeleted,

  /// Its part no longer includes any of the time it covers.
  outsidePart,

  /// Its part was cut differently since it was checked, which changed what
  /// it covers.
  partChanged,

  /// The next cue starts at the same moment, so it never shows.
  hidden,

  /// It is heard during a crossfade, along with the part on the other side.
  crossfade,

  /// Not a cue: audio that nothing has been marked for.
  unmarked;

  /// Comes from editing parts or cues, whatever the export settings.
  bool get fromEditing => this != crossfade && this != unmarked;
}

class CueWarning {
  const CueWarning(this.issue, this.message);
  final CueIssue issue;
  final String message;
}

/// One stretch of the final timeline, or a cue that has no place on it.
class TimingRow {
  const TimingRow({
    required this.cue,
    required this.part,
    required this.sourceStart,
    this.sourceEnd,
    this.start,
    this.end,
    this.occurrence = 0,
    this.warnings = const [],
  });

  /// Null for a stretch nothing has been marked for.
  final AyahCue? cue;

  /// Index of its part in the final order. Null if the part was deleted.
  final int? part;

  /// Seconds in the recording: what is really heard of it, or where the cue
  /// was if none of it is.
  final double sourceStart;
  final double? sourceEnd;

  /// Seconds on the final timeline. Null if it isn't on it.
  final double? start, end;

  /// Which time this reference is recited, counting along the final timeline
  /// from 1. 0 when it has no reference or no place there.
  final int occurrence;
  final List<CueWarning> warnings;

  bool has(CueIssue issue) => warnings.any((w) => w.issue == issue);

  /// "2:255", "Blank" or "Not marked".
  String get reference => cue == null ? 'Not marked' : cue!.ref?.toString() ?? 'Blank';
}

class TimingSheet {
  const TimingSheet({required this.rows, required this.unplaced, required this.length, required this.partStarts});

  /// What is on the final timeline, part by part in the final order. Rows on
  /// either side of a crossfade overlap; nothing picks between them.
  final List<TimingRow> rows;

  /// Cues that aren't on it, and why.
  final List<TimingRow> unplaced;

  /// Length of the finished recitation in seconds.
  final double length;

  /// Where each part starts, in the recording and on the final timeline.
  final List<({double source, double output})> partStarts;

  Iterable<TimingRow> get all => rows.followedBy(unplaced);

  /// How many rows have something to look at.
  int get toReview => all.where((r) => r.warnings.isNotEmpty).length;

  /// [sourceTime] in part [part], on the final timeline.
  double finalTime(int part, double sourceTime) => partStarts[part].output + sourceTime - partStarts[part].source;

  /// What is marked at [sourceTime] in part [part].
  TimingRow? rowAt(int part, double sourceTime) {
    TimingRow? found;
    for (final r in rows) {
      if (r.part == part && (found == null || r.sourceStart <= sourceTime)) found = r;
    }
    return found;
  }

  /// The last reference recited up to [sourceTime] in part [part], looking
  /// back past blanks and into earlier parts in the final order.
  AyahRef? refBefore(int part, double sourceTime) {
    AyahRef? found;
    for (final r in rows) {
      if (r.part! > part || (r.part == part && r.sourceStart > sourceTime)) break;
      found = r.cue?.ref ?? found;
    }
    return found;
  }
}

/// The cues of part [segmentId], in time order.
List<AyahCue> cuesIn(List<AyahCue> cues, String segmentId) => [
      for (final c in cues)
        if (c.segmentId == segmentId) c,
    ]..sort((a, b) => a.sourceTime.compareTo(b.sourceTime));

/// Lays [project]'s cues on the final timeline of an export with [settings].
TimingSheet buildTimingSheet(Project project, ExportSettings settings) {
  final timeline = finalTimeline(project.segments, settings, sourceDuration: project.duration);
  final rows = <TimingRow>[], unplaced = <TimingRow>[];
  final times = <AyahRef, int>{};

  for (final (i, part) in timeline.parts.indexed) {
    final cut = project.segments[i];
    double output(double t) => timeline.starts[i] + t - part.start;
    void unmarked(double from, double to) => rows.add(TimingRow(
          cue: null,
          part: i,
          sourceStart: from,
          sourceEnd: to,
          start: output(from),
          end: output(to),
          warnings: const [CueWarning(CueIssue.unmarked, 'Nothing is marked here.')],
        ));

    final cues = cuesIn(project.cues, part.id);
    var placed = false;
    for (final (j, cue) in cues.indexed) {
      final at = cue.sourceTime;
      final next = j + 1 < cues.length ? cues[j + 1].sourceTime : double.infinity;
      final from = max(at, part.start), to = min(next, part.end);
      if (to - from < _same) {
        final outside = at > part.end - _same || next < part.start + _same;
        unplaced.add(TimingRow(cue: cue, part: i, sourceStart: at, warnings: [
          outside
              ? CueWarning(
                  CueIssue.outsidePart,
                  'Part ${i + 1} was cut to ${_range(cut.start, cut.end)} in the recording and no longer includes this.')
              : const CueWarning(
                  CueIssue.hidden, 'The next cue starts at the same moment, so this one never shows.'),
        ]));
        continue;
      }
      if (!placed && from - part.start >= minCueGap) unmarked(part.start, from);
      placed = true;
      final ref = cue.ref;
      rows.add(TimingRow(
        cue: cue,
        part: i,
        sourceStart: from,
        sourceEnd: to,
        start: output(from),
        end: output(to),
        occurrence: ref == null ? 0 : times.update(ref, (n) => n + 1, ifAbsent: () => 1),
        warnings: [
          ?_partChanged(cue, next, cut, i),
          if (timeline.overlap > 0)
            for (final join in [if (i > 0) i, if (i + 1 < timeline.parts.length) i + 1])
              ?_crossfade(output(from), output(to), timeline.starts[join], timeline.overlap, join),
        ],
      ));
    }
    if (!placed) unmarked(part.start, part.end);
  }

  final ids = {for (final s in project.segments) s.id};
  final deleted = [
    for (final c in project.cues)
      if (!ids.contains(c.segmentId)) c,
  ]..sort((a, b) => a.sourceTime.compareTo(b.sourceTime));
  for (final cue in deleted) {
    unplaced.add(TimingRow(cue: cue, part: null, sourceStart: cue.sourceTime, warnings: const [
      CueWarning(CueIssue.partDeleted, 'The part this belongs to was deleted.'),
    ]));
  }
  return TimingSheet(
    rows: rows,
    unplaced: unplaced,
    length: timeline.length,
    partStarts: [
      for (final (i, p) in timeline.parts.indexed) (source: p.start, output: timeline.starts[i]),
    ],
  );
}

/// Whether the part being cut differently since [cue] was checked changed
/// which stretch of the recording it covers.
CueWarning? _partChanged(AyahCue cue, double next, Segment cut, int part) {
  final (checkedStart, checkedEnd) = (cue.checkedStart, cue.checkedEnd);
  if (checkedStart == null || checkedEnd == null) return null;
  final wasFrom = max(cue.sourceTime, checkedStart), wasTo = min(next, checkedEnd);
  final from = max(cue.sourceTime, cut.start), to = min(next, cut.end);
  if ((wasFrom - from).abs() < _same && (wasTo - to).abs() < _same) return null;
  return CueWarning(
      CueIssue.partChanged,
      'Part ${part + 1} was cut differently since this was checked. It covered ${_range(wasFrom, wasTo)} '
      'of the recording and now covers ${_range(from, to)}.');
}

/// Whether [start] to [end] on the final timeline reaches into the crossfade
/// where part [join] begins, at [at].
CueWarning? _crossfade(double start, double end, double at, double overlap, int join) {
  if (start > at + overlap - _same || end < at + _same) return null;
  return CueWarning(
      CueIssue.crossfade,
      'Parts $join and ${join + 1} are both heard from ${_range(at, at + overlap)} (crossfade). '
      'Check which reference applies there.');
}

String _range(double from, double to) => '${formatTime(from, decimals: 2)} – ${formatTime(to, decimals: 2)}';

/// How many cues editing the parts has left to review, whatever the export
/// settings.
int cuesToReview(Project project) => project.cues.isEmpty
    ? 0
    : buildTimingSheet(project, ExportSettings())
        .all
        .where((r) => r.warnings.any((w) => w.issue.fromEditing))
        .length;

/// Where the boundary of [cue] can go without passing the cues next to it or
/// leaving its part. Null if there is no such place.
({double min, double max})? cueRange(Project project, AyahCue cue) {
  final part = project.segments.where((s) => s.id == cue.segmentId).firstOrNull;
  if (part == null) return null;
  final cues = cuesIn(project.cues, part.id);
  final i = cues.indexWhere((c) => c.id == cue.id);
  final low = i > 0 ? max(part.start, cues[i - 1].sourceTime + minCueGap) : part.start;
  final end = i + 1 < cues.length ? min(part.end, cues[i + 1].sourceTime) : part.end;
  return low > end - minCueGap ? null : (min: low, max: end - minCueGap);
}

/// The timing sheet as plain text: a few "#" lines about it, then one line
/// per row with its columns separated by tabs, "-" where there is nothing.
String timingSheetText(Project project, ExportSettings settings) {
  final sheet = buildTimingSheet(project, settings);
  String line(String text) => text.replaceAll(RegExp(r'\s+'), ' ').trim();
  String cell(String text) => line(text).isEmpty ? '-' : line(text);
  String time(double? t) => t == null ? '-' : formatTime(t, decimals: 2);
  final join = settings.join == JoinMode.hardCut
      ? settings.join.label
      : '${settings.join.label}, ${settings.joinSeconds.toStringAsFixed(1)} s';
  final parts = project.segments.length;
  final b = StringBuffer()
    ..writeln('# Ayah timings: ${line(project.title)}')
    ..writeln('# Between parts: $join')
    ..writeln('# Length: ${time(sheet.length)}, $parts part${parts == 1 ? '' : 's'}')
    ..writeln('# To review: ${sheet.toReview}')
    ..writeln(['Start', 'End', 'Reference', 'Occurrence', 'Label', 'Part', 'Recording start', 'Recording end', 'Review']
        .join('\t'));
  for (final r in sheet.all) {
    b.writeln([
      time(r.start),
      time(r.end),
      r.reference,
      r.occurrence == 0 ? '-' : '${r.occurrence}',
      cell(r.cue?.label ?? ''),
      r.part == null ? '-' : '${r.part! + 1}',
      time(r.sourceStart),
      time(r.sourceEnd),
      cell(r.warnings.map((w) => w.message).join(' ')),
    ].join('\t'));
  }
  return b.toString();
}
