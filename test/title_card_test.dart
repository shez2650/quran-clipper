import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/core/render.dart';
import 'package:quran_clipper/services/title_card.dart';
import 'package:quran_clipper/ui/still_preview.dart';

/// The pixels of a picture, for looking at what was really drawn.
class Pixels {
  Pixels(this.width, this.height, this.rgba);
  final int width;
  final int height;
  final Uint8List rgba;

  static Future<Pixels> of(ui.Image image) async {
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final out = Pixels(image.width, image.height, data!.buffer.asUint8List());
    image.dispose();
    return out;
  }

  static Future<Pixels> read(File file) async {
    final codec = await ui.instantiateImageCodec(await file.readAsBytes());
    try {
      return await of((await codec.getNextFrame()).image);
    } finally {
      codec.dispose();
    }
  }

  (int, int, int) at(int x, int y) {
    final i = (y * width + x) * 4;
    return (rgba[i], rgba[i + 1], rgba[i + 2]);
  }

  /// The smallest box around every pixel whose colour passes [test].
  Rect? box(bool Function(int r, int g, int b) test) => _boxWhere((x, y) {
        final (r, g, b) = at(x, y);
        return test(r, g, b);
      });

  /// The smallest box around every pixel that differs from [other].
  Rect? changedFrom(Pixels other) => _boxWhere((x, y) => at(x, y) != other.at(x, y));

  Rect? _boxWhere(bool Function(int x, int y) test) {
    var l = width, t = height, r = -1, b = -1;
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        if (!test(x, y)) continue;
        l = min(l, x);
        t = min(t, y);
        r = max(r, x);
        b = max(b, y);
      }
    }
    return r < 0 ? null : Rect.fromLTRB(l.toDouble(), t.toDouble(), r + 1, b + 1);
  }

  /// The largest difference in any channel of any pixel.
  int differenceFrom(Pixels other) {
    var worst = 0;
    for (var i = 0; i < rgba.length; i++) {
      worst = max(worst, (rgba[i] - other.rgba[i]).abs());
    }
    return worst;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('qc card '));
  tearDown(() => dir.delete(recursive: true));

  Project project(String title) => Project(id: 'p', title: title, audioPath: 'a.m4a', duration: 600,
      segments: [Segment(id: 'a', start: 0, end: 200), Segment(id: 'b', start: 300, end: 520)]);

  const longMixed = 'Surah Al-Baqarah سورة البقرة (verses 1–141) recited by Mishary Rashid Alafasy مشاري راشد العفاسي | Ramadan 1446';
  final titles = {
    'short': 'Al-Mulk',
    'long Arabic': 'تلاوة خاشعة من سورة البقرة وآل عمران للشيخ محمد صديق المنشاوي من المسجد الحرام بمكة المكرمة في رمضان',
    'mixed': longMixed,
    'mixed, Arabic first': 'سورة الكهف كاملة Surah Al-Kahf full recitation القارئ مشاري راشد العفاسي Mishary Rashid Alafasy',
    'one unbroken word': 'Voice_Recording_2025_10_12_Al_Fatiha_final_version_take_2_with_a_very_long_name',
    'far too long': '$longMixed ' * 6,
  };

  for (final o in VideoOrientation.values) {
    for (final resolution in [480, 720, 1080]) {
      test('text stays inside the margins: ${o.name} at $resolution', () async {
        final f = stillFrameSize(resolution, o);
        final frame = Size(f.width.toDouble(), f.height.toDouble());
        final layout = TitleCardLayout.of(frame);
        expect(layout, o == VideoOrientation.portrait ? TitleCardLayout.portrait : TitleCardLayout.landscape);
        final unit = resolution / TitleCardLayout.shortSide;
        final side = (frame.width - layout.textWidth * unit) / 2;
        expect(side, greaterThan(88 * unit + 10), reason: 'well inside the gold border');
        // Edges are smoothed over the pixels next to them.
        const smooth = 2;
        Future<Pixels> card(String title, String? subtitle) async => Pixels.read(await renderTitleCard(
            title: title, subtitle: subtitle, width: f.width, height: f.height, outputPath: p.join(dir.path, 'card.png')));
        final empty = await card(' ', null);
        expect([empty.width, empty.height], [f.width, f.height]);
        final subtitleBox = (await card(' ', '114 parts · 1440 min')).changedFrom(empty)!;
        for (final MapEntry(key: name, value: title) in titles.entries) {
          final titleBox = (await card(title, null)).changedFrom(empty)!;
          for (final box in [titleBox, subtitleBox]) {
            expect(box.left, greaterThanOrEqualTo(side - smooth), reason: name);
            expect(box.right, lessThanOrEqualTo(frame.width - side + smooth), reason: name);
          }
          expect(titleBox.top, greaterThanOrEqualTo(layout.title.top * unit - smooth), reason: name);
          expect(titleBox.bottom, lessThanOrEqualTo(layout.title.bottom * unit + smooth), reason: name);
          expect(subtitleBox.top, greaterThanOrEqualTo(layout.subtitle.top * unit - smooth), reason: name);
          expect(subtitleBox.bottom, lessThanOrEqualTo(layout.subtitle.bottom * unit + smooth), reason: name);
        }
      });
    }
  }

  test('no two texts can meet, and none can reach the border', () {
    for (final (l, height) in [(TitleCardLayout.landscape, 1080.0), (TitleCardLayout.portrait, 1920.0)]) {
      expect(l.basmala.top, greaterThan(100));
      expect(l.title.top, greaterThan(l.basmala.bottom));
      expect(l.subtitle.top, greaterThan(l.title.bottom));
      expect(l.subtitle.bottom, lessThan(height - 100));
    }
  });

  test('the subtitle counts the parts as the export cuts them', () {
    expect(titleCardSubtitle(project('t'), ExportSettings()), '2 parts · 7 min');
    expect(titleCardSubtitle(project('t')..segments.removeLast(), ExportSettings()), '1 part · 3 min');
    expect(titleCardSubtitle(project('t')..segments = [Segment(id: 'a', start: 590, end: 700)], ExportSettings()), '1 part · 10s',
        reason: 'the source ends at 600 seconds');
    expect(titleCardSubtitle(project('t')..useWholeFile(), ExportSettings()), '10 min');
  });

  group('the preview is the frame that gets encoded', () {
    /// What [StillFrame] shows on a screen as many times denser than
    /// [logical] as it takes to match the video's pixels.
    Future<Pixels> preview(WidgetTester t, Project pr, ExportSettings s) async {
      final f = stillFrameSize(s.videoHeight, s.orientation);
      final key = GlobalKey();
      final ratio = s.videoHeight / 360;
      if (s.imagePath != null) {
        // Loaded before it's shown: reading a file needs real time to pass.
        await t.runAsync(() {
          final loaded = Completer<void>();
          FileImage(File(s.imagePath!)).resolve(ImageConfiguration.empty).addListener(ImageStreamListener(
              (_, _) => loaded.isCompleted ? null : loaded.complete(), onError: loaded.completeError));
          return loaded.future;
        });
      }
      t.view.physicalSize = const Size(1000, 1000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        home: Center(
          child: SizedBox(
            width: f.width / ratio,
            height: f.height / ratio,
            child: RepaintBoundary(key: key, child: StillFrame(project: pr, settings: s)),
          ),
        ),
      ));
      final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      return (await t.runAsync(() async => Pixels.of(await boundary.toImage(pixelRatio: ratio))))!;
    }

    for (final o in VideoOrientation.values) {
      testWidgets('title card, ${o.name}', (t) async {
        final pr = project(longMixed);
        final s = ExportSettings(video: VideoMode.stillImage, videoHeight: 720, orientation: o);
        final f = stillFrameSize(720, o);
        final shown = await preview(t, pr, s);
        final encoded = (await t.runAsync(() async => Pixels.read(await renderTitleCard(title: pr.title,
            subtitle: titleCardSubtitle(pr, s), width: f.width, height: f.height, outputPath: p.join(dir.path, 'card.png')))))!;
        expect([shown.width, shown.height], [encoded.width, encoded.height]);
        expect(shown.differenceFrom(encoded), lessThanOrEqualTo(2));
      });

      testWidgets('chosen picture, ${o.name}', (t) async {
        // A red square and a see-through one side by side: 2:1, neither shape.
        final cover = p.join(dir.path, 'cover.png');
        await t.runAsync(() async {
          final recorder = ui.PictureRecorder();
          Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 100, 100), Paint()..color = const Color(0xFFFF0000));
          final image = await recorder.endRecording().toImage(200, 100);
          await File(cover).writeAsBytes((await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List());
        });
        final s = ExportSettings(video: VideoMode.stillImage, videoHeight: 720, orientation: o, imagePath: cover);
        final f = stillFrameSize(720, o);
        final shown = await preview(t, project('t'), s);
        final encoded = (await t.runAsync(() async =>
            Pixels.read(await renderCover(image: cover, width: f.width, height: f.height, outputPath: p.join(dir.path, 'framed.png')))))!;
        expect([encoded.width, encoded.height], [f.width, f.height]);
        for (final px in [shown, encoded]) {
          // Fitted to the width, square still square, centred, black around it.
          final red = px.box((r, g, b) => r > 128)!;
          final half = f.width / 2;
          expect(red.left, 0);
          expect(red.width, closeTo(half, 1));
          expect(red.height, closeTo(half, 1));
          expect(red.center.dy, closeTo(f.height / 2, 1));
          expect(px.at(f.width - 5, f.height ~/ 2), (0, 0, 0), reason: 'see-through shows the black behind it');
          expect(px.at(5, 5), (0, 0, 0));
        }
      });
    }
  });

  test('a picture bigger than the frame is shrunk whole, and a smaller one enlarged', () async {
    Future<Rect> framed(int w, int h) async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawRect(Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), Paint()..color = const Color(0xFFFFFFFF));
      final image = await recorder.endRecording().toImage(w, h);
      final cover = File(p.join(dir.path, 'c.png'));
      await cover.writeAsBytes((await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List());
      final px = await Pixels.read(await renderCover(image: cover.path, width: 720, height: 1280, outputPath: p.join(dir.path, 'f.png')));
      return px.box((r, g, b) => r > 128)!;
    }

    expect(await framed(2880, 5120), const Rect.fromLTWH(0, 0, 720, 1280));
    expect(await framed(90, 160), const Rect.fromLTWH(0, 0, 720, 1280));
    expect(await framed(3000, 3000), const Rect.fromLTWH(0, 280, 720, 720));
    final tall = await framed(100, 400);
    expect([tall.width, tall.height], [320, 1280]);
    expect(tall.center.dx, 360);
  });

  test('a file that is not a picture is refused', () async {
    final bad = File(p.join(dir.path, 'bad.png'));
    await bad.writeAsString('not a picture');
    await expectLater(renderCover(image: bad.path, width: 720, height: 1280, outputPath: p.join(dir.path, 'f.png')), throwsA(anything));
  });
}
