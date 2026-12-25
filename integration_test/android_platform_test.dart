import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:quran_clipper/platform/file_save.dart';
import 'package:quran_clipper/platform/stay_awake.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The app's own Android code: the Keystore-backed secret store and the
/// keep-alive foreground service.
///
/// Every secret here uses its own test key, never the app's real sign-in
/// keys, and is removed afterwards: running this on a phone with Quran
/// Clipper signed in leaves that sign-in alone.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const prefix = 'qcIntegrationTest_';
  const credentialsKey = '${prefix}googleCredentials';
  const clientSecretKey = '${prefix}googleClientSecret';

  Future<void> forgetTestSecrets() async {
    final prefs = await SharedPreferences.getInstance();
    final store = AndroidKeystoreSecretStore();
    for (final key in [credentialsKey, clientSecretKey, 'qcTestSecret']) {
      await prefs.remove(key);
      try {
        await store.write(key, null);
      } catch (_) {}
    }
  }

  testWidgets('secrets round-trip through the Android Keystore', (tester) async {
    if (!Platform.isAndroid) return;
    final store = AndroidKeystoreSecretStore();
    try {
      await store.write('qcTestSecret', 'first value ✓');
      expect(await store.read('qcTestSecret'), 'first value ✓');
      await store.write('qcTestSecret', 'second');
      expect(await store.read('qcTestSecret'), 'second');
      await store.write('qcTestSecret', null);
      expect(await store.read('qcTestSecret'), isNull);
    } finally {
      await forgetTestSecrets();
    }
  });

  testWidgets('a sign-in saved by an older version moves out of plain preferences', (tester) async {
    if (!Platform.isAndroid) return;
    final prefs = await SharedPreferences.getInstance();
    final realCredentials = prefs.getString('googleCredentials');
    try {
      await prefs.setString(credentialsKey, '{"refreshToken":"test"}');
      await prefs.setString(clientSecretKey, 'test-secret');
      await SettingsStore.init(keyPrefix: prefix);
      expect(SettingsStore.instance.googleCredentials, '{"refreshToken":"test"}');
      expect(SettingsStore.instance.googleClientSecret, 'test-secret');
      await prefs.reload();
      expect(prefs.getString(credentialsKey), isNull);
      expect(prefs.getString(clientSecretKey), isNull);
      expect(await AndroidKeystoreSecretStore().read(credentialsKey), '{"refreshToken":"test"}');
      await SettingsStore.instance.setGoogleCredentials(null);
      expect(await AndroidKeystoreSecretStore().read(credentialsKey), isNull);
      expect(prefs.getString('googleCredentials'), realCredentials, reason: 'the real sign-in is untouched');
    } finally {
      await forgetTestSecrets();
    }
  });

  testWidgets('"Save to" only copies out the app\'s own files', (tester) async {
    if (!Platform.isAndroid) return;
    for (final outside in ['/system/etc/hosts', '/proc/self/status', '/data/local/tmp/x']) {
      await expectLater(NativeFileSave().save(outside),
          throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'invalid_request')), reason: outside);
    }
    // Nor as one of a set, however fine the others are; and no picker opens
    // for a set that can't be saved.
    final dir = await getTemporaryDirectory();
    final own = File('${dir.path}/qc_own.mp3')..writeAsStringSync('mine');
    try {
      for (final (paths, code) in [
        ([own.path, '/system/etc/hosts'], 'invalid_request'),
        ([own.path, '${dir.path}/../../../etc/hosts'], 'invalid_request'),
        ([own.path, '${dir.path}/gone.mp3'], 'missing_file'),
        (<String>[], 'invalid_request'),
      ]) {
        await expectLater(NativeFileSave().saveAll(paths, folderName: 'Test'),
            throwsA(isA<PlatformException>().having((e) => e.code, 'code', code)), reason: '$paths');
      }
    } finally {
      own.deleteSync();
    }
  });

  testWidgets('starting and at once stopping the keep-alive service never crashes the app', (tester) async {
    if (!Platform.isAndroid) return;
    for (var i = 0; i < 10; i++) {
      await StayAwake.during('Quick job $i', () async {});
    }
    // Android kills an app whose foreground service misses its deadline
    // (about 10 seconds); still being here afterwards is the check.
    await Future<void>.delayed(const Duration(seconds: 12));
    await StayAwake.during('Longer job', () => Future<void>.delayed(const Duration(seconds: 2)));
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets("one job's stop, sent just before the next job starts, leaves the next one protected", (tester) async {
    if (!Platform.isAndroid) return;
    const channel = MethodChannel('quran_clipper/keep_alive');
    await channel.invokeMethod('start', {'text': 'Job A'});
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(await StayAwake.status(), (running: true, locks: true));
    // A finishes and B starts straight away: both intents are on their way
    // before the service has handled A's stop.
    await Future.wait([
      channel.invokeMethod('stop'),
      channel.invokeMethod('start', {'text': 'Job B'}),
    ]);
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(await StayAwake.status(), (running: true, locks: true), reason: "A's stale stop must not end B");
    await channel.invokeMethod('stop');
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(await StayAwake.status(), (running: false, locks: false));

    // Overlapping jobs through the app's own helper: the service stays for
    // as long as either runs, and goes once both are done.
    final first = StayAwake.during('Overlap 1', () => Future<void>.delayed(const Duration(seconds: 2)));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final second = StayAwake.during('Overlap 2', () async {
      await first;
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(await StayAwake.status(), (running: true, locks: true), reason: 'still running the second job');
    });
    await second;
    // Back to back: the next job starts as soon as the last one ends.
    await StayAwake.during('Back to back 1', () async {});
    await StayAwake.during('Back to back 2', () async {
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(await StayAwake.status(), (running: true, locks: true));
    });
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(await StayAwake.status(), (running: false, locks: false));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
