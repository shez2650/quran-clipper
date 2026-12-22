import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit_config.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:quran_clipper/platform/ffmpeg_runner.dart';

import '../tool/benchmark_audio_seek.dart' show benchmarkAudioSeek;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('single audio cut on bundled FFmpeg', (tester) async {
    debugPrint('FFmpeg ${await FFmpegKitConfig.getFFmpegVersion()}');
    await benchmarkAudioSeek(FfmpegRunner.instance, await getTemporaryDirectory());
  }, timeout: const Timeout(Duration(minutes: 10)));
}
