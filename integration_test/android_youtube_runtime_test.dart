import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:quran_clipper/services/android_youtube.dart';
import 'package:quran_clipper/services/storage.dart';

/// Runs the packaged Android downloader on a real device or emulator.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('launch prepares the pinned downloader before any YouTube request', (tester) async {
    if (!Platform.isAndroid) return;
    final app = (await getApplicationDocumentsDirectory()).parent;
    final folder = p.join(app.path, 'no_backup', 'youtubedl-android', 'yt-dlp');
    final marker = File(p.join(folder, 'quran-clipper-version'));
    final deadline = Stopwatch()..start();
    while (deadline.elapsed < const Duration(seconds: 30)) {
      if (await marker.exists() && (await marker.readAsString()).startsWith('2026.10.26 ')) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(await marker.readAsString(), startsWith('2026.10.26 '));
    expect(await File(p.join(folder, 'yt-dlp')).length(), greaterThan(0));
  });

  testWidgets('Android package starts Python and QuickJS with bundled EJS', (tester) async {
    if (!Platform.isAndroid) return;
    await ProjectStore.init();
    final projects = ProjectStore.instance.root.path;
    final status = await AndroidYouTube().runtimeCheck(projectDir: projects);
    expect(status['version'], '2026.10.26');
    expect(status['quickjs'], true);
    expect(status['ejs'], true);
    // Python itself imported the challenge solver, not just found the file.
    expect(status['ejsImport'], true, reason: '${status['ejsVersion']} / ${status['jsRuntimes']}');
    expect(status['ejsVersion'], '0.8.0');
    // Projects live in app_flutter (getApplicationDocumentsDirectory), not
    // under filesDir: downloads there must be accepted.
    expect(projects, contains('app_flutter'));
    expect(status['projectDirAccepted'], true);
  });

  testWidgets('the runtime check also works the way Android 7 waits for a process', (tester) async {
    if (!Platform.isAndroid) return;
    // Android 7 (API 24-25) has no Process.waitFor(timeout) or
    // destroyForcibly(): the check polls the exit value there instead.
    final status = await AndroidYouTube().runtimeCheck(legacyProcessWait: true);
    expect(status['legacyProcessWait'], true);
    expect(status['quickjs'], true);
    expect(status['version'], '2026.10.26');
  });

  testWidgets('downloads are only allowed inside app-private storage', (tester) async {
    if (!Platform.isAndroid) return;
    await ProjectStore.init();
    final android = AndroidYouTube();
    final project = await ProjectStore.instance.createDir('runtime-check');
    final temp = await project.createTemp('.youtube-');
    try {
      expect(await android.acceptsFolder(temp.path), true);
      expect(await android.acceptsFolder(ProjectStore.instance.root.path), true);
      for (final outside in [
        '/sdcard/evil',
        '/storage/emulated/0/Download',
        '/data/local/tmp',
        p.join(temp.path, '..', '..', '..', '..', '..', '..', 'evil'),
        // app_flutter itself (only folders inside a storage root count), and
        // the app's whole data folder above it.
        p.dirname(p.dirname(ProjectStore.instance.root.path)),
        p.dirname(p.dirname(p.dirname(ProjectStore.instance.root.path))),
        '',
      ]) {
        expect(await android.acceptsFolder(outside), false, reason: outside);
      }
      // The real download call refuses it too, before anything runs.
      await expectLater(
        const MethodChannel('quran_clipper/youtube').invokeMethod<String>('download', {
          'requestId': 'outside-check',
          'videoId': 'BaW_jenozKc',
          'directory': '/sdcard/evil',
          'video': false,
          'maxHeight': 360,
        }),
        throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'invalid_request')),
      );
      // So do malformed request ids, for every method.
      for (final method in ['metadata', 'download', 'cancel']) {
        await expectLater(
          const MethodChannel('quran_clipper/youtube').invokeMethod<Object>(method, {
            'requestId': '../bad id',
            'videoId': 'BaW_jenozKc',
            'directory': temp.path,
          }),
          throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'invalid_request')),
          reason: method,
        );
      }
    } finally {
      await ProjectStore.instance.deleteById('runtime-check');
    }
  });
}
