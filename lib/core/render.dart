import 'dart:math';

import 'models.dart';

/// Builds ffmpeg argument lists. Everything here is pure so it can be unit
/// tested without running ffmpeg.

const double declickSeconds = 0.01;
const double edgeFadeSeconds = 1.5;

/// Seconds of reverb ringing added after the last part.
const double reverbTailSeconds = 9;

/// The impulse response rings for longer than [reverbTailSeconds], so without
/// an edge fade the very end of the tail is faded out over this long instead
/// of being cut off mid-ring.
const double reverbTailFadeSeconds = 0.75;

/// Frame rate of exported footage. Parts cut for a video are aligned to this
/// frame grid so picture and sound have exactly the same length.
const int videoFrameRate = 30;

/// Sample rate everything is rendered at.
const int renderSampleRate = 48000;

/// Seconds read before a seek point when each part is read separately.
const double seekPreRollSeconds = 1;

/// A single part starting at least this many seconds in is read from just
/// before it, where that is exact (see [seeksToLateCut]). Earlier than this
/// there is too little to skip to be worth it.
const double lateCutSeconds = 30;

/// Filter graphs longer than this many characters are passed in a file, so
/// long projects can't run into a command-line length limit (32,767
/// characters on Windows).
const int filterScriptThreshold = 8192;

/// Reverb gains, tuned by ear. They include the gain the impulse response
/// files were scaled by (+30.39 dB and +29.42 dB), so the real wet level is
/// [reverbWetTargetDb].
const double reverbWetDb = -49.39;
const double reverbShimmerDb = -57.42;
const double reverbWetTargetDb = -19;
const double reverbLimit = 0.84;

/// The two reverb steps that depend on which ffmpeg is running. Found by
/// testing it (see services/reverb.dart), because this differs per build.
class ReverbEngine {
  const ReverbEngine({required this.noAutoGain, required this.pitchUp});

  /// afir option that stops it normalising the impulse response.
  final String noAutoGain;

  /// Filter chain raising 48 kHz audio by an octave at the same speed.
  final String pitchUp;

  static const pitchRubberband = 'rubberband=pitch=2';
  static const pitchResample = 'asetrate=96000,aresample=48000,atempo=0.5';
}

/// Everything an export needs to apply the reverb.
class ReverbRig {
  const ReverbRig({required this.mainIr, required this.shimmerIr, required this.engine});
  final String mainIr;
  final String shimmerIr;
  final ReverbEngine engine;

  List<String> inputArgs(ExportSettings s) => ['-i', mainIr, if (s.reverbSparkle) ...['-i', shimmerIr]];
}

String _n(double v) => v.toStringAsFixed(3);

/// A length that adds to the duration: finer for frame-aligned renders, so
/// many joins can't add up to a drift.
String _len(double v, int? fps) => fps == null ? _n(v) : v.toStringAsFixed(6);
String _db(double v) => '${v.toStringAsFixed(2)}dB';

/// A seek position for `-ss`. Rounded down at microsecond precision so a
/// frame that starts exactly on a part's first frame is never skipped.
String _seekTo(double v) => ((v * 1e6).floor() / 1e6).toStringAsFixed(6);

const _irFormat = 'aformat=sample_fmts=fltp:channel_layouts=stereo';

/// [seconds] moved to the nearest frame of a [fps] video.
double alignToFrame(double seconds, {int fps = videoFrameRate}) => (seconds * fps).round() / fps;

/// Whole frames in [seconds] of [fps] video.
int framesIn(double seconds, {int fps = videoFrameRate}) => (seconds * fps).round();

/// Copies of [segs] with both edges moved to the nearest frame of a [fps]
/// video (at most half a frame), and never shorter than one frame. Cutting
/// sound and picture at the same frame-aligned edges keeps them the same
/// length however many short parts are joined. With a known
/// [sourceDuration], no end is moved past the source's last whole frame.
List<Segment> alignSegmentsToFrames(List<Segment> segs, {int fps = videoFrameRate, double sourceDuration = 0}) {
  final limit = sourceDuration > 0 ? (sourceDuration * fps + 1e-6).floor() / fps : double.infinity;
  final out = <Segment>[];
  for (final s in segs) {
    final start = max(0.0, alignToFrame(s.start, fps: fps));
    var end = max(start + 1 / fps, alignToFrame(s.end, fps: fps));
    if (end > limit && limit > start) end = limit;
    out.add(Segment(id: s.id, start: start, end: end, label: s.label));
  }
  return out;
}

/// The parts exactly as an export cuts them: ends kept within the source
/// ([clampToSource]) and, with [fps] (footage), both edges on its frame grid.
/// Validation, rendering and chapter times all use this one timeline.
List<Segment> exportSegments(List<Segment> segs, double sourceDuration, {int? fps}) {
  final clamped = clampToSource(segs, sourceDuration);
  return fps == null ? clamped : alignSegmentsToFrames(clamped, fps: fps, sourceDuration: sourceDuration);
}

/// [s] with its join length on the same frame grid, so gaps and fades add
/// whole frames to the picture and exactly as long to the sound.
ExportSettings alignSettingsToFrames(ExportSettings s, {int fps = videoFrameRate}) =>
    s.copy()..joinSeconds = max(1 / fps, alignToFrame(s.joinSeconds, fps: fps));

/// Crossfade length actually used: never more than half the shortest part,
/// otherwise ffmpeg's acrossfade fails. With [fps] it is rounded down to whole
/// frames, for exports with footage.
double crossfadeSeconds(List<Segment> segs, ExportSettings s, {int? fps}) {
  if (segs.length < 2) return 0;
  final shortest = segs.map((e) => e.length).reduce(min);
  final xf = max(0.0, min(s.joinSeconds, shortest / 2 - 0.01));
  if (fps == null) return xf;
  return (xf * fps + 1e-9).floor() / fps;
}

/// Length of the finished recitation in seconds. Pass the same [fps] as the
/// render, for exports with footage.
double stitchedDuration(List<Segment> segs, ExportSettings s, {int? fps}) {
  if (segs.isEmpty) return 0;
  final sum = segs.fold(0.0, (a, e) => a + e.length);
  final joins = segs.length - 1;
  final tail = s.masjidReverb ? reverbTailSeconds : 0.0;
  switch (s.join) {
    case JoinMode.gap:
      return sum + s.joinSeconds * joins + tail;
    case JoinMode.crossfade:
      return sum - crossfadeSeconds(segs, s, fps: fps) * joins + tail;
    case JoinMode.hardCut:
    case JoinMode.fade:
      return sum + tail;
  }
}

/// Where each part starts in the finished recitation, in seconds. Used for
/// chapter timestamps, so it follows gaps and crossfades.
List<double> stitchedStarts(List<Segment> segs, ExportSettings s, {int? fps}) {
  final out = <double>[];
  final xf = s.join == JoinMode.crossfade ? crossfadeSeconds(segs, s, fps: fps) : 0.0;
  var at = 0.0;
  for (var i = 0; i < segs.length; i++) {
    out.add(at);
    at += segs[i].length;
    if (i < segs.length - 1) {
      if (s.join == JoinMode.gap) at += s.joinSeconds;
      if (s.join == JoinMode.crossfade) at -= xf;
    }
  }
  return out;
}

/// The finished recitation as an export with [settings] lays it out: the
/// parts as they are really cut ([exportSegments]), where each one starts,
/// how long neighbours overlap (crossfades only), and the whole length.
({List<Segment> parts, List<double> starts, double overlap, double length}) finalTimeline(
  List<Segment> segments,
  ExportSettings settings, {
  double sourceDuration = 0,
}) {
  final footage = settings.video == VideoMode.original;
  final fps = footage ? videoFrameRate : null;
  final parts = exportSegments(segments, sourceDuration, fps: fps);
  final s = footage ? alignSettingsToFrames(settings) : settings;
  return (
    parts: parts,
    starts: stitchedStarts(parts, s, fps: fps),
    overlap: s.join == JoinMode.crossfade ? crossfadeSeconds(parts, s, fps: fps) : 0,
    length: stitchedDuration(parts, s, fps: fps),
  );
}

/// Whether [segs] are in time order without overlapping, so reading the
/// source once from start to end serves every part as it's needed. Otherwise
/// a single read would have to hold everything between parts in memory.
bool playsInSourceOrder(List<Segment> segs) {
  for (var i = 1; i < segs.length; i++) {
    if (segs[i].start < segs[i - 1].end) return false;
  }
  return true;
}

/// A short stretch to audition settings on, ending where a part really ends
/// so the reverb tail can be heard. Whole parts while they fit, then the last
/// seconds of the part that doesn't.
List<Segment> previewSegments(List<Segment> segs, double seconds) {
  final out = <Segment>[];
  var left = seconds;
  for (final s in segs) {
    if (left < 1) break;
    if (s.length <= left) {
      out.add(s.copy());
    } else {
      out.add(Segment(id: s.id, start: s.end - left, end: s.end, label: s.label));
    }
    left -= out.last.length;
  }
  return out;
}

/// One stream through the main impulse response and its gain.
String _wetBranch(String from, String ir, ReverbEngine e, double offsetDb, String to) =>
    '[$from][$ir]afir=${e.noAutoGain}:irfmt=input,volume=${_db(reverbWetDb + offsetDb)}[$to]';

/// Voice clean-up and reverb, from [from] to the label [reverbed]. The main
/// impulse response is input [ir], the shimmer one input [ir] + 1.
String reverbGraph(String from, ExportSettings s, ReverbEngine e, {required int ir}) {
  final offset = s.reverbAmount.offsetDb;
  final sparkle = s.reverbSparkle;
  return [
    '[$from]highpass=f=100,'
        'equalizer=f=850:t=o:w=1.2:g=3.5,'
        'equalizer=f=3500:t=o:w=1.5:g=-2,'
        'acompressor=threshold=0.063:ratio=3:attack=15:release=180,'
        'extrastereo=m=0.7,'
        'apad=pad_dur=${reverbTailSeconds.toStringAsFixed(0)},'
        'asplit=${sparkle ? 3 : 2}[rdry][rv]${sparkle ? '[rsh]' : ''}',
    '[$ir:a]$_irFormat[ir1]',
    if (sparkle) '[${ir + 1}:a]$_irFormat[ir2]',
    _wetBranch('rv', 'ir1', e, offset, 'rwet'),
    if (sparkle) ...[
      '[rsh]${e.pitchUp},highpass=f=900[rshp]',
      '[rshp][ir2]afir=${e.noAutoGain}:irfmt=input,highpass=f=1500,lowpass=f=6000,'
          'volume=${_db(reverbShimmerDb + offset)}[rshw]',
    ],
    '[rdry][rwet]${sparkle ? '[rshw]' : ''}amix=inputs=${sparkle ? 3 : 2}:normalize=0,'
        'alimiter=limit=$reverbLimit:level=0[reverbed]',
  ].join(';');
}

/// The shortest part that can be exported, in seconds.
const double minPartSeconds = 0.2;

/// Whether [seconds] is too short for a part. Allows for floating point:
/// 1.2 - 1.0 is 0.19999999999999996, which is still a 0.2 second part.
bool tooShortForPart(double seconds) => seconds < minPartSeconds - 1e-6;

/// Problems that would stop a render, in plain words. Empty when fine.
///
/// The parts are checked as given and then as they will really be cut
/// ([exportSegments] with the same [fps]): a part that only reaches into the
/// source by a sliver, or whose aligned start lands on the very end, is
/// refused here instead of becoming an empty or broken stretch.
List<String> validateSegments(List<Segment> segs, double sourceDuration, {int? fps}) {
  final problems = <String>[];
  if (segs.isEmpty) problems.add('Mark at least one part first.');
  for (var i = 0; i < segs.length; i++) {
    final s = segs[i];
    final name = 'Part ${i + 1}';
    if (!s.start.isFinite || !s.end.isFinite) {
      problems.add('$name has a start or end time that is not a number.');
      continue;
    }
    if (s.start < 0) problems.add('$name starts before the beginning.');
    if (s.end <= s.start) problems.add('$name ends before it starts.');
    if (s.length > 0 && tooShortForPart(s.length)) problems.add('$name is shorter than ${minPartSeconds}s.');
    if (sourceDuration > 0 && s.start >= sourceDuration) {
      problems.add('$name starts after the end of the source.');
    } else if (sourceDuration > 0 && s.end > sourceDuration + sourceEndTolerance) {
      problems.add('$name ends after the end of the source.');
    }
  }
  if (problems.isNotEmpty) return problems;

  // As they will really be cut.
  final clamped = clampToSource(segs, sourceDuration);
  final cut = exportSegments(segs, sourceDuration, fps: fps);
  for (var i = 0; i < segs.length; i++) {
    final name = 'Part ${i + 1}';
    if (sourceDuration > 0 && cut[i].start >= sourceDuration - 1e-9) {
      problems.add('$name starts at the very end of the source.');
    } else if (tooShortForPart(clamped[i].length)) {
      problems.add('$name is shorter than ${minPartSeconds}s once it stops at the end of the source.');
    } else if (fps != null && framesIn(cut[i].length, fps: fps) < framesIn(minPartSeconds, fps: fps) - 1) {
      // Lining up with the frames moves each edge by half a frame at most.
      problems.add('$name is shorter than ${minPartSeconds}s once it stops at the end of the source.');
    }
  }
  return problems;
}

/// How far a part may run past the reported source length. Players and
/// probes disagree about the exact end by a fraction of a second.
const double sourceEndTolerance = 0.5;

/// [segs] with their ends kept within [sourceDuration] (when known), as
/// copies. Parts that run past the end by less than [sourceEndTolerance] would
/// otherwise come out shorter than planned.
List<Segment> clampToSource(List<Segment> segs, double sourceDuration) => [
      for (final s in segs)
        Segment(
          id: s.id,
          start: s.start,
          end: sourceDuration > 0 ? min(s.end, sourceDuration) : s.end,
          label: s.label,
        ),
    ];

/// The stretch of a render that is kept, for hearing one place in a longer
/// recording: everything is rendered from before it, so echoes and levels
/// have built up by then as they would have in the whole recording, and only
/// this much is written.
class AudioWindow {
  const AudioWindow({required this.start, required this.length, this.fadeIn, this.fadeOut});

  /// Where it starts in the render, and how long it is, in seconds.
  final double start;
  final double length;

  /// The whole recording's own edge fades, where they reach into the window:
  /// how long the one from the start of the render is, and where the closing
  /// one starts in the render and its length.
  final double? fadeIn;
  final (double at, double length)? fadeOut;

  /// Its ends are de-clicked, as it starts and stops mid-sound.
  String get _filters => [
        if (fadeIn case final d?) 'afade=t=in:d=${_n(d)}',
        if (fadeOut case (final at, final d)) 'afade=t=out:st=${_n(at)}:d=${_n(d)}',
        'atrim=start=${start.toStringAsFixed(6)}:end=${(start + length).toStringAsFixed(6)}',
        'asetpts=PTS-STARTPTS',
        'afade=t=in:d=${_n(declickSeconds)}',
        'afade=t=out:st=${_n(max(0, length - declickSeconds))}:d=${_n(declickSeconds)}',
      ].join(',');
}

/// Per-part audio chains plus the join, ending in the label [aout]. With the
/// reverb on, [engine] is required and the impulse responses start at input
/// [irInput].
///
/// With [seekOffsets], part i is read from its own input `input + i`, which
/// starts at `seekOffsets[i]` seconds into the source. With [fps], every part
/// comes out exactly its frame-aligned length, for exports with footage, and
/// is cut from the source's own timeline: sound that starts late, or has a
/// hole, stays silent where it really is silent instead of being pulled
/// forward, so it stays in step with the picture cut from the same times.
///
/// With a [window] only that stretch comes out, and the fades at the very
/// start and end are the window's own ([segs] is then not the whole recording).
String audioGraph(
  List<Segment> segs,
  ExportSettings s, {
  int input = 0,
  ReverbEngine? engine,
  int irInput = 1,
  List<double>? seekOffsets,
  int? fps,
  AudioWindow? window,
}) {
  final parts = <String>[];
  final n = segs.length;
  final xf = s.join == JoinMode.crossfade ? crossfadeSeconds(segs, s, fps: fps) : 0.0;

  for (var i = 0; i < n; i++) {
    final seg = segs[i];
    final len = seg.length;
    final from = seekOffsets == null ? input : input + i;
    final offset = seekOffsets == null ? 0.0 : seekOffsets[i];
    final StringBuffer f;
    if (fps == null) {
      f = StringBuffer('[$from:a]atrim=start=${_n(seg.start - offset)}:end=${_n(seg.end - offset)},'
          'asetpts=PTS-STARTPTS,aresample=$renderSampleRate,'
          'aformat=sample_fmts=fltp:sample_rates=$renderSampleRate:channel_layouts=stereo');
    } else {
      // Silence first wherever the sound starts after the read point (or has
      // a hole), so sample n really is at time n; then exactly as many
      // samples as the picture has frames, even where the sound stops early.
      final first = ((seg.start - offset) * renderSampleRate).round();
      final samples = framesIn(len, fps: fps) * renderSampleRate ~/ fps;
      f = StringBuffer('[$from:a]aresample=$renderSampleRate:async=1:first_pts=0,'
          'aformat=sample_fmts=fltp:sample_rates=$renderSampleRate:channel_layouts=stereo,'
          'atrim=start_sample=$first:end_sample=${first + samples},asetpts=PTS-STARTPTS,'
          'apad=whole_len=$samples,atrim=end_sample=$samples');
    }
    switch (s.join) {
      case JoinMode.hardCut:
      case JoinMode.gap:
        if (len > declickSeconds * 4) {
          f.write(',afade=t=in:d=${_n(declickSeconds)}'
              ',afade=t=out:st=${_n(len - declickSeconds)}:d=${_n(declickSeconds)}');
        }
        if (s.join == JoinMode.gap && i < n - 1 && s.joinSeconds > 0) {
          f.write(',apad=pad_dur=${_len(s.joinSeconds, fps)}');
        }
      case JoinMode.fade:
        final d = min(s.joinSeconds, len / 2);
        if (d > 0 && i > 0) f.write(',afade=t=in:d=${_n(d)}');
        if (d > 0 && i < n - 1) f.write(',afade=t=out:st=${_n(len - d)}:d=${_n(d)}');
      case JoinMode.crossfade:
        break;
    }
    f.write('[a$i]');
    parts.add(f.toString());
  }

  String joined;
  if (n == 1) {
    joined = 'a0';
  } else if (s.join == JoinMode.crossfade && xf > 0) {
    var prev = 'a0';
    for (var i = 1; i < n; i++) {
      final out = 'x$i';
      parts.add('[$prev][a$i]acrossfade=d=${_len(xf, fps)}:c1=tri:c2=tri[$out]');
      prev = out;
    }
    joined = prev;
  } else {
    parts.add('${List.generate(n, (i) => '[a$i]').join()}concat=n=$n:v=0:a=1[acat]');
    joined = 'acat';
  }

  if (s.masjidReverb) {
    parts.add(reverbGraph(joined, s, engine!, ir: irInput));
    joined = 'reverbed';
  }

  final post = <String>[];
  final total = stitchedDuration(segs, s, fps: fps);
  if (s.normalize) {
    post.add('loudnorm=I=-16:TP=-1.5:LRA=11,aresample=$renderSampleRate');
    // Up to three seconds loudnorm measures it all and lets go of it in one
    // piece, which past 65,535 samples is more than a FLAC file can start
    // with. The same samples in smaller pieces are fine.
    if (s.format == AudioFormat.flac && total < 3.5) post.add('asetnsamples=n=4096:p=0');
  }
  if (window != null) {
    post.add(window._filters);
  } else if (s.fadeEdges && total > 1) {
    final d = min(edgeFadeSeconds, total / 4);
    post.add('afade=t=in:d=${_n(d)},afade=t=out:st=${_n(total - d)}:d=${_n(d)}');
  } else if (s.masjidReverb && total > reverbTailFadeSeconds) {
    // Let the tail die away instead of stopping while it still rings.
    post.add('afade=t=out:st=${_n(total - reverbTailFadeSeconds)}:d=${_n(reverbTailFadeSeconds)}');
  }
  parts.add('[$joined]${post.isEmpty ? 'anull' : post.join(',')}[aout]');
  return parts.join(';');
}

/// Footage exports with more parts than this make their picture in batches
/// of at most this many parts, one after another, then join the batches
/// without encoding them again. Each part is read by its own decoder, so
/// this bounds how many run at once (and the memory they need).
const int footageBatchParts = 8;

/// One stretch of the source read for the picture of a footage export: a
/// whole part or, where two batches meet in a crossfade, the start or the
/// rest of one (see [planFootage]).
class FootagePiece {
  const FootagePiece(this.range, {this.gapAfter = 0, this.fadeIn = 0, this.fadeOut = 0, this.blend = false});

  /// Where it is read from in the source.
  final Segment range;

  /// Black added after it, for silent gaps.
  final double gapAfter;

  /// Fades at its start and end, for fade joins.
  final double fadeIn;
  final double fadeOut;

  /// Crossfades from the piece before it.
  final bool blend;

  double get length => range.length;
}

/// A stretch of the finished picture made by one ffmpeg run.
class FootageBatch {
  const FootageBatch({
    required this.pieces,
    required this.start,
    required this.length,
    required this.total,
    required this.last,
    required this.crossfade,
  });

  final List<FootagePiece> pieces;

  /// Where it starts in the finished picture, and how long it is (the last
  /// one includes the reverb tail).
  final double start;
  final double length;

  /// The length of the whole finished picture.
  final double total;
  final bool last;

  /// How long blended pieces overlap.
  final double crossfade;
}

/// How the picture of frame-aligned [segs] is made: one batch when there are
/// at most [maxParts] parts, otherwise consecutive batches of at most that
/// many, whose lengths add up to exactly [stitchedDuration].
///
/// With crossfades the part where two batches meet is read by both: the
/// first batch ends with its first crossfade's worth, which the part before
/// blends into, and the next batch starts with the rest of it, which blends
/// into nothing. Joined end to end they are the same picture as one batch.
List<FootageBatch> planFootage(List<Segment> segs, ExportSettings s,
    {int maxParts = footageBatchParts, int fps = videoFrameRate}) {
  assert(maxParts >= 3);
  final n = segs.length;
  final xf = s.join == JoinMode.crossfade ? crossfadeSeconds(segs, s, fps: fps) : 0.0;
  final blending = xf > 0;

  FootagePiece piece(int i, {Segment? range, bool? blend}) {
    final len = segs[i].length;
    var gap = 0.0, fadeIn = 0.0, fadeOut = 0.0;
    switch (s.join) {
      case JoinMode.gap:
        if (i < n - 1 && s.joinSeconds > 0) gap = s.joinSeconds;
      case JoinMode.fade:
        final d = min(s.joinSeconds, len / 2);
        if (d > 0 && i > 0) fadeIn = d;
        if (d > 0 && i < n - 1) fadeOut = d;
      case JoinMode.hardCut:
      case JoinMode.crossfade:
        break;
    }
    return FootagePiece(range ?? segs[i], gapAfter: gap, fadeIn: fadeIn, fadeOut: fadeOut, blend: blend ?? (blending && i > 0));
  }

  final groups = <List<FootagePiece>>[];
  if (n <= maxParts) {
    groups.add([for (var i = 0; i < n; i++) piece(i)]);
  } else if (!blending) {
    for (var a = 0; a < n; a += maxParts) {
      groups.add([for (var i = a; i < min(n, a + maxParts); i++) piece(i)]);
    }
  } else {
    var a = 0;
    while (true) {
      final b = min(n - 1, a + maxParts - 1);
      final last = b == n - 1;
      groups.add([
        for (var i = a; i <= b; i++)
          if (i == a && a > 0)
            piece(i, range: Segment(id: segs[i].id, start: segs[i].start + xf, end: segs[i].end, label: segs[i].label), blend: false)
          else if (i == b && !last)
            piece(i, range: Segment(id: segs[i].id, start: segs[i].start, end: segs[i].start + xf, label: segs[i].label))
          else
            piece(i),
      ]);
      if (last) break;
      a = b;
    }
  }

  final total = stitchedDuration(segs, s, fps: fps);
  final out = <FootageBatch>[];
  var at = 0.0;
  for (var k = 0; k < groups.length; k++) {
    final pieces = groups[k];
    final last = k == groups.length - 1;
    var length = 0.0;
    for (var j = 0; j < pieces.length; j++) {
      length += pieces[j].length + pieces[j].gapAfter;
      if (j > 0 && pieces[j].blend) length -= xf;
    }
    if (last && s.masjidReverb) length += reverbTailSeconds;
    out.add(FootageBatch(pieces: pieces, start: at, length: length, total: total, last: last, crossfade: xf));
    at += length;
  }
  return out;
}

/// The filter graph making [batch] of the picture, ending in [vout]. Piece i
/// is read from input `input + i`, opened at the keyframe before the piece
/// (see [buildFootageBatchArgs]), so the source is never decoded between
/// parts and reordered parts never have to be held in memory.
///
/// Each piece is put on the [fps] frame grid of the source's own timeline
/// before it is cut, so the frame shown at its start is the one the source
/// really shows then (a variable frame rate source may hold one frame for
/// seconds), and it is exactly its frame-aligned length: the last frame is
/// held where the picture ends early, or before the part even starts.
String footageGraph(FootageBatch batch, ExportSettings s, {int input = 0, int fps = videoFrameRate}) {
  final parts = <String>[];
  final pieces = batch.pieces;
  final n = pieces.length;
  final h = s.videoHeight;

  for (var i = 0; i < n; i++) {
    final pc = pieces[i];
    final frames = max(1, framesIn(pc.length, fps: fps));
    final f = StringBuffer('[${input + i}:v]'
        // Onto the frame grid, from the keyframe the read starts at...
        'fps=$fps,'
        // ...showing the last frame for as long as needed...
        'tpad=stop_mode=clone:stop=-1,'
        // ...then exactly [frames] frames from the piece's start (time 0).
        'fps=$fps:start_time=0,trim=end_frame=$frames,setpts=PTS-STARTPTS,'
        // Never upscale: a 360p source stays 360p.
        "scale=-2:'trunc(min($h,ih)/2)*2',format=yuv420p,setsar=1");
    if (pc.gapAfter > 0) f.write(',tpad=stop_mode=add:stop_duration=${_len(pc.gapAfter, fps)}:color=black');
    if (pc.fadeIn > 0) f.write(',fade=t=in:st=0:d=${_n(pc.fadeIn)}');
    if (pc.fadeOut > 0) f.write(',fade=t=out:st=${_n(pc.length - pc.fadeOut)}:d=${_n(pc.fadeOut)}');
    f.write('[v$i]');
    parts.add(f.toString());
  }

  String joined;
  if (n == 1) {
    joined = 'v0';
  } else if (batch.crossfade > 0 && pieces.skip(1).every((p) => p.blend)) {
    var prev = 'v0';
    var offset = 0.0;
    for (var i = 1; i < n; i++) {
      offset += pieces[i - 1].length - batch.crossfade;
      final out = 'y$i';
      parts.add('[$prev][v$i]xfade=transition=fade:duration=${_len(batch.crossfade, fps)}:offset=${_len(offset, fps)}[$out]');
      prev = out;
    }
    joined = prev;
  } else {
    parts.add('${List.generate(n, (i) => '[v$i]').join()}concat=n=$n:v=1:a=0[vcat]');
    joined = 'vcat';
  }

  final post = <String>[
    // Hold the last frame while the reverb rings out.
    if (batch.last && s.masjidReverb) 'tpad=stop_mode=clone:stop_duration=${reverbTailSeconds.toStringAsFixed(0)}',
  ];
  final total = batch.total;
  if (s.fadeEdges && total > 1) {
    final d = min(edgeFadeSeconds, total / 4);
    final fades = [
      if (batch.start < d) 'fade=t=in:st=0:d=${_n(d)}',
      if (batch.start + batch.length > total - d) 'fade=t=out:st=${_n(total - d)}:d=${_n(d)}',
    ];
    if (fades.isNotEmpty) {
      // A later batch is moved to where it is in the whole picture for the
      // fades (whose start can't be negative), then back. Moved by whole
      // frames, rounded: ffmpeg cuts a timestamp's fraction off, so 22 frames
      // given as 0.733333 s would land a frame early.
      final shift = framesIn(batch.start, fps: fps);
      post.add(shift > 0
          ? 'setpts=PTS+round($shift/($fps*TB)),${fades.join(',')},setpts=PTS-STARTPTS'
          : fades.join(','));
    }
  }
  parts.add('[$joined]${post.isEmpty ? 'null' : post.join(',')}[vout]');
  return parts.join(';');
}

/// The whole picture of frame-aligned [segs] as one graph (see
/// [footageGraph]), ending in [vout].
String videoGraph(List<Segment> segs, ExportSettings s, {int input = 0, int fps = videoFrameRate}) =>
    footageGraph(planFootage(segs, s, maxParts: max(3, segs.length), fps: fps).single, s, input: input, fps: fps);

/// Inputs for [pieces], each opened at the keyframe before it. Accurate
/// seeking would drop every frame before the piece, including one that is
/// still showing when it starts; the graph picks the right frame instead.
/// The read stops by itself once the graph has the frames it needs.
List<String> _pieceInputs(List<FootagePiece> pieces, String videoInput) => [
      for (final pc in pieces) ...[
        // Many parts means many decoders at once: keep each one small.
        if (pieces.length > 4) ...['-threads', '2'],
        '-noaccurate_seek', '-ss', _seekTo(pc.range.start), '-i', videoInput,
      ],
    ];

const _videoEncoderArgs = ['-c:v', 'libx264', '-preset', 'veryfast', '-crf', '23', '-pix_fmt', 'yuv420p'];

List<String> _videoAudioArgs(ExportSettings s, bool copyAudio) =>
    copyAudio ? const ['-c:a', 'copy'] : ['-c:a', 'aac', '-b:a', '${max(s.bitrateKbps, 128)}k'];

List<String> audioEncoderArgs(AudioFormat f, int kbps) {
  switch (f) {
    case AudioFormat.mp3:
      return ['-c:a', 'libmp3lame', '-b:a', '${kbps}k'];
    case AudioFormat.m4a:
      return ['-c:a', 'aac', '-b:a', '${kbps}k', '-movflags', '+faststart'];
    case AudioFormat.opus:
      return ['-c:a', 'libopus', '-b:a', '${min(kbps, maxOpusKbps)}k'];
    case AudioFormat.wav:
      return ['-c:a', 'pcm_s16le'];
    case AudioFormat.flac:
      return ['-c:a', 'flac'];
  }
}

/// libopus can't go higher than this for stereo.
const int maxOpusKbps = 256;

/// Bitrates offered for [f]. Opus stops at [maxOpusKbps].
List<int> bitrateChoices(AudioFormat f) =>
    [for (final b in const [96, 128, 160, 192, 256, 320]) if (f != AudioFormat.opus || b <= maxOpusKbps) b];

/// File types a late cut may be read from a seek point in, going by the name.
/// Every other type is read from the start: see [readsExactlyFromSeek].
const _seekableTypes = {'m4a', 'mp3', 'wav', 'flac'};

String _extension(String path) {
  final dot = path.lastIndexOf('.');
  final sep = max(path.lastIndexOf('/'), path.lastIndexOf('\\'));
  return dot <= sep ? '' : path.substring(dot + 1).toLowerCase();
}

/// Whether [buildAudioArgs] on its own reads this cut from a seek point: one
/// part, starting late, without footage, from a file type where that can be
/// exact. A name says little about what's inside, so the exporter also checks
/// [readsExactlyFromSeek] and reads from the start when it says no.
bool seeksToLateCut(String input, List<Segment> segments, {int? fps}) =>
    fps == null &&
    segments.length == 1 &&
    segments.single.start >= lateCutSeconds &&
    _seekableTypes.contains(_extension(input));

/// Whether reading a file's sound from a seek point gives the same samples at
/// the same times as reading it from the start, going by what ffprobe says of
/// it. Checked by the "late cut" tests in render_test.dart. Left out on
/// purpose:
///
/// - WebM/MKV (YouTube's Opus), and any clock that doesn't count samples:
///   times are rounded, for instance to whole milliseconds, so sound after a
///   seek lands slightly away from where it should.
/// - Ogg/Opus and MPEG-TS: a jump in the timestamps is closed up when read
///   from the start but not after a seek, and seeking in joined Ogg files
///   finds nothing.
/// - Files with a moving picture: the seek follows the picture, which may
///   start after the wanted sound and lose it.
/// - ADPCM and other rare codecs, which may not start cleanly mid-file.
bool readsExactlyFromSeek({
  required String? format,
  required String? codec,
  required String? timeBase,
  required int? sampleRate,
  required bool hasPicture,
}) {
  if (hasPicture || format == null || codec == null || sampleRate == null || sampleRate <= 0) return false;
  final known = switch (format) {
    'mp3' => codec == 'mp3',
    'flac' => codec == 'flac',
    'wav' => codec.startsWith('pcm_'),
    _ => format.split(',').contains('m4a') && const {'aac', 'alac', 'mp3', 'opus'}.contains(codec),
  };
  final clock = RegExp(r'^1/(\d+)$').firstMatch(timeBase ?? '');
  final ticks = clock == null ? 0 : int.parse(clock.group(1)!);
  // HE-AAC may count in pairs of samples.
  return known && ticks > 0 && (ticks % sampleRate == 0 || ticks * 2 == sampleRate);
}

/// Cut + join the audio into [output].
///
/// When the parts are not in time order, or for one late part where seeking
/// is exact ([seeksToLateCut]), each part is read separately from just before
/// where it starts, instead of decoding the whole source once and holding
/// everything between parts in memory. [seekEachPart] overrides the choice:
/// the reverb preview sets it to skip straight to the stretch it plays, and
/// false always reads from the start. [readFrom] gives the second to start
/// reading each part from, whatever the rest would choose. Pass [fps] for the sound of an export with
/// footage, and [window] to keep only one stretch (see [audioGraph]).
List<String> buildAudioArgs({
  required String input,
  required List<Segment> segments,
  required ExportSettings settings,
  required String output,
  ReverbRig? reverb,
  bool? seekEachPart,
  List<double>? readFrom,
  int? fps,
  AudioWindow? window,
}) {
  final late = seekEachPart == null && seeksToLateCut(input, segments, fps: fps);
  final separate = seekEachPart ?? (late || !playsInSourceOrder(segments));
  // A late cut seeks to a whole second. That is a whole number of samples at
  // any sample rate, so the cut falls on the same sample as when reading from
  // the start; a seek point between two samples can move it by one.
  final offsets = readFrom ??
      (!separate
          ? null
          : late
              ? [(segments.single.start - seekPreRollSeconds).floorToDouble()]
              : [for (final s in segments) max(0.0, s.start - seekPreRollSeconds)]);
  return [
    '-y', '-hide_banner',
    if (offsets == null)
      ...['-i', input]
    else
      for (var i = 0; i < segments.length; i++)
        ...['-ss', _seekTo(offsets[i]), '-t', _n(segments[i].end - offsets[i] + 0.5), '-i', input],
    if (settings.masjidReverb) ...reverb!.inputArgs(settings),
    '-filter_complex',
    audioGraph(segments, settings,
        engine: reverb?.engine, irInput: offsets?.length ?? 1, seekOffsets: offsets, fps: fps, window: window),
    '-map', '[aout]',
    '-vn', '-map_metadata', '-1',
    ...audioEncoderArgs(settings.format, settings.bitrateKbps),
    output,
  ];
}

/// Encodes an already-rendered [input] (the lossless master of an export
/// with video) into the chosen audio format, without changing the sound.
List<String> buildEncodeAudioArgs({required String input, required ExportSettings settings, required String output}) => [
      '-y', '-hide_banner',
      '-i', input,
      '-map', '0:a:0',
      '-vn', '-map_metadata', '-1',
      ...audioEncoderArgs(settings.format, settings.bitrateKbps),
      output,
    ];

/// Cut + join the picture into an MP4 in one run, under already-rendered
/// [audioInput] (the finished, joined sound of the same [segments]). Each
/// part reads the video from its own seek point; see [footageGraph]. Past
/// [footageBatchParts] parts use [planFootage] and the batch functions.
///
/// [segments] and [settings] must be frame-aligned ([alignSegmentsToFrames],
/// [alignSettingsToFrames]) and the sound rendered with the same `fps`, or
/// picture and sound drift apart over many parts. [copyAudio] keeps AAC
/// sound as it is.
List<String> buildOriginalVideoArgs({
  required String audioInput,
  required String videoInput,
  required List<Segment> segments,
  required ExportSettings settings,
  required String output,
  bool copyAudio = false,
}) {
  final batch = planFootage(segments, settings, maxParts: max(3, segments.length)).single;
  final n = batch.pieces.length;
  return [
    '-y', '-hide_banner',
    ..._pieceInputs(batch.pieces, videoInput),
    '-i', audioInput,
    '-filter_complex', footageGraph(batch, settings),
    '-map', '[vout]', '-map', '$n:a:0',
    ..._videoEncoderArgs,
    ..._videoAudioArgs(settings, copyAudio),
    '-map_metadata', '-1',
    '-movflags', '+faststart',
    output,
  ];
}

/// One batch of the picture (see [planFootage]) into its own MP4 with no
/// sound, encoded the same way every time so [buildFootageJoinArgs] can join
/// the batches without encoding them again.
List<String> buildFootageBatchArgs({
  required String videoInput,
  required FootageBatch batch,
  required ExportSettings settings,
  required String output,
}) =>
    [
      '-y', '-hide_banner',
      ..._pieceInputs(batch.pieces, videoInput),
      '-filter_complex', footageGraph(batch, settings),
      '-map', '[vout]', '-an',
      ..._videoEncoderArgs,
      '-map_metadata', '-1',
      output,
    ];

/// The concat list for [files], made from [batches] in order. Each length is
/// given exactly, so the joined picture is exactly as long as they add up to.
String footageBatchList(List<String> files, List<FootageBatch> batches) {
  final b = StringBuffer('ffconcat version 1.0\n');
  for (var i = 0; i < files.length; i++) {
    // Quoted, with any quote in the path closed, escaped and reopened.
    b
      ..writeln("file '${files[i].replaceAll("'", r"'\''")}'")
      ..writeln('duration ${batches[i].length.toStringAsFixed(6)}');
  }
  return b.toString();
}

/// Joins the batches listed in [batchList] (see [footageBatchList]) as they
/// are, under already-rendered [audioInput].
List<String> buildFootageJoinArgs({
  required String batchList,
  required String audioInput,
  required ExportSettings settings,
  required String output,
  bool copyAudio = false,
}) =>
    [
      '-y', '-hide_banner',
      '-f', 'concat', '-safe', '0', '-i', batchList,
      '-i', audioInput,
      '-map', '0:v:0', '-map', '1:a:0',
      '-c:v', 'copy',
      ..._videoAudioArgs(settings, copyAudio),
      '-map_metadata', '-1',
      '-movflags', '+faststart',
      output,
    ];

/// The exact pixels of a still-image video at [resolution] (480, 720 or
/// 1080): its short side, with the long side 16:9 to it, rounded to the
/// nearest even number because H.264 with yuv420p needs even sides.
///
/// Landscape: 854x480, 1280x720, 1920x1080. Portrait: 480x854, 720x1280,
/// 1080x1920.
({int width, int height}) stillFrameSize(int resolution, VideoOrientation orientation) {
  final long = (resolution * 16 / 9 / 2).round() * 2;
  return switch (orientation) {
    VideoOrientation.landscape => (width: long, height: resolution),
    VideoOrientation.portrait => (width: resolution, height: long),
  };
}

/// Put an already-rendered [audio] file under a still [image]. [copyAudio]
/// (by default for M4A exports) keeps AAC sound as it is.
///
/// The exporter gives an [image] already drawn at [stillFrameSize]. Any other
/// is fitted whole inside the frame, in its own proportions, on black.
List<String> buildStillImageArgs({
  required String image,
  required String audio,
  required double durationSeconds,
  required ExportSettings settings,
  required String output,
  bool? copyAudio,
}) {
  final (width: w, height: h) = stillFrameSize(settings.videoHeight, settings.orientation);
  final copy = copyAudio ?? settings.format == AudioFormat.m4a;
  return [
    '-y', '-hide_banner',
    '-loop', '1', '-framerate', '2', '-i', image,
    '-i', audio,
    '-filter_complex',
    // Fitted by hand, to even sides of at least 2: a very long, thin picture
    // would otherwise be rounded down to no height or width at all.
    "[0:v]scale=w='max(2,2*round(min($w,$h*iw/ih)/2))':h='max(2,2*round(min($h,$w*ih/iw)/2))',"
        'pad=$w:$h:(ow-iw)/2:(oh-ih)/2:color=black,setsar=1,format=yuv420p[v]',
    '-map', '[v]', '-map', '1:a',
    '-c:v', 'libx264', '-preset', 'veryfast', '-tune', 'stillimage', '-r', '2',
    if (copy) ...['-c:a', 'copy'] else ...['-c:a', 'aac', '-b:a', '${max(settings.bitrateKbps, 128)}k'],
    '-t', _n(durationSeconds),
    '-movflags', '+faststart',
    output,
  ];
}

/// How ffmpeg is told to read the filter graph from a file. FFmpegKit, which
/// the app bundles on every platform, parses options like FFmpeg 6 and only
/// knows the first; FFmpeg 8 and later only know the second.
const filterScriptOptionClassic = '-filter_complex_script';
const filterScriptOptionModern = '-/filter_complex';

/// [args] with a long `-filter_complex` graph moved into the file at
/// [scriptPath], passed with [option]: returns the new arguments and the graph
/// to write there, or [args] unchanged and no script when the graph is short.
({List<String> args, String? script}) withFilterScript(List<String> args, String scriptPath,
    {int threshold = filterScriptThreshold, String option = filterScriptOptionClassic}) {
  final at = args.indexOf('-filter_complex');
  if (at < 0 || at + 1 >= args.length || args[at + 1].length <= threshold) return (args: args, script: null);
  return (
    args: [...args.sublist(0, at), option, scriptPath, ...args.sublist(at + 2)],
    script: args[at + 1],
  );
}

/// Sends [click] through only the main reverb branch into raw 32-bit floats,
/// to measure the real wet level on the ffmpeg that's running.
List<String> buildWetCheckArgs({
  required String click,
  required String mainIr,
  required ReverbEngine engine,
  required String output,
}) =>
    [
      '-y', '-hide_banner',
      '-i', click,
      '-i', mainIr,
      '-filter_complex',
      '[0:a]apad=pad_dur=${reverbTailSeconds.toStringAsFixed(0)}[rv];[1:a]$_irFormat[ir1];'
          '${_wetBranch('rv', 'ir1', engine, 0, 'aout')}',
      '-map', '[aout]',
      '-c:a', 'pcm_f32le', '-f', 'f32le',
      output,
    ];

/// Fails if this ffmpeg can't run [filter].
List<String> buildFilterCheckArgs({required String input, required String filter}) => [
      '-y', '-hide_banner',
      '-i', input,
      '-af', filter,
      '-f', 'null', '-',
    ];

/// Decode to mono 16-bit PCM at a low rate, for drawing the waveform.
List<String> buildWaveformArgs({required String input, required String output, int sampleRate = 4000}) => [
      '-y', '-hide_banner', '-v', 'error',
      '-i', input,
      '-vn', '-ac', '1', '-ar', '$sampleRate',
      '-f', 's16le', '-acodec', 'pcm_s16le',
      output,
    ];
