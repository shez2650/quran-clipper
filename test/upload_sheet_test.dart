import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:quran_clipper/services/youtube_service.dart';
import 'package:quran_clipper/ui/upload_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// YouTube as the sheet sees it, with uploads and playlist steps the test
/// finishes by hand.
class _FakeYouTube extends YouTubeService {
  _FakeYouTube() : super.forTesting();

  bool signedIn = true;
  int uploads = 0, signIns = 0, playlistAdds = 0;
  String? sentPrivacy;
  bool? sentMadeForKids;
  String? sentPlaylistId;
  Completer<UploadResult> uploadDone = Completer<UploadResult>();
  final addedVideos = <String>[];
  String channel = 'My channel';
  Object? channelError;
  Object? playlistsError;
  Completer<List<PlaylistRef>>? playlistsGate;
  Completer<void>? playlistStep;
  Object? playlistError;

  @override
  bool get isConfigured => true;

  @override
  bool get isSignedIn => signedIn;

  @override
  Future<String?> loadChannel() async {
    if (channelError case final e?) throw e;
    return channelTitle = channel;
  }

  @override
  Future<List<PlaylistRef>> playlists() async {
    if (playlistsGate case final gate?) return gate.future;
    if (playlistsError case final e?) throw e;
    return const [PlaylistRef('PL1', 'Recitations', 'private')];
  }

  @override
  Future<UploadResult> upload({
    required File file,
    required String title,
    required bool madeForKids,
    String description = '',
    String privacy = 'private',
    String categoryId = '27',
    String? playlistId,
    void Function(double fraction)? onProgress,
  }) {
    uploads++;
    sentPrivacy = privacy;
    sentMadeForKids = madeForKids;
    sentPlaylistId = playlistId;
    onProgress?.call(0.4);
    return uploadDone.future;
  }

  @override
  Future<void> addToPlaylist(String videoId, String playlistId) async {
    playlistAdds++;
    addedVideos.add(videoId);
    await playlistStep?.future;
    final e = playlistError;
    if (e != null) throw e;
  }

  @override
  Future<void> signIn() async {
    signIns++;
    signedIn = true;
  }

  @override
  Future<void> signOut() async {
    signedIn = false;
    channelTitle = null;
  }
}

void main() {
  late _FakeYouTube yt;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'lastPlaylistId': 'PL1'});
    await SettingsStore.init(secrets: PrefsSecretStore(await SharedPreferences.getInstance()));
  });

  Future<void> open(WidgetTester t, {Object? channelError, Object? playlistsError}) async {
    // Made inside the test, so its futures complete in the test's own time.
    yt = _FakeYouTube()
      ..channelError = channelError
      ..playlistsError = playlistsError;
    t.view.physicalSize = const Size(900, 1800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => showUploadSheet(context, videoPath: '/x/video.mp4', title: 'Al-Mulk', description: '', service: yt),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    ));
    await t.tap(find.text('Open'));
    await t.pumpAndSettle();
    expect(find.text('Upload to YouTube'), findsOneWidget);
  }

  Future<void> answerAndUpload(WidgetTester t, {String answer = "No, it's not made for kids"}) async {
    await t.tap(find.text(answer));
    await t.pump();
    await t.tap(find.text('Upload'));
  }

  /// Tries every way of closing the sheet without its own buttons.
  Future<void> tryToDismiss(WidgetTester t) async {
    // Dragging it down, from the very top where a drag handle would be...
    await t.dragFrom(t.getTopLeft(find.byType(BottomSheet)) + const Offset(450, 6), const Offset(0, 900));
    await t.pumpAndSettle();
    // ...and from its title.
    await t.fling(find.text('Upload to YouTube'), const Offset(0, 900), 3000);
    await t.pumpAndSettle();
    // Tapping outside it.
    await t.tapAt(const Offset(450, 20));
    await t.pumpAndSettle();
    // The system Back.
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
  }

  testWidgets('has no drag handle, and nothing but its own buttons can close it', (t) async {
    await open(t);
    final sheet = t.widget<BottomSheet>(find.byType(BottomSheet));
    expect(sheet.showDragHandle, isNot(true));
    expect(sheet.enableDrag, isFalse);
    // Not uploading: Back closes it.
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('Upload to YouTube'), findsNothing);
  });

  testWidgets('stays open however it is pushed while the video is uploading', (t) async {
    await open(t);
    await answerAndUpload(t);
    await t.pump();
    expect(find.text('Uploading… 40%'), findsOneWidget);
    expect(find.byTooltip('Close'), findsNothing);
    await tryToDismiss(t);
    expect(find.text('Uploading… 40%'), findsOneWidget, reason: 'still open, still uploading');
    yt.uploadDone.complete(const UploadResult(videoId: 'vid123', playlistId: 'PL1'));
    await t.pumpAndSettle();
    expect(find.text('Open on YouTube'), findsOneWidget);
    expect(yt.uploads, 1);
  });

  testWidgets('stays open while the playlist step is retried', (t) async {
    await open(t);
    await answerAndUpload(t);
    await t.pump();
    yt.uploadDone.complete(UploadResult(videoId: 'vid123', playlistId: 'PL1', playlistError: Exception('backend busy')));
    await t.pumpAndSettle();
    expect(find.textContaining('could not be added to the playlist'), findsOneWidget);
    yt.playlistStep = Completer<void>();
    await t.tap(find.text('Retry adding to playlist'));
    await t.pump();
    await tryToDismiss(t);
    expect(find.text('Open on YouTube'), findsOneWidget, reason: 'the uploaded video is still remembered');
    yt.playlistStep!.complete();
    await t.pumpAndSettle();
    expect(find.textContaining('could not be added to the playlist'), findsNothing);
    expect(yt.uploads, 1);
    expect(yt.playlistAdds, 1);
    expect(yt.addedVideos, ['vid123']);
  });

  testWidgets('when the sign-in expired at the playlist step, signs in again and adds the same video', (t) async {
    await open(t);
    await answerAndUpload(t);
    await t.pump();
    // The upload worked; adding it to the playlist found the sign-in expired
    // (and was signed out by that).
    yt.signedIn = false;
    yt.uploadDone.complete(UploadResult(
        videoId: 'vid123', playlistId: 'PL1', playlistError: YouTubeAuthException('Your Google sign-in expired.')));
    await t.pumpAndSettle();
    expect(find.text('Retry adding to playlist'), findsNothing, reason: 'that would only fail again');
    expect(find.text('Sign in & retry adding to playlist'), findsOneWidget);
    expect(find.text('Open on YouTube'), findsOneWidget);

    await t.tap(find.text('Sign in & retry adding to playlist'));
    await t.pumpAndSettle();
    expect(yt.signIns, 1);
    expect(yt.playlistAdds, 1);
    expect(yt.addedVideos, ['vid123']);
    expect(yt.uploads, 1, reason: 'never uploaded twice');
    expect(find.textContaining('could not be added to the playlist'), findsNothing);
    expect(find.text('Open on YouTube'), findsOneWidget);
  });

  testWidgets('a retry that fails again keeps the video and says why', (t) async {
    await open(t);
    await answerAndUpload(t);
    await t.pump();
    yt.uploadDone.complete(UploadResult(videoId: 'vid123', playlistId: 'PL1', playlistError: Exception('first')));
    await t.pumpAndSettle();
    yt.signedIn = false;
    yt.playlistError = YouTubeAuthException('Your Google sign-in expired.');
    await t.tap(find.text('Retry adding to playlist'));
    await t.pumpAndSettle();
    expect(find.textContaining('sign-in expired'), findsWidgets);
    expect(find.text('Sign in & retry adding to playlist'), findsOneWidget);
    yt.playlistError = null;
    await t.tap(find.text('Sign in & retry adding to playlist'));
    await t.pumpAndSettle();
    expect(find.textContaining('could not be added to the playlist'), findsNothing);
    expect(yt.uploads, 1);
  });

  group('made for kids', () {
    const prompt = 'Choose whether this video is made for kids before uploading.';

    testWidgets('must be answered before anything is sent, and starts private', (t) async {
      await open(t);
      expect(t.widget<RadioGroup<bool>>(find.byType(RadioGroup<bool>)).groupValue, isNull);
      expect(find.text(prompt), findsNothing);
      expect(find.text('My channel'), findsOneWidget);
      expect(find.text('Private'), findsOneWidget);
      await t.tap(find.text('Upload'));
      await t.pump();
      expect(find.text(prompt), findsOneWidget);
      expect(yt.uploads, 0);
      expect(find.byTooltip('Close'), findsOneWidget, reason: 'nothing is running');

      await t.tap(find.text("Yes, it's made for kids"));
      await t.pump();
      expect(find.text(prompt), findsNothing);
      await t.tap(find.text('Upload'));
      await t.pump();
      expect(yt.uploads, 1);
      expect(yt.sentMadeForKids, isTrue);
      expect(yt.sentPrivacy, 'private');
    });

    testWidgets('"not made for kids" is passed on, and the answer is not remembered', (t) async {
      await open(t);
      await answerAndUpload(t);
      await t.pump();
      expect(yt.sentMadeForKids, isFalse);
      yt.uploadDone.complete(const UploadResult(videoId: 'vid123'));
      await t.pumpAndSettle();
      await t.tap(find.text('Close'));
      await t.pumpAndSettle();
      await open(t);
      expect(t.widget<RadioGroup<bool>>(find.byType(RadioGroup<bool>)).groupValue, isNull);
    });

    testWidgets('is not decided by the title, category or visibility', (t) async {
      SettingsStore.instance.youtubePrivacy = 'unlisted';
      await open(t);
      expect(find.text('Unlisted'), findsOneWidget, reason: 'the remembered visibility is in view');
      await t.enterText(find.widgetWithText(TextField, 'Title'), 'Quran for children');
      for (final (from, to) in [('Education', 'Music'), ('Unlisted', 'Public')]) {
        await t.tap(find.text(from));
        await t.pumpAndSettle();
        await t.tap(find.text(to).last);
        await t.pumpAndSettle();
      }
      await t.tap(find.text('Upload'));
      await t.pump();
      expect(find.text(prompt), findsOneWidget);
      expect(yt.uploads, 0);
    });

    testWidgets('is not decided by changing channel', (t) async {
      await open(t);
      await t.tap(find.text('Sign out'));
      await t.pumpAndSettle();
      yt.channel = 'Another channel';
      await t.tap(find.text('Sign in with Google'));
      await t.pumpAndSettle();
      expect(find.text('Another channel'), findsOneWidget);
      await t.tap(find.text('Upload'));
      await t.pump();
      expect(find.text(prompt), findsOneWidget);
      expect(yt.uploads, 0);
    });

    testWidgets('nothing is uploaded to a channel that is not shown', (t) async {
      await open(t, channelError: Exception('offline'));
      expect(find.text('Your channel could not be loaded'), findsOneWidget);
      expect(find.textContaining('offline'), findsOneWidget);
      await answerAndUpload(t);
      await t.pump();
      expect(yt.uploads, 0);
      yt.channelError = null;
      await t.tap(find.text('Retry'));
      await t.pumpAndSettle();
      expect(find.text('My channel'), findsOneWidget);
      await t.tap(find.text('Upload'));
      await t.pump();
      expect(yt.uploads, 1);
      expect(yt.sentMadeForKids, isFalse);
    });

    testWidgets('nothing is added to a hidden playlist when playlists fail or after signing out', (t) async {
      await open(t, playlistsError: Exception('playlists down'));
      expect(find.text('Your playlists could not be loaded'), findsOneWidget);
      await answerAndUpload(t);
      await t.pump();
      expect(yt.uploads, 1);
      expect(yt.sentPlaylistId, isNull);
      expect(SettingsStore.instance.lastPlaylistId, 'PL1', reason: 'saved choice is kept until playlists load');
      yt.uploadDone.complete(const UploadResult(videoId: 'vid123'));
      await t.pumpAndSettle();
      await t.tap(find.text('Close'));
      await t.pumpAndSettle();

      await open(t);
      await t.tap(find.text('Sign out'));
      await t.pumpAndSettle();
      yt.channel = 'Another channel';
      yt.playlistsError = Exception('playlists down');
      await t.tap(find.text('Sign in with Google'));
      await t.pumpAndSettle();
      expect(find.text('Another channel'), findsOneWidget);
      expect(find.text('Your playlists could not be loaded'), findsOneWidget);
      await answerAndUpload(t);
      await t.pump();
      expect(yt.uploads, 1);
      expect(yt.sentPlaylistId, isNull);
    });

    testWidgets('failed upload resets progress so later actions stay unlocked', (t) async {
      await open(t, playlistsError: Exception('down'));
      await answerAndUpload(t);
      await t.pump();
      expect(find.text('Uploading… 40%'), findsOneWidget);
      yt.uploadDone.completeError(Exception('network'));
      await t.pumpAndSettle();
      expect(find.textContaining('Uploading…'), findsNothing);

      yt.playlistsGate = Completer<List<PlaylistRef>>();
      await t.tap(find.text('Retry'));
      await t.pump();
      expect(find.textContaining('Uploading…'), findsNothing);
      expect(t.widget<TextField>(find.widgetWithText(TextField, 'Title')).enabled, isTrue);
      yt.playlistsGate!.complete(const [PlaylistRef('PL1', 'Recitations', 'private')]);
      await t.pumpAndSettle();
    });

    testWidgets('new playlist dialog closes cleanly', (t) async {
      await open(t);
      await t.tap(find.byTooltip('New playlist'));
      await t.pumpAndSettle();
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    });

    for (final madeForKids in [true, false]) {
      test('$madeForKids is what YouTube is sent', () async {
        final dir = await Directory.systemTemp.createTemp('qc upload ');
        addTearDown(() => dir.delete(recursive: true));
        final video = File('${dir.path}/video.mp4')..writeAsStringSync('video');
        final requests = <http.Request>[];
        final service = YouTubeService.forTesting(client: MockClient((r) async {
          requests.add(r);
          return requests.length == 1
              ? http.Response('', 200, headers: {'location': 'https://upload.test/session'})
              : http.Response('{"id": "vid123"}', 200, headers: {'content-type': 'application/json'});
        }));
        final result = await service.upload(file: video, title: 'Al-Mulk', madeForKids: madeForKids);
        expect(result.videoId, 'vid123');
        expect(requests, hasLength(2));
        expect(requests.first.url.queryParametersAll['part'], containsAll(['snippet', 'status']));
        final status = (jsonDecode(requests.first.body) as Map)['status'] as Map;
        expect(status, {'privacyStatus': 'private', 'selfDeclaredMadeForKids': madeForKids});
        expect(requests.last.body, 'video');
      });
    }
  });
}
