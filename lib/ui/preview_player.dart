import 'package:media_kit/media_kit.dart';

/// What the previews need of a media player. A stand-in in tests, which have
/// no real one. Calls are carried out in the order they are made.
abstract class PreviewPlayer {
  /// Seconds into the open file, and how long it is.
  Stream<double> get position;
  Stream<double> get duration;

  /// The end was reached. Never while repeating.
  Stream<void> get finished;

  /// Plays [path] from [start] seconds in, instead of what was open before.
  Future<void> open(String path, {double start = 0});

  Future<void> play();
  Future<void> pause();
  Future<void> seek(double seconds);

  /// Whether to start over at the end. Can change while playing.
  Future<void> setRepeat(bool repeat);

  /// Stops and lets go of the file.
  Future<void> stop();

  Future<void> dispose();
}

class MediaKitPreviewPlayer implements PreviewPlayer {
  final _player = Player();

  static double _seconds(Duration d) => d.inMicroseconds / 1e6;
  static Duration _duration(double seconds) => Duration(microseconds: (seconds * 1e6).round());

  @override
  Stream<double> get position => _player.stream.position.map(_seconds);

  @override
  Stream<double> get duration => _player.stream.duration.map(_seconds);

  @override
  Stream<void> get finished => _player.stream.completed.where((done) => done);

  @override
  Future<void> open(String path, {double start = 0}) => _player.open(Media(path, start: _duration(start)));

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seek(double seconds) => _player.seek(_duration(seconds));

  @override
  Future<void> setRepeat(bool repeat) => _player.setPlaylistMode(repeat ? PlaylistMode.single : PlaylistMode.none);

  @override
  Future<void> stop() => _player.stop();

  @override
  Future<void> dispose() => _player.dispose();
}
