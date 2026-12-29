import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path/path.dart' as p;

import '../core/export_receipt.dart';
import '../core/models.dart';
import '../core/render.dart';
import '../platform/ffmpeg_runner.dart';
import 'downloader.dart';
import 'file_digest.dart';
import 'reverb.dart';
import 'storage.dart';
import 'title_card.dart';
import 'tracks.dart';

class ExportResult {
  ExportResult({
    required this.audioPath,
    this.videoPath,
    required this.files,
    required this.duration,
    required this.took,
    this.videoHeight,
    this.notice,
  });
  final String audioPath;
  final String? videoPath;

  /// Every file made, the sound first.
  final List<ExportReceipt> files;
  final double duration;

  /// How long the export took.
  final Duration took;

  /// Height of the finished picture, when there is one.
  final int? videoHeight;

  /// Something worth telling the user about how it turned out, such as the
  /// source having no sharper picture than the one used.
  final String? notice;
}

/// The audio file was finished and kept, but making the video then failed or
/// was cancelled ([cause] is then a [CancelledException]).
class ExportIncomplete implements Exception {
  ExportIncomplete({required this.audio, required this.cause});
  final ExportReceipt audio;
  final Object cause;

  String get audioPath => audio.path;

  bool get cancelled => cause is CancelledException;

  @override
  String toString() => cancelled ? 'Cancelled' : 'The video could not be made: $cause';
}

/// A finished file still under its staging name, and the name it's to get.
typedef _Finished = ({String staging, String base, String ext});

/// A finished file of a separate-files export.
class ExportedTrack {
  const ExportedTrack({
    required this.number,
    required this.path,
    required this.duration,
    required this.size,
    required this.modified,
    required this.digest,
  });

  /// Which part it is, from 1 (see [Track.number]).
  final int number;
  final String path;
  final double duration;

  /// The file as it was when it was finished.
  final int size;
  final DateTime modified;
  final Digest digest;

  /// Whether the file is still there, and still the one that was made: not
  /// moved away, edited, or replaced by something else of the same name.
  Future<bool> get intact async {
    try {
      if (await FileSystemEntity.isLink(p.dirname(path))) return false;
      if (await FileSystemEntity.type(path, followLinks: false) != FileSystemEntityType.file) return false;
      final now = await FileStat.stat(path);
      return now.size == size && now.modified == modified && await sha256.bind(File(path).openRead()).single == digest;
    } on FileSystemException {
      return false;
    }
  }
}

/// Every part of a project, each in its own file.
class SeparateResult {
  SeparateResult({required this.batch, required this.folder, required this.tracks, required this.took});

  final SeparateBatch batch;

  /// Holds these [tracks] and was made for them.
  final String folder;
  final List<ExportedTrack> tracks;
  final Duration took;
}

/// A separate-files export that was stopped or failed part-way. The finished
/// [tracks] are kept, and [Exporter.runSeparate] can carry on from here.
class SeparateIncomplete implements Exception {
  SeparateIncomplete({required this.batch, required this.folder, required this.tracks, required this.cause});

  /// All that should have been made. Only the same batch can be carried on.
  final SeparateBatch batch;
  final String folder;

  /// The finished ones, at least one.
  final List<ExportedTrack> tracks;

  final Object cause;

  /// How many there should have been.
  int get total => batch.tracks.length;

  bool get cancelled => cause is CancelledException;

  @override
  String toString() => cancelled ? 'Cancelled' : 'Only ${tracks.length} of $total tracks could be made: $cause';
}

/// Turns a project's marked parts into finished files.
///
/// Every file is written under a staging name only this export uses, and is
/// renamed to its real name only once it's complete. A failed or cancelled
/// export removes its own staging files and nothing else, so it can never
/// touch an earlier or later export, even if ffmpeg stops long after being
/// given up on. Real names are claimed one export at a time, each by
/// creating the file, so two exports finishing together never get the same
/// name.
class Exporter {
  Exporter({
    required this.onStatus,
    required this.onProgress,
    CancelHandle? cancel,
    this.downloader,
    this.titleCard = renderTitleCard,
    bool? intoProject,
  })  : cancel = cancel ?? CancelHandle(),
        intoProject = intoProject ?? !isDesktop;

  final void Function(String status) onStatus;

  /// Overall progress 0..1.
  final void Function(double fraction) onProgress;
  final CancelHandle cancel;

  /// Fetches footage that isn't on disk. A new one by default.
  final YouTubeDownloader? downloader;

  /// Draws the picture of a still-image video that has none of its own.
  final Future<File> Function({
    required String title,
    String? subtitle,
    required int width,
    required int height,
    required String outputPath,
  }) titleCard;

  /// Whether finished files go into the project's own folder, as on a phone,
  /// instead of the shared Downloads folder. By platform by default.
  final bool intoProject;

  /// Unique to this export, for its staging and scratch files.
  final String _job = newId();
  var _files = 0;

  /// Staging and scratch files this export has created and still owns.
  final _owned = <String>{};

  /// Files this export published, as they were then. Undoing a half-saved
  /// export removes only those still exactly as it left them.
  final _published = <String, ({FileStat stat, String? sha256})>{};

  /// What to tell the user once it's done.
  final _notices = <String>[];

  /// Every export's naming, one at a time, across all exporters.
  static Future<void> _naming = Future.value();

  static Future<T> _oneAtATime<T>(Future<T> Function() fn) {
    final result = _naming.then((_) => fn());
    _naming = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<Directory> _outputDir(Project project) =>
      intoProject ? ProjectStore.instance.createExportsDir(project.id) : desktopExportDir();

  /// A new file name in [dir] that only this export uses.
  String _scratch(Directory dir, String kind, String ext) {
    final path = p.join(dir.path, '.$kind-$_job-${_files++}.$ext');
    _owned.add(path);
    return path;
  }

  static Future<bool> _isEmptyFile(String path) async {
    try {
      final st = await FileStat.stat(path);
      return st.type == FileSystemEntityType.file && st.size == 0;
    } catch (_) {
      return false;
    }
  }

  /// Gives [files] their real names: "Title.mp3", or "Title (2).mp3" and so
  /// on, never replacing a file that's already there. All of them or, if one
  /// fails or the export is cancelled in between, none.
  ///
  /// The names are claimed by creating them, which fails if anything (another
  /// export in this app or another copy of it, or the user) already has one,
  /// and only then are the files moved onto those empty claims.
  Future<List<String>> _publish(Project project, Directory dir, List<_Finished> files, {bool reportStatus = true}) async {
    if (reportStatus) onStatus('Finishing…');
    // First, as reading a long file takes a while.
    final digests = [for (final f in files) await _digest(f.staging)];
    cancel.throwIfCancelled();
    return _oneAtATime(() async {
      final targets = <String>[];
      var pending = false;
      try {
        for (final f in files) {
          targets.add(await _claim(dir, f.base, f.ext));
        }
        // Files inside the project count as finished by just being there.
        pending = intoProject && files.length > 1 && await _markPending(project, files, targets);
        for (final (i, f) in files.indexed) {
          if (i > 0) cancel.throwIfCancelled();
          await _moveOnto(f.staging, targets[i]);
          _published[targets[i]] = (stat: await FileStat.stat(targets[i]), sha256: digests[i]);
        }
      } catch (_) {
        final undone = await _unpublish(targets);
        if (pending && undone) await _clearPending(project);
        rethrow;
      }
      // All there, so from here on nothing can leave only some of them.
      if (pending) await _clearPending(project);
      return targets;
    });
  }

  /// Makes a new folder in [parent] for a set of files: "Title", or
  /// "Title (2)" and so on when that name is taken, so a set never mixes with
  /// an earlier one or anything else already there.
  ///
  /// Unlike a file, a folder can't be made only if it's new. If another
  /// program makes the same one at the same moment both use it, and
  /// [_publish] still never replaces a file in it.
  Future<Directory> _claimFolder(Directory parent, String base) => _oneAtATime(() async {
        for (var i = 1; i <= 1000; i++) {
          final dir = Directory(p.join(parent.path, i == 1 ? base : '$base ($i)'));
          if (await FileSystemEntity.type(dir.path, followLinks: false) != FileSystemEntityType.notFound) continue;
          await dir.create();
          return dir;
        }
        throw FileSystemException('Could not find a free name for the folder', p.join(parent.path, base));
      });

  Future<String?> _digest(String path) async {
    try {
      return await fileDigest(path);
    } catch (e) {
      debugPrint('Could not read back $path: $e');
      return null;
    }
  }

  /// Creates the first free name in [dir], empty, and returns its path.
  Future<String> _claim(Directory dir, String base, String ext) async {
    for (var i = 1; i <= 1000; i++) {
      final target = p.join(dir.path, i == 1 ? '$base.$ext' : '$base ($i).$ext');
      try {
        await File(target).create(exclusive: true);
        return target;
      } on FileSystemException {
        if (await FileSystemEntity.type(target, followLinks: false) == FileSystemEntityType.notFound) rethrow;
      }
    }
    throw FileSystemException('Could not find a free name for the export', p.join(dir.path, '$base.$ext'));
  }

  /// Moves [staging] onto this export's own empty claim, [target].
  Future<void> _moveOnto(String staging, String target) async {
    try {
      await File(staging).rename(target);
    } on FileSystemException {
      // A system that won't move a file over another, even this export's own
      // empty claim: give the claim up and move straight in. No export in
      // this app can take the name meanwhile.
      if (!await _isEmptyFile(target)) rethrow;
      await File(target).delete();
      await File(staging).rename(target);
    }
    _owned.remove(staging);
  }

  /// Notes that [targets] only count together (see ProjectStore.addPending).
  /// Carries on without if that fails: all of them are finished and about to
  /// be moved, and refusing to would lose them for certain.
  Future<bool> _markPending(Project project, List<_Finished> files, List<String> targets) async {
    try {
      await ProjectStore.instance.addPending(project.id, _job, {
        for (final (i, f) in files.indexed) p.basename(targets[i]): await File(f.staging).length(),
      });
      return true;
    } catch (e) {
      debugPrint('Could not note the files being saved: $e');
      return false;
    }
  }

  Future<void> _clearPending(Project project) async {
    try {
      await ProjectStore.instance.removePending(project.id, _job);
    } catch (e) {
      // Does no harm: it only counts while one of its files is missing.
      debugPrint('Could not clear the note of files being saved: $e');
    }
  }

  /// Records the file just published at [path], so it can be found again
  /// after a restart. The file is what matters: if this fails, the export
  /// still counts as finished.
  Future<ExportReceipt> _record(Project project, ExportKind kind, String path,
      {required double duration, int? parts, int? videoHeight, ExportSettings? settings}) async {
    final file = _published[path]!;
    final receipt = ExportReceipt(
      id: newId(),
      projectId: project.id,
      kind: kind,
      path: path,
      inProject: intoProject,
      size: file.stat.size,
      modified: file.stat.modified,
      sha256: file.sha256,
      created: DateTime.now(),
      duration: duration,
      parts: parts,
      videoHeight: videoHeight,
      settings: settings?.copy(),
    );
    try {
      await ProjectStore.instance.addReceipt(receipt);
    } catch (e) {
      debugPrint('Could not record the export $path: $e');
      // One inside the project is found without a receipt too.
      if (!intoProject) {
        _notices.add('"${p.basename(path)}" was saved, but could not be added to this project\'s previous exports.');
      }
    }
    return receipt;
  }

  String? get _notice => _notices.isEmpty ? null : _notices.join('\n');

  /// Removes what this export put at [targets], but only files still exactly
  /// as it left them, or claims still empty: never one that something else
  /// has put there since. False if one of its own is still there.
  Future<bool> _unpublish(List<String> targets) async {
    var undone = true;
    for (final path in targets) {
      final was = _published.remove(path)?.stat;
      try {
        final now = await FileStat.stat(path);
        if (now.type != FileSystemEntityType.file) continue;
        final own = was == null ? now.size == 0 : now.size == was.size && now.modified == was.modified;
        if (own) await File(path).delete();
      } catch (_) {
        undone = false;
      }
    }
    return undone;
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

  /// Exports [project] as it is now, or as it was in [snapshot], a copy of it
  /// taken earlier. Either way it's read only once: the editor stays open
  /// underneath and can still change the project, such as when the player
  /// finds the recording's real length. [project] itself is only used for the
  /// footage saved with it, which an export may fetch or replace.
  Future<ExportResult> run(Project project, ExportSettings s, {Project? snapshot}) async {
    final from = snapshot ?? project.copy();
    try {
      if (from.keepOriginal) return await _copyOriginal(from);
      return await _run(project, from, s);
    } finally {
      await _discard(_owned);
    }
  }

  /// Renders each part of [project] into an audio file of its own, one after
  /// another, in a new folder. What joins parts together, and the picture,
  /// don't apply; everything else is done to each file separately.
  ///
  /// Each file appears under its real name as soon as it's finished. Stopping
  /// or failing after that throws [SeparateIncomplete] and keeps them.
  ///
  /// Pass that as [resume] to make only the missing files, in the same
  /// folder. [project] and [settings] have to be what it was started with, or
  /// it fails with [BatchChanged] as the cause. Finished files that have been
  /// moved, edited or replaced since are made again next to whatever is there
  /// now. However it fails, the finished files are never lost sight of: as
  /// long as there are any, the failure is a [SeparateIncomplete] with them.
  Future<SeparateResult> runSeparate(Project project, ExportSettings settings, {SeparateIncomplete? resume}) async {
    try {
      return await _runSeparate(Project.fromJson(project.toJson()), settings.copy(), resume);
    } on SeparateIncomplete {
      rethrow;
    } catch (e) {
      if (resume == null) rethrow;
      final kept = await _intact(resume.tracks);
      if (kept.isEmpty) rethrow;
      throw SeparateIncomplete(batch: resume.batch, folder: resume.folder, tracks: kept, cause: e);
    } finally {
      await _discard(_owned);
    }
  }

  static Future<List<ExportedTrack>> _intact(List<ExportedTrack> tracks) async => [
        for (final t in tracks)
          if (await t.intact) t,
      ];

  Future<SeparateResult> _runSeparate(Project project, ExportSettings settings, SeparateIncomplete? resume) async {
    final clock = Stopwatch()..start();
    await _checkParts(project);
    final batch = await SeparateBatch.of(project, settings);
    resume?.batch.checkSame(batch);
    final s = batch.settings;
    final outDir = await _outputDir(project);
    final workDir = await ProjectStore.instance.createDir(project.id);

    final done = await _intact(resume?.tracks ?? const []);
    final finished = done.map((t) => t.number).toSet();
    final left = batch.tracks.where((t) => !finished.contains(t.number)).toList();
    final total = left.fold(0.0, (sum, t) => sum + t.duration);
    var folder = done.isEmpty ? null : Directory(resume!.folder);
    try {
      ReverbRig? reverb;
      if (s.masjidReverb) {
        onStatus('Getting the reverb ready…');
        reverb = await MasjidReverb.instance.rig(cancel: cancel);
      }
      var before = 0.0;
      for (final t in left) {
        cancel.throwIfCancelled();
        onStatus('Part ${t.number} of ${batch.tracks.length}${t.label.isEmpty ? '' : ' · ${t.label}'}');
        // Next to the folder, not in it: the folder only ever holds finished
        // files, and is only made once there is one.
        final staging = _scratch(outDir, 'staging', s.format.extension);
        await _renderAudio(project, [t.segment], s, staging, workDir, total: t.duration, reverb: reverb,
            onProgress: (sec) => onProgress(((before + sec.clamp(0, t.duration)) / total).clamp(0, 1)));
        final digest = await sha256.bind(File(staging).openRead().map((chunk) {
          cancel.throwIfCancelled();
          return chunk;
        })).single;
        folder ??= await _claimFolder(outDir, batch.folderName);
        final path = (await _publish(
          project,
          folder,
          [(staging: staging, base: t.baseName, ext: s.format.extension)],
          reportStatus: false,
        ))
            .single;
        final made = _published[path]!;
        done.add(ExportedTrack(
          number: t.number,
          path: path,
          duration: t.duration,
          size: made.stat.size,
          modified: made.stat.modified,
          digest: digest,
        ));
        before += t.duration;
        onProgress((before / total).clamp(0, 1));
      }
    } catch (e) {
      if (done.isEmpty) {
        try {
          // Only goes if it's empty.
          await folder?.delete();
        } catch (_) {}
        rethrow;
      }
      throw SeparateIncomplete(batch: batch, folder: folder!.path, tracks: _inOrder(done), cause: e);
    }
    onProgress(1);
    onStatus('Done');
    return SeparateResult(batch: batch, folder: folder!.path, tracks: _inOrder(done), took: clock.elapsed);
  }

  static List<ExportedTrack> _inOrder(List<ExportedTrack> tracks) =>
      List.unmodifiable([...tracks]..sort((a, b) => a.number.compareTo(b.number)));

  /// Throws, in words for the user, if [project]'s parts can't be rendered.
  Future<void> _checkParts(Project project, {int? fps}) async {
    final problems = validateSegments(project.segments, project.duration, fps: fps);
    if (problems.isNotEmpty) throw FfmpegException(problems.join('\n'));
    if (!await File(project.audioPath).exists()) {
      throw FfmpegException('The recording for this project is no longer there. Open the file again.');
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
    final staged = <_Finished>[];
    var copied = 0;
    var lastReport = DateTime.fromMillisecondsSinceEpoch(0);
    onStatus('Saving unchanged recording…');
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
      staged.add((staging: staging, base: base, ext: ext));
    }
    cancel.throwIfCancelled();
    // Only now that every copy is complete: a half-saved pair is no use.
    final published = await _publish(project, outDir, staged);
    final files = [
      for (final path in published) await _record(project, ExportKind.original, path, duration: project.duration),
    ];
    onStatus('Done');
    onProgress(1);
    return ExportResult(audioPath: published.first,
        videoPath: project.videoPath == null ? null : published.last, files: files,
        duration: project.duration, took: clock.elapsed, notice: _notice);
  }

  /// Cuts and joins the sound into [output], [total] seconds long. A late cut
  /// is read from a seek point where that's exact; when that turns out not to
  /// work for this file, it's read from the start like any other.
  Future<void> _renderAudio(Project project, List<Segment> segs, ExportSettings s, String output, Directory workDir,
      {required double total, ReverbRig? reverb, int? fps, void Function(double)? onProgress}) async {
    Future<void> render({required bool seek}) => _ffmpeg(
          buildAudioArgs(input: project.audioPath, segments: segs, settings: s, output: output,
              reverb: reverb, fps: fps, seekEachPart: seek ? null : false),
          output,
          workDir,
          onProgress: onProgress,
        );
    if (!seeksToLateCut(project.audioPath, segs, fps: fps)) {
      // Other cuts choose for themselves: parts out of order are read apart.
      return render(seek: true);
    }
    var exact = false;
    try {
      exact = (await FfmpegRunner.instance.probe(project.audioPath)).seeksExactly;
    } catch (_) {}
    cancel.throwIfCancelled();
    if (exact) {
      try {
        await render(seek: true);
        // A damaged file can seek to the wrong place, and find less there.
        if ((await FfmpegRunner.instance.probe(output)).duration >= total - 0.1) return;
      } on FfmpegException catch (_) {}
      cancel.throwIfCancelled();
      await _discard([output]);
    }
    await render(seek: false);
  }

  /// Height of the footage on disk, read once and then remembered.
  Future<int?> _footageHeight(Project project) async {
    final known = project.videoHeight;
    if (known != null) return known;
    try {
      final h = (await FfmpegRunner.instance.probe(project.videoPath!)).videoHeight;
      if (h != null) {
        project.videoHeight = h;
        await ProjectStore.instance.save(project);
      }
      return h;
    } catch (_) {
      return null;
    }
  }

  /// Whether a sharper copy of the footage is worth fetching for [s]: the
  /// copy on disk came from YouTube, is lower than asked for now, and YouTube
  /// hasn't already been asked for this quality.
  Future<bool> _wantsSharper(Project project, Project from, ExportSettings s) async {
    final path = project.videoPath;
    final url = from.sourceUrl;
    if (path == null || url == null || YouTubeDownloader.parseId(url) == null) return false;
    if (path == from.audioPath || !await File(path).exists()) return false;
    if ((project.videoRequestedHeight ?? 0) >= s.videoHeight) return false;
    final have = await _footageHeight(project);
    return have != null && have < s.videoHeight;
  }

  /// The footage for [project]: downloaded again if it was removed, or, with
  /// [sharper], a sharper copy fetched first if YouTube has one.
  Future<String?> _footage(Project project, Project from, ExportSettings s, Directory workDir, void Function(double) progress,
      {required bool sharper}) async {
    final existing = project.videoPath;
    final present = existing != null && await File(existing).exists();
    if (present && !sharper) return existing;
    final id = from.sourceUrl == null ? null : YouTubeDownloader.parseId(from.sourceUrl!);
    if (id == null) {
      throw FfmpegException(existing == null
          ? 'This project has no video to use. Choose "Still image" instead.'
          : 'The video file for this project is no longer there. Choose "Still image" instead.');
    }
    if (present) {
      await _fetchSharper(project, id, s, workDir, progress);
      return project.videoPath;
    }
    onStatus('Downloading video…');
    final path = await (downloader ?? YouTubeDownloader()).downloadVideo(id, workDir,
        maxHeight: s.videoHeight, onProgress: progress, cancel: cancel);
    project
      ..videoPath = path
      ..videoHeight = null
      ..videoRequestedHeight = s.videoHeight;
    await ProjectStore.instance.save(project);
    return path;
  }

  /// Downloads the footage again at [s]'s quality into a folder of its own
  /// and switches to it only if it really is sharper. Until then the copy
  /// already there is untouched, and it stays in use if anything goes wrong.
  Future<void> _fetchSharper(Project project, String id, ExportSettings s, Directory workDir,
      void Function(double) progress) async {
    final old = project.videoPath!;
    final have = project.videoHeight;
    final folder = Directory(p.join(workDir.path, '.sharper-$_job'));
    onStatus('Downloading a sharper copy of the video…');
    try {
      final path = await (downloader ?? YouTubeDownloader()).downloadVideo(id, folder,
          maxHeight: s.videoHeight, onProgress: progress, cancel: cancel);
      final got = (await FfmpegRunner.instance.probe(path)).videoHeight;
      if (got != null && have != null && got > have) {
        final target = p.join(workDir.path, 'video-${got}p-$_job${p.extension(path)}');
        await File(path).rename(target);
        project
          ..videoPath = target
          ..videoHeight = got
          ..videoRequestedHeight = s.videoHeight;
        await ProjectStore.instance.save(project);
        // No longer used. If the player still has it open (Windows won't
        // delete it then) it goes with the project.
        if (old != project.audioPath && ProjectStore.instance.ownsFile(project, old)) {
          try {
            await File(old).delete();
          } catch (_) {}
        }
      } else {
        // YouTube has nothing sharper: don't ask again for this quality.
        project.videoRequestedHeight = s.videoHeight;
        await ProjectStore.instance.save(project);
      }
    } on CancelledException {
      rethrow;
    } catch (e) {
      _notices.add('A sharper copy of the video could not be downloaded, so the one already saved was used '
          '(${'$e'.split('\n').first}).');
    } finally {
      try {
        if (await folder.exists()) await folder.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// The finished video must really have a picture and sound, and a picture
  /// as long as the sound: ffmpeg can succeed and still write less.
  Future<MediaInfo> _checkVideo(String path, double expected, {required bool stillImage}) async {
    final info = await FfmpegRunner.instance.probe(path);
    if (!info.hasVideo) throw FfmpegException('The video came out with no picture.');
    if (!info.hasAudio) throw FfmpegException('The video came out with no sound.');
    final picture = info.videoDuration ?? info.duration;
    final tolerance = stillImage ? 0.75 : 0.25;
    if (expected > 0 && picture + tolerance < expected) {
      throw FfmpegException('The video came out shorter than the sound '
          '(${picture.toStringAsFixed(1)} of ${expected.toStringAsFixed(1)} seconds).');
    }
    return info;
  }

  /// The picture of a footage export into [output], under [audio]: in one
  /// run, or for many parts in batches joined afterwards (see [planFootage]).
  Future<void> _footageVideo(String video, String audio, List<Segment> segs, ExportSettings s, String output,
      Directory workDir, {required bool copyAudio, required double total, required void Function(double) progress}) async {
    final batches = planFootage(segs, s);
    if (batches.length == 1) {
      await _ffmpeg(
        buildOriginalVideoArgs(audioInput: audio, videoInput: video, segments: segs, settings: s, output: output,
            copyAudio: copyAudio),
        output,
        workDir,
        onProgress: (sec) => progress(total > 0 ? sec / total : 0),
      );
      return;
    }
    final files = <String>[];
    for (final b in batches) {
      cancel.throwIfCancelled();
      final file = _scratch(workDir, 'picture', 'mp4');
      await _ffmpeg(buildFootageBatchArgs(videoInput: video, batch: b, settings: s, output: file), file, workDir,
          onProgress: (sec) => progress(total > 0 ? (b.start + sec) / total : 0));
      files.add(file);
    }
    final list = _scratch(workDir, 'pictures', 'txt');
    await File(list).writeAsString(footageBatchList(files, batches), flush: true);
    await _ffmpeg(
      buildFootageJoinArgs(batchList: list, audioInput: audio, settings: s, output: output, copyAudio: copyAudio),
      output,
      workDir,
    );
    await _discard([...files, list]);
  }

  /// The picture of a still-image video, drawn at its exact size by the code
  /// the export screen's preview uses: the chosen cover, or a title card.
  Future<String> _stillFrame(Project from, ExportSettings s, Directory workDir) async {
    final (:width, :height) = stillFrameSize(s.videoHeight, s.orientation);
    final cover = s.imagePath;
    if (cover != null && File(cover).existsSync()) {
      final output = _scratch(workDir, 'title', 'png');
      try {
        await renderCover(image: cover, width: width, height: height, outputPath: output);
        return output;
      } catch (_) {
        // A picture Flutter can't read may still be one ffmpeg can, and it
        // fits it into the frame the same way. If not, its error is reported.
        return cover;
      }
    }
    final output = _scratch(workDir, 'title', 'png');
    await titleCard(
      title: from.title,
      subtitle: titleCardSubtitle(from, s),
      width: width,
      height: height,
      outputPath: output,
    );
    return output;
  }

  Future<ExportResult> _run(Project project, Project from, ExportSettings settings) async {
    final clock = Stopwatch()..start();
    final footage = settings.video == VideoMode.original;
    // Footage needs picture and sound cut on the same frame grid, and the
    // parts are checked as they will really be cut.
    final fps = footage ? videoFrameRate : null;
    await _checkParts(from, fps: fps);

    final segs = exportSegments(from.segments, from.duration, fps: fps);
    final s = footage ? alignSettingsToFrames(settings) : settings;
    final total = stitchedDuration(segs, s, fps: fps);
    final outDir = await _outputDir(from);
    final base = exportBaseName(from, s);
    final workDir = await ProjectStore.instance.createDir(from.id);
    Future<String> publish(String staging, String ext) async =>
        (await _publish(from, outDir, [(staging: staging, base: base, ext: ext)])).single;

    // With a video, sound that would otherwise be encoded twice (MP3 or Opus,
    // then AAC for the video) is rendered once to a lossless master and both
    // are encoded from it. M4A goes into the video as it is; WAV and FLAC are
    // lossless already.
    final withVideo = s.video != VideoMode.none;
    final master = withVideo && s.format.lossy && s.format != AudioFormat.m4a;
    final sharper = footage && await _wantsSharper(project, from, s);
    final needsDownload = footage && (sharper || project.videoPath == null || !File(project.videoPath!).existsSync());

    // Weights of each step in the overall bar.
    final wDownload = needsDownload ? 0.2 : 0.0;
    const wAudio = 1.0;
    final wEncode = master ? 0.15 : 0.0;
    final wVideo = withVideo ? 1.5 : 0.0;
    final sum = wDownload + wAudio + wEncode + wVideo;
    var done = 0.0;
    void step(double weight, double fraction) =>
        onProgress(((done + weight * fraction.clamp(0, 1)) / sum).clamp(0, 1));

    // 1. Fetch the picture if footage is wanted but there's none on disk, or
    // only a copy at a lower quality than asked for.
    String? videoSource;
    if (footage) {
      videoSource = await _footage(project, from, s, workDir, (f) => step(wDownload, f), sharper: sharper);
      done += wDownload;
    }

    ReverbRig? reverb;
    if (s.masjidReverb) {
      onStatus('Getting the reverb ready…');
      reverb = await MasjidReverb.instance.rig(cancel: cancel);
      cancel.throwIfCancelled();
    }

    // 2. The sound, rendered once.
    onStatus(from.reverbOnly
        ? 'Adding reverb…'
        : s.masjidReverb
            ? 'Cutting, joining and adding reverb…'
            : 'Cutting and joining audio…');
    final rendered = master
        ? _scratch(workDir, 'master', 'flac')
        : _scratch(outDir, 'staging', s.format.extension);
    final renderSettings = master ? (s.copy()..format = AudioFormat.flac) : s;
    await _renderAudio(from, segs, renderSettings, rendered, workDir,
        total: total, reverb: reverb, fps: fps, onProgress: (sec) => step(wAudio, total > 0 ? sec / total : 0));
    done += wAudio;

    String audioOut;
    if (master) {
      onStatus('Saving ${s.format.label}…');
      final staging = _scratch(outDir, 'staging', s.format.extension);
      await _ffmpeg(buildEncodeAudioArgs(input: rendered, settings: s, output: staging), staging, workDir,
          onProgress: (sec) => step(wEncode, total > 0 ? sec / total : 0));
      done += wEncode;
      audioOut = await publish(staging, s.format.extension);
    } else {
      audioOut = await publish(rendered, s.format.extension);
    }
    final parts = from.reverbOnly ? null : segs.length;
    // Straight away: the audio is kept whatever becomes of the video.
    final audio = await _record(from, ExportKind.audio, audioOut, duration: total, parts: parts, settings: s);
    // The video is made from the master if there is one, else the saved file.
    final videoAudio = master ? rendered : audioOut;
    final copyAudio = p.extension(videoAudio).toLowerCase() == '.m4a';

    // 3. Optional video.
    ExportReceipt? videoFile;
    int? videoHeight;
    if (withVideo) {
      try {
        final staging = _scratch(outDir, 'staging', 'mp4');
        if (s.video == VideoMode.stillImage) {
          onStatus('Making video…');
          final image = await _stillFrame(from, s, workDir);
          await _ffmpeg(
            buildStillImageArgs(image: image, audio: videoAudio, durationSeconds: total, settings: s,
                output: staging, copyAudio: copyAudio),
            staging,
            workDir,
            onProgress: (sec) => step(wVideo, total > 0 ? sec / total : 0),
          );
        } else {
          onStatus(from.reverbOnly ? 'Adding the sound to the video…' : 'Cutting and joining video…');
          await _footageVideo(videoSource!, videoAudio, segs, s, staging, workDir,
              copyAudio: copyAudio, total: total, progress: (f) => step(wVideo, f));
        }
        final info = await _checkVideo(staging, total, stillImage: s.video == VideoMode.stillImage);
        videoHeight = info.videoHeight;
        if (footage && videoHeight != null && videoHeight < s.videoHeight) {
          _notices.add('The video is ${videoHeight}p: the source has nothing sharper.');
        }
        final videoOut = await publish(staging, 'mp4');
        videoFile = await _record(from, ExportKind.video, videoOut,
            duration: total, parts: parts, videoHeight: videoHeight, settings: s);
      } catch (e) {
        // The audio is finished and saved: keep it, and say what happened.
        throw ExportIncomplete(audio: audio, cause: e);
      }
      done += wVideo;
    }

    onProgress(1);
    onStatus('Done');
    return ExportResult(audioPath: audioOut, videoPath: videoFile?.path, files: [audio, ?videoFile], duration: total,
        took: clock.elapsed, videoHeight: videoHeight, notice: _notice);
  }
}
