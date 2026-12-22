import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:quran_clipper/platform/ffmpeg_runner.dart';
import 'package:quran_clipper/services/stream_fetch.dart';

/// A local stand-in for YouTube's video servers. [behave] decides each reply.
class _Server {
  _Server(this.body);
  final Uint8List body;
  late HttpServer server;
  final ranges = <String?>[];
  late Future<void> Function(HttpRequest req, int index) behave;

  Uri get url => Uri.parse('http://127.0.0.1:${server.port}/videoplayback');

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      ranges.add(req.headers.value('range'));
      await behave(req, ranges.length - 1);
    });
  }

  /// Replies to the requested range properly (or, with [shift], with a part
  /// of the file starting that many bytes later, saying so in Content-Range).
  Future<void> serveRange(HttpRequest req, {int? stopAfter, int shift = 0}) async {
    final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(req.headers.value('range') ?? '')!;
    final from = int.parse(m.group(1)!) + shift;
    final to = m.group(2)!.isEmpty ? body.length - 1 : int.parse(m.group(2)!);
    final slice = body.sublist(from, to + 1);
    req.response
      ..statusCode = 206
      ..contentLength = slice.length
      ..headers.set('content-range', 'bytes $from-$to/${body.length}');
    if (stopAfter != null) {
      req.response.bufferOutput = false;
      req.response.add(slice.sublist(0, stopAfter));
      await req.response.flush();
      return; // Then goes quiet, holding the connection open.
    }
    req.response.add(slice);
    await req.response.close();
  }

  Future<void> close() => server.close(force: true);
}

void main() {
  late Directory dir;
  final body = Uint8List.fromList(List.generate(25000, (i) => i * 7 % 256));

  setUp(() => dir = Directory.systemTemp.createTempSync('qc_fetch'));
  tearDown(() => dir.delete(recursive: true));

  Future<_Server> serve(Future<void> Function(_Server s, HttpRequest req, int i) behave) async {
    final s = _Server(body);
    s.behave = (req, i) => behave(s, req, i);
    await s.start();
    addTearDown(s.close);
    return s;
  }

  Future<File> fetch(_Server s, {CancelHandle? cancel, List<int>? progress, int retries = 2}) async {
    final out = File('${dir.path}/out.part');
    await fetchInChunks(
      url: s.url,
      total: body.length,
      into: out,
      chunkSize: 10000,
      stallAfter: const Duration(milliseconds: 400),
      retries: retries,
      cancel: cancel,
      onBytes: progress?.add,
    );
    return out;
  }

  test('downloads in ranged pieces', () async {
    final s = await serve((s, req, i) => s.serveRange(req));
    final progress = <int>[];
    final out = await fetch(s, progress: progress);
    expect(out.readAsBytesSync(), body);
    expect(s.ranges, ['bytes=0-9999', 'bytes=10000-19999', 'bytes=20000-24999']);
    expect(progress.last, body.length);
  });

  test('a refusal is reported at once, not retried forever', () async {
    final s = await serve((s, req, i) async {
      req.response.statusCode = 403;
      await req.response.close();
    });
    await expectLater(fetch(s), throwsA(isA<StreamRefused>().having((e) => e.status, 'status', 403)));
    expect(s.ranges, hasLength(1));
  });

  test('rate limiting is reported as such', () async {
    final s = await serve((s, req, i) async {
      req.response.statusCode = 429;
      await req.response.close();
    });
    await expectLater(fetch(s), throwsA(isA<StreamRateLimited>()));
  });

  test('a server that never answers is given up on', () async {
    final s = await serve((s, req, i) async {}); // Never replies.
    final clock = Stopwatch()..start();
    await expectLater(fetch(s, retries: 1), throwsA(isA<StreamStalled>()));
    expect(clock.elapsed, lessThan(const Duration(seconds: 5)));
    expect(s.ranges, hasLength(2));
  });

  test('a reply that stops halfway carries on from where it got to', () async {
    final s = await serve((s, req, i) => s.serveRange(req, stopAfter: i == 0 ? 4000 : null));
    final progress = <int>[];
    final out = await fetch(s, progress: progress);
    expect(out.readAsBytesSync(), body);
    expect(s.ranges.take(2), ['bytes=0-9999', 'bytes=4000-13999']);
    expect(progress.first, 4000);
  });

  test('a server that ignores the range still gives the right file', () async {
    final s = await serve((s, req, i) async {
      req.response
        ..statusCode = 200
        ..contentLength = body.length
        ..add(body);
      await req.response.close();
    });
    final out = await fetch(s);
    expect(out.readAsBytesSync(), body);
    expect(s.ranges, hasLength(1));
  });

  test('a passing server error is retried', () async {
    final s = await serve((s, req, i) async {
      if (i == 0) {
        req.response.statusCode = 503;
        await req.response.close();
      } else {
        await s.serveRange(req);
      }
    });
    final out = await fetch(s);
    expect(out.readAsBytesSync(), body);
  });

  test('cancel works while waiting on a silent server', () async {
    final s = await serve((s, req, i) async {});
    final cancel = CancelHandle();
    Timer(const Duration(milliseconds: 150), cancel.cancel);
    final out = File('${dir.path}/out.part');
    final clock = Stopwatch()..start();
    await expectLater(
      fetchInChunks(url: s.url, total: body.length, into: out, stallAfter: const Duration(seconds: 30), cancel: cancel),
      throwsA(isA<CancelledException>()),
    );
    expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
  });

  test('a whole-file reply that ends early is not taken as complete', () async {
    final s = await serve((s, req, i) async {
      req.response
        ..statusCode = 200
        ..contentLength = 15000
        ..add(body.sublist(0, 15000));
      await req.response.close();
    });
    await expectLater(fetch(s), throwsA(isA<StreamStalled>().having((e) => e.got, 'got', 15000)));
  });

  test('a reply for the wrong part of the file is never written', () async {
    final s = await serve((s, req, i) => s.serveRange(req, shift: i == 0 ? 0 : 100));
    final out = File('${dir.path}/out.part');
    await expectLater(
      fetchInChunks(url: s.url, total: body.length, into: out, chunkSize: 10000, retries: 1,
          stallAfter: const Duration(milliseconds: 400)),
      throwsA(isA<StreamRangeMismatch>().having((e) => e.expected, 'expected', 10000)),
    );
    // Only the first, correct piece was written.
    expect(out.readAsBytesSync(), body.sublist(0, 10000));
  });

  test('a passing wrong range is retried and then the right bytes arrive', () async {
    final s = await serve((s, req, i) => s.serveRange(req, shift: i == 1 ? 100 : 0));
    final out = await fetch(s);
    expect(out.readAsBytesSync(), body);
    expect(s.ranges, ['bytes=0-9999', 'bytes=10000-19999', 'bytes=10000-19999', 'bytes=20000-24999']);
  });

  test('extra bytes past the expected size are not written', () async {
    final s = await serve((s, req, i) async {
      req.response
        ..statusCode = 200
        ..add([...body, 1, 2, 3]);
      await req.response.close();
    });
    final out = await fetch(s);
    expect(out.readAsBytesSync(), body);
  });

  group('partial replies must say what they carry', () {
    final abcdef = Uint8List.fromList('ABCDEF'.codeUnits);

    Future<void> reply206(HttpRequest req, List<int> data, {String? range}) async {
      req.response.statusCode = 206;
      if (range != null) req.response.headers.set('content-range', range);
      req.response
        ..contentLength = data.length
        ..add(data);
      await req.response.close();
    }

    Future<File> fetchSmall(_Server s, {int total = 6, int chunkSize = 3, int retries = 1}) async {
      final out = File('${dir.path}/small.part');
      await fetchInChunks(url: s.url, total: total, into: out, chunkSize: chunkSize, retries: retries,
          stallAfter: const Duration(milliseconds: 400));
      return out;
    }

    test('one with no Content-Range is refused, never written twice over', () async {
      // Each reply is "ABC" with no range: once accepted as ABCABC.
      final s = await serve((s, req, i) => reply206(req, abcdef.sublist(0, 3)));
      final out = File('${dir.path}/small.part');
      await expectLater(
        fetchInChunks(url: s.url, total: 6, into: out, chunkSize: 3, retries: 1, stallAfter: const Duration(milliseconds: 400)),
        throwsA(isA<StreamRangeMismatch>().having((e) => e.actual, 'actual', 'no Content-Range')),
      );
      expect(out.readAsBytesSync(), isEmpty);
    });

    test('when the size is not known beforehand, the first reply tells it, and the rest is fetched', () async {
      final s = await serve((s, req, i) async {
        final from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(req.headers.value('range')!)!.group(1)!);
        final to = min(from + 2, 5);
        await reply206(req, abcdef.sublist(from, to + 1), range: 'bytes $from-$to/6');
      });
      final out = await fetchSmall(s, total: 0);
      expect(String.fromCharCodes(out.readAsBytesSync()), 'ABCDEF');
      expect(s.ranges, ['bytes=0-', 'bytes=3-5']);
    });

    test('a size that is never stated is not guessed', () async {
      final s = await serve((s, req, i) => reply206(req, abcdef.sublist(0, 3), range: 'bytes 0-2/*'));
      await expectLater(fetchSmall(s, total: 0), throwsA(isA<StreamLengthUnknown>()));
    });

    test('malformed or impossible ranges are refused without crashing', () async {
      for (final range in ['bytes 99999999999999999999-2/6', 'bytes 0-2/x', 'bytes 2-0/6', 'bytes 0-6/6', 'items 0-2/6', 'bytes 0-2']) {
        final s = await serve((s, req, i) => reply206(req, abcdef.sublist(0, 3), range: range));
        await expectLater(fetchSmall(s), throwsA(isA<StreamRangeMismatch>()), reason: range);
      }
    });

    test('one that carries more than it said is refused, and the extra is never written', () async {
      final s = await serve((s, req, i) => reply206(req, abcdef.sublist(0, 5), range: 'bytes 0-2/6'));
      final out = File('${dir.path}/small.part');
      await expectLater(
        fetchInChunks(url: s.url, total: 6, into: out, chunkSize: 3, retries: 0, stallAfter: const Duration(milliseconds: 400)),
        throwsA(isA<StreamRangeMismatch>()),
      );
      expect(String.fromCharCodes(out.readAsBytesSync()), 'ABC');
    });

    test('one for a file of a different size is refused', () async {
      final s = await serve((s, req, i) => reply206(req, abcdef.sublist(0, 3), range: 'bytes 0-2/9'));
      await expectLater(fetchSmall(s), throwsA(isA<StreamRangeMismatch>()));
    });

    test('Content-Range is read strictly', () {
      expect(parseContentRange('bytes 0-2/6'), (start: 0, end: 2, total: 6));
      expect(parseContentRange(' bytes 10-19/* '), (start: 10, end: 19, total: null));
      for (final bad in [null, '', 'bytes */6', 'bytes 3-2/6', 'bytes 0-6/6', 'bytes -1-2/6', 'bytes 1e3-2/6', 'bytes ${'9' * 30}-1/2']) {
        expect(parseContentRange(bad), isNull, reason: bad);
      }
    });
  });
}
