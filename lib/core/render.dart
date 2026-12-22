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
/// length however many short parts are joined.
List<Segment> alignSegmentsToFrames(List<Segment> segs, {int fps = videoFrameRate}) {
  final out = <Segment>[];
  for (final s in segs) {
    final start = max(0.0, alignToFrame(s.start, fps: fps));
    final end = max(start + 1 / fps, alignToFrame(s.end, fps: fps));
    out.add(Segment(id: s.id, start: start, end: end, label: s.label));
  }
  return out;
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

/// Problems that would stop a render, in plain words. Empty when fine.
List<String> validateSegments(List<Segment> segs, double sourceDuration) {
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
    if (s.length > 0 && s.length < 0.2) problems.add('$name is shorter than 0.2s.');
    if (sourceDuration > 0 && s.start >= sourceDuration) {
      problems.add('$name starts after the end of the source.');
    } else if (sourceDuration > 0 && s.end > sourceDuration + sourceEndTolerance) {
      problems.add('$name ends after the end of the source.');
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

/// Per-part audio chains plus the join, ending in the label [aout]. With the
/// reverb on, [engine] is required and the impulse responses start at input
/// [irInput].
///
/// With [seekOffsets], part i is read from its own input `input + i`, which
/// starts at `seekOffsets[i]` seconds into the source. With [fps], every part
/// comes out exactly its frame-aligned length, for exports with footage.
String audioGraph(
  List<Segment> segs,
  ExportSettings s, {
  int input = 0,
  ReverbEngine? engine,
  int irInput = 1,
  List<double>? seekOffsets,
  int? fps,
}) {
  final parts = <String>[];
  final n = segs.length;
  final xf = s.join == JoinMode.crossfade ? crossfadeSeconds(segs, s, fps: fps) : 0.0;

  for (var i = 0; i < n; i++) {
    final seg = segs[i];
    final len = seg.length;
    final from = seekOffsets == null ? input : input + i;
    final offset = seekOffsets == null ? 0.0 : seekOffsets[i];
    final f = StringBuffer('[$from:a]atrim=start=${_n(seg.start - offset)}:end=${_n(seg.end - offset)},'
        'asetpts=PTS-STARTPTS,aresample=$renderSampleRate,'
        'aformat=sample_fmts=fltp:sample_rates=$renderSampleRate:channel_layouts=stereo');
    if (fps != null) {
      // Exactly as many samples as the picture has frames, even where the
      // source's sound stops early or has a hole.
      final samples = framesIn(len, fps: fps) * renderSampleRate ~/ fps;
      f.write(',apad=whole_len=$samples,atrim=end_sample=$samples');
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
  if (s.normalize) post.add('loudnorm=I=-16:TP=-1.5:LRA=11,aresample=$renderSampleRate');
  final total = stitchedDuration(segs, s, fps: fps);
  if (s.fadeEdges && total > 1) {
    final d = min(edgeFadeSeconds, total / 4);
    post.add('afade=t=in:d=${_n(d)},afade=t=out:st=${_n(total - d)}:d=${_n(d)}');
  } else if (s.masjidReverb && total > reverbTailFadeSeconds) {
    // Let the tail die away instead of stopping while it still rings.
    post.add('afade=t=out:st=${_n(total - reverbTailFadeSeconds)}:d=${_n(reverbTailFadeSeconds)}');
  }
  parts.add('[$joined]${post.isEmpty ? 'anull' : post.join(',')}[aout]');
  return parts.join(';');
}

/// Per-part video chains matching [audioGraph] timing, ending in [vout].
///
/// Part i is read from input `input + i`, already seeked to the part's start
/// (see [buildOriginalVideoArgs]), so the source is never decoded between
/// parts and reordered parts never have to be held in memory. Each part is
/// made exactly its frame-aligned length at [fps], so it lines up with sound
/// rendered by [audioGraph] with the same [fps].
String videoGraph(List<Segment> segs, ExportSettings s, {int input = 0, int fps = videoFrameRate}) {
  final parts = <String>[];
  final n = segs.length;
  final h = s.videoHeight;
  final xf = s.join == JoinMode.crossfade ? crossfadeSeconds(segs, s, fps: fps) : 0.0;

  for (var i = 0; i < n; i++) {
    final seg = segs[i];
    final len = seg.length;
    final frames = max(1, framesIn(len, fps: fps));
    final f = StringBuffer('[${input + i}:v]setpts=PTS-STARTPTS,'
        // Never upscale: a 360p source stays 360p.
        "scale=-2:'trunc(min($h,ih)/2)*2',fps=$fps,format=yuv420p,setsar=1,"
        // Exactly [frames] frames: repeat the last one if the source ends early.
        'tpad=stop_mode=clone:stop_duration=${_n(len + 1)},trim=end_frame=$frames,setpts=PTS-STARTPTS');
    switch (s.join) {
      case JoinMode.gap:
        if (i < n - 1 && s.joinSeconds > 0) {
          f.write(',tpad=stop_mode=add:stop_duration=${_len(s.joinSeconds, fps)}:color=black');
        }
      case JoinMode.fade:
        final d = min(s.joinSeconds, len / 2);
        if (d > 0 && i > 0) f.write(',fade=t=in:st=0:d=${_n(d)}');
        if (d > 0 && i < n - 1) f.write(',fade=t=out:st=${_n(len - d)}:d=${_n(d)}');
      case JoinMode.hardCut:
      case JoinMode.crossfade:
        break;
    }
    f.write('[v$i]');
    parts.add(f.toString());
  }

  String joined;
  if (n == 1) {
    joined = 'v0';
  } else if (s.join == JoinMode.crossfade && xf > 0) {
    var prev = 'v0';
    var offset = 0.0;
    for (var i = 1; i < n; i++) {
      offset += segs[i - 1].length - xf;
      final out = 'y$i';
      parts.add('[$prev][v$i]xfade=transition=fade:duration=${_len(xf, fps)}:offset=${_len(offset, fps)}[$out]');
      prev = out;
    }
    joined = prev;
  } else {
    parts.add('${List.generate(n, (i) => '[v$i]').join()}concat=n=$n:v=1:a=0[vcat]');
    joined = 'vcat';
  }

  final post = <String>[
    // Hold the last frame while the reverb rings out.
    if (s.masjidReverb) 'tpad=stop_mode=clone:stop_duration=${reverbTailSeconds.toStringAsFixed(0)}',
  ];
  final total = stitchedDuration(segs, s, fps: fps);
  if (s.fadeEdges && total > 1) {
    final d = min(edgeFadeSeconds, total / 4);
    post.add('fade=t=in:st=0:d=${_n(d)},fade=t=out:st=${_n(total - d)}:d=${_n(d)}');
  }
  parts.add('[$joined]${post.isEmpty ? 'null' : post.join(',')}[vout]');
  return parts.join(';');
}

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

/// Cut + join the audio into [output].
///
/// When the parts are not in time order (or [seekEachPart] is set), each part
/// is read separately from just before where it starts, instead of decoding
/// the whole source once and holding everything between parts in memory. The
/// reverb preview uses that to skip straight to the stretch it plays. Pass
/// [fps] for the sound of an export with footage (see [audioGraph]).
List<String> buildAudioArgs({
  required String input,
  required List<Segment> segments,
  required ExportSettings settings,
  required String output,
  ReverbRig? reverb,
  bool? seekEachPart,
  int? fps,
}) {
  final separate = seekEachPart ?? !playsInSourceOrder(segments);
  final offsets = separate ? [for (final s in segments) max(0.0, s.start - seekPreRollSeconds)] : null;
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
        engine: reverb?.engine, irInput: offsets?.length ?? 1, seekOffsets: offsets, fps: fps),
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

/// Cut + join the picture into an MP4, under already-rendered [audioInput]
/// (the finished, joined sound of the same [segments]). Each part reads the
/// video from its own seek point; see [videoGraph].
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
  final n = segments.length;
  return [
    '-y', '-hide_banner',
    for (final seg in segments) ...[
      // Many parts means many decoders at once: keep each one small.
      if (n > 4) ...['-threads', '2'],
      '-ss', _seekTo(seg.start), '-t', _n(seg.length + 0.5), '-i', videoInput,
    ],
    '-i', audioInput,
    '-filter_complex', videoGraph(segments, settings),
    '-map', '[vout]', '-map', '$n:a:0',
    '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '23', '-pix_fmt', 'yuv420p',
    if (copyAudio) ...['-c:a', 'copy'] else ...['-c:a', 'aac', '-b:a', '${max(settings.bitrateKbps, 128)}k'],
    '-map_metadata', '-1',
    '-movflags', '+faststart',
    output,
  ];
}

/// Put an already-rendered [audio] file under a still [image]. [copyAudio]
/// (by default for M4A exports) keeps AAC sound as it is.
List<String> buildStillImageArgs({
  required String image,
  required String audio,
  required double durationSeconds,
  required ExportSettings settings,
  required String output,
  bool? copyAudio,
}) {
  final h = settings.videoHeight;
  final w = (h * 16 / 9).round() ~/ 2 * 2;
  final copy = copyAudio ?? settings.format == AudioFormat.m4a;
  return [
    '-y', '-hide_banner',
    '-loop', '1', '-framerate', '2', '-i', image,
    '-i', audio,
    '-filter_complex',
    '[0:v]scale=$w:$h:force_original_aspect_ratio=decrease,'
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
