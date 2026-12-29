// Renders the app icons (square, macOS and Android adaptive foreground) into tool/
// from the canonical Mihrab Echo vector artwork (tool/icon.svg).
// Run with: flutter test tool/make_icon.dart
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('render icons', () async {
    await render('tool/icon_square.png', radius: 0, inset: 0);
    await render('tool/icon_macos.png', radius: 0.225, inset: 100);
    // Android adaptive icon foreground: transparent, centered inside the 66dp safe zone.
    await render(
      'tool/icon_foreground.png',
      radius: 0,
      inset: 70,
      offsetY: 12,
      background: false,
    );
  });
}

Future<void> render(
  String path, {
  required double radius,
  required double inset,
  double offsetY = 0,
  bool background = true,
}) async {
  const full = 1024.0;
  final size = full - inset * 2;
  final recorder = ui.PictureRecorder();
  final c = Canvas(recorder);
  c.translate(inset, inset);
  c.scale(size / full);

  // Background: luminous deep lapis radial gradient. Square for Android
  // (the launcher masks it), rounded with a margin for macOS and Windows.
  if (background) {
    final bg = RRect.fromRectAndRadius(
      const Rect.fromLTWH(0, 0, full, full),
      Radius.circular(full * radius),
    );
    c.drawRRect(
      bg,
      Paint()
        ..shader = ui.Gradient.radial(
          const Offset(427, 328),
          795,
          const [Color(0xFF225BEE), Color(0xFF1638B5), Color(0xFF100854)],
          const [0.0, 0.5, 1.0],
        ),
    );
  }

  if (offsetY != 0) {
    c.save();
    c.translate(0, offsetY);
  }

  _drawMihrabEcho(c);

  if (offsetY != 0) {
    c.restore();
  }

  final image = await recorder.endRecording().toImage(
    full.toInt(),
    full.toInt(),
  );
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  File(path).writeAsBytesSync(bytes!.buffer.asUint8List());
}

void _drawMihrabEcho(Canvas c) {
  Paint linear(
    Offset a,
    Offset b,
    List<Color> colors,
    List<double> stops, {
    double opacity = 1.0,
  }) {
    final tinted = opacity == 1.0
        ? colors
        : [for (final col in colors) col.withValues(alpha: col.a * opacity)];
    return Paint()
      ..isAntiAlias = true
      ..shader = ui.Gradient.linear(a, b, tinted, stops);
  }

  const pearlescentColors = [
    Color(0xFFA496FF),
    Color(0xFFEDE4FF),
    Color(0xFFF6FCFF),
    Color(0xFF75F0FF),
    Color(0xFF27AEFF),
  ];
  const pearlescentStops = [0.0, 0.24, 0.44, 0.74, 1.0];

  const shadedCyanColors = [
    Color(0xFF88FFFE),
    Color(0xFF34DBFF),
    Color(0xFF4965FF),
    Color(0xFF3233AC),
  ];
  const shadedCyanStops = [0.0, 0.42, 0.78, 1.0];

  const eastColors = [
    Color(0x0080EEFF),
    Color(0x8CAFFAFF),
    Color(0xFFFBFDFF),
  ];
  const eastStops = [0.0, 0.6, 1.0];

  const silkColors = [
    Color(0xFFF8ECFF),
    Color(0xC4EADFFF),
    Color(0x00FFF7FF),
  ];
  const silkStops = [0.0, 0.45, 1.0];

  final pReturn = linear(
    const Offset(512, 235),
    const Offset(507, 573),
    const [
      Color(0xFF88FFFE),
      Color(0xFF34DBFF),
      Color(0xFF4965FF),
      Color(0xFF242B9E),
    ],
    const [0.0, 0.29, 0.66, 1.0],
  );
  final pPortal = linear(
    const Offset(250, 462),
    const Offset(771, 606),
    pearlescentColors,
    pearlescentStops,
  );
  final pWest = linear(
    const Offset(255, 330),
    const Offset(391, 532),
    silkColors,
    silkStops,
  );
  final pEast = linear(
    const Offset(776, 576),
    const Offset(561, 222),
    eastColors,
    eastStops,
  );
  final pLip = linear(
    const Offset(476, 340),
    const Offset(500, 536),
    shadedCyanColors,
    shadedCyanStops,
  );
  final pInner = linear(
    const Offset(350, 361),
    const Offset(671, 520),
    pearlescentColors,
    pearlescentStops,
  );
  final pLeft = linear(
    const Offset(333, 525),
    const Offset(314, 736),
    const [
      Color(0xFFE4E4FF),
      Color(0xFF9B9EFF),
      Color(0xFF4C48D8),
      Color(0xFF242B9E),
    ],
    const [0.0, 0.41, 0.85, 1.0],
  );
  final pRight = linear(
    const Offset(717, 532),
    const Offset(701, 744),
    shadedCyanColors,
    shadedCyanStops,
  );
  final pBracket = linear(
    const Offset(283, 553),
    const Offset(709, 713),
    pearlescentColors,
    pearlescentStops,
  );
  final pRay = linear(
    const Offset(293, 720),
    const Offset(723, 527),
    eastColors,
    eastStops,
  );
  final pVoice = linear(
    const Offset(355, 551),
    const Offset(637, 702),
    pearlescentColors,
    pearlescentStops,
  );
  final pBass = linear(
    const Offset(491, 759),
    const Offset(534, 535),
    shadedCyanColors,
    shadedCyanStops,
    opacity: 0.68,
  );
  final pCurl = linear(
    const Offset(415, 492),
    const Offset(416, 695),
    silkColors,
    silkStops,
    opacity: 0.72,
  );
  final pIce = linear(
    const Offset(452, 688),
    const Offset(534, 461),
    eastColors,
    eastStops,
    opacity: 0.86,
  );

  // Outer pointed Mihrab arch
  c.drawPath(
    _svgPath(
      'M512 183 C442 275 246 311 242 528 L311 544 C287 388 432 345 512 263 '
      'C592 345 737 388 713 544 L782 528 C778 311 582 275 512 183 Z',
    ),
    pReturn,
  );
  c.drawPath(
    _svgPath(
      'M512 183 C442 275 246 311 242 528 L282 549 C275 369 441 331 512 237 '
      'C583 331 749 369 742 549 L782 528 C778 311 582 275 512 183 Z',
    ),
    pPortal,
  );
  c.drawPath(
    _svgPath('M512 183 C442 275 246 311 242 528 C260 337 455 308 512 183 Z'),
    pWest,
  );
  c.drawPath(
    _svgPath('M512 183 C582 275 778 311 782 528 C758 339 564 302 512 183 Z'),
    pEast,
  );

  // Inner echo arch
  c.drawPath(
    _svgPath(
      'M512 316 C455 366 336 395 345 516 L346 526 377 539 C372 450 458 428 '
      '512 378 C566 428 652 450 647 539 L678 526 679 516 C688 395 569 366 '
      '512 316 Z',
    ),
    pLip,
  );
  c.drawPath(
    _svgPath(
      'M512 316 C455 366 336 395 345 516 L368 538 C366 434 461 401 512 360 '
      'C563 401 658 434 656 538 L679 516 C688 395 569 366 512 316 Z',
    ),
    pInner,
  );
  c.drawPath(
    _svgPath('M512 316 C569 366 688 395 679 516 C667 424 545 384 512 316 Z'),
    pEast,
  );

  // Integrated trim brackets at the base of the arch
  c.drawPath(
    _svgPath('M242 528 L345 516 378 538 355 566 316 566 327 690 377 735 269 735 Z'),
    pLeft,
  );
  c.drawPath(
    _svgPath('M782 528 L679 516 646 538 669 566 708 566 697 690 647 735 755 735 Z'),
    pRight,
  );
  c.drawPath(
    _svgPath(
      'M242 528 L345 516 378 538 298 554 313 686 377 735 269 735 Z '
      'M782 528 L679 516 646 538 726 554 711 686 647 735 755 735 Z',
    ),
    pBracket,
  );
  c.drawPath(
    _svgPath(
      'M242 528 L345 516 378 538 298 554 Z '
      'M782 528 L679 516 646 538 726 554 Z',
    ),
    pRay,
  );
  c.drawPath(
    _svgPath(
      'M269 735 L313 686 377 735 Z '
      'M755 735 L711 686 647 735 Z',
    ),
    pRay,
  );

  // Slim sculpted central waveform with clipped dimensional sheen
  final wave = _svgPath(
    'M358.0 627.0 C358.0 618.4 362.8 615.0 371.8 615.0 L403.3 615.0 '
    'C416.3 615.0 415.0 532.0 432.0 532.0 C449.0 532.0 447.7 612.0 460.7 612.0 '
    'L475.6 612.0 C492.0 612.0 490.4 455.0 512.0 455.0 C533.6 455.0 532.0 612.0 '
    '548.4 612.0 L563.3 612.0 C576.3 612.0 575.0 532.0 592.0 532.0 '
    'C609.0 532.0 607.7 615.0 620.7 615.0 L652.2 615.0 C661.2 615.0 666.0 618.4 '
    '666.0 627.0 C666.0 635.6 661.2 639.0 652.2 639.0 L620.7 639.0 '
    'C607.7 639.0 609.0 722.0 592.0 722.0 C575.0 722.0 576.3 642.0 563.3 642.0 '
    'L548.4 642.0 C532.0 642.0 533.6 799.0 512.0 799.0 C490.4 799.0 492.0 642.0 '
    '475.6 642.0 L460.7 642.0 C447.7 642.0 449.0 722.0 432.0 722.0 '
    'C415.0 722.0 416.3 639.0 403.3 639.0 L371.8 639.0 '
    'C362.8 639.0 358.0 635.6 358.0 627.0 Z',
  );
  c.drawPath(wave, pVoice);

  c.save();
  c.clipPath(wave);
  c.drawPath(
    _svgPath(
      'M512.0 455.0 C544.9 506.6 544.9 747.4 512.0 799.0 '
      'C522.6 704.4 515.5 549.6 512.0 455.0 Z',
    ),
    pBass,
  );
  c.drawPath(
    _svgPath(
      'M406.1 627.0 C419.1 532.0 444.9 532.0 441.2 722.0 '
      'C428.3 655.5 417.2 637.0 406.1 627.0 Z',
    ),
    pCurl,
  );
  c.drawPath(
    _svgPath(
      'M407.0 620.0 C415.4 532.0 448.6 532.0 457.0 620.0 '
      'C444.0 555.1 420.0 555.1 407.0 620.0 Z',
    ),
    pIce,
  );
  c.drawPath(
    _svgPath(
      'M480.3 620.0 C490.9 455.0 533.1 455.0 543.7 620.0 '
      'C527.3 484.4 496.7 484.4 480.3 620.0 Z',
    ),
    pIce,
  );
  c.drawPath(
    _svgPath(
      'M567.0 620.0 C575.4 532.0 608.6 532.0 617.0 620.0 '
      'C604.0 555.1 580.0 555.1 567.0 620.0 Z',
    ),
    pIce,
  );
  c.restore();
}

/// Minimal parser for absolute SVG path strings containing M, L, C, and Z.
Path _svgPath(String d) {
  final tokens = RegExp(r'[MLCZ]|-?\d+(?:\.\d+)?')
      .allMatches(d)
      .map((m) => m.group(0)!)
      .toList();
  final path = Path();
  var i = 0;
  var cmd = '';
  double next() => double.parse(tokens[i++]);
  while (i < tokens.length) {
    final t = tokens[i];
    if (t == 'M' || t == 'L' || t == 'C' || t == 'Z') {
      cmd = t;
      i++;
      if (cmd == 'Z') {
        path.close();
        continue;
      }
    }
    switch (cmd) {
      case 'M':
        path.moveTo(next(), next());
        cmd = 'L';
      case 'L':
        path.lineTo(next(), next());
      case 'C':
        path.cubicTo(next(), next(), next(), next(), next(), next());
      default:
        throw StateError('Unsupported SVG command: $cmd');
    }
  }
  return path;
}
