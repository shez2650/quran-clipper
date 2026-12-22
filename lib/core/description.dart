import 'models.dart';
import 'render.dart';
import 'time_format.dart';

/// Chapter lines ("0:00 Part 1") for the finished recitation: where each part
/// starts in the exported file, after gaps and crossfades, not where it was
/// in the source. YouTube turns these into clickable chapters.
List<String> chapterLines(List<Segment> segments, ExportSettings settings) {
  final footage = settings.video == VideoMode.original;
  // The same timeline the export renders.
  final segs = footage ? alignSegmentsToFrames(segments) : segments;
  final s = footage ? alignSettingsToFrames(settings) : settings;
  final starts = stitchedStarts(segs, s, fps: footage ? videoFrameRate : null);
  return [
    for (var i = 0; i < segs.length; i++)
      '${formatTime(starts[i].floorToDouble(), decimals: 0)} '
          '${segs[i].label.trim().isEmpty ? 'Part ${i + 1}' : segs[i].label.trim()}',
  ];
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
  if (project.segments.length > 1) {
    b.writeln('Chapters:');
    chapterLines(project.segments, settings).forEach(b.writeln);
    b.writeln();
  }
  b.writeln('Stitched with Quran Clipper.');
  return b.toString();
}
