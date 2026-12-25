import 'dart:typed_data';

const _red = 0, _blue = 1;

/// One red pixel.
final redGif = _gif([_red]);

/// One blue pixel.
final blueGif = _gif([_blue]);

/// One pixel that turns from red to blue and back, ten times a second.
final redThenBlueGif = _gif([_red, _blue]);

Uint8List _gif(List<int> frames) => Uint8List.fromList([
      ...'GIF89a'.codeUnits,
      1, 0, 1, 0, 0x80, 0, 0, // 1 x 1, with two colours:
      0xFF, 0, 0, 0, 0, 0xFF,
      if (frames.length > 1) ...[0x21, 0xFF, 11, ...'NETSCAPE2.0'.codeUnits, 3, 1, 0, 0, 0], // For ever.
      for (final colour in frames) ...[
        0x21, 0xF9, 4, 0, 10, 0, 0, 0, // Shown for 10 hundredths of a second.
        0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0,
        2, 2, 0x44 | colour << 3, 1, 0,
      ],
      0x3B,
    ]);
