import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:quran_clipper/platform/ffmpeg_runner.dart';
import 'package:quran_clipper/ui/preview_player.dart';

/// The real player behind the previews, which the widget tests replace.
/// Not run in CI, whose machines may have nothing to play sound on.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();

  late String sound;
  setUpAll(() async {
    final dir = await (await (await getTemporaryDirectory()).create(recursive: true)).createTemp('qc_join_player');
    sound = p.join(dir.path, 'three seconds.wav');
    await FfmpegRunner.instance.run(['-y', '-f', 'lavfi', '-i', 'sine=frequency=300:duration=3', '-ar', '48000', '-ac', '2', sound]);
  });

  tearDownAll(() => File(sound).parent.delete(recursive: true));

  testWidgets('starts part-way, repeats from the very start, and ends when told not to repeat', (t) async {
    await t.runAsync(() async {
      final player = MediaKitPreviewPlayer();
      addTearDown(player.dispose);
      final heard = <double>[];
      var ends = 0;
      player.position.listen(heard.add);
      player.finished.listen((_) => ends++);
      Future<void> until(bool Function() ready, String what) async {
        final clock = Stopwatch()..start();
        while (!ready()) {
          if (clock.elapsed > const Duration(seconds: 15)) fail('$what never happened. Heard: $heard');
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }

      await player.setRepeat(true);
      await player.open(sound, start: 2);
      heard.clear();
      // Reports lag by what is still in the sound buffer, so not all the way to 3.
      await until(() => heard.any((at) => at > 2.1), 'playing');
      expect(heard.where((at) => at > 0).first, greaterThan(1.7), reason: 'started part-way');

      // Round again, from the beginning of the file and not from 2 seconds.
      heard.clear();
      await until(() => heard.any((at) => at > 0 && at < 0.5), 'starting over');
      await until(() => heard.any((at) => at > 1 && at < 1.5), 'playing on');
      expect(ends, 0);

      await player.setRepeat(false);
      await until(() => ends > 0, 'the end');

      // Another file while one is playing, then stopping.
      await player.open(sound);
      await until(() => heard.last > 0.3 && heard.last < 1, 'playing again');

      // Pausing holds it, and it goes on from where it was moved to.
      await player.pause();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final held = heard.last;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(heard.last, held);
      await player.seek(1.5);
      heard.clear();
      await player.play();
      await until(() => heard.any((at) => at > 1.6), 'going on');
      expect(heard.where((at) => at < 1.2), isEmpty);

      await player.stop();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      heard.clear();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(heard.where((at) => at > 0), isEmpty);

      // Stopping one that is still opening keeps it from playing.
      unawaited(player.open(sound));
      await player.stop();
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(heard.where((at) => at > 0), isEmpty);

      // So does pausing one: nothing moves until it's told to play.
      unawaited(player.open(sound));
      await player.pause();
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(heard.where((at) => at > 0.2), isEmpty);
      await player.play();
      await until(() => heard.any((at) => at > 0.5), 'playing after a pause');
    });
  }, timeout: const Timeout(Duration(minutes: 2)));
}
