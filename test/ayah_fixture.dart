import 'package:quran_clipper/core/models.dart';

/// A synthetic recording with two marked parts. In the first the same ayah is
/// recited three times, with a pause before the third; the second carries on
/// with the next ayah. References only.
///
///     Recording  10        16        22       28        40 ... 100       120
///     Part       a                                       a     b         b
///     Marked     2:255     2:255     blank    2:255            2:256
Project ayahFixture({String id = 'ayahs', String audioPath = '/nowhere/a.m4a'}) {
  final a = Segment(id: 'a', start: 10, end: 40, label: 'First');
  final b = Segment(id: 'b', start: 100, end: 120);
  AyahCue cue(String id, Segment part, double at, AyahRef? ref, [String label = '']) => AyahCue(
        id: id,
        segmentId: part.id,
        sourceTime: at,
        ref: ref,
        label: label,
        checkedStart: part.start,
        checkedEnd: part.end,
      );
  const kursi = AyahRef(2, 255);
  return Project(
    id: id,
    title: 'Fixture',
    audioPath: audioPath,
    duration: 300,
    segments: [a, b],
    cues: [
      cue('one', a, 10, kursi),
      cue('two', a, 16, kursi, 'again'),
      cue('pause', a, 22, null),
      cue('three', a, 28, kursi),
      cue('next', b, 100, const AyahRef(2, 256)),
    ],
  );
}

AyahCue cueOf(Project p, String id) => p.cues.singleWhere((c) => c.id == id);

Segment partOf(Project p, String id) => p.segments.singleWhere((s) => s.id == id);
