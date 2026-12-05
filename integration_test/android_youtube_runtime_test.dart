import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Android package starts Python and QuickJS with bundled EJS', (tester) async {
    if (!Platform.isAndroid) return;
    const channel = MethodChannel('quran_clipper/youtube');
    final status = await channel.invokeMapMethod<String, Object>('runtimeCheck');
    expect(status?['version'], '2026.10.26');
    expect(status?['quickjs'], true);
    expect(status?['ejs'], true);
  });
}
