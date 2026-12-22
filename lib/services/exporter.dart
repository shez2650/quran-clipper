import 'dart:async';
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

/// The audio file was finished and kept, but making the video then failed or
/// was cancelled ([cause] is then a [CancelledException]).
class ExportIncomplete implements Exception {
  ExportIncomplete({required this.audioPath, required this.duration, required this.cause});
  final String audioPath;
  final double duration;
  final Object cause;

  bool get cancelled => cause is CancelledException;

  @override
  String toString() => cancelled ? 'Cancelled' : 'The video could not be made: $cause';
}

/// Turns a project's marked parts into finished files.
///
/// Every file is written under a staging name only this export uses, and is
/// renamed to its real name only once it's complete. A failed or cancelled
/// export removes its own staging files and nothing else, so it can never
/// touch an earlier or later export, even if ffmpeg stops long after being
/// given up on.
class Exporter {
  Exporter({required this.onStatus, required this.onProgress, CancelHandle? cancel, this.downloader})
      : cancel = cancel ?? CancelHandle();

  final void Function(String status) onStatus;

  /// Overall progress 0..1.
  final void Function(double fraction) onProgress;
  final CancelHandle cancel;

  /// Fetches footage that isn't on disk. A new one by default.
  final YouTubeDownloader? downloader;

  /// Unique to this export, for its staging and scratch files.
  final String _job = newId();
  var _files = 0;

  /// Staging and scratch files this export has created and still owns.
  final _owned = <String>{};

  Future<Directory> _outputDir(Project project) async {
    if (isDesktop) return desktopExportDir();
    final dir = Directory(p.join(ProjectStore.instance.dirFor(project.id).path, 'exports'));
    await dir.create(recursive: true);
    return dir;
  }

  /// "Title.mp3", or "Title (2).mp3" if that exists.
  static String _freeName(Directory dir, String base, String ext) {
    var path = p.join(dir.path, '$base.$ext');
    var i = 2;
    while (File(path).existsSync()) {
      path = p.join(dir.path, '$base ($i).$ext');
      i++;
    }
    return path;
  }

  /// A new file name in [dir] that only this export uses.
  String _scratch(Directory dir, String kind, String ext) {
    final path = p.join(dir.path, '.$kind-$_job-${_files++}.$ext');
    _owned.add(path);
    return path;
  }

  /// Gives the finished [staging] file its real name, never replacing a file
  /// that's already there.
  Future<String> _publish(String staging, Directory dir, String base, String ext) async {
    for (var attempt = 0; attempt < 20; attempt++) {
      final target = _freeName(dir, base, ext);
      try {
        await File(staging).rename(target);
        _owned.remove(staging);
        return target;
      } on FileSystemException {
        // Taken between choosing it and renaming (Windows refuses to replace).
        if (!File(target).existsSync()) rethrow;
      }
    }
    throw FileSystemException('Could not find a free name for the export', p.join(dir.path, '$base.$ext'));
  }

  Future<void> _discard(Iterable<String> paths) async {
    for (final path in paths.toList()) {
      try {
        await File(path).delete();
      } catch (_) {}
      _owned.remove(path);
    }
  }

  /// Runs ffmpeg into this export's own [output] file. If it had to be given
  /// up on, [output] is removed again once ffmpeg finally stops.
  Future<void> _ffmpeg(List<String> args, String output, Directory scratchDir, {void Function(double)? onProgress}) async {
    final scriptPath = p.join(scratchDir.path, '.filter-$_job-${_files++}.txt');
    final scripted = withFilterScript(args, scriptPath, option: FfmpegRunner.instance.filterScriptOption);
    final script = scripted.script == null ? null : scriptPath;
    if (script != null) {
      _owned.add(script);
      await File(script).writeAsString(scripted.script!, flush: true);
    }
    try {
      await FfmpegRunner.instance.run(scripted.args, onProgress: onProgress, cancel: cancel);
    } on FfmpegAbandoned catch (e) {
      final late = [output, ?script];
      unawaited(e.stopped.then((_) => _discard(late)));
      rethrow;
    } finally {
      if (script != null) await _discard([script]);
    }
  }

  Future<ExportResult> run(Project project, ExportSettings s) async {
    try {
      if (project.keepOriginal) return await _copyOriginal(project);
      return await _run(project, s);
    } finally {
      await _discard(_owned);
    }
  }

  /// Copy bytes instead of rendering: even the normal hard-cut export applies
  /// de-click fades and encoding, which would change an untouched recording.
  Future<ExportResult> _copyOriginal(Project project) async {
    cancel.throwIfCancelled();
    final clock = Stopwatch()..start();
    final sources = [project.audioPath,
      if (project.videoPath != null && project.videoPath != project.audioPath) project.videoPath!];
    for (final source in sources) {
      if (!await File(source).exists()) {
        throw FileSystemException('The original recording is no longer there. Open the file again.', source);
      }
    }
    final sizes = await Future.wait(sources.map((source) => File(source).length()));
    final total = sizes.fold<int>(0, (sum, size) => sum + size);
    final outDir = await _outputDir(project);
    final published = <String>[];
    var copied = 0;
    var lastReport = DateTime.fromMillisecondsSinceEpoch(0);
    onStatus('Saving unchanged recording…');
    try {
      for (var i = 0; i < sources.length; i++) {
        cancel.throwIfCancelled();
        final extension = p.extension(sources[i]);
        final ext = extension.isEmpty ? 'media' : extension.substring(1);
        final staging = _scratch(outDir, 'staging', ext);
        final sink = File(staging).openWrite();
        var written = 0;
        try {
          // addStream waits for each piece to be written before reading the
          // next, so a fast disk read can't fill memory; flushed once at the end.
          await sink.addStream(File(sources[i]).openRead().map((bytes) {
            cancel.throwIfCancelled();
            written += bytes.length;
            copied += bytes.length;
            final now = DateTime.now();
            if (total > 0 && now.difference(lastReport) >= const Duration(milliseconds: 100)) {
              lastReport = now;
              onProgress(copied / total);
            }
            return bytes;
          }));
          await sink.flush();
        } finally {
          try {
            await sink.close();
          } catch (_) {}
        }
        cancel.throwIfCancelled();
        final size = await File(staging).length();
        if (written != sizes[i] || size != sizes[i]) {
          throw FileSystemException('The copy came out ${size == sizes[i] ? 'incomplete' : 'a different size'} '
              '($size of ${sizes[i]} bytes). Check there is enough free space.', staging);
        }
        final base = '${safeFileName(project.title)} (original${i == 0 ? '' : ' video'})';
        published.add(await _publish(staging, outDir, base, ext));
      }
      cancel.throwIfCancelled();
      onStatus('Done');
      onProgress(1);
      return ExportResult(audioPath: published.first,
          videoPath: project.videoPath == null ? null : published.last,
          duration: project.duration, took: clock.elapsed);
    } catch (_) {
      // All or nothing: a half-saved pair is no use.
      await _discard(published);
      rethrow;
    }
  }

  /// The footage for [project], downloading it again if it was removed.
  Future<String?> _footage(Project project, ExportSettings s, Directory workDir, void Function(double) progress) async {
    final existing = project.videoPath;
    if (existing != null && await File(existing).exists()) return existing;
    final id = project.sourceUrl == null ? null : YouTubeDownloader.parseId(project.sourceUrl!);
    if (id == null) {
      throw FfmpegException(existing == null
          ? 'This project has no video to use. Choose "Still image" instead.'
          : 'The video file for this project is no longer there. Choose "Still image" instead.');
    }
    onStatus('Downloading video…');
    final path = await (downloader ?? YouTubeDownloader()).downloadVideo(id, workDir,
        maxHeight: s.videoHeight, onProgress: progress, cancel: cancel);
    project.videoPath = path;
    await ProjectStore.instance.save(project);
    return path;
  }

  Future<ExportResult> _run(Project project, ExportSettings settings) async {
    final clock = Stopwatch()..start();
    final problems = validateSegments(project.segments, project.duration);
    if (problems.isNotEmpty) throw FfmpegException(problems.join('\n'));
    if (!await File(project.audioPath).exists()) {
      throw FfmpegException('The recording for this project is no longer there. Open the file again.');
    }

    final footage = settings.video == VideoMode.original;
    // Footage needs picture and sound cut on the same frame grid.
    var segs = clampToSource(project.segments, project.duration);
    var s = settings;
    if (footage) {
      segs = alignSegmentsToFrames(segs);
      s = alignSettingsToFrames(settings);
    }
    final fps = footage ? videoFrameRate : null;
    final total = stitchedDuration(segs, s, fps: fps);
    final outDir = await _outputDir(project);
    final base = '${safeFileName(project.title)}${s.masjidReverb ? ' (masjid reverb)' : ''}';
    final workDir = await ProjectStore.instance.createDir(project.id);

    // With a video, sound that would otherwise be encoded twice (MP3 or Opus,
    // then AAC for the video) is rendered once to a lossless master and both
    // are encoded from it. M4A goes into the video as it is; WAV and FLAC are
    // lossless already.
    final withVideo = s.video != VideoMode.none;
    final master = withVideo && s.format.lossy && s.format != AudioFormat.m4a;
    final needsDownload = footage && (project.videoPath == null || !File(project.videoPath!).existsSync());

    // Weights of each step in the overall bar.
    final wDownload = needsDownload ? 0.2 : 0.0;
    const wAudio = 1.0;
    final wEncode = master ? 0.15 : 0.0;
    final wVideo = withVideo ? 1.5 : 0.0;
    final sum = wDownload + wAudio + wEncode + wVideo;
    var done = 0.0;
    void step(double weight, double fraction) =>
        onProgress(((done + weight * fraction.clamp(0, 1)) / sum).clamp(0, 1));

    // 1. Fetch the picture if footage is wanted but there's none on disk.
    String? videoSource;
    if (footage) {
      videoSource = await _footage(project, s, workDir, (f) => step(wDownload, f));
      done += wDownload;
    }

    ReverbRig? reverb;
    if (s.masjidReverb) {
      onStatus('Getting the reverb ready…');
      reverb = await MasjidReverb.instance.rig(cancel: cancel);
      cancel.throwIfCancelled();
    }

    // 2. The sound, rendered once.
    onStatus(project.reverbOnly
        ? 'Adding reverb…'
        : s.masjidReverb
            ? 'Cutting, joining and adding reverb…'
            : 'Cutting and joining audio…');
    final rendered = master
        ? _scratch(workDir, 'master', 'flac')
        : _scratch(outDir, 'staging', s.format.extension);
    final renderSettings = master ? (s.copy()..format = AudioFormat.flac) : s;
    await _ffmpeg(
      buildAudioArgs(input: project.audioPath, segments: segs, settings: renderSettings, output: rendered,
          reverb: reverb, fps: fps),
      rendered,
      workDir,
      onProgress: (sec) => step(wAudio, total > 0 ? sec / total : 0),
    );
    done += wAudio;

    String audioOut;
    if (master) {
      onStatus('Saving ${s.format.label}…');
      final staging = _scratch(outDir, 'staging', s.format.extension);
      await _ffmpeg(buildEncodeAudioArgs(input: rendered, settings: s, output: staging), staging, workDir,
          onProgress: (sec) => step(wEncode, total > 0 ? sec / total : 0));
      done += wEncode;
      audioOut = await _publish(staging, outDir, base, s.format.extension);
    } else {
      audioOut = await _publish(rendered, outDir, base, s.format.extension);
    }
    // The video is made from the master if there is one, else the saved file.
    final videoAudio = master ? rendered : audioOut;
    final copyAudio = p.extension(videoAudio).toLowerCase() == '.m4a';

    // 3. Optional video.
    String? videoOut;
    if (withVideo) {
      try {
        final staging = _scratch(outDir, 'staging', 'mp4');
        if (s.video == VideoMode.stillImage) {
          onStatus('Making video…');
          var image = s.imagePath;
          if (image == null || !File(image).existsSync()) {
            image = (await renderTitleCard(
              title: project.title,
              subtitle: project.reverbOnly ? _mins(total) : '${segs.length} part${segs.length == 1 ? '' : 's'} · ${_mins(total)}',
              outputPath: _scratch(workDir, 'title', 'png'),
            ))
                .path;
          }
          await _ffmpeg(
            buildStillImageArgs(image: image, audio: videoAudio, durationSeconds: total, settings: s,
                output: staging, copyAudio: copyAudio),
            staging,
            workDir,
            onProgress: (sec) => step(wVideo, total > 0 ? sec / total : 0),
          );
        } else {
          onStatus(project.reverbOnly ? 'Adding the sound to the video…' : 'Cutting and joining video…');
          await _ffmpeg(
            buildOriginalVideoArgs(audioInput: videoAudio, videoInput: videoSource!, segments: segs, settings: s,
                output: staging, copyAudio: copyAudio),
            staging,
            workDir,
            onProgress: (sec) => step(wVideo, total > 0 ? sec / total : 0),
          );
        }
        videoOut = await _publish(staging, outDir, base, 'mp4');
      } catch (e) {
        // The audio is finished and saved: keep it, and say what happened.
        throw ExportIncomplete(audioPath: audioOut, duration: total, cause: e);
      }
      done += wVideo;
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
