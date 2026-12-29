import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/description.dart';
import '../core/export_receipt.dart';
import '../core/join_excerpt.dart';
import '../core/mime.dart';
import '../core/models.dart';
import '../core/render.dart';
import '../core/time_format.dart';
import '../platform/ffmpeg_runner.dart';
import '../platform/file_save.dart';
import '../platform/stay_awake.dart';
import '../services/export_history.dart';
import '../services/exporter.dart';
import '../services/storage.dart';
import '../services/tracks.dart';
import 'adaptive_segments.dart';
import 'export_results.dart';
import 'join_preview.dart';
import 'mark_screen.dart';
import 'preview_player.dart';
import 'preview_turn.dart';
import 'reverb_preview.dart';
import 'stall_hint.dart';
import 'still_preview.dart';
import 'upload_sheet.dart';

class ExportScreen extends StatefulWidget {
  const ExportScreen({super.key, required this.project, this.joinRender, this.joinPlayer});
  final Project project;

  /// Stand-ins for tests: see [JoinPreview].
  @visibleForTesting
  final JoinRenderer? joinRender;
  @visibleForTesting
  final PreviewPlayer Function()? joinPlayer;

  @override
  State<ExportScreen> createState() => _ExportScreenState();
}

class _ExportScreenState extends State<ExportScreen> {
  Project get project => widget.project;
  late ExportSettings s = SettingsStore.instance.exportDefaults;

  bool _running = false;
  final _progress = ValueNotifier(('', 0.0));
  // The marking screen is closed to edits while this route is open.
  final _plans = <bool, List<Track>>{};
  CancelHandle? _cancel;
  final _scroll = ScrollController();
  final _previewTurn = PreviewTurn();
  ExportResult? _result;
  String? _error;
  bool _cancelled = false;

  /// Finished audio from an export whose video then failed or was cancelled.
  ExportReceipt? _partialAudio;

  /// The YouTube description of the finished export in [_result]. Written
  /// from the parts and settings it was made with, so that changing either
  /// afterwards can't make it describe a different video.
  String _description = '';

  /// Goes up with every picture chosen: the same path may be a new picture.
  int _coverRevision = 0;

  /// Each part goes into an audio file of its own instead of all into one.
  /// Every export starts out joined: this is never saved as a default.
  bool _separate = false;

  /// A finished set of separate files, or one that stopped part-way.
  SeparateResult? _tracks;
  SeparateIncomplete? _someTracks;
  Timer? _stallTimer;
  bool _stalled = false;

  /// The whole file going straight through the reverb, with no cutting.
  bool get _keepOriginal => project.keepOriginal;
  bool get _reverbOnly => !_keepOriginal && project.reverbOnly;

  /// The picture the next export will have: separate files never have one.
  VideoMode get _video => _separate ? VideoMode.none : s.video;

  @override
  void initState() {
    super.initState();
    if (_reverbOnly) s = s.forWholeFile();
    if (s.video == VideoMode.original && !project.canUseFootage) s.video = VideoMode.stillImage;
    if (s.imagePath != null && !File(s.imagePath!).existsSync()) s.imagePath = null;
    _fitBitrate();
  }

  /// Keeps the chosen bitrate one the format offers (Opus stops at 256 kbps).
  void _fitBitrate() {
    final choices = bitrateChoices(s.format);
    if (!choices.contains(s.bitrateKbps)) {
      s.bitrateKbps = choices.lastWhere((b) => b <= s.bitrateKbps, orElse: () => choices.last);
    }
  }

  /// Crossfades and fades go up to 3 seconds; only gaps can be longer.
  void _setJoin(JoinMode join) {
    s.join = join;
    if (join != JoinMode.gap) s.joinSeconds = min(s.joinSeconds, 3.0);
  }

  @override
  void dispose() {
    _cancel?.cancel();
    _stallTimer?.cancel();
    _scroll.dispose();
    _previewTurn.dispose();
    _progress.dispose();
    super.dispose();
  }

  Future<void> _run({bool thenUpload = false}) {
    final settings = s.copy();
    if (thenUpload && settings.video == VideoMode.none) settings.video = VideoMode.stillImage;
    // One copy for both, so the description is of what's really rendered even
    // if the project changes meanwhile.
    final snapshot = project.copy();
    final description = uploadDescription(snapshot, settings);
    return _export(settings, (e) => e.run(project, settings, snapshot: snapshot), (r) {
      setState(() {
        _result = r;
        _description = description;
      });
      if (thenUpload && r.videoPath != null) _upload(r.videoPath!);
    });
  }

  /// Exports each part on its own. With [resume], makes only the files that
  /// one didn't get to, with the settings it had.
  Future<void> _runSeparate({SeparateIncomplete? resume}) {
    final settings = resume?.batch.settings ?? s.copy();
    return _export(settings, (e) => e.runSeparate(project, settings, resume: resume), (r) => setState(() => _tracks = r));
  }

  /// Runs one export with everything around it: progress, cancelling, what to
  /// show if it stops, and [done] when it finishes with the screen still open.
  Future<void> _export<T>(ExportSettings settings, Future<T> Function(Exporter exporter) work, void Function(T result) done) async {
    final cancel = _cancel = CancelHandle();
    setState(() {
      _running = true;
      _error = null;
      _result = null;
      _description = '';
      _cancelled = false;
      _partialAudio = null;
      _tracks = null;
      _someTracks = null;
      _progress.value = ('', 0.0);
      _stalled = false;
    });
    _stallTimer?.cancel();
    _stallTimer = Timer(stallHintAfter, () {
      if (mounted && _running && _progress.value.$2 == 0) setState(() => _stalled = true);
    });
    // The progress card sits at the top, so bring it into view.
    _scroll.animateTo(0, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
    try {
      final r = await StayAwake.during(
        'Exporting ${project.title}…',
        () => work(Exporter(
          cancel: cancel,
          onStatus: (v) {
            if (mounted) _progress.value = (v, _progress.value.$2);
          },
          onProgress: (v) {
            if (!mounted) return;
            _progress.value = (_progress.value.$1, v);
            if (v > 0 && _stalled) setState(() => _stalled = false);
          },
        )),
      );
      if (!mounted) return;
      done(r);
    } on SeparateIncomplete catch (e) {
      if (mounted) setState(() => _someTracks = e);
    } on ExportIncomplete catch (e) {
      // The audio was saved; only the video is missing.
      if (mounted) {
        setState(() {
          _partialAudio = e.audio;
          if (e.cancelled) {
            _cancelled = true;
          } else {
            _error = 'The audio was saved, but the video could not be made:\n${e.cause}';
          }
        });
      }
    } on CancelledException {
      if (mounted) setState(() => _cancelled = true);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      _stallTimer?.cancel();
      if (mounted) {
        setState(() {
          _running = false;
          _stalled = false;
        });
      }
    }
  }

  /// From the reverb-only screen: mark parts by hand instead.
  Future<void> _clipInstead() async {
    project.useForClipping();
    await ProjectStore.instance.save(project);
    if (!mounted) return;
    Navigator.of(context).pushReplacement(MaterialPageRoute<void>(builder: (_) => MarkScreen(project: project)));
  }

  void _saveDefaults() {
    final store = SettingsStore.instance;
    store.exportDefaults = _separate
        ? s.separateDefaultsKeeping(store.exportDefaults)
        : _reverbOnly ? s.defaultsKeeping(store.exportDefaults) : s.copy();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(_separate
            ? 'Saved as your default settings. Exports still start as one joined file.'
            : 'Saved as your default settings')));
  }

  Future<void> _pickImage() async {
    final f = await FilePicker.pickFile(type: FileType.image, dialogTitle: 'Choose a picture');
    if (f == null || !mounted) return;
    var path = f.path;
    try {
      if (path == null || Platform.isAndroid) {
        final dir = await ProjectStore.instance.createDir(project.id);
        // A new name each time, so the copy in use is never written over.
        final dest = File(p.join(dir.path, 'cover_${newId()}${p.extension(f.name)}'));
        final sink = dest.openWrite();
        try {
          await sink.addStream(f.xFile.openRead());
        } finally {
          await sink.close();
        }
        path = dest.path;
      }
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not use that picture: $e')));
      return;
    }
    if (!mounted) return;
    _forgetCover(s.imagePath, except: path);
    setState(() {
      s.imagePath = path;
      _coverRevision++;
    });
  }

  /// Deletes an earlier cover if it's this project's own copy.
  void _forgetCover(String? old, {String? except}) {
    if (old == null || old == except) return;
    final name = p.basename(old);
    if (ProjectStore.instance.ownsFile(project, old) && (name.startsWith('cover_') || name.startsWith('cover.'))) {
      File(old).delete().catchError((_) => File(old));
    }
  }

  void _upload(String videoPath) => showUploadSheet(
        context,
        videoPath: videoPath,
        title: project.title,
        description: _description,
      );

  /// Copies the finished video's description, for publishing it without this
  /// app. Needs no connection or sign-in, and touches nothing else.
  Future<void> _copyDescription() async {
    String said;
    try {
      await Clipboard.setData(ClipboardData(text: _description));
      said = 'Description copied. You can paste it into YouTube Studio.';
    } catch (e) {
      said = 'Could not copy the description, please try again: ${e is PlatformException ? e.message ?? e.code : e}';
    }
    if (!mounted) return;
    // Straight away, not after what an earlier try had to say.
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(said)));
  }

  /// "→ 10:09 long", or nothing to say when the length isn't known.
  String _lengthText(double total) {
    final what = _reverbOnly || _keepOriginal
        ? 'Whole file'
        : '${project.segments.length} part${project.segments.length == 1 ? '' : 's'}';
    if (_keepOriginal && total <= 0) return 'Original recording';
    if (_separate) return '$what → ${_files(project.segments.length)}, ${formatTime(total, decimals: 0)} in all';
    return '$what → ${formatTime(total, decimals: 0)} long';
  }

  static String _files(int n) => n == 1 ? '1 separate file' : '$n separate files';

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final tracks = _separate ? _plans.putIfAbsent(s.masjidReverb, () => planTracks(project, s)) : const <Track>[];
    // The parts as the export cuts them, so this agrees with the title card.
    final total = _keepOriginal
        ? project.duration
        : _separate
            ? tracks.fold(0.0, (sum, e) => sum + e.duration)
            : stitchedDuration(exportSegments(project.segments, project.duration), s);
    // With large text on a phone, the words of the button at the top would
    // squeeze out the title. (Measured at the button's own text size, as
    // Android enlarges small text more than big text.)
    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final roomForWords = MediaQuery.sizeOf(context).width / textScale >= 240;
    return Scaffold(
      appBar: AppBar(
        title: Text(_keepOriginal ? 'Keep recording as is' : _reverbOnly ? 'Masjid reverb' : 'Export'),
        actions: [
          if (_reverbOnly || _keepOriginal)
            if (roomForWords)
              TextButton.icon(
                onPressed: _running ? null : _clipInstead,
                icon: const Icon(Icons.content_cut),
                label: const Text('Clip instead'),
              )
            else
              IconButton(
                tooltip: 'Clip instead',
                onPressed: _running ? null : _clipInstead,
                icon: const Icon(Icons.content_cut),
              ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: ListView(
            controller: _scroll,
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(
                    children: [
                      Icon(Icons.graphic_eq, color: t.colorScheme.primary, size: 32),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(project.title, style: t.textTheme.titleMedium, maxLines: 2, overflow: TextOverflow.ellipsis),
                            Text(_lengthText(total), style: t.textTheme.bodyMedium),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (_running || _result != null || _error != null || _cancelled || _tracks != null || _someTracks != null) ...[
                const SizedBox(height: 12),
                _statusCard(t),
              ],
              // Keyed, so it stays as it is when the status card comes and goes.
              PreviousExportsCard(key: const ValueKey('previous exports'), project: project),
              if (_reverbOnly) ...[
                _section(t, 'Reverb'),
                Text(
                  'A long, dark, wide echo with a light clean-up of the voice. '
                  'Adds ${reverbTailSeconds.toStringAsFixed(0)} seconds at the end for it to ring out.',
                  style: t.textTheme.bodyMedium?.copyWith(color: t.colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                ..._reverbControls(),
              ],
              if (!_keepOriginal && !_reverbOnly) ...[
                _section(t, 'Save as'),
                RadioGroup<bool>(
                  groupValue: _separate,
                  onChanged: (v) => _running || v == null ? null : setState(() => _separate = v),
                  child: const Column(
                    children: [
                      RadioListTile<bool>(
                        value: false,
                        contentPadding: EdgeInsets.zero,
                        title: Text('One joined file'),
                        subtitle: Text('All the parts in order, as one recitation'),
                      ),
                      RadioListTile<bool>(
                        value: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text('Separate files'),
                        subtitle: Text('Each part in a numbered audio file of its own'),
                      ),
                    ],
                  ),
                ),
                if (_separate) ...[const SizedBox(height: 8), _trackPreview(t, tracks)],
              ],
              if (!_keepOriginal) ...[
                _section(t, 'Audio format'),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final f in AudioFormat.values)
                      ChoiceChip(
                        label: Text(f.label),
                        selected: s.format == f,
                        onSelected: _running
                            ? null
                            : (_) => setState(() {
                                  s.format = f;
                                  _fitBitrate();
                                }),
                      ),
                  ],
                ),
                if (s.format.lossy) ...[
                  const SizedBox(height: 12),
                  _dropdown(
                    'Quality',
                    value: s.bitrateKbps,
                    choices: {for (final b in bitrateChoices(s.format)) b: '$b kbps${b == 192 ? ' (recommended)' : ''}'},
                    onChanged: (v) => s.bitrateKbps = v,
                  ),
                ],
                if (!_reverbOnly && !_separate) ...[
                  _section(t, 'Between parts'),
                  RadioGroup<JoinMode>(
                    groupValue: s.join,
                    onChanged: (v) => _running || v == null ? null : setState(() => _setJoin(v)),
                    child: Column(
                      children: [
                        for (final j in JoinMode.values)
                          RadioListTile<JoinMode>(
                            value: j,
                            contentPadding: EdgeInsets.zero,
                            title: Text(j.label),
                            subtitle: Text(j.description),
                          ),
                      ],
                    ),
                  ),
                  if (s.join != JoinMode.hardCut)
                    Row(
                      children: [
                        SizedBox(width: 110, child: Text('${s.join == JoinMode.gap ? 'Gap' : 'Fade'}: ${s.joinSeconds.toStringAsFixed(1)}s')),
                        Expanded(
                          child: Slider(
                            min: 0.1,
                            max: s.join == JoinMode.gap ? 5 : 3,
                            divisions: s.join == JoinMode.gap ? 49 : 29,
                            value: s.joinSeconds.clamp(0.1, s.join == JoinMode.gap ? 5 : 3).toDouble(),
                            onChanged: _running ? null : (v) => setState(() => s.joinSeconds = v),
                          ),
                        ),
                      ],
                    ),
                  if (joinCount(project) > 0)
                    JoinPreview(
                      // Found by this when rows above it come and go, so it
                      // stays on the chosen join.
                      key: const ValueKey('join preview'),
                      project: project,
                      settings: s,
                      enabled: !_running,
                      turn: _previewTurn,
                      render: widget.joinRender,
                      player: widget.joinPlayer,
                    ),
                ],
                _section(t, _separate ? 'Extras for every file' : 'Extras'),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Normalise final audio'),
                  subtitle: Text(_separate
                      ? 'Adjusts each file’s overall loudness.'
                      : 'Adjusts overall loudness. Quiet parts may still sound quieter.'),
                  value: s.normalize,
                  onChanged: _running ? null : (v) => setState(() => s.normalize = v),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(_separate ? 'Fade each file in at its start and out at its end' : 'Fade in at the start and out at the end'),
                  value: s.fadeEdges,
                  onChanged: _running ? null : (v) => setState(() => s.fadeEdges = v),
                ),
                if (!_reverbOnly) ...[
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Masjid reverb'),
                    subtitle: Text(
                      'A long, dark, wide echo with a light clean-up of the voice. '
                      'Adds ${reverbTailSeconds.toStringAsFixed(0)} seconds at the end${_separate ? ' of every file' : ''} for it to ring out.',
                    ),
                    value: s.masjidReverb,
                    onChanged: _running ? null : (v) => setState(() => s.masjidReverb = v),
                  ),
                  if (s.masjidReverb) ...[const SizedBox(height: 4), ..._reverbControls()],
                ],
                if (!_separate) _section(t, 'Video'),
                if (!_separate) RadioGroup<VideoMode>(
                  groupValue: s.video,
                  onChanged: (v) => _running ? null : setState(() => s.video = v!),
                  child: Column(
                    children: [
                      for (final v in VideoMode.values)
                        RadioListTile<VideoMode>(
                          value: v,
                          enabled: v != VideoMode.original || project.canUseFootage,
                          contentPadding: EdgeInsets.zero,
                          title: Text(v.label),
                          subtitle: Text(v == VideoMode.original && !project.canUseFootage
                              ? 'This source has no picture'
                              : v == VideoMode.original && project.videoPath == null
                                  ? '${_videoDescription(v)} (video will be downloaded)'
                                  : _videoDescription(v)),
                        ),
                    ],
                  ),
                ),
                if (_video == VideoMode.stillImage) ..._stillControls(t),
                if (_video != VideoMode.none)
                  _dropdown(
                    'Resolution',
                    value: s.videoHeight,
                    onChanged: (v) => s.videoHeight = v,
                    choices: {
                      for (final r in const [480, 720, 1080])
                        r: _video == VideoMode.stillImage ? '${r}p (${stillSizeText(s, resolution: r)})' : '${r}p',
                    },
                  ),
                if (_resolutionHint() case final hint?)
                  Text(hint, style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant)),
                if (_separate) ...[
                  _section(t, 'Not used for separate files'),
                  Text(
                    'Transitions between parts (cuts, fades, crossfades and gaps), because nothing is joined, '
                    'and video, because each file is sound only. Choose "One joined file" to use them.',
                    style: t.textTheme.bodyMedium?.copyWith(color: t.colorScheme.onSurfaceVariant),
                  ),
                ],
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: _running ? null : _saveDefaults,
                    icon: const Icon(Icons.bookmark_add_outlined),
                    label: const Text('Make these my defaults'),
                  ),
                ),
              ],
              if (_keepOriginal) ...[
                const SizedBox(height: 16),
                const Text('Save an exact copy of the original recording. No trimming, reverb, volume changes, fades or format conversion.'),
                if (project.videoPath != null && project.videoPath != project.audioPath)
                  const Text('The downloaded audio and video are kept as separate, unchanged files.'),
              ],
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: _running ? null : () => _separate ? _runSeparate() : _run(),
                icon: const Icon(Icons.save_alt),
                label: Text(_separate
                    ? 'Export ${tracks.length} ${s.format.label} file${tracks.length == 1 ? '' : 's'}'
                    : _keepOriginal ? 'Save unchanged copy' : s.video == VideoMode.none ? 'Export ${s.format.label}' : 'Export ${s.format.label} + video'),
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
              ),
              if (!_keepOriginal && !_separate) ...[
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: _running ? null : () => _run(thenUpload: true),
                  icon: const Icon(Icons.smart_display_outlined),
                  label: const Text('Export and upload to YouTube'),
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(50)),
                ),
                if (s.video == VideoMode.none)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      'YouTube needs a video, so a ${s.orientation.label.toLowerCase()} still-image video '
                      '(${stillSizeText(s)}) is made automatically for the upload.',
                      style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant),
                      textAlign: TextAlign.center,
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// The shape and picture of a still-image video, with a small look at the
  /// frame that opens at phone size.
  List<Widget> _stillControls(ThemeData t) {
    final portrait = s.orientation == VideoOrientation.portrait;
    void preview() => showStillPreview(context, project: project, settings: s.copy());
    return [
      SegmentedButton<VideoOrientation>(
        segments: [
          for (final o in VideoOrientation.values)
            ButtonSegment(
              value: o,
              icon: Icon(o == VideoOrientation.portrait ? Icons.crop_portrait : Icons.crop_landscape),
              label: Text('${o.label} ${o.ratio}'),
            ),
        ],
        selected: {s.orientation},
        onSelectionChanged: _running ? null : (v) => setState(() => s.orientation = v.first),
      ),
      const SizedBox(height: 12),
      Row(
        children: [
          Tooltip(
            message: 'Preview at phone size',
            child: InkWell(
              onTap: preview,
              child: SizedBox(
                width: portrait ? 90 : 144,
                height: portrait ? 160 : 81,
                child: StillFrame(project: project, settings: s, coverRevision: _coverRevision),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                OutlinedButton(onPressed: _running ? null : _pickImage, child: const Text('Choose picture')),
                if (s.imagePath != null)
                  TextButton(
                    onPressed: _running
                        ? null
                        : () => setState(() {
                              _forgetCover(s.imagePath);
                              s.imagePath = null;
                            }),
                    child: const Text('Use title card'),
                  ),
                TextButton(onPressed: preview, child: const Text('Preview at phone size')),
              ],
            ),
          ),
        ],
      ),
      if (s.imagePath != null)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            'The whole picture is shown without cropping or stretching. '
            'If its shape is not ${s.orientation.ratio}, the space left over is black.',
            style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant),
          ),
        ),
      const SizedBox(height: 8),
    ];
  }

  /// What the chosen resolution will really give with the footage saved.
  String? _resolutionHint() {
    final have = project.videoHeight;
    if (_video != VideoMode.original || have == null || have >= s.videoHeight) return null;
    return project.sourceUrl != null
        ? 'The saved video is ${have}p. A sharper copy is downloaded from YouTube if it has one.'
        : 'This video is ${have}p, so the export will be too.';
  }

  String _videoDescription(VideoMode v) => _reverbOnly && v == VideoMode.original ? 'Keep the video' : v.description;

  /// A drop-down beside its label, or below it when there isn't room for both.
  /// A choice too long for a line of its own wraps, so large text is never cut
  /// off.
  Widget _dropdown(
    String label, {
    required int value,
    required Map<int, String> choices,
    required ValueChanged<int> onChanged,
  }) =>
      Wrap(
        spacing: 16,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(label),
          // Only as wide as the longest choice, but never wider than the screen.
          IntrinsicWidth(
            child: DropdownButton<int>(
              isExpanded: true,
              itemHeight: null,
              value: value,
              onChanged: _running ? null : (v) => setState(() => onChanged(v!)),
              items: [
                for (final MapEntry(:key, :value) in choices.entries) DropdownMenuItem(value: key, child: Text(value)),
              ],
            ),
          ),
        ],
      );

  List<Widget> _reverbControls() => [
        AdaptiveSegments<ReverbAmount>(
          label: 'Amount',
          choices: {for (final a in ReverbAmount.values) a: a.label},
          selected: s.reverbAmount,
          onChanged: _running ? null : (v) => setState(() => s.reverbAmount = v),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Sparkle'),
          subtitle: const Text('A faint shimmer an octave above the voice'),
          value: s.reverbSparkle,
          onChanged: _running ? null : (v) => setState(() => s.reverbSparkle = v),
        ),
        ReverbPreview(
          key: ValueKey(_separate),
          project: _separate
              ? Project(id: project.id, title: project.title, audioPath: project.audioPath, duration: project.duration,
                  segments: project.segments.take(1).toList())
              : project,
          settings: _separate ? s.forSeparateFiles() : s,
          caption: _separate ? 'Previewing part 1 on its own' : null,
          enabled: !_running,
          turn: _previewTurn,
        ),
      ];

  /// Everything to check before making separate files: their names and order,
  /// how long each is, what is done to them and where they go.
  Widget _trackPreview(ThemeData t, List<Track> tracks) {
    final quiet = t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant);
    final folder = exportBaseName(project, s);
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _trackRows(tracks.length, (context, i) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: Text(tracks[i].fileName(s.format), style: t.textTheme.bodyMedium)),
                    const SizedBox(width: 12),
                    Text(formatTime(tracks[i].duration, decimals: 0), style: t.textTheme.bodyMedium),
                  ],
                ),
              )),
            const SizedBox(height: 8),
            Text('Every file: ${_perTrackEffects()}.', style: quiet),
            const SizedBox(height: 4),
            Text(
              isDesktop
                  ? 'Saved together in a new folder, "$folder", in Downloads/Quran Clipper. '
                      'If that name is taken, the folder gets a number: nothing is replaced.'
                  : 'Afterwards you can save them all to one folder, or share them all, in one go. Nothing already there is replaced.',
              style: quiet,
            ),
            const SizedBox(height: 4),
            Text('To rename or reorder them, go back to the parts.', style: quiet),
          ],
        ),
      ),
    );
  }

  Widget _trackSet(SeparateBatch batch, String folder, List<ExportedTrack> tracks) => TrackSet(
        folder: folder,
        folderName: batch.folderName,
        paths: [for (final t in tracks) t.path],
      );

  /// What is done to each separate file with the settings chosen now.
  String _perTrackEffects() => [
        s.format.lossy ? '${s.format.label} at ${s.bitrateKbps} kbps' : s.format.label,
        if (s.normalize) 'volume evened out',
        if (s.fadeEdges) 'faded in and out on files longer than one second',
        if (s.masjidReverb) 'masjid reverb (${reverbTailSeconds.toStringAsFixed(0)} seconds longer)',
        if (!s.normalize && !s.fadeEdges && !s.masjidReverb) 'no extras',
      ].join(', ');

  Widget _section(ThemeData t, String title) => Padding(
        padding: const EdgeInsets.only(top: 24, bottom: 8),
        child: Text(title, style: t.textTheme.titleMedium?.copyWith(color: t.colorScheme.primary)),
      );

  Widget _statusCard(ThemeData t) {
    if (_running) {
      return ValueListenableBuilder(
        valueListenable: _progress,
        builder: (context, value, _) => Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(child: Text(value.$1, style: t.textTheme.titleSmall)),
                    Text('${(value.$2 * 100).toStringAsFixed(0)}%'),
                  ],
                ),
                const SizedBox(height: 10),
                LinearProgressIndicator(value: value.$2, minHeight: 6, borderRadius: BorderRadius.circular(3)),
                if (_stalled && value.$2 == 0) const StallHint(),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(onPressed: () => _cancel?.cancel(), child: const Text('Cancel')),
                ),
              ],
            ),
          ),
        ),
      );
    }
    final partial = _partialAudio;
    if (_error != null) {
      return Card(
        color: t.colorScheme.errorContainer,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText(partial == null ? 'Export failed:\n$_error' : _error!,
                  style: TextStyle(color: t.colorScheme.onErrorContainer)),
              if (partial != null) ...[const SizedBox(height: 8), ExportFileList(files: [PastExport(partial)])],
            ],
          ),
        ),
      );
    }
    if (_cancelled) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.cancel_outlined, color: t.colorScheme.onSurfaceVariant),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      partial == null ? 'Export cancelled. Nothing was saved.' : 'Video cancelled. The audio was saved.',
                      style: t.textTheme.titleSmall,
                    ),
                  ),
                ],
              ),
              if (partial != null) ...[const SizedBox(height: 8), ExportFileList(files: [PastExport(partial)])],
            ],
          ),
        ),
      );
    }
    if (_someTracks case final some?) {
      final left = some.total - some.tracks.length;
      final where = isDesktop ? ' in "${p.basename(some.folder)}"' : '';
      final on = some.cancelled ? null : t.colorScheme.onErrorContainer;
      return Card(
        color: some.cancelled ? null : t.colorScheme.errorContainer,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${some.cancelled ? 'Export cancelled' : 'The export stopped'}. '
                '${some.tracks.length} of ${some.total} files ${some.tracks.length == 1 ? 'is' : 'are'} finished and kept$where.',
                style: t.textTheme.titleSmall?.copyWith(color: on),
              ),
              if (!some.cancelled) ...[
                const SizedBox(height: 8),
                SelectableText('${some.cause}', style: TextStyle(color: on)),
              ],
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: () => _runSeparate(resume: some),
                icon: const Icon(Icons.replay),
                label: Text(left == 1 ? 'Make the missing file' : 'Make the $left missing files'),
              ),
              const SizedBox(height: 8),
              _trackSet(some.batch, some.folder, some.tracks),
            ],
          ),
        ),
      );
    }
    if (_tracks case final r?) {
      return Card(
        color: t.colorScheme.primaryContainer,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.check_circle, color: t.colorScheme.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Done: ${_files(r.tracks.length)}${isDesktop ? ' in "${p.basename(r.folder)}"' : ''}'
                      ' · took ${formatLength(r.took.inMilliseconds / 1000)}',
                      style: t.textTheme.titleSmall,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              _trackSet(r.batch, r.folder, r.tracks),
            ],
          ),
        ),
      );
    }
    final r = _result!;
    // An unchanged copy of a video from this device has nothing to say.
    final hasDescription = _description.trim().isNotEmpty;
    return Card(
      color: t.colorScheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.check_circle, color: t.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    [
                      if (r.duration > 0) 'Done: ${formatTime(r.duration, decimals: 0)} long' else 'Done',
                      'took ${formatLength(r.took.inMilliseconds / 1000)}',
                    ].join(' · '),
                    style: t.textTheme.titleSmall,
                  ),
                ),
              ],
            ),
            if (r.notice != null) ...[
              const SizedBox(height: 6),
              Text(r.notice!, style: t.textTheme.bodyMedium),
            ],
            const SizedBox(height: 8),
            ExportFileList(files: [for (final f in r.files) PastExport(f)]),
            if (r.videoPath != null) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (!_keepOriginal || project.videoPath == project.audioPath)
                    FilledButton.icon(
                      onPressed: () => _upload(r.videoPath!),
                      icon: const Icon(Icons.smart_display_outlined),
                      label: const Text('Upload video to YouTube'),
                    ),
                  if (hasDescription)
                    OutlinedButton.icon(
                      onPressed: _copyDescription,
                      icon: const Icon(Icons.copy),
                      label: const Text('Copy YouTube description'),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                hasDescription
                    ? 'Publishing it yourself? Copy the description and paste it into YouTube Studio. No sign-in needed.'
                    : 'There is no YouTube description to copy: this video has no chapters and no source link to credit.',
                style: t.textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
Widget _trackRows(int count, IndexedWidgetBuilder build) {
  if (count <= 8) return Builder(builder: (context) => Column(children: [for (var i = 0; i < count; i++) build(context, i)]));
  return SizedBox(
    height: 320,
    child: ListView.builder(primary: false, itemCount: count, itemBuilder: build),
  );
}

/// The finished files of a separate-files export: actions for all of them
/// together, then each on its own.
class TrackSet extends StatefulWidget {
  const TrackSet({super.key, required this.folder, required this.folderName, required this.paths, this.desktop});

  /// Where the files are.
  final String folder;

  /// What to call the folder they're saved in on Android.
  final String folderName;
  final List<String> paths;

  /// Which actions to show, for tests. By default, those of this device.
  @visibleForTesting
  final bool? desktop;

  @override
  State<TrackSet> createState() => _TrackSetState();
}

class _TrackSetState extends State<TrackSet> {
  bool _saving = false;

  void _say(ScaffoldMessengerState messenger, String text) {
    if (mounted && messenger.mounted) messenger.showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _openFolder() async {
    final messenger = ScaffoldMessenger.of(context);
    var opened = false;
    try {
      opened = await Directory(widget.folder).exists() && await launchUrl(Uri.directory(widget.folder));
    } catch (_) {}
    if (!opened) _say(messenger, 'Could not open ${widget.folder}');
  }

  /// One picker for the whole set: the files go into a new folder inside the
  /// one the user picks.
  Future<void> _saveAll() async {
    if (_saving) return;
    setState(() => _saving = true);
    final messenger = ScaffoldMessenger.of(context);
    final count = widget.paths.length == 1 ? '1 file' : '${widget.paths.length} files';
    try {
      final folder = await StayAwake.during(
          'Saving $count…', () => NativeFileSave().saveAll(widget.paths, folderName: widget.folderName));
      if (folder != null) _say(messenger, 'Saved $count in "$folder"');
    } on PartlySaved catch (e) {
      _say(messenger, e.toString());
    } catch (e) {
      _say(messenger, 'Could not save them, so none were: ${e is PlatformException ? e.message ?? e.code : e}');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _shareAll() async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await SharePlus.instance.share(
          ShareParams(files: [for (final path in widget.paths) XFile(path, mimeType: mimeTypeFor(path))]));
    } catch (e) {
      _say(messenger, 'Could not share them: $e');
    }
  }

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (widget.desktop ?? isDesktop)
                FilledButton.icon(onPressed: _openFolder, icon: const Icon(Icons.folder_open), label: const Text('Open folder'))
              else
                FilledButton.icon(
                  onPressed: _saving ? null : _saveAll,
                  icon: const Icon(Icons.save_alt),
                  label: Text(_saving ? 'Saving…' : 'Save all to a folder'),
                ),
              OutlinedButton.icon(onPressed: _shareAll, icon: const Icon(Icons.share), label: const Text('Share all')),
            ],
          ),
          const SizedBox(height: 8),
          _trackRows(widget.paths.length, (context, i) =>
              _FileRow(key: ValueKey(widget.paths[i]), path: widget.paths[i])),
        ],
      );
}

/// One exported file with open / share / save actions.
class _FileRow extends StatefulWidget {
  const _FileRow({super.key, required this.path});
  final String path;

  @override
  State<_FileRow> createState() => _FileRowState();
}

class _FileRowState extends State<_FileRow> {
  bool _saving = false;
  String get path => widget.path;

  Future<void> _reveal() async {
    if (Platform.isMacOS) {
      await Process.run('open', ['-R', path]);
    } else if (Platform.isWindows) {
      // explorer splits "/select," arguments at commas unless the path is
      // quoted, which only happens when it contains a space; otherwise open
      // the folder instead of selecting the file.
      if (path.contains(',') && !path.contains(RegExp(r'\s'))) {
        await launchUrl(Uri.file(p.dirname(path)));
      } else {
        await Process.run('explorer', ['/select,', path]);
      }
    }
  }

  /// Streams the file to where the user chooses, without reading it into
  /// memory (exports can be hundreds of megabytes).
  Future<void> _saveAs() async {
    if (_saving) return;
    setState(() => _saving = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final saved = await NativeFileSave().save(path);
      if (saved) messenger.showSnackBar(const SnackBar(content: Text('Saved')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Could not save: ${e is PlatformException ? e.message ?? e.code : e}')));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final name = p.basename(path);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Icon(name.endsWith('.mp4') ? Icons.movie_outlined : Icons.audio_file_outlined, size: 20),
          const SizedBox(width: 8),
          Expanded(child: Text(name, style: t.textTheme.bodyMedium, overflow: TextOverflow.ellipsis)),
          if (isDesktop) ...[
            IconButton(
              tooltip: 'Open',
              icon: const Icon(Icons.play_arrow),
              onPressed: () => launchUrl(Uri.file(path)),
            ),
            IconButton(
              tooltip: Platform.isMacOS ? 'Show in Finder' : 'Show in folder',
              icon: const Icon(Icons.folder_open),
              onPressed: _reveal,
            ),
          ] else ...[
            _saving
                ? const Padding(
                    padding: EdgeInsets.all(12),
                    child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
                  )
                : IconButton(tooltip: 'Save to…', icon: const Icon(Icons.save_alt), onPressed: _saveAs),
          ],
          IconButton(
            tooltip: 'Share',
            icon: const Icon(Icons.share),
            onPressed: () => SharePlus.instance.share(ShareParams(files: [XFile(path)])),
          ),
        ],
      ),
    );
  }
}
