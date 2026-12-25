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
    settings.toJson(),
    [window.start, window.length, window.fadeIn, window.fadeOut?.$1, window.fadeOut?.$2],
  ]);

  /// Where the sound [at] seconds into this excerpt is in [other], another
  /// excerpt of the same join. From the start when that is at its very end.
  double sameSpotIn(JoinExcerpt other, double at) {
    final to = at < incomingStart
        ? min(other.outgoingEnd, other.outgoingEnd - outgoingEnd + at)
        : other.incomingStart + at - incomingStart;
    return to > other.length - 0.25 ? 0 : max(0, to);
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

  /// How much of [p] to render to have [wanted] seconds of it: never so little
  /// that its fades or crossfades would be made shorter to fit.
  double keep(Segment p, double wanted) {
    var k = max(wanted, dry ? 0.0 : 2 * blend(p) + 0.1);
    if (fps != null) k = (k * fps).ceil() / fps;
    return k > p.length - 1e-6 ? p.length : k;
  }

  // Back from the join, then on from it, until there is enough.
  final parts = <Segment>[];
  var first = join;
  for (var i = join, wanted = before + warmUp; i >= 0 && wanted > 0; i--) {
    final p = segs[i];
    final kept = keep(p, wanted);
    first = i;
    parts.insert(0, kept == p.length ? p.copy() : Segment(id: p.id, start: p.end - kept, end: p.end, label: p.label));
    if (kept < p.length) break;
    wanted -= p.length + spacing;
  }
  final outgoing = parts.length - 1;
  for (var i = join + 1, wanted = after + runOn; i < n && wanted > 0; i++) {
    final p = segs[i];
    final kept = keep(p, wanted);
    parts.add(kept == p.length ? p.copy() : Segment(id: p.id, start: p.start, end: p.start + kept, label: p.label));
    if (kept < p.length) break;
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
    settings: s,
    fps: fps,
    window: AudioWindow(start: start, length: length, fadeIn: fadeIn, fadeOut: fadeOut),
    outgoingEnd: before,
    incomingStart: before + spacing,
  );
}

/// ffmpeg arguments that render [excerpt] into [output].
List<String> buildJoinExcerptArgs(JoinExcerpt excerpt, {required String output, ReverbRig? reverb}) => buildAudioArgs(
      input: excerpt.input,
      segments: excerpt.parts,
      settings: excerpt.settings,
      output: output,
      reverb: reverb,
      seekEachPart: true,
      fps: excerpt.fps,
      window: excerpt.window,
    );
