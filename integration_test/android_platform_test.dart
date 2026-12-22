import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:quran_clipper/platform/stay_awake.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The app's own Android code: the Keystore-backed secret store and the
/// keep-alive foreground service.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('secrets round-trip through the Android Keystore', (tester) async {
    if (!Platform.isAndroid) return;
    final store = AndroidKeystoreSecretStore();
    await store.write('qcTestSecret', 'first value ✓');
    expect(await store.read('qcTestSecret'), 'first value ✓');
    await store.write('qcTestSecret', 'second');
    expect(await store.read('qcTestSecret'), 'second');
    await store.write('qcTestSecret', null);
    expect(await store.read('qcTestSecret'), isNull);
  });

  testWidgets('a sign-in saved by an older version moves out of plain preferences', (tester) async {
    if (!Platform.isAndroid) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('googleCredentials', '{"refreshToken":"test"}');
    await SettingsStore.init();
    expect(SettingsStore.instance.googleCredentials, '{"refreshToken":"test"}');
    await prefs.reload();
    expect(prefs.getString('googleCredentials'), isNull);
    expect(await AndroidKeystoreSecretStore().read('googleCredentials'), '{"refreshToken":"test"}');
    SettingsStore.instance.googleCredentials = null;
    await SettingsStore.instance.flushSecrets();
    expect(await AndroidKeystoreSecretStore().read('googleCredentials'), isNull);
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
}
