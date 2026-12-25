import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../core/models.dart';
import '../core/render.dart';
import '../services/title_card.dart';

/// "720 × 1280": the exact pixels of a still-image video with [s].
String stillSizeText(ExportSettings s, {int? resolution}) {
  final f = stillFrameSize(resolution ?? s.videoHeight, s.orientation);
  return '${f.width} × ${f.height}';
}

/// The frame a still-image video of [project] will hold, as large as fits
/// where it's put. Drawn by what draws the video's own frame, so the framing
/// and line breaks are the same.
class StillFrame extends StatelessWidget {
  const StillFrame({super.key, required this.project, required this.settings, this.coverRevision = 0});
  final Project project;
  final ExportSettings settings;

  /// Changed to read the cover again when its path is the same but the file
  /// may not be.
  final int coverRevision;

  @override
  Widget build(BuildContext context) {
    final f = stillFrameSize(settings.videoHeight, settings.orientation);
    final cover = settings.imagePath;
    return Semantics(
      image: true,
      label: '${cover == null ? 'Title card' : 'Picture'} in ${settings.orientation.label.toLowerCase()}',
      child: AspectRatio(
        aspectRatio: f.width / f.height,
        child: cover == null
            ? CustomPaint(painter: _TitleCardPainter(project.title, titleCardSubtitle(project, settings)))
            : _Cover(path: cover, revision: coverRevision, width: f.width, height: f.height),
      ),
    );
  }
}

/// A chosen picture as [decodeCover] reads it for the video.
class _Cover extends StatefulWidget {
  const _Cover({required this.path, required this.revision, required this.width, required this.height});
  final String path;
  final int revision;
  final int width;
  final int height;

  @override
  State<_Cover> createState() => _CoverState();
}

class _CoverState extends State<_Cover> {
  /// Owned by this state, which disposes of it once replaced or gone.
  ui.Image? _image;
  bool _failed = false;

  /// Counts the reads, so one overtaken by a later one is thrown away.
  int _reads = 0;

  @override
  void initState() {
    super.initState();
    _read();
  }

  @override
  void didUpdateWidget(_Cover old) {
    super.didUpdateWidget(old);
    if ((old.path, old.revision, old.width, old.height) != (widget.path, widget.revision, widget.width, widget.height)) _read();
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  /// Reads the picture, leaving the one before it in place until it's ready.
  Future<void> _read() async {
    final read = ++_reads;
    ui.Image? image;
    try {
      image = await decodeCover(widget.path, width: widget.width, height: widget.height);
    } catch (_) {}
    if (!mounted || read != _reads) {
      image?.dispose();
      return;
    }
    final replaced = _image;
    setState(() {
      _image = image;
      _failed = image == null;
    });
    replaced?.dispose();
  }

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: coverMatte,
        child: _failed
            ? const Center(child: Icon(Icons.broken_image_outlined, color: Colors.white70))
            : SizedBox.expand(child: RawImage(image: _image, fit: coverFit, filterQuality: coverQuality)),
      );
}

class _TitleCardPainter extends CustomPainter {
  const _TitleCardPainter(this.title, this.subtitle);
  final String title;
  final String subtitle;

  @override
  void paint(Canvas canvas, Size size) => paintTitleCard(canvas, size, title: title, subtitle: subtitle);

  @override
  bool shouldRepaint(_TitleCardPainter old) => old.title != title || old.subtitle != subtitle;
}

/// Shows the frame at the size it has on a phone filling its screen: 360 x
/// 640 points, or 640 x 360 with the phone on its side. Smaller only when
/// the window is.
Future<void> showStillPreview(BuildContext context, {required Project project, required ExportSettings settings}) {
  final portrait = settings.orientation == VideoOrientation.portrait;
  return showDialog<void>(
    context: context,
    builder: (context) => Dialog(
      insetPadding: const EdgeInsets.all(12),
      // Tighter corners than usual, so they don't cut into the frame's.
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: portrait ? 360 : 640, maxHeight: portrait ? 640 : 360),
                child: StillFrame(project: project, settings: settings),
              ),
            ),
            const SizedBox(height: 4),
            Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              children: [
                Text('${settings.orientation.label} · ${stillSizeText(settings)}'),
                TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
