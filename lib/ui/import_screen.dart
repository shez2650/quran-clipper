import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/models.dart';
import '../platform/ffmpeg_runner.dart';
import '../platform/share_inbox.dart';
import '../platform/stay_awake.dart';
import '../services/diagnostics.dart';
import '../services/downloader.dart';
import '../services/storage.dart';
import 'choose_screen.dart';

const _mediaExtensions = [
  'mp3', 'm4a', 'aac', 'wav', 'flac', 'ogg', 'oga', 'opus', 'amr', 'wma', '3gp',
  'mp4', 'm4v', 'mov', 'mkv', 'webm', 'avi', 'wmv', 'flv', 'ts', 'mts',
];

/// Creates a project from a YouTube link or a local file, then asks what to
/// do with it.
class ImportScreen extends StatefulWidget {
  const ImportScreen({
    super.key,
    this.link,
    this.editLink = false,
    this.sharedUri,
    this.pickFile = false,
    this.downloader,
    this.working,
  });

  final String? link;
  final bool editLink;

  /// A file another Android app shared (see [ShareInbox]).
  final String? sharedUri;
  final bool pickFile;
  final YouTubeDownloader? downloader;

  /// Kept up to date with whether an import is running.
  final ValueNotifier<bool>? working;

  @override
  State<ImportScreen> createState() => _ImportScreenState();
}

class _ImportScreenState extends State<ImportScreen> {
  late final _link = TextEditingController(text: widget.link ?? '');
  late bool _withVideo = SettingsStore.instance.downloadVideoByDefault;
  bool _busy = false;
  String _status = '';
  double? _progress;
  String? _error;
  Object? _problem;
  CancelHandle? _cancel;
  Directory? _workDir;

  bool get _fileMode => widget.pickFile || widget.sharedUri != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (widget.sharedUri != null) {
        _importShared(widget.sharedUri!);
      } else if (widget.pickFile) {
        _pick();
      } else if (!widget.editLink && widget.link != null) {
        _importLink();
      }
    });
  }

  @override
  void dispose() {
    _cancel?.cancel();
    _link.dispose();
    super.dispose();
  }

  CancelHandle _start() {
    final cancel = _cancel = CancelHandle();
    widget.working?.value = true;
    setState(() {
      _busy = true;
      _error = null;
      _problem = null;
    });
    return cancel;
  }

  /// Whether this screen is the one showing: not once it has been left, even
  /// while it's still sliding away.
  bool get _showing => mounted && (ModalRoute.of(context)?.isCurrent ?? true);

  void _set({String? status, double? progress, bool clearProgress = false}) {
    if (!mounted) return;
    setState(() {
      if (status != null) _status = status;
      if (clearProgress) {
        _progress = null;
      } else if (progress != null) {
        _progress = progress;
      }
    });
  }

  Future<void> _fail(Object e) async {
    final dir = _workDir;
    _workDir = null;
    if (dir != null) {
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
    }
    widget.working?.value = false;
    if (!mounted) return;
    final cancelled = e is CancelledException || (_cancel?.cancelled ?? false);
    setState(() {
      _busy = false;
      _cancel = null;
      _error = cancelled ? null : e.toString();
      _problem = cancelled ? null : e;
    });
    if (cancelled && _showing) Navigator.pop(context);
  }

  Future<void> _done(Project project, {String? notice}) async {
    await ProjectStore.instance.save(project);
    if (_cancel?.cancelled ?? false) {
      // Cancelled while it was being saved.
      await ProjectStore.instance.delete(project);
      throw CancelledException();
    }
    widget.working?.value = false;
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    Navigator.of(context).pushReplacement(MaterialPageRoute<void>(builder: (_) => ChooseScreen(project: project)));
    if (notice != null) {
      messenger.showSnackBar(SnackBar(content: Text(notice), duration: const Duration(seconds: 8)));
    }
  }

  /// Copies [source] into [dest], [size] bytes, a piece at a time: it waits
  /// for each piece to be written (so a fast source can't fill memory), can
  /// be cancelled at any point, and always closes the file.
  Future<void> _copyInto(Stream<List<int>> source, File dest, int size, CancelHandle cancel) async {
    final sink = dest.openWrite();
    var got = 0;
    var lastReport = DateTime.fromMillisecondsSinceEpoch(0);
    try {
      await sink.addStream(source.map((chunk) {
        cancel.throwIfCancelled();
        got += chunk.length;
        final now = DateTime.now();
        if (size > 0 && now.difference(lastReport) >= const Duration(milliseconds: 100)) {
          lastReport = now;
          _set(progress: got / size);
        }
        return chunk;
      }));
      await sink.flush();
    } finally {
      try {
        await sink.close();
      } catch (_) {}
    }
    cancel.throwIfCancelled();
    if (size > 0 && await dest.length() != size) {
      throw FileSystemException('The copy is incomplete. Check there is enough free space.', dest.path);
    }
  }

  /// A file the picker copied into the app's own cache can simply be moved.
  /// Anything else (the user's own file) is never moved.
  Future<bool> _moveFromPickerCache(String from, String to) async {
    try {
      final cache = await getTemporaryDirectory();
      if (!p.isWithin(cache.path, from)) return false;
      await File(from).rename(to);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _clearPickerCache() async {
    if (!Platform.isAndroid) return;
    try {
      await FilePicker.clearTemporaryFiles();
    } catch (_) {}
  }

  Future<void> _pick() async {
    final file = await FilePicker.pickFile(
      dialogTitle: 'Choose a video or recording',
      type: Platform.isAndroid ? FileType.any : FileType.custom,
      allowedExtensions: Platform.isAndroid ? null : _mediaExtensions,
    );
    if (!mounted) return _clearPickerCache();
    if (file == null) {
      // Back to a shared file's error, or out of an empty screen.
      if (_showing && widget.sharedUri == null) Navigator.pop(context);
      return;
    }
    final path = file.path;
    if (path != null && isDesktop) {
      await _importFile(path, file.name);
    } else {
      await _importPlatformFile(file);
    }
  }

  /// Android hands back a content URI (or a copy in the picker's cache):
  /// bring it into the project folder.
  Future<void> _importPlatformFile(PlatformFile file) async {
    final cancel = _start();
    try {
      await StayAwake.during('Copying ${file.name}…', () async {
        final id = newId();
        _workDir = await ProjectStore.instance.createDir(id);
        final ext = p.extension(file.name).isEmpty ? '.media' : p.extension(file.name);
        final dest = File(p.join(_workDir!.path, 'source$ext'));
        _set(status: 'Copying file…', progress: 0);
        final cached = file.path;
        if (cached == null || !await _moveFromPickerCache(cached, dest.path)) {
          await _copyInto(file.xFile.openRead(), dest, await file.xFile.length(), cancel);
        }
        await _finishFile(id, dest.path, file.name, cancel: cancel);
      });
    } catch (e) {
      await _fail(e);
    } finally {
      await _clearPickerCache();
    }
  }

  /// Uses a file on this computer where it is.
  Future<void> _importFile(String path, String name) async {
    final cancel = _start();
    try {
      await _finishFile(newId(), path, name, cancel: cancel);
    } catch (e) {
      await _fail(e);
    }
  }

  /// Brings in a file another Android app shared. It's copied once, and only
  /// moved into a project once it's known to be usable.
  Future<void> _importShared(String uri) async {
    final cancel = _start();
    File? copy;
    try {
      await StayAwake.during('Copying shared file…', () async {
        _set(status: 'Copying file…', clearProgress: true);
        final shared = await ShareInbox.instance.copy(uri, cancel: cancel, onProgress: (name, copied, size) {
          if (cancel.cancelled) return;
          final label = name == null ? 'Copying file…' : 'Copying file…\n$name';
          if (size == null) {
            _set(status: '$label\n${(copied / 1e6).toStringAsFixed(1)} MB', clearProgress: true);
          } else {
            _set(status: label, progress: (copied / size).clamp(0.0, 1.0));
          }
        });
        copy = shared.file;
        final name = p.basename((shared.name ?? '').trim());
        // The sender's name is only a label. Of it, just a known extension is
        // used for the file.
        final ext = p.extension(name).toLowerCase();
        final known = ext.isNotEmpty && _mediaExtensions.contains(ext.substring(1));
        await _finishFile(newId(), shared.file.path, name.isEmpty ? 'Shared recording' : name,
            cancel: cancel, moveInAs: 'source${known ? ext : '.media'}');
      });
    } catch (e) {
      try {
        if (copy != null && await copy!.exists()) await copy!.delete();
      } catch (_) {}
      await _fail(e);
    }
  }

  /// Makes a project of the file at [path], which is moved into the project's
  /// own folder first when it's to be called [moveInAs] there.
  Future<void> _finishFile(String id, String path, String name, {CancelHandle? cancel, String? moveInAs}) async {
    _set(status: 'Reading file…', clearProgress: true);
    final info = await FfmpegRunner.instance.probe(path);
    cancel?.throwIfCancelled();
    if (!info.hasAudio) throw Exception('This file has no sound in it.');
    var media = path;
    if (moveInAs != null) {
      _workDir = await ProjectStore.instance.createDir(id);
      media = p.join(_workDir!.path, moveInAs);
      await File(path).rename(media);
      cancel?.throwIfCancelled();
    }
    await _done(Project(
      id: id,
      title: p.basenameWithoutExtension(name),
      audioPath: media,
      videoPath: info.hasVideo ? media : null,
      duration: info.duration,
    ));
  }

  Future<void> _importLink() async {
    if (_busy) return;
    final id = YouTubeDownloader.parseId(_link.text);
    if (id == null) {
      setState(() => _error = "That doesn't look like a YouTube link.");
      return;
    }
    SettingsStore.instance.downloadVideoByDefault = _withVideo;
    final cancel = _start();
    try {
      await StayAwake.during('Downloading from YouTube…', () => _downloadLink(id, cancel));
    } catch (e) {
      await _fail(e);
    }
  }

  Future<void> _downloadLink(String id, CancelHandle cancel) async {
    final dl = widget.downloader ?? YouTubeDownloader();
    final formats = _withVideo ? VideoFormats() : null;
    _set(status: 'Finding audio…', clearProgress: true);
    var meta = VideoMeta(id: id, title: 'YouTube $id', author: '');
    var finding = true;
    // Start extraction immediately. A late preview must never overwrite
    // yt-dlp's metadata, a retry, or the status of the next step.
    unawaited(dl.previewTitle(id).then((title) {
      if (!finding || cancel.cancelled || _cancel != cancel || title == null || title.isEmpty) return;
      meta = VideoMeta(id: id, title: title, author: '');
      _set(status: 'Finding audio…\n$title');
    }));
    final projectId = newId();
    _workDir = await ProjectStore.instance.createDir(projectId);
    final audio = await dl.downloadAudio(id, _workDir!, formats: formats, cancel: cancel, onMetadata: (details) {
      finding = false;
      meta = details;
      _set(status: 'Downloading audio…\n${meta.title}', progress: 0);
    }, onProgress: (fraction) {
      if (finding) _set(status: 'Downloading audio…\n${meta.title}');
      finding = false;
      _set(progress: fraction);
    });
    finding = false;
    cancel.throwIfCancelled();

    // Check the audio before spending time on the optional video.
    _set(status: 'Reading audio…', clearProgress: true);
    final info = await FfmpegRunner.instance.probe(audio);
    if (cancel.cancelled || !mounted) throw CancelledException();
    if (!info.hasAudio) throw DownloadException('The downloaded file has no playable audio.');

    String? video;
    String? notice;
    final videoHeight = SettingsStore.instance.exportDefaults.videoHeight;
    if (_withVideo) {
      _set(status: 'Downloading video…\n${meta.title}', progress: 0);
      try {
        video = await dl.downloadVideo(id, _workDir!,
            maxHeight: videoHeight, onProgress: (f) => _set(progress: f), cancel: cancel, formats: formats);
      } on CancelledException {
        rethrow;
      } catch (e) {
        // The audio is all that's needed to start: keep it.
        notice = 'The audio was imported, but the video could not be downloaded'
            '${e is DownloadException ? ': ${e.message.split('\n').first}' : '.'} '
            'It can be fetched again when exporting with the original footage.';
      }
      if (cancel.cancelled || !mounted) throw CancelledException();
    }

    await _done(notice: notice, Project(
      id: projectId,
      title: meta.title,
      audioPath: audio,
      videoPath: video,
      videoRequestedHeight: video == null ? null : videoHeight,
      sourceUrl: 'https://www.youtube.com/watch?v=$id',
      duration: info.duration > 0 ? info.duration : (meta.duration?.inMilliseconds ?? 0) / 1000,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return PopScope(
      // Leaving stops the import at once, not when the screen has slid away.
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _cancel?.cancel();
      },
      child: Scaffold(
        appBar: AppBar(title: Text(_fileMode ? 'Open file' : 'YouTube link')),
        body: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: _busy ? _working(t) : (_fileMode ? _fileRetry(t) : _linkForm(t)),
            ),
          ),
        ),
      ),
    );
  }

  Widget _working(ThemeData t) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(_status, textAlign: TextAlign.center, style: t.textTheme.titleMedium),
          const SizedBox(height: 20),
          LinearProgressIndicator(value: _progress, minHeight: 6, borderRadius: BorderRadius.circular(3)),
          if (_progress != null) ...[
            const SizedBox(height: 8),
            Text('${(_progress! * 100).toStringAsFixed(0)}%', style: t.textTheme.bodySmall),
          ],
          const SizedBox(height: 24),
          if (_cancel != null) TextButton(onPressed: () => _cancel?.cancel(), child: const Text('Cancel')),
        ],
      );

  Widget _fileRetry(ThemeData t) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_error != null) _ErrorBox(_error!, problem: _problem),
          const SizedBox(height: 16),
          if (widget.sharedUri != null) ...[
            FilledButton.icon(
              onPressed: () => _importShared(widget.sharedUri!),
              icon: const Icon(Icons.refresh),
              label: const Text('Try again'),
            ),
            const SizedBox(height: 8),
          ],
          FilledButton.icon(onPressed: _pick, icon: const Icon(Icons.folder_open), label: const Text('Choose a file')),
        ],
      );

  Widget _linkForm(ThemeData t) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('Copy a YouTube video URL from your browser, then paste it here. No browser extension is needed.'),
          const SizedBox(height: 16),
          TextField(
            controller: _link,
            autofocus: _link.text.isEmpty,
            keyboardType: TextInputType.url,
            decoration: InputDecoration(
              labelText: 'YouTube link',
              hintText: 'https://youtu.be/…',
              prefixIcon: const Icon(Icons.link),
              suffixIcon: IconButton(
                tooltip: 'Paste',
                icon: const Icon(Icons.content_paste),
                onPressed: () async {
                  final d = await Clipboard.getData(Clipboard.kTextPlain);
                  if (mounted && d?.text != null) _link.text = d!.text!.trim();
                },
              ),
            ),
            onSubmitted: (_) => _importLink(),
          ),
          const SizedBox(height: 12),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: _withVideo,
            onChanged: (v) => setState(() => _withVideo = v),
            title: const Text('Also download the video'),
            subtitle: const Text('Only needed to watch while marking or to export the original footage. '
                'It can be fetched later when exporting.'),
          ),
          if (_error != null) ...[const SizedBox(height: 8), _ErrorBox(_error!, problem: _problem)],
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: _importLink,
            icon: const Icon(Icons.download),
            label: const Text('Import'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          ),
        ],
      );
}

class _ErrorBox extends StatelessWidget {
  const _ErrorBox(this.message, {this.problem});
  final String message;

  /// The failure itself, for "Copy diagnostics".
  final Object? problem;

  Future<void> _copyDiagnostics(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final report = await diagnosticsReport(error: problem ?? message, context: 'importing');
    await Clipboard.setData(ClipboardData(text: report));
    messenger.showSnackBar(const SnackBar(content: Text('Diagnostics copied. They contain no sign-in details.')));
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: c.errorContainer, borderRadius: BorderRadius.circular(12)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectableText(message, style: TextStyle(color: c.onErrorContainer)),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: () => _copyDiagnostics(context),
              icon: const Icon(Icons.copy, size: 16),
              label: const Text('Copy diagnostics'),
            ),
          ),
        ],
      ),
    );
  }
}
