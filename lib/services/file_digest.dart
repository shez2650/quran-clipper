import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../core/sha256.dart';

/// The SHA-256 of the file at [path]. Read a megabyte at a time and away
/// from the main isolate, as exports can be hundreds of megabytes.
Future<String> fileDigest(String path) => Isolate.run(() {
      final file = File(path).openSync();
      try {
        final sha = Sha256();
        final buffer = Uint8List(1 << 20);
        for (var n = file.readIntoSync(buffer); n > 0; n = file.readIntoSync(buffer)) {
          sha.add(buffer, n);
        }
        return sha.close();
      } finally {
        file.closeSync();
      }
    });
