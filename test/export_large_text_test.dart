import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:quran_clipper/ui/export_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The export screens on phones, up to the largest system font size.
void main() {
  late Directory dir;

  // The usual test font draws every letter as a wide square, so what fits on a
  // phone can only be judged with the real one, which comes with Flutter.
  setUpAll(() async {
    final fonts = p.join(Platform.environment['FLUTTER_ROOT']!, 'bin', 'cache', 'artifacts', 'material_fonts');
    final roboto = FontLoader('Roboto');
    for (final weight in ['Regular', 'Medium', 'Bold']) {
      roboto.addFont(File(p.join(fonts, 'Roboto-$weight.ttf')).readAsBytes().then(ByteData.sublistView));
    }
    await roboto.load();
  });

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('qc large text ');
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    await ProjectStore.initAt(Directory(p.join(dir.path, 'projects')));
  });
  tearDown(() => dir.delete(recursive: true));

  /// Opens the export screen from another one, so that it has a back button.
  /// With [footage], the project has a 720p video and keeps it.
  Future<void> show(
    WidgetTester t,
    Size size,
    double scale, {
    bool wholeFile = false,
    String? picture,
    bool footage = false,
    String? fontFamily,
  }) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearAllTestValues);
    SettingsStore.instance.exportDefaults = ExportSettings(
      join: JoinMode.gap,
      video: footage ? VideoMode.original : VideoMode.stillImage,
      masjidReverb: true,
      imagePath: picture,
    );
    final project = Project(
      id: 'p',
      title: 'Al-Mulk',
      audioPath: '/source.m4a',
      videoPath: footage ? '/source.mp4' : null,
      videoHeight: footage ? 720 : null,
      duration: 60,
      segments: [Segment(id: 'a', start: 1, end: 5)],
    );
    if (wholeFile) project.useWholeFile();
    final navigator = GlobalKey<NavigatorState>();
    await t.pumpWidget(MaterialApp(
      key: UniqueKey(),
      navigatorKey: navigator,
      theme: ThemeData(fontFamily: fontFamily),
      home: const SizedBox(),
    ));
    navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => ExportScreen(project: project)));
    await t.pumpAndSettle();
    expect(find.byType(BackButton), findsOneWidget);
  }

  /// Scrolls from the top until [f] is in the middle of the screen.
  Future<void> bring(WidgetTester t, Finder f) async {
    final list = find.byType(Scrollable).first;
    t.state<ScrollableState>(list).position.jumpTo(0);
    await t.pump();
    await t.scrollUntilVisible(f, 100, scrollable: list);
    await Scrollable.ensureVisible(t.element(f), alignment: 0.5);
    await t.pumpAndSettle();
  }

  /// Fails if any of [f] is cut off, breaks in the middle of a word, or can't
  /// be tapped.
  void expectReadable(WidgetTester t, Finder f) {
    expect(f.hitTestable(), findsOneWidget);
    final words = t.renderObject<RenderParagraph>(find.descendant(of: f, matching: find.byType(RichText), matchRoot: true));
    expect(words.size.width, greaterThanOrEqualTo(words.getMinIntrinsicWidth(double.infinity)), reason: 'whole words in $f');
    expect(words.size.height, greaterThanOrEqualTo(words.getMinIntrinsicHeight(words.size.width)), reason: 'whole lines in $f');
    final screen = Offset.zero & t.view.physicalSize;
    final at = t.getRect(f);
    expect(screen.expandToInclude(at), screen, reason: '$f is on the screen');
  }

  /// Checks the drop-down showing [from] and each choice it opens, picks [to],
  /// and checks that too.
  Future<void> change(WidgetTester t, {required String from, required String to, required List<String> choices}) async {
    await bring(t, find.text(from));
    expectReadable(t, find.text(from));
    final button = find.ancestor(of: find.text(from), matching: find.byType(DropdownButton<int>));
    final arrow = find.descendant(of: button, matching: find.byIcon(Icons.arrow_drop_down));
    expect(arrow.hitTestable(), findsOneWidget);
    await t.tap(arrow);
    await t.pumpAndSettle();
    for (final c in choices) {
      // The menu is drawn over the button, which still shows [from].
      expectReadable(t, find.text(c).last);
    }
    await t.tap(find.text(to).last);
    await t.pumpAndSettle();
    expect(find.text(from), findsNothing);
    expectReadable(t, find.text(to));
  }

  for (final size in const [Size(360, 640), Size(390, 844)]) {
    for (final scale in const [1.0, 1.3, 2.0]) {
      for (final wholeFile in [false, true]) {
        final where = '${size.width.toInt()} × ${size.height.toInt()} at $scale× text, '
            '${wholeFile ? 'whole-file reverb' : 'clipping'}';

        // A layout that overflows also fails these by itself.
        testWidgets('quality can be read and changed: $where', (t) async {
          await show(t, size, scale, wholeFile: wholeFile);
          await change(
            t,
            from: '192 kbps (recommended)',
            to: '320 kbps',
            choices: ['96 kbps', '128 kbps', '160 kbps', '192 kbps (recommended)', '256 kbps', '320 kbps'],
          );

          await bring(t, find.text('Opus'));
          await t.tap(find.text('Opus'));
          await t.pumpAndSettle();
          await change(
            t,
            from: '256 kbps',
            to: '192 kbps (recommended)',
            choices: ['96 kbps', '128 kbps', '160 kbps', '192 kbps (recommended)', '256 kbps'],
          );

          for (final lossless in ['WAV', 'FLAC']) {
            await bring(t, find.text(lossless));
            await t.tap(find.text(lossless));
            await t.pumpAndSettle();
            expect(find.text('Quality', skipOffstage: false), findsNothing);
            expect(find.textContaining('kbps', skipOffstage: false), findsNothing);
          }
        });

        testWidgets('reverb amount can be read and changed: $where', (t) async {
          await show(t, size, scale, wholeFile: wholeFile);
          await bring(t, find.text('Normal'));
          for (final a in ReverbAmount.values) {
            await t.tap(find.text(a.label));
            await t.pumpAndSettle();
            expect(t.widget<SegmentedButton<ReverbAmount>>(find.byType(SegmentedButton<ReverbAmount>)).selected, {a});
            // The tick on the chosen one leaves its words less room.
            for (final b in ReverbAmount.values) {
              expectReadable(t, find.text(b.label));
            }
          }
        });

        testWidgets('still video can be read and changed: $where', (t) async {
          final picture = File(p.join(dir.path, 'cover.png'))..writeAsBytesSync(_tinyPicture);
          await show(t, size, scale, wholeFile: wholeFile, picture: picture.path);
          await change(
            t,
            from: '720p (1280 × 720)',
            to: '1080p (1920 × 1080)',
            choices: ['480p (854 × 480)', '720p (1280 × 720)', '1080p (1920 × 1080)'],
          );

          await bring(t, find.text('Use title card'));
          expectReadable(t, find.text('Choose picture'));
          expectReadable(t, find.text('Use title card'));
          await t.tap(find.text('Use title card'));
          await t.pumpAndSettle();
          expect(find.text('Use title card'), findsNothing);
          expectReadable(t, find.text('Preview at phone size'));
          expectReadable(t, find.text('Choose picture'));

          // On to the end, so that nothing below overflows either.
          await bring(t, find.text('Export and upload to YouTube'));
        });
      }
    }
  }

  for (final wholeFile in [false, true]) {
    final where = wholeFile ? 'whole-file reverb' : 'clipping';
    testWidgets('original footage and its resolution hint can be read at the largest text: $where', (t) async {
      final hint = find.text('This video is 720p, so the export will be too.');
      await show(t, const Size(360, 640), 2, wholeFile: wholeFile, footage: true);
      await change(t, from: '720p', to: '1080p', choices: ['480p', '720p', '1080p']);
      await bring(t, hint);
      expectReadable(t, hint);

      await change(t, from: '1080p', to: '480p', choices: ['480p', '720p', '1080p']);
      expect(hint, findsNothing);
      await bring(t, find.text('Export and upload to YouTube'));
    });
  }

  group('Clip instead', () {
    final words = find.text('Clip instead');
    final icon = find.widgetWithIcon(IconButton, Icons.content_cut);

    for (final size in const [Size(360, 640), Size(390, 844)]) {
      testWidgets('shows its words at ${size.width.toInt()} wide unless the text is very large', (t) async {
        for (final scale in const [1.0, 1.3]) {
          await show(t, size, scale, wholeFile: true);
          expectReadable(t, words);
          expect(icon, findsNothing);
        }
      });

      // The second is the test font, wider than any a phone would have.
      for (final font in const ['Roboto', 'FlutterTest']) {
        testWidgets('is an icon that says what it does at ${size.width.toInt()} wide with the largest text in $font', (t) async {
          final semantics = t.ensureSemantics();
          await show(t, size, 2, wholeFile: true, fontFamily: font);
          expect(words, findsNothing);
          expect(icon.hitTestable(), findsOneWidget);
          expect(t.widget<IconButton>(icon).onPressed, isNotNull);
          expect(t.getSemantics(icon), isSemantics(tooltip: 'Clip instead', isButton: true, isEnabled: true, hasTapAction: true));
          if (font == 'Roboto') {
            final title = t.renderObject<RenderParagraph>(find.text('Masjid reverb'));
            expect(title.didExceedMaxLines, isFalse, reason: 'the title is no longer cut short');
          }
          semantics.dispose();
        });
      }
    }
  });

  testWidgets('labels stay beside their controls when there is room', (t) async {
    void expectSameLine(String label, String control) =>
        expect(t.getCenter(find.text(label)).dy, moreOrLessEquals(t.getCenter(find.text(control)).dy, epsilon: 2));

    await show(t, const Size(390, 844), 1);
    await bring(t, find.text('Quality'));
    expectSameLine('Quality', '192 kbps (recommended)');
    await bring(t, find.text('Resolution'));
    expectSameLine('Resolution', '720p (1280 × 720)');
    await bring(t, find.text('Normal'));
    expectSameLine('Light', 'Strong');

    await show(t, const Size(700, 900), 1);
    await bring(t, find.text('Normal'));
    expectSameLine('Amount', 'Normal');
  });
}

/// A 1 × 1 picture.
final _tinyPicture = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, //
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);
