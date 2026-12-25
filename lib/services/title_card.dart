import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../core/models.dart';
import '../core/render.dart';

/// Arabic, Hebrew, Syriac, Thaana and N'Ko letters, and Arabic presentation forms.
final _rtl = RegExp('[\u0590-\u08FF\uFB1D-\uFDFF\uFE70-\uFEFF]');

/// Latin, Greek and Cyrillic letters.
final _ltr = RegExp(r'[A-Za-z\u00C0-\u024F\u0370-\u03FF\u0400-\u04FF]');

/// Whether [text] should be laid out right to left: when its first strongly
/// directional letter is Arabic or another right-to-left script.
TextDirection textDirectionFor(String text) {
  for (final rune in text.runes) {
    final c = String.fromCharCode(rune);
    if (_rtl.hasMatch(c)) return TextDirection.rtl;
    if (_ltr.hasMatch(c)) return TextDirection.ltr;
  }
  return TextDirection.ltr;
}

/// A band of the title card that one text is centred in and never leaves.
class TitleCardSlot {
  const TitleCardSlot({
    required this.centerY,
    required this.height,
    required this.size,
    required this.minSize,
    this.lineHeight = 1.25,
  });
  final double centerY;
  final double height;

  /// Font size while the text fits, and the smallest it is shrunk to before
  /// the end is cut off with an ellipsis.
  final double size;
  final double minSize;

  /// Distance between lines, as a multiple of the font size.
  final double lineHeight;

  double get top => centerY - height / 2;
  double get bottom => centerY + height / 2;
}

/// Where everything on a title card goes, measured in units of which the
/// frame's short side always has 1080. The same layout therefore serves every
/// resolution and the preview on screen, with the same line breaks.
class TitleCardLayout {
  const TitleCardLayout._({required this.textWidth, required this.basmala, required this.title, required this.subtitle});

  factory TitleCardLayout.of(Size frame) => frame.height > frame.width ? portrait : landscape;

  static const landscape = TitleCardLayout._(
    textWidth: 1560,
    basmala: TitleCardSlot(centerY: 330, height: 120, size: 96, minSize: 50),
    title: TitleCardSlot(centerY: 560, height: 285, size: 76, minSize: 44),
    subtitle: TitleCardSlot(centerY: 780, height: 100, size: 40, minSize: 30),
  );

  /// Kept to the middle of the frame, clear of the top and bottom that phone
  /// apps cover with their own buttons and captions. A title takes more lines
  /// here, so they are further apart to keep vowel marks from touching.
  static const portrait = TitleCardLayout._(
    textWidth: 800,
    basmala: TitleCardSlot(centerY: 500, height: 120, size: 96, minSize: 50),
    title: TitleCardSlot(centerY: 900, height: 588, size: 84, minSize: 46, lineHeight: 1.4),
    subtitle: TitleCardSlot(centerY: 1290, height: 110, size: 44, minSize: 32),
  );

  static const shortSide = 1080.0;

  /// How wide a line of text can be. Always inside the gold border.
  final double textWidth;
  final TitleCardSlot basmala;
  final TitleCardSlot title;
  final TitleCardSlot subtitle;
}

/// [text] laid out for [slot]: as large as fits without breaking a word. One
/// too long for a line even at the smallest size is broken where it must be.
TextPainter _fitText(String text, TitleCardSlot slot, double width, Color color, FontWeight weight) {
  bool? keepWords;
  for (var size = slot.size;; size = max(slot.minSize, size - 2)) {
    final tp = TextPainter(
      text: TextSpan(text: text, style: TextStyle(fontSize: size, color: color, fontWeight: weight, height: slot.lineHeight)),
      textAlign: TextAlign.center,
      textDirection: textDirectionFor(text),
      maxLines: max(1, (slot.height / (size * slot.lineHeight) + 1e-6).floor()),
      ellipsis: '…',
    )..layout(maxWidth: width);
    final longestWord = tp.minIntrinsicWidth;
    keepWords ??= longestWord * slot.minSize / size <= width;
    if (size <= slot.minSize || (!tp.didExceedMaxLines && (!keepWords || longestWord <= width))) return tp;
    tp.dispose();
  }
}

/// Draws the title card over a frame of [size]. The one drawing of it: used
/// for both the exported video and the preview on the export screen.
void paintTitleCard(Canvas canvas, Size size, {required String title, String? subtitle}) {
  final layout = TitleCardLayout.of(size);
  final scale = size.shortestSide / TitleCardLayout.shortSide;
  final w = size.width / scale, h = size.height / scale;
  canvas.save();
  canvas.scale(scale);

  canvas.drawRect(
    Rect.fromLTWH(0, 0, w, h),
    Paint()
      ..shader = ui.Gradient.linear(
        Offset.zero,
        Offset(w, h),
        [const Color(0xFF0B2A24), const Color(0xFF123C33), const Color(0xFF071A16)],
        [0, 0.55, 1],
      ),
  );

  // Thin gold frame.
  final gold = Paint()
    ..color = const Color(0xFFC9A75A)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 3;
  canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(70, 70, w - 140, h - 140), const Radius.circular(24)), gold);
  canvas.drawRRect(
    RRect.fromRectAndRadius(Rect.fromLTWH(88, 88, w - 176, h - 176), const Radius.circular(18)),
    gold..color = const Color(0x66C9A75A)..strokeWidth = 1.5,
  );

  void text(String s, TitleCardSlot slot, Color color, FontWeight weight) {
    final tp = _fitText(s, slot, layout.textWidth, color, weight);
    tp.paint(canvas, Offset((w - tp.width) / 2, slot.centerY - tp.height / 2));
    tp.dispose();
  }

  text('﷽', layout.basmala, const Color(0xFFC9A75A), FontWeight.w400);
  text(title, layout.title, const Color(0xFFF4EFE2), FontWeight.w600);
  if (subtitle != null && subtitle.trim().isNotEmpty) {
    text(subtitle, layout.subtitle, const Color(0xFFBFD3CC), FontWeight.w500);
  }
  canvas.restore();
}

/// The line under the title: how many parts, and how long the result is.
String titleCardSubtitle(Project project, ExportSettings s) {
  final parts = exportSegments(project.segments, project.duration);
  final sec = stitchedDuration(parts, s);
  final m = (sec / 60).round();
  final length = m < 1 ? '${sec.round()}s' : '$m min';
  return project.reverbOnly ? length : '${parts.length} part${parts.length == 1 ? '' : 's'} · $length';
}

/// How a chosen cover sits in the frame, on screen and in the video: all of
/// it, in its own proportions, centred, with [coverMatte] in the space left.
const coverFit = BoxFit.contain;
const coverMatte = Color(0xFF000000);

/// Draws the title card into a [width] x [height] PNG.
Future<File> renderTitleCard({
  required String title,
  String? subtitle,
  required int width,
  required int height,
  required String outputPath,
}) =>
    _savePng(width, height, outputPath, (canvas, size) => paintTitleCard(canvas, size, title: title, subtitle: subtitle));

const coverQuality = FilterQuality.medium;

/// Reads the picture at [path] for a [width] x [height] frame, for both the
/// preview and the video: the first frame if it's animated, the right way up,
/// and shrunk while reading so a huge photo is never whole in memory. The
/// file is read afresh every time. Whoever asked disposes of the result.
Future<ui.Image> decodeCover(String path, {required int width, required int height}) async {
  final buffer = await ui.ImmutableBuffer.fromFilePath(path);
  final codec = await ui.instantiateImageCodecWithSize(buffer, getTargetSize: (w, h) {
    final scale = min(1.0, min(width / w, height / h));
    return ui.TargetImageSize(width: max(1, (w * scale).round()), height: max(1, (h * scale).round()));
  });
  try {
    return (await codec.getNextFrame()).image;
  } finally {
    codec.dispose();
  }
}

/// Draws the picture at [image] into a [width] x [height] PNG, framed as
/// [coverFit] says. Reading it here rather than in ffmpeg turns a phone photo
/// the right way up and shows transparency just as the preview does.
Future<File> renderCover({required String image, required int width, required int height, required String outputPath}) async {
  final cover = await decodeCover(image, width: width, height: height);
  try {
    return await _savePng(width, height, outputPath, (canvas, size) {
      canvas.drawRect(Offset.zero & size, Paint()..color = coverMatte);
      paintImage(canvas: canvas, rect: Offset.zero & size, image: cover, fit: coverFit, filterQuality: coverQuality);
    });
  } finally {
    cover.dispose();
  }
}

Future<File> _savePng(int width, int height, String outputPath, void Function(Canvas canvas, Size size) paint) async {
  final recorder = ui.PictureRecorder();
  final size = Size(width.toDouble(), height.toDouble());
  paint(Canvas(recorder, Offset.zero & size), size);
  final picture = recorder.endRecording();
  ui.Image? image;
  try {
    image = await picture.toImage(width, height);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    if (bytes == null) throw StateError('Could not draw the picture');
    final file = File(outputPath);
    await file.writeAsBytes(bytes.buffer.asUint8List(), flush: true);
    return file;
  } finally {
    image?.dispose();
    picture.dispose();
  }
}
