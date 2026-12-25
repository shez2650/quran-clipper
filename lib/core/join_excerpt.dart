import 'dart:convert';
import 'dart:math';

import 'models.dart';
import 'render.dart';

/// How much of each part is heard around a join, besides the part of it that
/// is fading or blending.
const double joinPreviewSeconds = 3;

/// Sound rendered before a join excerpt and thrown away, when the settings
/// make earlier sound matter: the impulse response rings for 13.3 seconds, and
/// volume levelling needs a while to settle.
const double _warmUpSeconds = 14;

/// Sound rendered after a join excerpt and thrown away: volume levelling looks
/// 3 seconds ahead.
const double _levellingLookAhead = 3;

/// Positions within half a sample of the end round to the end itself.
const double _endSeconds = 0.5 / renderSampleRate;

/// A short stretch of the finished recording around one join, and what has to
/// be rendered to hear it.
///
/// What is rendered is a shortened recording: the parts by the join, cut down
/// as far as possible without changing how they are joined, plus enough before
/// and after for everything that reaches into the stretch. The stretch itself
/// ([window]) then sounds as it will in the full export, except that volume
/// levelling only has this much to go by.
class JoinExcerpt {
  JoinExcerpt._({
    required this.input,
    required this.dry,
    required this.parts,
    required this.exportReadsFrom,
    required this.settings,
    required this.fps,
    required this.window,
    required this.outgoingEnd,
    required this.incomingStart,
  });

  /// The recording it is cut from.
  final String input;

  /// Only the parts back to back, with nothing done to them.
  final bool dry;

  /// The shortened recording to render, and how. Only settings that change
  /// this excerpt are carried over; the rest are left at their defaults.
  final List<Segment> parts;

  /// Where in the recording the export starts reading for each of [parts],
  /// when it reads them one by one; null when it reads once from the start.
  /// The same place in some files is only reached the same way.
  final List<double>? exportReadsFrom;
  final ExportSettings settings;
  final int? fps;
  final AudioWindow window;

  /// Where, in seconds into the excerpt, the part before the join ends and the
  /// part after it starts: apart with a gap, overlapping with a crossfade.
  final double outgoingEnd;
  final double incomingStart;

  double get length => window.length;

  /// Everything that changes how it sounds: the same key is the same sound.
  late final String key = jsonEncode([
    input,
    fps,
    [for (final p in parts) [p.start, p.end]],
    exportReadsFrom,
    settings.toJson(),
    [window.start, window.length, window.fadeIn, window.fadeOut?.$1, window.fadeOut?.$2],
  ]);

  /// Where the sound [at] seconds into this excerpt is in [other], another
  /// excerpt of the same join. The start when that is past its end.
  double sameSpotIn(JoinExcerpt other, double at) {
    final to = at < incomingStart
        ? min(other.outgoingEnd, other.outgoingEnd - outgoingEnd + at)
        : other.incomingStart + at - incomingStart;
    return to >= other.length - _endSeconds ? 0 : max(0, to);
  }
}

/// How many joins [project]'s export has: none for a single part, or when the
/// recording is kept whole.
int joinCount(Project project) =>
    project.keepOriginal || project.reverbOnly ? 0 : max(0, project.segments.length - 1);

/// The excerpt around the join between parts [join] and [join] + 1, as an
/// export of [project] with [settings] will have it: about
/// [joinPreviewSeconds] of each part on either side of the transition, or the
/// whole part when it is shorter.
///
/// With [dry], the same stretch of both parts straight back to back instead,
/// with no gap, fades, reverb or volume changes.
JoinExcerpt joinExcerpt(Project project, ExportSettings settings, int join, {bool dry = false}) {
  // The parts and the settings exactly as the exporter uses them.
  final footage = settings.video == VideoMode.original;
  final fps = footage ? videoFrameRate : null;
  final segs = exportSegments(project.segments, project.duration, fps: fps);
  final chosen = footage ? alignSettingsToFrames(settings) : settings;
  final n = segs.length;
  RangeError.checkValidIndex(join, segs, 'join', n - 1);
  final a = segs[join], b = segs[join + 1];

  // How much of a part fades or blends at each of its joins. A crossfade is
  // limited by the shortest part of the whole project, wherever that is.
  final overlap = chosen.join == JoinMode.crossfade ? crossfadeSeconds(segs, chosen, fps: fps) : 0.0;
  double blend(Segment p) => switch (chosen.join) {
        JoinMode.fade => min(chosen.joinSeconds, p.length / 2),
        JoinMode.crossfade => overlap,
        JoinMode.hardCut || JoinMode.gap => 0,
      };

  final before = min(a.length, joinPreviewSeconds + blend(a));
  var after = min(b.length, joinPreviewSeconds + blend(b));
  // The echo of a short last part rings on after it.
  if (!dry && chosen.masjidReverb && join + 1 == n - 1) after = joinPreviewSeconds + blend(b);

  final s = ExportSettings(format: AudioFormat.wav);
  if (!dry) {
    s
      ..join = chosen.join
      ..normalize = chosen.normalize
      ..masjidReverb = chosen.masjidReverb;
    if (chosen.join != JoinMode.hardCut) s.joinSeconds = chosen.join == JoinMode.crossfade ? overlap : chosen.joinSeconds;
    if (chosen.masjidReverb) {
      s
        ..reverbAmount = chosen.reverbAmount
        ..reverbSparkle = chosen.reverbSparkle;
    }
  }

  /// Added between two parts (or, when negative, how far they overlap).
  final spacing = switch (s.join) {
    JoinMode.gap => max(0.0, s.joinSeconds),
    JoinMode.crossfade => -overlap,
    JoinMode.hardCut || JoinMode.fade => 0.0,
  };

  // Rendered around the window. Always reaching past the fade or blend at the
  // far end of a part, so where the window touches one, the part next to it
  // is included too; and past the edge fades.
  final warmUp = max(s.masjidReverb || s.normalize ? _warmUpSeconds : edgeFadeSeconds, dry ? 0.0 : blend(a));
  final runOn = max(s.normalize ? _levellingLookAhead : 0.5, dry ? 0.0 : blend(b));

  /// How much of [p] can be left out and still leave [wanted] seconds of it.
  /// Never so much that its fades or crossfades would be made shorter to fit,
  /// and in tenths of a second: whole milliseconds, samples and frames, so
  /// everything is rounded just as in the export.
  double spare(Segment p, double wanted) {
    final least = max(wanted, dry ? 0.0 : 2 * blend(p) + 0.1);
    return max(0, ((p.length - least) * 10).floor() / 10);
  }

  // Back from the join, then on from it, until there is enough.
  final parts = <Segment>[];
  final from = <double>[]; // Where the export reads each from.
  var first = join;
  for (var i = join, wanted = before + warmUp; i >= 0 && wanted > 0; i--) {
    final p = segs[i];
    final skip = spare(p, wanted);
    first = i;
    from.insert(0, max(0, p.start - seekPreRollSeconds));
    parts.insert(0, p.copy()..start += skip);
    if (skip > 0) break;
    wanted -= p.length + spacing;
  }
  final outgoing = parts.length - 1;
  for (var i = join + 1, wanted = after + runOn; i < n && wanted > 0; i++) {
    final p = segs[i];
    final skip = spare(p, wanted);
    from.add(max(0, p.start - seekPreRollSeconds));
    parts.add(p.copy()..end -= skip);
    if (skip > 0) break;
    wanted -= p.length + spacing;
  }

  final start = stitchedStarts(parts, s, fps: fps)[outgoing] + parts[outgoing].length - before;
  final length = before + spacing + after;

  // The fades at the very start and end of the recording, when the join is
  // that close to one.
  double? fadeIn;
  (double, double)? fadeOut;
  final total = stitchedDuration(segs, chosen, fps: fps);
  if (!dry && chosen.fadeEdges && total > 1) {
    final d = min(edgeFadeSeconds, total / 4);
    // Where the render starts in the whole recording.
    final at = stitchedStarts(segs, chosen, fps: fps)[first] + segs[first].length - parts.first.length;
    if (at + start < d) fadeIn = d;
    if (at + start + length > total - d) fadeOut = (total - d - at, d);
  }

  return JoinExcerpt._(
    input: project.audioPath,
    dry: dry,
    parts: parts,
    exportReadsFrom: playsInSourceOrder(segs) ? null : from,
    settings: s,
    fps: fps,
    window: AudioWindow(start: start, length: length, fadeIn: fadeIn, fadeOut: fadeOut),
    outgoingEnd: before,
    incomingStart: before + spacing,
  );
}

/// ffmpeg arguments that render [excerpt] into [output].
///
/// With [seek], for recordings where that is exact ([readsExactlyFromSeek]),
/// only the few seconds needed are read. Otherwise the recording is read just
/// as the export reads it, however long that takes: elsewhere a seek can land
/// off the mark or find nothing.
List<String> buildJoinExcerptArgs(JoinExcerpt excerpt, {required String output, required bool seek, ReverbRig? reverb}) =>
    buildAudioArgs(
      input: excerpt.input,
      segments: excerpt.parts,
      settings: excerpt.settings,
      output: output,
      reverb: reverb,
      seekEachPart: false,
      // Whole seconds are whole samples at any rate, so nothing moves.
      readFrom: seek
          ? [for (final p in excerpt.parts) max(0, (p.start - seekPreRollSeconds).floorToDouble())]
          : excerpt.exportReadsFrom,
      fps: excerpt.fps,
      window: excerpt.window,
    );
