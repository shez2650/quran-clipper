import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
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
  final uploadDone = Completer<UploadResult>();
  Completer<void>? playlistStep;
  Object? playlistError;

  @override
  bool get isConfigured => true;

  @override
  bool get isSignedIn => signedIn;

  @override
  Future<String?> loadChannel() async => channelTitle = 'My channel';

  @override
  Future<List<PlaylistRef>> playlists() async => const [PlaylistRef('PL1', 'Recitations', 'private')];

  @override
  Future<UploadResult> upload({
    required File file,
    required String title,
    String description = '',
    String privacy = 'private',
    String categoryId = '27',
    String? playlistId,
    void Function(double fraction)? onProgress,
  }) {
    uploads++;
    onProgress?.call(0.4);
    return uploadDone.future;
  }

  @override
  Future<void> addToPlaylist(String videoId, String playlistId) async {
    playlistAdds++;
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
  Future<void> signOut() async => signedIn = false;
}

void main() {
  late _FakeYouTube yt;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'lastPlaylistId': 'PL1'});
    await SettingsStore.init(secrets: PrefsSecretStore(await SharedPreferences.getInstance()));
  });

  Future<void> open(WidgetTester t) async {
    // Made inside the test, so its futures complete in the test's own time.
    yt = _FakeYouTube();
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
    await t.tap(find.text('Upload'));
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
    await t.tap(find.text('Upload'));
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
  });

  testWidgets('when the sign-in expired at the playlist step, signs in again and adds the same video', (t) async {
    await open(t);
    await t.tap(find.text('Upload'));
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
    expect(yt.uploads, 1, reason: 'never uploaded twice');
    expect(find.textContaining('could not be added to the playlist'), findsNothing);
    expect(find.text('Open on YouTube'), findsOneWidget);
  });

  testWidgets('a retry that fails again keeps the video and says why', (t) async {
    await open(t);
    await t.tap(find.text('Upload'));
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
}
