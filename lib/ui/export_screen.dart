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
import '../core/models.dart';
import '../core/render.dart';
import '../core/time_format.dart';
import '../platform/ffmpeg_runner.dart';
import '../platform/file_save.dart';
import '../platform/stay_awake.dart';
import '../services/exporter.dart';
import '../services/storage.dart';
import 'adaptive_segments.dart';
import 'mark_screen.dart';
import 'reverb_preview.dart';
import 'stall_hint.dart';
import 'still_preview.dart';
import 'upload_sheet.dart';

class ExportScreen extends StatefulWidget {
  const ExportScreen({super.key, required this.project});
  final Project project;

  @override
  State<ExportScreen> createState() => _ExportScreenState();
}

class _ExportScreenState extends State<ExportScreen> {
  Project get project => widget.project;
  late ExportSettings s = SettingsStore.instance.exportDefaults;

  bool _running = false;
  String _status = '';
  double _progress = 0;
  CancelHandle? _cancel;
  final _scroll = ScrollController();
  ExportResult? _result;
  String? _error;
  bool _cancelled = false;

  /// Finished audio from an export whose video then failed or was cancelled.
  String? _partialAudio;

  /// The YouTube description of the finished export in [_result]. Written
  /// from the parts and settings it was made with, so that changing either
  /// afterwards can't make it describe a different video.
  String _description = '';

  /// Goes up with every picture chosen: the same path may be a new picture.
  int _coverRevision = 0;
  Timer? _stallTimer;
  bool _stalled = false;

  bool get _canUseFootage => project.videoPath != null || project.sourceUrl != null;

  /// The whole file going straight through the reverb, with no cutting.
  bool get _keepOriginal => project.keepOriginal;
  bool get _reverbOnly => !_keepOriginal && project.reverbOnly;

  @override
  void initState() {
    super.initState();
    if (_reverbOnly) s = s.forWholeFile();
    if (s.video == VideoMode.original && !_canUseFootage) s.video = VideoMode.stillImage;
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
    super.dispose();
  }

  Future<void> _run({bool thenUpload = false}) async {
    final settings = s.copy();
    if (thenUpload && settings.video == VideoMode.none) settings.video = VideoMode.stillImage;
    final cancel = _cancel = CancelHandle();
    // One copy for both, so the description is of what's really rendered even
    // if the project changes meanwhile.
    final snapshot = project.copy();
    final description = uploadDescription(snapshot, settings);
    setState(() {
      _running = true;
      _error = null;
      _result = null;
      _description = '';
      _cancelled = false;
      _partialAudio = null;
      _progress = 0;
      _stalled = false;
    });
    _stallTimer?.cancel();
    _stallTimer = Timer(stallHintAfter, () {
      if (mounted && _running && _progress == 0) setState(() => _stalled = true);
    });
    // The progress card sits at the top, so bring it into view.
    _scroll.animateTo(0, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
    try {
      final r = await StayAwake.during(
        'Exporting ${project.title}…',
        () => Exporter(
          cancel: cancel,
          onStatus: (v) => mounted ? setState(() => _status = v) : null,
          onProgress: (v) => mounted
              ? setState(() {
                  _progress = v;
                  if (v > 0) _stalled = false;
                })
              : null,
        ).run(project, settings, snapshot: snapshot),
      );
      if (!mounted) return;
      setState(() {
        _result = r;
        _description = description;
      });
      if (thenUpload && r.videoPath != null) _upload(r.videoPath!);
    } on ExportIncomplete catch (e) {
      // The audio was saved; only the video is missing.
      if (mounted) {
        setState(() {
          _partialAudio = e.audioPath;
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
    store.exportDefaults = _reverbOnly ? s.defaultsKeeping(store.exportDefaults) : s.copy();
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Saved as your default settings')));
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
    return '$what → ${formatTime(total, decimals: 0)} long';
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    // The parts as the export cuts them, so this agrees with the title card.
    final total =
        _keepOriginal ? project.duration : stitchedDuration(exportSegments(project.segments, project.duration), s);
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
              if (_running || _result != null || _error != null || _cancelled) ...[
                const SizedBox(height: 12),
                _statusCard(t),
              ],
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
                if (!_reverbOnly) ...[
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
                ],
                _section(t, 'Extras'),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Normalise final audio'),
                  subtitle: const Text('Adjusts overall loudness. Quiet parts may still sound quieter.'),
                  value: s.normalize,
                  onChanged: _running ? null : (v) => setState(() => s.normalize = v),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Fade in at the start and out at the end'),
                  value: s.fadeEdges,
                  onChanged: _running ? null : (v) => setState(() => s.fadeEdges = v),
                ),
                if (!_reverbOnly) ...[
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Masjid reverb'),
                    subtitle: Text(
                      'A long, dark, wide echo with a light clean-up of the voice. '
                      'Adds ${reverbTailSeconds.toStringAsFixed(0)} seconds at the end for it to ring out.',
                    ),
                    value: s.masjidReverb,
                    onChanged: _running ? null : (v) => setState(() => s.masjidReverb = v),
                  ),
                  if (s.masjidReverb) ...[const SizedBox(height: 4), ..._reverbControls()],
                ],
                _section(t, 'Video'),
                RadioGroup<VideoMode>(
                  groupValue: s.video,
                  onChanged: (v) => _running ? null : setState(() => s.video = v!),
                  child: Column(
                    children: [
                      for (final v in VideoMode.values)
                        RadioListTile<VideoMode>(
                          value: v,
                          enabled: v != VideoMode.original || _canUseFootage,
                          contentPadding: EdgeInsets.zero,
                          title: Text(v.label),
                          subtitle: Text(v == VideoMode.original && !_canUseFootage
                              ? 'This source has no picture'
                              : v == VideoMode.original && project.videoPath == null
                                  ? '${_videoDescription(v)} (video will be downloaded)'
                                  : _videoDescription(v)),
                        ),
                    ],
                  ),
                ),
                if (s.video == VideoMode.stillImage) ..._stillControls(t),
                if (s.video != VideoMode.none)
                  _dropdown(
                    'Resolution',
                    value: s.videoHeight,
                    onChanged: (v) => s.videoHeight = v,
                    choices: {
                      for (final r in const [480, 720, 1080])
                        r: s.video == VideoMode.stillImage ? '${r}p (${stillSizeText(s, resolution: r)})' : '${r}p',
                    },
                  ),
                if (_resolutionHint() case final hint?)
                  Text(hint, style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant)),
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
                onPressed: _running ? null : () => _run(),
                icon: const Icon(Icons.save_alt),
                label: Text(_keepOriginal ? 'Save unchanged copy' : s.video == VideoMode.none ? 'Export ${s.format.label}' : 'Export ${s.format.label} + video'),
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
              ),
              if (!_keepOriginal) ...[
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
    if (s.video != VideoMode.original || have == null || have >= s.videoHeight) return null;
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
        ReverbPreview(project: project, settings: s, enabled: !_running),
      ];

  Widget _section(ThemeData t, String title) => Padding(
        padding: const EdgeInsets.only(top: 24, bottom: 8),
        child: Text(title, style: t.textTheme.titleMedium?.copyWith(color: t.colorScheme.primary)),
      );

  Widget _statusCard(ThemeData t) {
    if (_running) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(child: Text(_status, style: t.textTheme.titleSmall)),
                  Text('${(_progress * 100).toStringAsFixed(0)}%'),
                ],
              ),
              const SizedBox(height: 10),
              LinearProgressIndicator(value: _progress, minHeight: 6, borderRadius: BorderRadius.circular(3)),
              if (_stalled) const StallHint(),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(onPressed: () => _cancel?.cancel(), child: const Text('Cancel')),
              ),
            ],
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
              if (partial != null) ...[const SizedBox(height: 8), _FileRow(path: partial)],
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
              if (partial != null) ...[const SizedBox(height: 8), _FileRow(path: partial)],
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
            _FileRow(path: r.audioPath),
            if (r.videoPath != null) ...[
              if (r.videoPath != r.audioPath) _FileRow(path: r.videoPath!),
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

/// One exported file with open / share / save actions.
class _FileRow extends StatefulWidget {
  const _FileRow({required this.path});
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
