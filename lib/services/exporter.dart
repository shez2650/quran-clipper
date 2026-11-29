import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/models.dart';
import '../core/render.dart';
import '../platform/ffmpeg_runner.dart';
import 'downloader.dart';
import 'reverb.dart';
import 'storage.dart';
import 'title_card.dart';

class ExportResult {
  ExportResult({required this.audioPath, this.videoPath, required this.duration, required this.took});
  final String audioPath;
  final String? videoPath;
  final double duration;

  /// How long the export took.
  final Duration took;
}

/// Turns a project's marked parts into finished files.
class Exporter {
  Exporter({required this.onStatus, required this.onProgress, CancelHandle? cancel})
      : cancel = cancel ?? CancelHandle();

  final void Function(String status) onStatus;

  /// Overall progress 0..1.
  final void Function(double fraction) onProgress;
  final CancelHandle cancel;

  Future<Directory> _outputDir(Project project) async {
    if (isDesktop) return desktopExportDir();
    final dir = Directory(p.join(ProjectStore.instance.dirFor(project.id).path, 'exports'));
    await dir.create(recursive: true);
    return dir;
  }

  /// "Title.mp3", or "Title (2).mp3" if that exists.
  String _freeName(Directory dir, String base, String ext) {
    var path = p.join(dir.path, '$base.$ext');
    var i = 2;
    while (File(path).existsSync()) {
      path = p.join(dir.path, '$base ($i).$ext');
      i++;
    }
    return path;
  }

  /// The file being written. It's removed if the export fails or is cancelled.
  String? _writing;

  Future<ExportResult> run(Project project, ExportSettings s) async {
    try {
      if (project.keepOriginal) return await _copyOriginal(project);
      return await _run(project, s);
    } catch (_) {
      final partial = _writing;
      if (partial != null) {
        try {
          await File(partial).delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  /// Copy bytes instead of rendering: even the normal hard-cut export applies
  /// de-click fades and encoding, which would change an untouched recording.
  Future<ExportResult> _copyOriginal(Project project) async {
    if (cancel.cancelled) throw CancelledException();
    final clock = Stopwatch()..start();
    final sources = [project.audioPath,
      if (project.videoPath != null && project.videoPath != project.audioPath) project.videoPath!];
    final sizes = await Future.wait(sources.map((source) => File(source).length()));
    final total = sizes.fold<int>(0, (sum, size) => sum + size);
    final outDir = await _outputDir(project);
    final copies = <String>[];
    var copied = 0;
    try {
      for (var i = 0; i < sources.length; i++) {
        if (cancel.cancelled) throw CancelledException();
        final extension = p.extension(sources[i]);
        final base = '${safeFileName(project.title)} (original${i == 0 ? '' : ' video'})';
        final output = _freeName(outDir, base, extension.isEmpty ? 'media' : extension.substring(1));
        copies.add(output);
        onStatus('Saving unchanged recording…');
        final sink = File(output).openWrite();
        try {
          await for (final bytes in File(sources[i]).openRead()) {
            if (cancel.cancelled) throw CancelledException();
            sink.add(bytes);
            await sink.flush();
            copied += bytes.length;
            if (total > 0) onProgress(copied / total);
          }
        } finally {
          await sink.close();
        }
      }
      if (cancel.cancelled) throw CancelledException();
      onStatus('Done');
      onProgress(1);
      return ExportResult(audioPath: copies.first,
          videoPath: project.videoPath == null ? null : copies.last,
          duration: project.duration, took: clock.elapsed);
    } catch (_) {
      for (final output in copies) {
        try {
          await File(output).delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  Future<ExportResult> _run(Project project, ExportSettings s) async {
    final clock = Stopwatch()..start();
    final segs = project.segments;
    final problems = validateSegments(segs, project.duration);
    if (problems.isNotEmpty) throw FfmpegException(problems.join('\n'));

    final total = stitchedDuration(segs, s);
    final outDir = await _outputDir(project);
    final base = '${safeFileName(project.title)}${s.masjidReverb ? ' (masjid reverb)' : ''}';
    final workDir = ProjectStore.instance.dirFor(project.id);
    await workDir.create(recursive: true);

    // Weights of each step in the overall bar.
    final steps = <double>[if (s.video == VideoMode.original && project.videoPath == null) 0.2, 1, if (s.video != VideoMode.none) 1.5];
    final sum = steps.reduce((a, b) => a + b);
    var done = 0.0;
    void step(double weight, double fraction) => onProgress(((done + weight * fraction.clamp(0, 1)) / sum).clamp(0, 1));
    void finish(double weight) => done += weight;

    // 1. Fetch the picture if footage is wanted but only audio was downloaded.
    if (s.video == VideoMode.original && project.videoPath == null) {
      final id = project.sourceUrl == null ? null : YouTubeDownloader.parseId(project.sourceUrl!);
      if (id == null) throw FfmpegException('This project has no video to use. Choose "Still image" instead.');
      onStatus('Downloading video…');
      project.videoPath = await YouTubeDownloader().downloadVideo(id, workDir,
          maxHeight: s.videoHeight, onProgress: (f) => step(steps[0], f), cancel: cancel);
      await ProjectStore.instance.save(project);
      finish(steps[0]);
    }

    ReverbRig? reverb;
    if (s.masjidReverb) {
      onStatus('Getting the reverb ready…');
      reverb = await MasjidReverb.instance.rig();
      if (cancel.cancelled) throw CancelledException();
    }

    // 2. Audio file in the chosen format.
    onStatus(project.reverbOnly
        ? 'Adding reverb…'
        : s.masjidReverb
            ? 'Cutting, joining and adding reverb…'
            : 'Cutting and joining audio…');
    final audioOut = _writing = _freeName(outDir, base, s.format.extension);
    final audioWeight = steps[steps.length - (s.video == VideoMode.none ? 1 : 2)];
    await FfmpegRunner.instance.run(
      buildAudioArgs(input: project.audioPath, segments: segs, settings: s, output: audioOut, reverb: reverb),
      onProgress: (sec) => step(audioWeight, total > 0 ? sec / total : 0),
      cancel: cancel,
    );
    _writing = null;
    finish(audioWeight);

    // 3. Optional video.
    String? videoOut;
    if (s.video != VideoMode.none) {
      final weight = steps.last;
      videoOut = _writing = _freeName(outDir, base, 'mp4');
      if (s.video == VideoMode.stillImage) {
        onStatus('Making video…');
        var image = s.imagePath;
        if (image == null || !File(image).existsSync()) {
          image = (await renderTitleCard(
            title: project.title,
            subtitle: project.reverbOnly ? _mins(total) : '${segs.length} part${segs.length == 1 ? '' : 's'} · ${_mins(total)}',
            outputPath: p.join(workDir.path, 'title_card.png'),
          ))
              .path;
        }
        await FfmpegRunner.instance.run(
          buildStillImageArgs(image: image, audio: audioOut, durationSeconds: total, settings: s, output: videoOut),
          onProgress: (sec) => step(weight, total > 0 ? sec / total : 0),
          cancel: cancel,
        );
      } else {
        onStatus(project.reverbOnly ? 'Adding reverb to the video…' : 'Cutting and joining video…');
        await FfmpegRunner.instance.run(
          buildOriginalVideoArgs(
            audioInput: project.audioPath,
            videoInput: project.videoPath!,
            segments: segs,
            settings: s,
            output: videoOut,
            reverb: reverb,
          ),
          onProgress: (sec) => step(weight, total > 0 ? sec / total : 0),
          cancel: cancel,
        );
      }
      _writing = null;
      finish(weight);
    }

    onProgress(1);
    onStatus('Done');
    return ExportResult(audioPath: audioOut, videoPath: videoOut, duration: total, took: clock.elapsed);
  }

  static String _mins(double sec) {
    final m = (sec / 60).round();
    return m < 1 ? '${sec.round()}s' : '$m min';
  }
}
