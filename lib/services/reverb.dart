import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/join_excerpt.dart';
import '../core/models.dart';
import '../core/render.dart';
import '../platform/ffmpeg_runner.dart';

const _mainAsset = 'assets/reverb/masjid_ir_main.flac';
const _shimmerAsset = 'assets/reverb/masjid_ir_shimmer.flac';

/// How far the measured wet level may be from [reverbWetTargetDb].
const reverbLevelToleranceDb = 0.75;

/// afir's "no auto gain" option changed between ffmpeg versions, and the wrong
/// one can run without any error and make the reverb inaudible. So each is
/// measured until one gives the right level.
const noAutoGainCandidates = ['irnorm=-1', 'gtype=none', 'irnorm=-1:gtype=none'];

/// Copies the impulse responses out of the app, since ffmpeg can't read Flutter
/// assets. Writes only when missing or different, and atomically, so an
/// interrupted copy can't leave a broken file behind.
Future<(String main, String shimmer)> extractReverbAssets(Directory dir) async {
  await dir.create(recursive: true);
  Future<String> extract(String asset) async {
    final bytes = (await rootBundle.load(asset)).buffer.asUint8List();
    final file = File(p.join(dir.path, p.basename(asset)));
    if (await file.exists() && listEquals(await file.readAsBytes(), bytes)) return file.path;
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(file.path);
    return file.path;
  }

  return (await extract(_mainAsset), await extract(_shimmerAsset));
}

/// A tenth of a second of 48 kHz stereo silence with one sample at 0.5.
Uint8List clickWav() {
  const frames = 4800, clickAt = 100;
  final data = ByteData(44 + frames * 4);
  void tag(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      data.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  data.setUint32(4, 36 + frames * 4, Endian.little);
  tag(8, 'WAVEfmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 2, Endian.little);
  data.setUint32(24, 48000, Endian.little);
  data.setUint32(28, 48000 * 4, Endian.little);
  data.setUint16(32, 4, Endian.little);
  data.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  data.setUint32(40, frames * 4, Endian.little);
  data.setInt16(44 + clickAt * 4, 16384, Endian.little);
  data.setInt16(46 + clickAt * 4, 16384, Endian.little);
  return data.buffer.asUint8List();
}

/// Energy per channel of raw stereo 32-bit floats, in dB relative to [clickWav].
List<double> clickRelativeDb(Uint8List raw) {
  final v = raw.buffer.asByteData(raw.offsetInBytes, raw.lengthInBytes);
  final energy = [0.0, 0.0];
  for (var i = 0; i + 4 <= raw.lengthInBytes; i += 4) {
    final x = v.getFloat32(i, Endian.little);
    energy[(i ~/ 4) % 2] += x * x;
  }
  return [for (final e in energy) e <= 0 ? -200.0 : 10 * log(e / 0.25) / ln10];
}

/// Finds what this ffmpeg needs by testing it. Throws, rather than export the
/// wrong sound, if no option gives the right reverb level.
Future<ReverbEngine> detectReverbEngine(FfmpegRunner ffmpeg, {required String mainIr, required Directory workDir}) async {
  await workDir.create(recursive: true);
  final click = File(p.join(workDir.path, 'reverb_click.wav'));
  final out = File(p.join(workDir.path, 'reverb_check.raw'));
  await click.writeAsBytes(clickWav());
  try {
    String pitchUp;
    try {
      await ffmpeg.run(buildFilterCheckArgs(input: click.path, filter: ReverbEngine.pitchRubberband));
      pitchUp = ReverbEngine.pitchRubberband;
    } on FfmpegException {
      pitchUp = ReverbEngine.pitchResample;
    }

    final tried = <String>[];
    for (final option in noAutoGainCandidates) {
      final engine = ReverbEngine(noAutoGain: option, pitchUp: pitchUp);
      try {
        await ffmpeg.run(buildWetCheckArgs(click: click.path, mainIr: mainIr, engine: engine, output: out.path));
      } on FfmpegException catch (e) {
        tried.add('$option: failed (${e.tail.split('\n').last})');
        continue;
      }
      final levels = clickRelativeDb(await out.readAsBytes());
      if (levels.every((db) => (db - reverbWetTargetDb).abs() <= reverbLevelToleranceDb)) return engine;
      tried.add('$option: ${levels.map((d) => d.toStringAsFixed(1)).join(' / ')} dB');
    }
    throw FfmpegException(
      "Masjid reverb can't run correctly on this device, so nothing was exported.",
      'Expected $reverbWetTargetDb dB.\n${tried.join('\n')}',
    );
  } finally {
    for (final f in [click, out]) {
      if (await f.exists()) await f.delete();
    }
  }
}

/// Sets the reverb up once per app run.
class MasjidReverb {
  MasjidReverb._();
  static final instance = MasjidReverb._();

  Future<ReverbRig>? _rig;

  /// The reverb setup, prepared on first use. [cancel] stops this caller
  /// waiting for it; the setup itself carries on for the next caller.
  Future<ReverbRig> rig({CancelHandle? cancel}) async {
    final shared = _rig ??= _prepare().catchError((Object e) {
      _rig = null; // Try again next time.
      throw e;
    });
    if (cancel == null) return shared;
    cancel.throwIfCancelled();
    final stop = Completer<ReverbRig>();
    void stopWaiting() {
      if (!stop.isCompleted) stop.completeError(CancelledException());
    }

    final FutureOr<void> Function() handler = stopWaiting;
    final previous = cancel.onCancel;
    cancel.onCancel = handler;
    try {
      return await Future.any([shared, stop.future]);
    } finally {
      if (identical(cancel.onCancel, handler)) cancel.onCancel = previous;
    }
  }

  Future<ReverbRig> _prepare() async {
    final dir = Directory(p.join((await getApplicationSupportDirectory()).path, 'reverb'));
    final (main, shimmer) = await extractReverbAssets(dir);
    final engine = await detectReverbEngine(FfmpegRunner.instance, mainIr: main, workDir: dir);
    return ReverbRig(mainIr: main, shimmerIr: shimmer, engine: engine);
  }
}

Future<void> _deleteQuietly(File f) async {
  try {
    if (await f.exists()) await f.delete();
  } catch (_) {}
}

/// Runs ffmpeg with [args] into a new WAV in [dir]. A cancelled or failed
/// render leaves no file behind.
Future<String> _renderWav(Directory dir, List<String> Function(String output) args, CancelHandle? cancel) async {
  await dir.create(recursive: true);
  final file = File(p.join(dir.path, 'preview_${newId()}.wav'));
  try {
    await FfmpegRunner.instance.run(args(file.path), cancel: cancel);
  } catch (e) {
    if (e is FfmpegAbandoned) unawaited(e.stopped.then((_) => _deleteQuietly(file)));
    await _deleteQuietly(file);
    rethrow;
  }
  return file.path;
}

/// Renders a short stretch of [project] to a WAV in [dir] for listening.
///
/// Each part is read from just before where it starts, so a stretch near the
/// end of a two-hour recording is ready as fast as one at the start. A
/// cancelled or failed render leaves no file behind.
Future<String> renderPreview({
  required Project project,
  required ExportSettings settings,
  required bool withReverb,
  required Directory dir,
  double seconds = 20,
  CancelHandle? cancel,
}) async {
  // Edge fades belong to the whole result, not to this stretch of it.
  final s = settings.copy()
    ..format = AudioFormat.wav
    ..video = VideoMode.none
    ..fadeEdges = false
    ..masjidReverb = withReverb;
  final reverb = withReverb ? await MasjidReverb.instance.rig(cancel: cancel) : null;
  cancel?.throwIfCancelled();
  return _renderWav(
    dir,
    (output) => buildAudioArgs(
      input: project.audioPath,
      segments: previewSegments(project.segments, seconds),
      settings: s,
      output: output,
      reverb: reverb,
      seekEachPart: true,
    ),
    cancel,
  );
}

/// Renders [excerpt], a join of [project], to a WAV in [dir] for listening. A
/// cancelled or failed render leaves no file behind. Refuses what an export
/// would.
///
/// Quick anywhere in the recording where it can be read from a seek point
/// without changing a sample. Other recordings are read the way the export
/// reads them, which takes longer the later in them the join is.
Future<String> renderJoinPreview({
  required Project project,
  required JoinExcerpt excerpt,
  required Directory dir,
  CancelHandle? cancel,
}) async {
  final problems = validateSegments(project.segments, project.duration, fps: excerpt.fps);
  if (problems.isNotEmpty) throw FfmpegException(problems.join('\n'));
  if (!await File(excerpt.input).exists()) {
    throw FfmpegException('The recording for this project is no longer there. Open the file again.');
  }
  cancel?.throwIfCancelled();
  final reverb = excerpt.settings.masjidReverb ? await MasjidReverb.instance.rig(cancel: cancel) : null;
  var exact = false;
  try {
    exact = (await FfmpegRunner.instance.probe(excerpt.input)).seeksExactly;
  } catch (_) {}
  cancel?.throwIfCancelled();
  Future<String> render({required bool seek}) => _renderWav(
      dir, (output) => buildJoinExcerptArgs(excerpt, output: output, seek: seek, reverb: reverb), cancel);
  if (exact) {
    String? candidate;
    try {
      candidate = await render(seek: true);
      cancel?.throwIfCancelled();
      // A damaged file can seek to the wrong place, and find less there.
      final info = await FfmpegRunner.instance.probe(candidate);
      cancel?.throwIfCancelled();
      if (info.duration >= excerpt.length - 0.1) {
        final path = candidate;
        candidate = null;
        return path;
      }
    } on FfmpegException catch (_) {
      // Retry with the export's read positions.
    } finally {
      if (candidate != null) await _deleteQuietly(File(candidate));
    }
    cancel?.throwIfCancelled();
  }
  return render(seek: false);
}
