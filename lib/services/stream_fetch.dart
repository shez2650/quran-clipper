import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../platform/ffmpeg_runner.dart' show CancelHandle, CancelledException;

/// YouTube said no to this stream (403 and the like). Another way of asking
/// may still work.
class StreamRefused implements Exception {
  StreamRefused(this.status);
  final int status;
  @override
  String toString() => 'YouTube refused the download (HTTP $status).';
}

/// YouTube is limiting requests from this connection.
class StreamRateLimited implements Exception {
  @override
  String toString() => 'YouTube is limiting downloads from this connection.';
}

/// Nothing arrived for too long, even after retrying.
class StreamStalled implements Exception {
  StreamStalled(this.got, this.total);
  final int got;
  final int total;
  @override
  String toString() => 'The download stopped arriving ($got of $total bytes).';
}

/// The server answered a ranged request with a different part of the file,
/// or without saying which part (or how much of it) it sent.
class StreamRangeMismatch implements Exception {
  StreamRangeMismatch(this.expected, this.actual);
  final int expected;
  final String actual;
  @override
  String toString() => 'YouTube sent the wrong part of the file (asked from byte $expected, got "$actual").';
}

/// The server never said how big the file is, so there's no telling whether
/// all of it arrived.
class StreamLengthUnknown implements Exception {
  @override
  String toString() => 'YouTube did not say how big the file is, so the download could not be checked.';
}

/// A `Content-Range: bytes <start>-<end>/<total or *>` header, read without
/// ever throwing: null when it isn't one.
({int start, int end, int? total})? parseContentRange(String? header) {
  if (header == null) return null;
  final m = RegExp(r'^\s*bytes\s+(\d{1,18})-(\d{1,18})/(\d{1,18}|\*)\s*$').firstMatch(header);
  if (m == null) return null;
  final start = int.tryParse(m.group(1)!), end = int.tryParse(m.group(2)!);
  final total = m.group(3) == '*' ? null : int.tryParse(m.group(3)!);
  if (start == null || end == null || end < start || (m.group(3) != '*' && (total == null || end >= total))) return null;
  return (start: start, end: end, total: total);
}

/// Downloads [url] into [into] in ranged pieces, checking every answer.
///
/// Unlike youtube_explode's own download, a refusal is reported straight away
/// instead of being retried forever, and a connection that goes quiet for
/// [stallAfter] is retried and then given up on. [cancel] is honoured at any
/// point, including while waiting for a reply.
///
/// Every partial (206) reply must say which bytes it carries, starting where
/// the file has got to, and carry no more than that; one that doesn't is
/// retried and then reported as [StreamRangeMismatch]. The result is exactly
/// the file's size, as given by [total] or, when that's 0 (unknown), by the
/// first reply: a download that can't get all of it throws [StreamStalled],
/// and one whose size is never stated throws [StreamLengthUnknown].
Future<void> fetchInChunks({
  required Uri url,
  required int total,
  required File into,
  Map<String, String> headers = const {},
  http.Client? client,
  void Function(int got)? onBytes,
  CancelHandle? cancel,
  Duration stallAfter = const Duration(seconds: 20),
  int chunkSize = 10 * 1024 * 1024,
  int retries = 3,
}) async {
  final http_ = client ?? http.Client();
  final sink = into.openWrite();
  var got = 0;
  var size = total;
  try {
    var failures = 0;
    while (size <= 0 || got < size) {
      final to = size > 0 ? (got + chunkSize > size ? size : got + chunkSize) - 1 : null;
      final before = got;
      try {
        final whole = await _fetchRange(
          http_,
          url,
          headers,
          from: got,
          to: to,
          stallAfter: stallAfter,
          cancel: cancel,
          onSize: (n, {whole = false}) {
            if (size <= 0) {
              size = n;
            } else if (n != size && !whole) {
              throw StreamRangeMismatch(got, 'a file of $n bytes, not $size');
            }
          },
          onData: (data) {
            // Never more than the file is meant to have.
            if (size > 0 && got + data.length > size) data = data.sublist(0, size - got);
            if (data.isEmpty) return;
            sink.add(data);
            got += data.length;
            onBytes?.call(got);
          },
        );
        failures = 0;
        // A whole-file reply is all the server has: done, or short.
        if (whole) break;
        if (size <= 0) throw StreamLengthUnknown();
        if (got >= size) break;
        if (got == before) throw StreamStalled(got, size);
      } on _Quiet {
        failures++;
        if (failures > retries) throw StreamStalled(got, size);
        await Future<void>.delayed(const Duration(milliseconds: 500));
      } on _ServerError {
        failures++;
        if (failures > retries) throw StreamStalled(got, size);
        await Future<void>.delayed(Duration(seconds: failures));
      } on StreamRangeMismatch {
        failures++;
        if (failures > retries) rethrow;
        await Future<void>.delayed(Duration(seconds: failures));
      } on SocketException {
        failures++;
        if (failures > retries) rethrow;
        await Future<void>.delayed(Duration(seconds: failures));
      } on http.ClientException {
        failures++;
        if (failures > retries) rethrow;
        await Future<void>.delayed(Duration(seconds: failures));
      }
    }
    // The server said it was finished, but not everything arrived.
    if (size > 0 && got < size) throw StreamStalled(got, size);
  } finally {
    await sink.close();
    if (client == null) http_.close();
  }
}

class _Quiet implements Exception {}

class _ServerError implements Exception {}

/// Fetches bytes [from]..[to] (to the end when [to] is null). Returns true
/// when the server sent the whole file (HTTP 200) instead of a range.
/// [onSize] hears the file's size whenever a reply states it.
Future<bool> _fetchRange(
  http.Client client,
  Uri url,
  Map<String, String> headers, {
  required int from,
  required int? to,
  required Duration stallAfter,
  required void Function(List<int> data) onData,
  required void Function(int size, {bool whole}) onSize,
  CancelHandle? cancel,
}) async {
  final done = Completer<bool>();
  var lastData = DateTime.now();
  StreamSubscription<List<int>>? sub;

  void fail(Object e) {
    if (!done.isCompleted) done.completeError(e);
  }

  // One watchdog covers waiting for the reply and waiting for data.
  final watchdog = Timer.periodic(const Duration(milliseconds: 200), (_) {
    if (cancel?.cancelled ?? false) {
      fail(CancelledException());
    } else if (DateTime.now().difference(lastData) > stallAfter) {
      fail(_Quiet());
    }
  });

  final req = http.Request('GET', url)
    ..headers.addAll(headers)
    ..headers['range'] = 'bytes=$from-${to ?? ''}';
  client.send(req).then((r) {
    if (done.isCompleted) {
      // Gave up waiting before the reply came: let the connection go.
      r.stream.listen(null).cancel();
      return;
    }
    if (r.statusCode == 429) return fail(StreamRateLimited());
    if (r.statusCode >= 500) return fail(_ServerError());
    if (r.statusCode >= 400) return fail(StreamRefused(r.statusCode));
    // 200 means the whole file came back, not just the range asked for.
    final whole = r.statusCode == 200;
    // How many bytes this reply may carry, for a 206.
    int? allowed;
    try {
      if (r.statusCode == 206) {
        // "bytes 1000-1999/5000": it must say so, and start where this piece starts.
        final header = r.headers['content-range'];
        final range = parseContentRange(header);
        if (range == null || range.start != from) {
          r.stream.listen(null).cancel();
          return fail(StreamRangeMismatch(from, header ?? 'no Content-Range'));
        }
        if (range.total != null) onSize(range.total!);
        allowed = range.end - range.start + 1;
      } else if (whole) {
        // Only to learn the size: a whole file that is shorter than expected
        // is found out when it ends.
        final length = r.contentLength;
        if (length != null && length > 0) onSize(length, whole: true);
      } else {
        r.stream.listen(null).cancel();
        return fail(StreamRangeMismatch(from, 'HTTP ${r.statusCode}'));
      }
    } catch (e) {
      r.stream.listen(null).cancel();
      return fail(e);
    }
    var skip = whole ? from : 0;
    var received = 0;
    lastData = DateTime.now();
    sub = r.stream.listen(
      (data) {
        if (done.isCompleted) return;
        lastData = DateTime.now();
        if (skip > 0) {
          if (data.length <= skip) {
            skip -= data.length;
            return;
          }
          data = data.sublist(skip);
          skip = 0;
        }
        final limit = allowed;
        if (limit != null && received + data.length > limit) {
          // More than it said it was sending: none of the extra is kept.
          final fits = limit - received;
          if (fits > 0) onData(data.sublist(0, fits));
          received = limit;
          return fail(StreamRangeMismatch(from, 'more than the $limit bytes it said it was sending'));
        }
        received += data.length;
        onData(data);
      },
      onError: fail,
      onDone: () {
        if (!done.isCompleted) done.complete(whole);
      },
      cancelOnError: true,
    );
  }, onError: fail);

  try {
    return await done.future;
  } finally {
    watchdog.cancel();
    await sub?.cancel();
  }
}
