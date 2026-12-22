import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:googleapis/youtube/v3.dart' as yt;
import 'package:googleapis_auth/auth_io.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import '../core/mime.dart';
import '../platform/stay_awake.dart';
import 'storage.dart';

class PlaylistRef {
  const PlaylistRef(this.id, this.title, this.privacy);
  final String id;
  final String title;
  final String privacy;
}

/// What an upload produced. The video is on YouTube even when adding it to
/// the playlist failed ([playlistError]), so that can be retried on its own.
class UploadResult {
  const UploadResult({required this.videoId, this.playlistId, this.playlistError});
  final String videoId;
  final String? playlistId;
  final Object? playlistError;
}

/// YouTube categories offered for uploads.
const youtubeCategories = {
  '27': 'Education',
  '22': 'People & Blogs',
  '29': 'Nonprofits & Activism',
  '10': 'Music',
};

/// [title] as YouTube accepts it: no angle brackets, at most 100 characters.
String youtubeTitle(String title, {String fallback = 'Recitation'}) {
  final cleaned = title.replaceAll(RegExp('[<>]'), '').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (cleaned.isEmpty) return fallback;
  final runes = cleaned.runes.toList();
  return runes.length > 100 ? String.fromCharCodes(runes.take(100)).trim() : cleaned;
}

/// Whether [e] means Google no longer accepts the saved sign-in, as opposed
/// to a passing problem (a 5xx, a dropped connection) that mustn't sign out.
bool isSignInRejected(Object e) {
  if (e is AccessDeniedException) return true;
  if (e is ServerRequestFailedException) {
    final text = '${e.message} ${e.responseContent}';
    return e.statusCode == 401 || text.contains('invalid_grant') || text.contains('unauthorized_client');
  }
  if (e is yt.DetailedApiRequestError) return e.status == 401;
  return false;
}

class YouTubeAuthException implements Exception {
  YouTubeAuthException(this.message);
  final String message;
  @override
  String toString() => message;
}

// On Android a link can switch straight back to the app.
final _backToApp = Platform.isAndroid
    ? '<p><a class="btn" href="intent:#Intent;action=android.intent.action.MAIN;'
        'category=android.intent.category.LAUNCHER;package=app.quranclipper.quran_clipper;end">'
        'Back to Quran Clipper</a></p>'
    : '';

final _postAuthPage = '''<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Quran Clipper</title>
<style>body{font-family:system-ui,sans-serif;background:#0b2a24;color:#f4efe2;display:grid;place-items:center;height:100vh;margin:0;text-align:center}
h1{font-weight:600}p{color:#bfd3cc}
.btn{display:inline-block;margin-top:12px;padding:14px 28px;border-radius:999px;background:#c9a75a;color:#0b2a24;font-weight:600;text-decoration:none}</style></head>
<body><div><h1>Signed in ✓</h1><p>You can close this tab and go back to Quran Clipper.</p>$_backToApp</div></body></html>''';

/// Google sign-in (loopback OAuth, same flow on every platform) and YouTube
/// Data API calls.
class YouTubeService {
  YouTubeService._() : _testClient = null;

  /// For tests: a stand-in for the real service, or the real one sending its
  /// requests to [client].
  @visibleForTesting
  YouTubeService.forTesting({http.Client? client}) : _testClient = client;

  static final instance = YouTubeService._();

  final http.Client? _testClient;
  AutoRefreshingAuthClient? _client;
  StreamSubscription<AccessCredentials>? _updates;
  String? channelTitle;

  SettingsStore get _settings => SettingsStore.instance;

  bool get isConfigured => _settings.googleClientId.isNotEmpty;
  bool get isSignedIn => _settings.googleCredentials != null;

  ClientId get _clientId =>
      ClientId(_settings.googleClientId, _settings.googleClientSecret.isEmpty ? null : _settings.googleClientSecret);

  static const _scopes = [yt.YouTubeApi.youtubeScope];

  /// Reads a client_secret_*.json downloaded from Google Cloud.
  static (String id, String secret) parseClientSecretJson(String text) {
    final j = jsonDecode(text) as Map<String, dynamic>;
    final inner = (j['installed'] ?? j['web'] ?? j) as Map<String, dynamic>;
    final id = inner['client_id'] as String?;
    if (id == null) throw const FormatException('No client_id in that file.');
    return (id, (inner['client_secret'] as String?) ?? '');
  }

  /// Opens Google's sign-in page in the browser. Google then redirects to a
  /// small web server this app runs on localhost, so the app must stay awake
  /// while the browser is in front.
  Future<void> signIn() async {
    if (!isConfigured) throw YouTubeAuthException('Add your Google OAuth client in Settings first.');
    final base = http.Client();
    try {
      final creds = await StayAwake.during(
        'Waiting for Google sign-in…',
        () => obtainAccessCredentialsViaUserConsent(
          _clientId,
          _scopes,
          base,
          (url) => launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication),
          customPostAuthPage: _postAuthPage,
        ).timeout(const Duration(minutes: 5), onTimeout: () => throw YouTubeAuthException('Sign-in timed out.')),
      );
      // Without a refresh token the sign-in would stop working within the hour.
      if (creds.refreshToken == null || creds.refreshToken!.isEmpty) {
        throw YouTubeAuthException('Google did not allow a lasting sign-in. Remove Quran Clipper from your '
            "Google account's third-party access, then sign in again.");
      }
      _attach(creds);
      try {
        await _settings.setGoogleCredentials(jsonEncode(creds.toJson()));
      } catch (e) {
        // Signed in for now, but say that it won't last.
        throw YouTubeAuthException('Signed in, but this device could not save the sign-in, so you will be asked '
            'to sign in again next time ($e).');
      }
      await loadChannel();
    } finally {
      base.close();
    }
  }

  /// Signs out at once. Completes when the saved sign-in is gone from the
  /// device, and fails if it couldn't be removed, so that can be said.
  Future<void> signOut() async {
    await _updates?.cancel();
    _updates = null;
    _client?.close();
    _client = null;
    channelTitle = null;
    await _settings.setGoogleCredentials(null);
  }

  void _attach(AccessCredentials creds) {
    _updates?.cancel();
    _client?.close();
    _client = autoRefreshingClient(_clientId, creds, http.Client());
    // Refreshed tokens: the refresh token itself doesn't change, so a failure
    // to save one only means another refresh next time.
    _updates = _client!.credentialUpdates.listen((c) => unawaited(_settings
        .setGoogleCredentials(jsonEncode(c.toJson()))
        .catchError((Object e) => debugPrint('Could not save refreshed sign-in: $e'))));
  }

  Future<yt.YouTubeApi> _api() async {
    if (_testClient != null) return yt.YouTubeApi(_testClient);
    if (_client == null) {
      final saved = _settings.googleCredentials;
      if (saved == null) throw YouTubeAuthException('Sign in to YouTube first.');
      _attach(AccessCredentials.fromJson(jsonDecode(saved) as Map<String, dynamic>));
    }
    return yt.YouTubeApi(_client!);
  }

  /// Runs [fn]; if Google rejected the saved login (expired after 7 days in
  /// Testing mode, or revoked), forgets it so the user is asked to sign in.
  /// Anything else, such as a server error, is passed on with the sign-in
  /// kept.
  Future<T> _guard<T>(Future<T> Function(yt.YouTubeApi api) fn) async {
    try {
      return await fn(await _api());
    } catch (e) {
      if (!isSignInRejected(e)) rethrow;
      Object? notRemoved;
      try {
        await signOut();
      } catch (removing) {
        notRemoved = removing;
      }
      throw YouTubeAuthException('Your Google sign-in expired. Please sign in again.'
          '${notRemoved == null ? '' : ' (The old sign-in could not be removed from this device: $notRemoved)'}');
    }
  }

  Future<String?> loadChannel() => _guard((api) async {
        final r = await api.channels.list(['snippet'], mine: true);
        channelTitle = r.items?.firstOrNull?.snippet?.title;
        return channelTitle;
      });

  Future<List<PlaylistRef>> playlists() => _guard((api) async {
        final out = <PlaylistRef>[];
        String? page;
        do {
          final r = await api.playlists.list(['snippet', 'status'], mine: true, maxResults: 50, pageToken: page);
          for (final p in r.items ?? <yt.Playlist>[]) {
            out.add(PlaylistRef(p.id!, p.snippet?.title ?? '(untitled)', p.status?.privacyStatus ?? ''));
          }
          page = r.nextPageToken;
        } while (page != null);
        out.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
        return out;
      });

  Future<PlaylistRef> createPlaylist(String title, {String privacy = 'private'}) => _guard((api) async {
        final p = await api.playlists.insert(
          yt.Playlist(
            snippet: yt.PlaylistSnippet(title: title),
            status: yt.PlaylistStatus(privacyStatus: privacy),
          ),
          ['snippet', 'status'],
        );
        return PlaylistRef(p.id!, title, privacy);
      });

  /// Uploads [file]. Once YouTube has the video, a failure to add it to
  /// [playlistId] is reported in the result instead of thrown, so the video
  /// isn't uploaded twice. [madeForKids] is the uploader's own answer to
  /// YouTube's audience question, so it has no default.
  Future<UploadResult> upload({
    required File file,
    required String title,
    required bool madeForKids,
    String description = '',
    String privacy = 'private',
    String categoryId = '27',
    String? playlistId,
    void Function(double fraction)? onProgress,
  }) =>
      StayAwake.during('Uploading to YouTube…', () async {
        final videoId = await _upload(file, title, description, privacy, categoryId, madeForKids, onProgress);
        if (playlistId == null) return UploadResult(videoId: videoId);
        try {
          await addToPlaylist(videoId, playlistId);
          return UploadResult(videoId: videoId, playlistId: playlistId);
        } catch (e) {
          return UploadResult(videoId: videoId, playlistId: playlistId, playlistError: e);
        }
      });

  Future<void> addToPlaylist(String videoId, String playlistId) => _guard((api) async {
        await api.playlistItems.insert(
          yt.PlaylistItem(
            snippet: yt.PlaylistItemSnippet(
              playlistId: playlistId,
              resourceId: yt.ResourceId(kind: 'youtube#video', videoId: videoId),
            ),
          ),
          ['snippet'],
        );
      });

  Future<String> _upload(File file, String title, String description, String privacy, String categoryId,
          bool madeForKids, void Function(double fraction)? onProgress) =>
      _guard((api) async {
        final length = await file.length();
        if (length <= 0) throw FileSystemException('The video file is empty.', file.path);
        var sent = 0;
        final stream = file.openRead().map((chunk) {
          sent += chunk.length;
          onProgress?.call((sent / length).clamp(0.0, 1.0));
          return chunk;
        });
        final video = await api.videos.insert(
          yt.Video(
            snippet: yt.VideoSnippet(
              title: youtubeTitle(title),
              description: description,
              categoryId: youtubeCategories.containsKey(categoryId) ? categoryId : '27',
            ),
            status: yt.VideoStatus(privacyStatus: privacy, selfDeclaredMadeForKids: madeForKids),
          ),
          ['snippet', 'status'],
          uploadMedia: yt.Media(stream, length, contentType: mimeTypeFor(file.path)),
          uploadOptions: yt.ResumableUploadOptions(chunkSize: 8 * 1024 * 1024),
          notifySubscribers: false,
        );
        final id = video.id;
        if (id == null) throw StateError('YouTube did not return the new video.');
        return id;
      });
}
