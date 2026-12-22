import 'models.dart';
import 'render.dart';
import 'time_format.dart';

/// YouTube only shows chapters when there are at least this many...
const minChapters = 3;

/// ...each at least this long, the last one included.
const minChapterSeconds = 10;

/// Chapter lines ("0:00 Part 1") for the finished recitation: where each part
/// starts in the exported file, after gaps and crossfades, not where it was
/// in the source. Worked out on the timeline the export really cuts
/// ([exportSegments] for [sourceDuration] and the same frame grid).
///
/// YouTube ignores a description's chapters altogether unless the first is
/// at 0:00, there are at least [minChapters] in ascending order and each
/// lasts at least [minChapterSeconds]. A part that starts too soon after the
/// one before becomes part of that chapter, a final chapter that is too
/// short joins the one before it, and when fewer than [minChapters] are left
/// there are no chapter lines at all.
List<String> chapterLines(List<Segment> segments, ExportSettings settings, {double sourceDuration = 0}) {
  if (segments.isEmpty) return const [];
  final footage = settings.video == VideoMode.original;
  final fps = footage ? videoFrameRate : null;
  final segs = exportSegments(segments, sourceDuration, fps: fps);
  final s = footage ? alignSettingsToFrames(settings) : settings;
  final starts = stitchedStarts(segs, s, fps: fps);
  final end = stitchedDuration(segs, s, fps: fps).floor();

  final chapters = <(int, String)>[];
  for (var i = 0; i < segs.length; i++) {
    final at = i == 0 ? 0 : starts[i].floor();
    final label = segs[i].label.trim().isEmpty ? 'Part ${i + 1}' : segs[i].label.trim();
    if (chapters.isNotEmpty && at - chapters.last.$1 < minChapterSeconds) continue;
    chapters.add((at, label));
  }
  while (chapters.length > 1 && end - chapters.last.$1 < minChapterSeconds) {
    chapters.removeLast();
  }
  if (chapters.length < minChapters) return const [];
  return [for (final (at, label) in chapters) '${formatTime(at.toDouble(), decimals: 0)} $label'];
}

/// The YouTube description for an export of [project] made with [settings].
String uploadDescription(Project project, ExportSettings settings) {
  final b = StringBuffer();
  if (project.sourceUrl != null) b.writeln('Source: ${project.sourceUrl}\n');
  if (project.keepOriginal) return b.toString();
  if (project.reverbOnly) {
    b.writeln('Masjid reverb added with Quran Clipper.');
    return b.toString();
  }
  final chapters = chapterLines(project.segments, settings, sourceDuration: project.duration);
  if (chapters.isNotEmpty) {
    b.writeln('Chapters:');
    chapters.forEach(b.writeln);
    b.writeln();
  }
  b.writeln('Stitched with Quran Clipper.');
  return b.toString();
}
