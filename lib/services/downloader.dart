import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import '../platform/ffmpeg_runner.dart' show CancelHandle, CancelledException;
import 'stream_fetch.dart';
import 'android_youtube.dart';
import 'yt_dlp.dart';
export 'yt_dlp.dart' show DownloadException, DownloadProblem, VideoFormats;

class VideoMeta {
  const VideoMeta({required this.id, required this.title, required this.author, this.duration, this.problem});
  final String id;
  final String title;
  final String author;
  final Duration? duration;

  /// Why the real title couldn't be looked up, when it couldn't. For
  /// diagnostics: the download itself decides whether the video is available.
  final String? problem;
}

/// Said when YouTube has temporarily blocked this connection.
const rateLimitedMessage = 'YouTube is limiting requests from this connection for now, usually after a lot of '
    'tries in a short time. Wait a while (often under an hour), or switch between Wi-Fi and mobile data, '
    'then try again.';

/// Said when YouTube lets the app list a video but refuses to send it.
const refusedMessage = "YouTube is refusing to let this app download videos at the moment. It only sends "
    'the first few seconds unless an app passes its anti-bot checks. Save the video another way, then '
    'open the file here (or share it to Quran Clipper).';

/// Said when YouTube won't play this video at all.
const unplayableMessage = "This video can't be downloaded. It may be private, age-restricted, "
    'members-only or not available in your country.';

final _idPattern = RegExp(r'^[a-zA-Z0-9_-]{11}$');
const _youtubeHosts = {
  'youtube.com', 'www.youtube.com', 'm.youtube.com', 'music.youtube.com',
  'youtube-nocookie.com', 'www.youtube-nocookie.com',
};

/// Punctuation a sentence may put straight after a link.
final _trailingPunctuation = RegExp('[.,;:!?)\\]"\']+\$');

/// Uses bundled yt-dlp on Android, Windows and macOS. Android falls back
/// to youtube_explode only if the packaged runtime couldn't start.
class YouTubeDownloader {
  YouTubeDownloader({this.ytDlp, this.androidDownloader, bool? windows, bool? macos, bool? android})
      : windows = windows ?? Platform.isWindows, macos = macos ?? Platform.isMacOS,
        android = android ?? Platform.isAndroid;
  final YtDlp? ytDlp;
  final AndroidYouTube? androidDownloader;
  final bool windows;
  final bool macos;
  final bool android;

  Future<YtDlp?> _desktopDownloader() async {
    if (ytDlp != null) return ytDlp;
    final exe = await findYtDlp();
    return exe == null ? null : YtDlp(exe);
  }

  Future<YtDlp> _windowsDownloader() async => await _desktopDownloader() ??
      (throw DownloadException('The bundled YouTube downloader is missing. Reinstall the complete app package and try again.',
          problem: DownloadProblem.runtime));

  /// The video id in a YouTube link (or shared text containing one), or a
  /// bare 11-character id when [allowBareId] is set. Null otherwise.
  static String? parseId(String text, {bool allowBareId = true}) {
    final raw = text.trim();
    if (allowBareId && _idPattern.hasMatch(raw)) return raw;
    final links = RegExp(r'https?://[^\s<>]+').allMatches(raw);
    for (final match in links) {
      final id = _idFromLink(match.group(0)!.replaceFirst(_trailingPunctuation, ''));
      if (id != null) return id;
    }
    return null;
  }

  /// The video id in one link, or null. Anything else on the clipboard can be
  /// in the text too, so a link that is broken (say, "%FF", which isn't
  /// UTF-8) is skipped rather than allowed to stop the search.
  static String? _idFromLink(String link) {
    try {
      final uri = Uri.tryParse(link);
      if (uri == null || uri.userInfo.isNotEmpty) return null;
      // Only YouTube's own links are looked into any further.
      final host = uri.host.toLowerCase();
      if (host != 'youtu.be' && !_youtubeHosts.contains(host)) return null;
      final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
      String? id;
      if (host == 'youtu.be') {
        id = segments.firstOrNull;
      } else if (segments.length == 1 && segments.first == 'watch') {
        id = uri.queryParameters['v'];
      } else if (segments.length == 2 && const ['shorts', 'live', 'embed', 'v'].contains(segments.first)) {
        id = segments[1];
      }
      return id != null && _idPattern.hasMatch(id) ? id : null;
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  /// Like [parseId], but only from a link: an ordinary 11-letter word such as
  /// "recitations" on the clipboard isn't taken for a video id.
  static String? parseUrlId(String text) => parseId(text, allowBareId: false);

  /// Optional title preview. Never hold up extraction or retry a
  /// failed request. Only the validated ID goes to YouTube, not shared text.
  Future<String?> previewTitle(String id) async {
    if (!_idPattern.hasMatch(id)) return null;
    final client = http.Client();
    try {
      final url = Uri.https('www.youtube.com', '/oembed',
          {'url': 'https://www.youtube.com/watch?v=$id', 'format': 'json'});
      final response = await client.get(url).timeout(const Duration(seconds: 3));
      if (response.statusCode != 200) return null;
      final data = jsonDecode(utf8.decode(response.bodyBytes));
      if (data is Map && data['title'] is String) return data['title'] as String;
    } catch (_) {
      // yt-dlp supplies the definitive title, duration and any errors.
    } finally {
      client.close();
    }
    return null;
  }

  /// Ways of asking YouTube for the streams, tried in turn. In November 2026
  /// YouTube said "sign in to confirm you're not a bot" to the others, and
  /// sends only the first megabyte to this one: anything past that is a 403.
  static final clients = [YoutubeApiClient.androidSdkless];

  /// What each way of asking ran into on the last download, for diagnosing.
  final attempts = <String>[];

  static String _clientName(YoutubeApiClient c) =>
      (((c.payload['context'] as Map?)?['client'] as Map?)?['clientName'] ?? '?').toString();

  /// Headers for downloading a stream that [client] listed: the library's own,
  /// with the client's user agent when it has one, as its app would send.
  static Map<String, String> streamHeaders(YoutubeApiClient client) {
    final ua = ((client.payload['context'] as Map?)?['client'] as Map?)?['userAgent'] as String?;
    return {...YoutubeHttpClient.defaultHeaders, 'user-agent': ?ua};
  }

  /// The video's title, author and length. Optional: when the lookup fails a
  /// fallback title is used and the download decides availability, except
  /// when YouTube has refused outright (sign-in or rate limit), which the
  /// download would only run into again.
  Future<VideoMeta> fetchMeta(String id, {CancelHandle? cancel}) async {
    if (cancel?.cancelled ?? false) throw CancelledException();
    if (android) {
      try {
        return _metaFrom(id, await (androidDownloader ?? AndroidYouTube()).metadata(id, cancel: cancel));
      } on CancelledException {
        rethrow;
      } on DownloadException catch (e) {
        if (e.definitive) rethrow;
        return VideoMeta(id: id, title: 'YouTube $id', author: '', problem: e.detail ?? e.message);
      } catch (e) {
        return VideoMeta(id: id, title: 'YouTube $id', author: '', problem: '$e');
      }
    }
    if (windows || macos) return _desktopMeta(await _windowsDownloader(), id, cancel);
    final yt = YoutubeExplode();
    try {
      final v = await yt.videos.get(id).timeout(const Duration(seconds: 30));
      if (cancel?.cancelled ?? false) throw CancelledException();
      return VideoMeta(id: id, title: v.title, author: v.author, duration: v.duration);
    } on CancelledException {
      rethrow;
    } catch (e) {
      final desktop = await _desktopDownloader();
      if (desktop != null) return _desktopMeta(desktop, id, cancel);
      // A title lookup is optional: the actual download reports availability.
      return VideoMeta(id: id, title: 'YouTube $id', author: '', problem: '$e');
    } finally {
      yt.close();
    }
  }

  static VideoMeta _metaFrom(String id, Map<String, dynamic> meta) => VideoMeta(
        id: id,
        title: meta['title'] is String ? meta['title'] as String : 'YouTube $id',
        author: meta['uploader'] is String ? meta['uploader'] as String : '',
        duration: meta['duration'] is num && (meta['duration'] as num).isFinite
            ? Duration(milliseconds: ((meta['duration'] as num) * 1000).round())
            : null,
      );

  Future<VideoMeta> _desktopMeta(YtDlp downloader, String id, CancelHandle? cancel) async {
    try {
      return _metaFrom(id, await downloader.metadata(id, cancel: cancel));
    } on CancelledException {
      rethrow;
    } on DownloadException catch (e) {
      if (e.definitive) rethrow;
      return VideoMeta(id: id, title: 'YouTube $id', author: '', problem: e.detail ?? e.message);
    } catch (e) {
      return VideoMeta(id: id, title: 'YouTube $id', author: '', problem: '$e');
    }
  }

  /// Android's packaged downloader couldn't run: tries the built-in Dart
  /// downloader, and if that fails too, says why both failed instead of
  /// hiding the first problem behind the second.
  Future<String> _androidFallback(AndroidRuntimeException native, String id, Directory dir,
      {required bool video, int maxHeight = 1080, void Function(double)? onProgress, CancelHandle? cancel}) async {
    try {
      return await _explode(id, dir, video: video, maxHeight: maxHeight, onProgress: onProgress, cancel: cancel);
    } on CancelledException {
      rethrow;
    } catch (fallback) {
      final why = fallback is DownloadException ? fallback.message : '$fallback';
      final fallbackDetail = fallback is DownloadException ? (fallback.detail ?? fallback.message) : '$fallback';
      throw AndroidRuntimeException(
        '${native.message}\n\nThe built-in fallback downloader also failed: $why',
        detail: [native.detail ?? native.message, 'Fallback: $fallbackDetail'].join('\n'),
      );
    }
  }

  /// Saves the best audio-only stream into [dir] and returns the path.
  Future<String> downloadAudio(String id, Directory dir,
      {void Function(double fraction)? onProgress, CancelHandle? cancel,
      void Function(VideoMeta)? onMetadata, VideoFormats? formats}) async {
    void metadata(String line) {
      if (onMetadata == null || (cancel?.cancelled ?? false)) return;
      try {
        final data = jsonDecode(line);
        if (data is Map<String, dynamic> && data['title'] is String && (data['title'] as String).isNotEmpty) {
          onMetadata(_metaFrom(id, data));
        }
      } on FormatException {
        // Don't lose a playable download over bad metadata.
      }
    }

    if (android) {
      try {
        return await (androidDownloader ?? AndroidYouTube()).download(id, dir,
            video: false, onProgress: onProgress, cancel: cancel, onMetadata: metadata, formats: formats);
      } on CancelledException {
        rethrow;
      } on AndroidRuntimeException catch (e) {
        return _androidFallback(e, id, dir, video: false, onProgress: onProgress, cancel: cancel);
      }
    }
    if (windows || macos) {
      return (await _windowsDownloader()).download(id, dir,
          video: false, onProgress: onProgress, cancel: cancel, onMetadata: metadata, formats: formats);
    }
    if (onMetadata != null) onMetadata(await fetchMeta(id, cancel: cancel));
    try {
      return await _explode(id, dir, video: false, onProgress: onProgress, cancel: cancel);
    } on CancelledException {
      rethrow;
    } catch (e) {
      final ytdlp = await _desktopDownloader();
      if (ytdlp == null) throw e is DownloadException ? e : DownloadException('YouTube download failed: $e');
      return ytdlp.download(id, dir, video: false, onProgress: onProgress, cancel: cancel);
    }
  }

  /// Saves a video-only stream (no sound) up to [maxHeight] into [dir].
  Future<String> downloadVideo(String id, Directory dir,
      {int maxHeight = 1080, void Function(double fraction)? onProgress, CancelHandle? cancel,
      VideoFormats? formats}) async {
    if (android) {
      try {
        return await (androidDownloader ?? AndroidYouTube()).download(id, dir,
            video: true, maxHeight: maxHeight, onProgress: onProgress, cancel: cancel, formats: formats);
      } on CancelledException {
        rethrow;
      } on AndroidRuntimeException catch (e) {
        return _androidFallback(e, id, dir, video: true, maxHeight: maxHeight,
            onProgress: onProgress, cancel: cancel);
      }
    }
    if (windows || macos) {
      return (await _windowsDownloader()).download(id, dir,
          video: true, maxHeight: maxHeight, onProgress: onProgress, cancel: cancel, formats: formats);
    }
    try {
      return await _explode(id, dir, video: true, maxHeight: maxHeight, onProgress: onProgress, cancel: cancel);
    } on CancelledException {
      rethrow;
    } catch (e) {
      final ytdlp = await _desktopDownloader();
      if (ytdlp == null) throw e is DownloadException ? e : DownloadException('YouTube video download failed: $e');
      return ytdlp.download(id, dir, video: true, maxHeight: maxHeight, onProgress: onProgress, cancel: cancel);
    }
  }

  Future<String> _explode(String id, Directory dir,
      {required bool video, int maxHeight = 1080, void Function(double)? onProgress, CancelHandle? cancel}) async {
    Object? lastProblem;
    var limited = false;
    var unplayable = 0;
    attempts.clear();
    for (final client in clients) {
      void note(Object what) => attempts.add('${_clientName(client)}: ${what.toString().split('\n').first}');
      if (cancel?.cancelled ?? false) throw CancelledException();
      final yt = YoutubeExplode();
      File? part;
      try {
        final StreamManifest manifest;
        try {
          // The watch page was already loaded for the title; asking for it
          // again only adds to what YouTube counts towards its limit.
          manifest = await yt.videos.streamsClient
              .getManifest(id, ytClients: [client], requireWatchPage: false)
              .timeout(const Duration(seconds: 30));
        } on RequestLimitExceededException catch (e) {
          note(e);
          limited = true;
          break;
        } on VideoUnplayableException catch (e) {
          // One way of asking can be told "unplayable" while another works.
          note(e);
          unplayable++;
          lastProblem = e;
          continue;
        } catch (e) {
          note(e);
          lastProblem = e;
          continue;
        }
        final info = video ? _pickVideo(manifest, maxHeight) : _pickAudio(manifest);
        if (info == null) {
          note('no suitable stream');
          continue;
        }

        final ext = info.container.name;
        final file = File(p.join(dir.path, video ? 'video.$ext' : 'audio.$ext'));
        part = File('${file.path}.part');
        final total = info.size.totalBytes;
        await fetchInChunks(
          url: info.url,
          total: total,
          into: part,
          headers: streamHeaders(client),
          cancel: cancel,
          onBytes: (got) => total > 0 ? onProgress?.call(got / total) : null,
        );
        if (await file.exists()) await file.delete();
        await part.rename(file.path);
        note('ok');
        return file.path;
      } on CancelledException {
        rethrow;
      } on StreamRateLimited catch (e) {
        note(e);
        limited = true;
        break;
      } catch (e) {
        note(e);
        lastProblem = e;
      } finally {
        yt.close();
        if (part != null && await part.exists()) {
          try {
            await part.delete();
          } catch (_) {}
        }
      }
    }
    if (cancel?.cancelled ?? false) throw CancelledException();
    final detail = attempts.join('\n');
    if (limited) throw DownloadException(rateLimitedMessage, detail: detail, problem: DownloadProblem.rateLimited);
    if (unplayable == clients.length) {
      throw DownloadException(unplayableMessage, detail: detail, problem: DownloadProblem.unavailable);
    }
    if (lastProblem is StreamRefused) throw DownloadException(refusedMessage, detail: detail);
    // youtube_explode itself can probe a missing stream URL with HEAD
    // before returning the manifest. Keep the Dart error in diagnostics.
    if (lastProblem is ArgumentError || lastProblem is FormatException) {
      throw DownloadException('YouTube returned unusable stream information. Try again later or open a local file.',
          detail: detail);
    }
    throw DownloadException("YouTube wouldn't let the app download this ${video ? 'video' : 'audio'}"
        "${lastProblem == null ? '' : ' ($lastProblem)'}. Try again later, or save it another way and open the file.",
        detail: detail);
  }

  static bool _hasStreamUrl(StreamInfo stream) =>
      stream.url.host.isNotEmpty && (stream.url.isScheme('https') || stream.url.isScheme('http'));

  static StreamInfo? _pickAudio(StreamManifest manifest) {
    final audio = manifest.audioOnly.where(_hasStreamUrl).toList();
    if (audio.isEmpty) return null;
    final mp4 = audio.where((s) => s.container == StreamContainer.mp4).toList();
    return (mp4.isNotEmpty ? mp4 : audio).withHighestBitrate();
  }

  static StreamInfo? _pickVideo(StreamManifest manifest, int maxHeight) {
    final candidates = manifest.videoOnly.where((s) => _hasStreamUrl(s) && s.videoResolution.height <= maxHeight).toList();
    if (candidates.isEmpty) return null;
    // Prefer H.264 (every device decodes it), then VP9, then AV1; tallest first.
    int codecRank(VideoOnlyStreamInfo s) {
      final c = s.videoCodec.toLowerCase();
      if (c.startsWith('avc1')) return 3;
      if (c.startsWith('vp9') || c.startsWith('vp09')) return 2;
      return 1;
    }

    candidates.sort((a, b) {
      final byCodec = codecRank(b) - codecRank(a);
      if (byCodec != 0) return byCodec;
      return b.videoResolution.height.compareTo(a.videoResolution.height);
    });
    return candidates.first;
  }
}
