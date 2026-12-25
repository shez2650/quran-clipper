import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:quran_clipper/core/ayah_timing.dart';
import 'package:quran_clipper/core/description.dart';
import 'package:quran_clipper/core/models.dart';

import 'ayah_fixture.dart';

void main() {
  final hardCut = ExportSettings();

  /// "id start-end #occurrence" for each row on the final timeline.
  List<String> lines(Project p, [ExportSettings? s]) => [
        for (final r in buildTimingSheet(p, s ?? hardCut).rows)
          '${r.cue?.id ?? 'unmarked'} ${r.start!.toStringAsFixed(2)}-${r.end!.toStringAsFixed(2)}'
              '${r.occurrence == 0 ? '' : ' #${r.occurrence}'}',
      ];

  /// The issues of every row that has any, by cue.
  Map<String, Set<CueIssue>> issues(Project p, [ExportSettings? s]) => {
        for (final r in buildTimingSheet(p, s ?? hardCut).all)
          if (r.warnings.isNotEmpty) r.cue?.id ?? 'unmarked': {for (final w in r.warnings) w.issue},
      };

  String partsJson(Project p) => jsonEncode([for (final s in p.segments) s.toJson()]);

  group('references', () {
    test('are a surah from 1 to 114 and an ayah from 1', () {
      for (final good in const [AyahRef(1, 1), AyahRef(2, 286), AyahRef(114, 6)]) {
        expect(good.isValid, isTrue, reason: '$good');
      }
      for (final bad in const [AyahRef(0, 1), AyahRef(115, 1), AyahRef(1, 0), AyahRef(-1, 5)]) {
        expect(bad.isValid, isFalse, reason: '$bad');
      }
      expect('${const AyahRef(2, 255).next}', '2:256');
      expect(const AyahRef(2, 255), AyahRef(2, 254 + 1));
    });
  });

  group('saved data', () {
    test('a project without cues saves exactly as before', () {
      const old = {
        'id': 'old',
        'title': 'Old',
        'audioPath': '/a.m4a',
        'videoPath': null,
        'videoHeight': null,
        'videoRequestedHeight': null,
        'sourceUrl': null,
        'duration': 60.0,
        'reverbOnly': false,
        'keepOriginal': false,
        'segments': [
          {'id': 'a', 'start': 1.0, 'end': 5.0, 'label': 'x'}
        ],
        'created': '2026-01-01T00:00:00.000',
        'updated': '2026-01-02T00:00:00.000',
      };
      final p = Project.fromJson(jsonDecode(jsonEncode(old)) as Map<String, dynamic>);
      expect(p.cues, isEmpty);
      expect(jsonEncode(p.toJson()), jsonEncode(old));
      p.cues = [AyahCue.mark(p.segments.single, 1, const AyahRef(1, 1))];
      p.cues = [];
      expect(jsonEncode(p.toJson()), jsonEncode(old), reason: 'nor once every cue is deleted again');
    });

    test('three occurrences of one ayah and a blank keep their own ids and times', () {
      final p = ayahFixture();
      final back = Project.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
      expect(jsonEncode(back.toJson()), jsonEncode(p.toJson()));
      final same = back.cues.where((c) => c.ref == const AyahRef(2, 255)).toList();
      expect([for (final c in same) c.id], ['one', 'two', 'three']);
      expect([for (final c in same) c.sourceTime], [10, 16, 28]);
      expect(same[1].label, 'again');
      expect(cueOf(back, 'pause').isBlank, isTrue);
      expect(cueOf(back, 'pause').sourceTime, 22);
      expect(lines(back), lines(p));
    });

    /// [good] with [changes] made to it, as saved.
    Map<String, Object?> saved(Map<String, Object?> changes) => {
          'id': 'x',
          'segmentId': 'a',
          'sourceTime': 12.5,
          'surah': 2,
          'ayah': 255,
          'label': '',
          'checkedStart': 10.0,
          'checkedEnd': 40.0,
          ...changes,
        };

    test('a damaged cue is set aside as it was saved, and takes nothing else with it', () {
      final damaged = <String, Object?>{
        'half a reference': saved({'ayah': null}),
        'the other half': saved({'surah': null}),
        'no reference at all, not even a blank': {'id': 'x', 'segmentId': 'a', 'sourceTime': 1},
        'fractional ayah': saved({'ayah': 2.5}),
        'surah too high': saved({'surah': 115}),
        'surah too low': saved({'surah': 0}),
        'ayah too low': saved({'ayah': 0}),
        'reference of the wrong type': saved({'surah': '2'}),
        'no time': saved({'sourceTime': null}),
        'time of the wrong type': saved({'sourceTime': '12'}),
        'negative time': saved({'sourceTime': -0.5}),
        'no part': saved({'segmentId': null}),
        'part of the wrong type': saved({'segmentId': 7}),
        'label of the wrong type': saved({'label': 3}),
        'half a checked cut': saved({'checkedEnd': null}),
        'a backwards checked cut': saved({'checkedStart': 40, 'checkedEnd': 10}),
        'not a cue': 'nonsense',
        'nothing': null,
      };
      for (final MapEntry(key: why, value: entry) in damaged.entries) {
        final json = ayahFixture().toJson();
        json['cues'] = [...(json['cues'] as List).take(2), entry, ...(json['cues'] as List).skip(2)];
        final p = Project.fromJson(jsonDecode(jsonEncode(json)) as Map<String, dynamic>);
        expect([for (final c in p.cues) c.id], ['one', 'two', 'pause', 'three', 'next'], reason: why);
        expect(partsJson(p), partsJson(ayahFixture()), reason: why);
        expect(p.damagedCues, [entry], reason: why);
        expect(cuesToReview(p), 1, reason: why);
        // Saving keeps it, still set aside when opened again.
        final again = Project.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
        expect(again.damagedCues, [entry], reason: why);
        expect(again.cues, hasLength(5), reason: why);
      }
    });

    test('times that are not finite are damaged, and never stop the project saving', () {
      for (final v in [double.nan, double.infinity, double.negativeInfinity]) {
        for (final field in ['sourceTime', 'checkedEnd']) {
          final json = ayahFixture().toJson();
          (json['cues'] as List).add(saved({field: v}));
          final p = Project.fromJson(json);
          expect(p.cues, hasLength(5), reason: '$field $v');
          expect(p.damagedCues, hasLength(1), reason: '$field $v');
          expect(() => jsonEncode(p.toJson()), returnsNormally);
        }
      }
      // 1e999 is how it can really get there: too large, so read as infinity.
      final p = Project.fromJson({
        ...ayahFixture().toJson(),
        'cues': jsonDecode('[{"id":"x","segmentId":"a","sourceTime":1e999,"surah":1,"ayah":1}]'),
      });
      expect('${p.damagedCues.single}', contains('Infinity'));
      expect(() => jsonEncode(p.toJson()), returnsNormally);
    });

    test('a track that is not a list is set aside too', () {
      final p = Project.fromJson({...ayahFixture().toJson(), 'cues': 'gone'});
      expect(p.cues, isEmpty);
      expect(p.damagedCues, ['gone']);
      expect(Project.fromJson(p.toJson()).damagedCues, ['gone']);
    });

    test('the sheet says how many timings could not be read', () {
      final p = ayahFixture()..damagedCues = [1, 2];
      expect(buildTimingSheet(p, hardCut).toReview, 2);
      final text = timingSheetText(p, hardCut);
      expect(text, contains('# To review: 2\n# Not listed: 2 saved timings could not be read.\nStart\t'));
      expect(timingSheetText(ayahFixture(), hardCut), isNot(contains('Not listed')));
    });

    test('missing and repeated ids are replaced, keeping every occurrence', () {
      final json = ayahFixture().toJson();
      final cues = (json['cues'] as List).cast<Map<String, dynamic>>();
      cues[1]['id'] = 'one';
      cues[2]['id'] = '';
      cues[3]['id'] = 'one';
      cues[4].remove('id');
      final p = Project.fromJson(jsonDecode(jsonEncode(json)) as Map<String, dynamic>);
      expect(p.damagedCues, isEmpty);
      final ids = [for (final c in p.cues) c.id];
      expect(ids.first, 'one', reason: 'the first keeps its id');
      expect(ids.toSet(), hasLength(5));
      expect(ids.every((id) => id.trim().isNotEmpty), isTrue);
      expect([for (final c in p.cues) (c.sourceTime, c.ref, c.label)],
          [for (final c in ayahFixture().cues) (c.sourceTime, c.ref, c.label)]);
      final again = Project.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
      expect([for (final c in again.cues) c.id], ids, reason: 'settled once saved');
    });

    test('marking the same ayah again makes a cue of its own', () {
      final part = Segment(id: 'a', start: 0, end: 10);
      final ids = {for (var i = 0; i < 100; i++) AyahCue.mark(part, 1, const AyahRef(1, 1)).id};
      expect(ids, hasLength(100));
    });
  });

  group('final timeline', () {
    test('numbers each occurrence and keeps the blank between them', () {
      expect(lines(ayahFixture()), [
        'one 0.00-6.00 #1',
        'two 6.00-12.00 #2',
        'pause 12.00-18.00',
        'three 18.00-30.00 #3',
        'next 30.00-50.00 #1',
      ]);
      expect(issues(ayahFixture()), isEmpty);
    });

    test('follows gaps, on the timeline chapters use', () {
      final p = ayahFixture()..segments.add(Segment(id: 'c', start: 200, end: 230));
      final gap = ExportSettings(join: JoinMode.gap, joinSeconds: 2);
      expect(lines(p, gap)[4], 'next 32.00-52.00 #1');
      expect(chapterLines(p.segments, gap, sourceDuration: 300), ['0:00 First', '0:32 Part 2', '0:54 Part 3']);
      expect([for (final s in buildTimingSheet(p, gap).parts) s.output], [0, 32, 54]);
      expect(buildTimingSheet(p, gap).length, 84);
    });

    test('footage puts parts on the frame grid', () {
      final p = ayahFixture();
      partOf(p, 'a').end = 40.01; // Cut at 40 on a 30 fps grid.
      final rows = buildTimingSheet(p, ExportSettings(video: VideoMode.original)).rows;
      expect(rows.last.start, closeTo(30, 1e-9));
      expect(buildTimingSheet(p, hardCut).rows.last.start, closeTo(30.01, 1e-9));
    });

    test('the frame grid does not make a cue at the start of a part late', () {
      final p = ayahFixture();
      final a = partOf(p, 'a')..start = 10.01; // Cut at 10 on the grid.
      p.cues = [for (final c in p.cues) c.id == 'one' ? c.placedIn(a, 10.01) : c.placedIn(partOf(p, c.segmentId), c.sourceTime)];
      final sheet = buildTimingSheet(p, ExportSettings(video: VideoMode.original));
      expect(sheet.rows.first.cue?.id, 'one');
      expect(sheet.rows.first.start, 0);
      expect(sheet.toReview, 0);
      a.start = 10.02; // And now at 10.033, after the cue.
      final later = buildTimingSheet(p, ExportSettings(video: VideoMode.original));
      expect(later.rowAt(0, 10.02)?.cue?.id, 'one');
      expect(later.refBefore(0, 10.02), const AyahRef(2, 255));
    });

    test('even a very short stretch before the first cue is not marked yet', () {
      final p = ayahFixture();
      p.cues = [for (final c in p.cues) c.id == 'one' ? c.placedIn(partOf(p, 'a'), 10.03) : c];
      final sheet = buildTimingSheet(p, hardCut);
      expect(lines(p).take(2), ['unmarked 0.00-0.03', 'one 0.03-6.00 #1']);
      expect(sheet.rowAt(0, 10)?.cue, isNull);
      expect(sheet.rowAt(0, 10)?.has(CueIssue.unmarked), isTrue);
      expect(sheet.rowAt(0, 10.029)?.cue, isNull);
      expect(sheet.rowAt(0, 10.03)?.cue?.id, 'one');
      expect(sheet.refBefore(0, 10.01), isNull);
      expect(sheet.toReview, 1);
    });

    test('reordering a part takes its cues with it', () {
      final p = ayahFixture();
      p.segments = [p.segments[1], p.segments[0]];
      expect(lines(p), [
        'next 0.00-20.00 #1',
        'one 20.00-26.00 #1',
        'two 26.00-32.00 #2',
        'pause 32.00-38.00',
        'three 38.00-50.00 #3',
      ]);
      expect(issues(p), isEmpty);
      expect([for (final c in p.cues) c.sourceTime], [10, 16, 22, 28, 100], reason: 'the cues themselves stay put');
    });

    test('occurrences are counted in the final order', () {
      final p = ayahFixture();
      p.cues = [...p.cues, AyahCue.mark(partOf(p, 'b'), 110, const AyahRef(2, 255))];
      final added = p.cues.last.id;
      int count(String id) => buildTimingSheet(p, hardCut).rows.singleWhere((r) => r.cue?.id == id).occurrence;
      expect([count('one'), count('three'), count(added)], [1, 3, 4]);
      p.segments = [p.segments[1], p.segments[0]];
      expect([count(added), count('one'), count('three')], [1, 2, 4]);
    });

    test('says where nothing is marked, instead of carrying a reference on', () {
      final p = ayahFixture();
      p.cues = [cueOf(p, 'two')];
      expect(lines(p), ['unmarked 0.00-6.00', 'two 6.00-30.00 #1', 'unmarked 30.00-50.00']);
      final rows = buildTimingSheet(p, hardCut).rows;
      expect(rows.first.has(CueIssue.unmarked), isTrue);
      expect(rows.last.has(CueIssue.unmarked), isTrue);
      expect(cuesToReview(p), 0, reason: 'not the result of an edit');
    });

    test('looks up what is recited at a moment, and what came before it', () {
      final sheet = buildTimingSheet(ayahFixture(), hardCut);
      expect(sheet.rowAt(0, 10)?.cue?.id, 'one');
      expect(sheet.rowAt(0, 21.9)?.cue?.id, 'two');
      expect(sheet.rowAt(0, 22)?.cue?.id, 'pause');
      expect(sheet.rowAt(0, 40)?.cue?.id, 'three');
      expect(sheet.rowAt(1, 105)?.cue?.id, 'next');
      expect(sheet.finalTime(1, 105), 35);
      expect(sheet.refBefore(0, 25), const AyahRef(2, 255), reason: 'past the blank');
      expect(sheet.refBefore(1, 100), const AyahRef(2, 256));
      final unmarkedPart = ayahFixture()..cues.removeLast();
      expect(buildTimingSheet(unmarkedPart, hardCut).refBefore(1, 105), const AyahRef(2, 255),
          reason: 'from the part before');
    });
  });

  group('correcting a boundary', () {
    test('moves that boundary alone', () {
      final p = ayahFixture();
      final parts = partsJson(p);
      p.cues = [for (final c in p.cues) c.id == 'two' ? c.placedIn(partOf(p, 'a'), 17.5) : c];
      expect(lines(p), [
        'one 0.00-7.50 #1',
        'two 7.50-12.00 #2',
        'pause 12.00-18.00',
        'three 18.00-30.00 #3',
        'next 30.00-50.00 #1',
      ]);
      expect(partsJson(p), parts, reason: 'the audio is cut as before');
      expect(cueOf(p, 'two').ref, const AyahRef(2, 255));
      expect(cueOf(p, 'two').label, 'again');
    });

    test('stays between the cues next to it and in the part', () {
      final p = ayahFixture();
      ({double min, double max})? range(String id) => cueRange(p, cueOf(p, id));
      expect(range('one'), (min: 10.0, max: 16 - minCueGap));
      expect(range('pause'), (min: 16 + minCueGap, max: 28 - minCueGap));
      expect(range('three'), (min: 22 + minCueGap, max: 40 - minCueGap));
      p.segments.removeAt(1);
      expect(range('next'), isNull, reason: 'its part is gone');
      partOf(p, 'a').end = 21;
      expect(range('pause'), (min: 16 + minCueGap, max: 21 - minCueGap), reason: 'it can be brought back in');
      expect(range('three'), isNull, reason: 'the one before it is in the way');
    });
  });

  group('cutting parts differently', () {
    test('a trimmed end flags the cue it cuts short and the ones it drops', () {
      final p = ayahFixture();
      partOf(p, 'a').end = 25;
      expect(issues(p), {
        'pause': {CueIssue.partChanged},
        'three': {CueIssue.outsidePart},
      });
      expect(lines(p), ['one 0.00-6.00 #1', 'two 6.00-12.00 #2', 'pause 12.00-15.00', 'next 15.00-35.00 #1']);
      final sheet = buildTimingSheet(p, hardCut);
      expect(sheet.rows[2].warnings.single.message, contains('covered 0:22.00 – 0:28.00'));
      expect(sheet.rows[2].warnings.single.message, contains('now covers 0:22.00 – 0:25.00'));
      expect(sheet.unplaced.single.start, isNull);
      expect(p.cues, hasLength(5), reason: 'nothing is dropped');
      expect(cuesToReview(p), 2);

      partOf(p, 'a').end = 40;
      expect(issues(p), isEmpty, reason: 'undoing the trim clears it');
    });

    test('a trimmed start flags them too', () {
      final p = ayahFixture();
      partOf(p, 'a').start = 18;
      expect(issues(p), {
        'one': {CueIssue.outsidePart},
        'two': {CueIssue.partChanged},
      });
      expect(lines(p).first, 'two 0.00-4.00 #1');
    });

    test('the last cue is flagged however little is trimmed, and when the part grows', () {
      for (final end in [39.9, 41.0]) {
        final p = ayahFixture();
        partOf(p, 'a').end = end;
        expect(issues(p), {
          'three': {CueIssue.partChanged}
        }, reason: '$end');
      }
    });

    test('a part running past the end of the recording is judged by where it really ends', () {
      final p = ayahFixture()..duration = 30;
      final a = partOf(p, 'a')..end = 30.3;
      p.segments = [a];
      p.cues = [AyahCue.mark(a, 10, const AyahRef(1, 1)), AyahCue.mark(a, 20, const AyahRef(1, 2))];
      expect(buildTimingSheet(p, hardCut).toReview, 0);
      for (final end in [30.0, 30.2, 30.45]) {
        a.end = end;
        expect(issues(p), isEmpty, reason: 'nothing that can be heard changed at $end');
      }
      a.end = 29;
      final warning = buildTimingSheet(p, hardCut).rows.last.warnings.single;
      expect(warning.issue, CueIssue.partChanged);
      expect(warning.message, contains('covered 0:20.00 – 0:30.00 of the recording and now covers 0:20.00 – 0:29.00'));
      // Checked at 29, then let run past the end again: that is one more second.
      p.cues = [for (final c in p.cues) c.placedIn(a, c.sourceTime)];
      a.end = 30.3;
      expect(buildTimingSheet(p, hardCut).rows.last.warnings.single.message, contains('now covers 0:20.00 – 0:30.00'));
      expect(cueRange(p, p.cues.last)?.max, 30 - minCueGap);
    });

    test('lining parts up with video frames is not a trim', () {
      final p = ayahFixture();
      for (final s in p.segments) {
        s.end += 0.012;
      }
      p.cues = [for (final c in p.cues) c.placedIn(partOf(p, c.segmentId), c.sourceTime)];
      expect(issues(p, ExportSettings(video: VideoMode.original)), isEmpty);
    });

    test('checking a cut-short cue settles it until the next change', () {
      final p = ayahFixture();
      partOf(p, 'a').end = 35;
      expect(cuesToReview(p), 1);
      p.cues = [for (final c in p.cues) c.id == 'three' ? c.placedIn(partOf(p, 'a'), c.sourceTime) : c];
      expect(issues(p), isEmpty);
      partOf(p, 'a').end = 34;
      expect(issues(p).keys, ['three']);
    });

    test("a deleted part's cues are kept and flagged, and return with it", () {
      final p = ayahFixture();
      final a = p.segments.removeAt(0);
      expect(issues(p), {
        for (final id in ['one', 'two', 'pause', 'three']) id: {CueIssue.partDeleted}
      });
      expect(lines(p), ['next 0.00-20.00 #1']);
      final back = Project.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
      expect(cuesToReview(back), 4, reason: 'also after saving');
      back.segments.insert(0, a);
      expect(issues(back), isEmpty);
      expect(lines(back), lines(ayahFixture()));
    });

    test('two cues at the same moment are flagged, not lost', () {
      final p = ayahFixture();
      p.cues = [...p.cues, AyahCue.mark(partOf(p, 'a'), 28, null)];
      expect(issues(p).values.single, {CueIssue.hidden});
      expect(buildTimingSheet(p, hardCut).all.where((r) => r.cue != null), hasLength(6));
    });
  });

  group('crossfades', () {
    final fade = ExportSettings(join: JoinMode.crossfade, joinSeconds: 2);

    test('cues heard on both sides of one are flagged and both keep their times', () {
      final p = ayahFixture();
      expect(lines(p, fade).sublist(3), ['three 18.00-30.00 #3', 'next 28.00-48.00 #1']);
      expect(issues(p, fade), {
        'three': {CueIssue.crossfade},
        'next': {CueIssue.crossfade},
      });
      final message = buildTimingSheet(p, fade).rows.last.warnings.single.message;
      expect(message, contains('Parts 1 and 2'));
      expect(message, contains('0:28.00 – 0:30.00'));
      for (final j in [JoinMode.hardCut, JoinMode.fade, JoinMode.gap]) {
        expect(issues(p, ExportSettings(join: j, joinSeconds: 2)), isEmpty, reason: j.name);
      }
    });

    test('every cue reaching into one is flagged, inside it or across its edge', () {
      final p = ayahFixture();
      // Starts inside the overlap at the end of a: 39 is 29 on the timeline.
      p.cues = [...p.cues, AyahCue.mark(partOf(p, 'a'), 39, null), AyahCue.mark(partOf(p, 'b'), 101, null)];
      expect(issues(p, fade).keys, unorderedEquals(['three', p.cues[5].id, 'next', p.cues[6].id]));
      // One that ends just as it begins is not.
      p.cues = [for (final c in p.cues) c.id == p.cues[5].id ? c.placedIn(partOf(p, 'a'), 38) : c];
      expect(issues(p, fade).keys, isNot(contains('three')));
    });

    test('occurrences are counted by when they start, not by part', () {
      final p = ayahFixture();
      const ref = AyahRef(1, 1);
      final a = partOf(p, 'a'), b = partOf(p, 'b');
      // The second part comes in at 28, before this one starts at 29.
      p.cues = [AyahCue.mark(a, 39, ref), AyahCue.mark(b, 100, ref), AyahCue.mark(b, 110, ref)];
      final rows = buildTimingSheet(p, fade).rows.where((r) => r.cue != null).toList();
      expect([for (final r in rows) (r.part, r.start, r.occurrence)], [(0, 29.0, 2), (1, 28.0, 1), (1, 38.0, 3)],
          reason: 'still listed part by part');
      expect(rows.take(2).every((r) => r.has(CueIssue.crossfade)), isTrue);
      final counts = [
        for (final l in const LineSplitter().convert(timingSheetText(p, fade)))
          if (l.contains('\t1:1\t')) l.split('\t')[3]
      ];
      expect(counts, ['2', '1', '3']);

      // Starting together, the earlier part counts first.
      p.cues = [AyahCue.mark(b, 100, ref), AyahCue.mark(a, 38, ref)];
      expect([
        for (final r in buildTimingSheet(p, fade).rows)
          if (r.cue != null) (r.part, r.start, r.occurrence)
      ], [(0, 28.0, 1), (1, 28.0, 2)]);
      expect([
        for (final r in buildTimingSheet(p, hardCut).rows)
          if (r.cue != null) r.occurrence
      ], [1, 2]);
    });

    test('use the length the export really uses', () {
      final p = ayahFixture();
      partOf(p, 'b').end = 101; // Short, so the crossfade is cut to 0.49 s.
      final rows = buildTimingSheet(p, fade).rows;
      expect(rows.last.start, closeTo(29.51, 1e-9));
      expect(rows.last.warnings.map((w) => w.issue), contains(CueIssue.crossfade));
    });

    test('are reviewed along with trimming, and only for this way of joining', () {
      final p = ayahFixture();
      partOf(p, 'a').end = 35;
      expect(issues(p, fade)['three'], {CueIssue.partChanged, CueIssue.crossfade});
      expect(cuesToReview(p), 1);
    });
  });

  group('exported text', () {
    test('has a line for every row, on the final timeline', () {
      expect(timingSheetText(ayahFixture(), hardCut), '''
# Ayah timings: Fixture
# Between parts: Hard cut
# Length: 0:50.00, 2 parts
# To review: 0
Start\tEnd\tReference\tOccurrence\tLabel\tPart\tRecording start\tRecording end\tReview
0:00.00\t0:06.00\t2:255\t1\t-\t1\t0:10.00\t0:16.00\t-
0:06.00\t0:12.00\t2:255\t2\tagain\t1\t0:16.00\t0:22.00\t-
0:12.00\t0:18.00\tBlank\t-\t-\t1\t0:22.00\t0:28.00\t-
0:18.00\t0:30.00\t2:255\t3\t-\t1\t0:28.00\t0:40.00\t-
0:30.00\t0:50.00\t2:256\t1\t-\t2\t1:40.00\t2:00.00\t-
''');
    });

    test('carries what is left to review, and cues that have no place', () {
      final p = ayahFixture();
      partOf(p, 'a').end = 25;
      final text = timingSheetText(p, ExportSettings(join: JoinMode.crossfade, joinSeconds: 0.5));
      final rows = [for (final l in const LineSplitter().convert(text)) l.split('\t')];
      expect(text, contains('# Between parts: Crossfade, 0.5 s\n'));
      expect(text, contains('# To review: 3\n'));
      final body = rows.sublist(5);
      expect(body, hasLength(5));
      expect(body.every((r) => r.length == 9), isTrue);
      expect(body[2].last, allOf(contains('Part 1 was cut differently'), contains('crossfade')));
      expect(body[3].last, contains('crossfade'));
      expect(body[4].take(3), ['-', '-', '2:255']);
      expect(body[4].last, contains('no longer includes this'));
    });

    test('never starts a cell with something a spreadsheet would run', () {
      String label(String text) {
        final p = ayahFixture();
        p.cues = [cueOf(p, 'one').withRef(const AyahRef(2, 255), label: text)];
        final row = const LineSplitter().convert(timingSheetText(p, hardCut))[5].split('\t');
        expect(row, hasLength(9), reason: text);
        return row[4];
      }

      for (final risky in ['=1+1', '+1', '-1', '@SUM(A1)', '"=1+1"', '＝1+1', '=HYPERLINK("http://x")']) {
        expect(label(risky), "'$risky");
      }
      expect(label('\t =1+1'), "'=1+1", reason: 'nor after spaces that are dropped');
      expect(label('\u0000=1+1'), "'=1+1");
      for (final fine in ['second half', 'a=b', "it's", '2-3']) {
        expect(label(fine), fine);
      }
      expect(label(''), '-');

      // A title follows "#" in its cell, and the app's own dashes stay as they are.
      final p = ayahFixture()..title = '=1+1';
      partOf(p, 'a').end = 25;
      final lines = const LineSplitter().convert(timingSheetText(p, hardCut));
      expect(lines.first, '# Ayah timings: =1+1');
      for (final cell in lines.expand((l) => l.split('\t'))) {
        expect(cell == '-' || !RegExp(r'^[=+\-@"]').hasMatch(cell), isTrue, reason: cell);
      }
      expect(lines.last.split('\t').take(2), ['-', '-']);
    });

    test('keeps tabs and line breaks out of the columns', () {
      final p = ayahFixture()..title = 'Two\nlines';
      p.cues = [cueOf(p, 'one').withRef(const AyahRef(2, 255), label: 'a\tb\r\nc')];
      final text = timingSheetText(p, hardCut);
      expect(text, contains('# Ayah timings: Two lines\n'));
      expect(text, contains('\ta b c\t'));
    });
  });
}
