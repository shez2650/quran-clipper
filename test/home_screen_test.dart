import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/core/search.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:quran_clipper/ui/home_screen.dart';
import 'package:quran_clipper/ui/rename_dialog.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('qc home ');
    await ProjectStore.initAt(dir);
  });
  tearDown(() => dir.delete(recursive: true));

  Project project(String id, String title, {List<String> parts = const []}) => Project(
        id: id,
        title: title,
        audioPath: p.join(dir.path, id, 'audio.m4a'),
        videoPath: p.join(dir.path, id, 'video.mp4'),
        duration: 600,
        segments: [
          for (final (i, label) in parts.indexed) Segment(id: '$i', start: i * 10, end: i * 10 + 5, label: label),
        ],
      );

  File jsonOf(String id) => File(p.join(dir.path, id, 'project.json'));
  Map<String, dynamic> saved(String id) => jsonDecode(jsonOf(id).readAsStringSync()) as Map<String, dynamic>;
  Project inMemory(String id) => ProjectStore.instance.projects.singleWhere((e) => e.id == id);

  /// Saves [projects], given most recent first, and opens the home screen.
  Future<void> show(WidgetTester t, List<Project> projects,
      {Size size = const Size(800, 1600), TextDirection direction = TextDirection.ltr}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.runAsync(() async {
      for (final project in projects.reversed) {
        await ProjectStore.instance.save(project);
      }
    });
    await t.pumpWidget(MaterialApp(
      builder: (_, child) => Directionality(textDirection: direction, child: child!),
      home: HomeScreen(receiveShares: false),
    ));
    await t.pump();
  }

  /// The ids of the projects listed, from the top.
  List<String> listed(WidgetTester t) =>
      [for (final card in t.widgetList<Card>(find.byType(Card))) (card.key! as ValueKey<String>).value];

  Finder tile(String id) => find.byKey(ValueKey(id));

  Future<void> search(WidgetTester t, String text) async {
    await t.enterText(find.byType(TextField), text);
    await t.pump();
  }

  Future<void> openMenu(WidgetTester t, String id) async {
    await t.tap(find.descendant(of: tile(id), matching: find.byType(PopupMenuButton<String>)));
    await t.pumpAndSettle();
  }

  final titleField = find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField));
  final saveButton = find.widgetWithText(FilledButton, 'Save');

  Future<void> openRename(WidgetTester t, String id) async {
    await openMenu(t, id);
    await t.tap(find.text('Rename'));
    await t.pumpAndSettle();
  }

  /// Lets real file work go on, a step at a time, until [done].
  Future<void> until(WidgetTester t, bool Function() done) async {
    for (var i = 0; i < 500 && !done(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump();
    }
    expect(done(), isTrue, reason: 'still waiting');
    await t.pumpAndSettle();
  }

  Future<void> rename(WidgetTester t, String id, String title) async {
    await openRename(t, id);
    await t.enterText(titleField, title);
    await t.pump();
    await t.tap(saveButton);
    await until(t, () => inMemory(id).title == title.trim() || find.byType(SnackBar).evaluate().isNotEmpty);
  }

  group('search', () {
    List<Project> library() => [
          project('night3', 'Review', parts: ['Al-Mulk 1–10', '']),
          project('night2', 'Review', parts: ['سُورَةُ الرَّحْمَٰن']),
          project('arabic', 'تلاوة سورة الكهف'),
          project('voice', 'Voice_0021'),
        ];

    testWidgets('finds titles and part labels, keeping the most recent first', (t) async {
      await show(t, library());
      expect(listed(t), ['night3', 'night2', 'arabic', 'voice']);

      await search(t, 'rEVIEW');
      expect(listed(t), ['night3', 'night2']);
      await search(t, 'al-mulk');
      expect(listed(t), ['night3']);
      expect(find.textContaining('Part: Al-Mulk 1–10'), findsOneWidget, reason: 'the title does not say why it is here');
      await search(t, 'الرحمن');
      expect(listed(t), ['night2']);
      await search(t, 'الكهف');
      expect(listed(t), ['arabic']);
      expect(find.textContaining('Part:'), findsNothing);
      await search(t, 'سورة');
      expect(listed(t), ['night2', 'arabic'], reason: 'one by its part, one by its title');
      await search(t, 'voice 0021');
      expect(listed(t), ['voice']);
      await search(t, '  ');
      expect(listed(t), ['night3', 'night2', 'arabic', 'voice']);
    });

    testWidgets('clearing it brings back the whole list', (t) async {
      await show(t, library());
      expect(find.byTooltip('Clear search'), findsNothing);
      await search(t, 'الكهف');
      await t.tap(find.byTooltip('Clear search'));
      await t.pump();
      expect(listed(t), ['night3', 'night2', 'arabic', 'voice']);
      expect(t.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    });

    testWidgets('no matches says so, with a way back', (t) async {
      await show(t, library());
      await search(t, 'Yasin');
      expect(listed(t), isEmpty);
      expect(find.text('No project has a title or part called "Yasin"'), findsOneWidget);
      expect(find.text('Clip recitations, add reverb'), findsNothing, reason: 'the library is not empty');
      await t.tap(find.text('Clear search'));
      await t.pump();
      expect(listed(t), ['night3', 'night2', 'arabic', 'voice']);
    });

    testWidgets('shows results from the top after scrolling down', (t) async {
      await show(t, [for (var i = 0; i < 60; i++) project('p$i', 'Night $i')]);
      await t.drag(find.byType(CustomScrollView), const Offset(0, -3000));
      await t.pumpAndSettle();
      expect(tile('p0'), findsNothing);
      await search(t, 'night');
      expect(listed(t).first, 'p0');
    });

    testWidgets('fits the little room left by large text and an open keyboard', (t) async {
      await show(t, library());
      t.view.physicalSize = const Size(800, 360);
      t.view.viewInsets = const FakeViewPadding(bottom: 240);
      t.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      await search(t, 'Yasin');
      expect(t.takeException(), isNull);
      t.view.viewInsets = FakeViewPadding.zero; // The keyboard closes.
      await t.pump();
      await t.ensureVisible(find.text('Clear search'));
      await t.pump();
      await t.tap(find.text('Clear search'));
      await t.pump();
      expect(t.takeException(), isNull);
      expect(listed(t).first, 'night3');
    });

    testWidgets('works right to left on a narrow phone with large text', (t) async {
      // Every letter of the test font is as wide as it is tall, so this is
      // more like 2.5 times larger text in a real one.
      t.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      await show(t, [
        ...library(),
        for (var i = 0; i < 6; i++) project('old$i', 'تسجيل قديم $i'),
      ], size: const Size(360, 640), direction: TextDirection.rtl);
      expect(t.takeException(), isNull);
      const phone = Rect.fromLTWH(0, 0, 360, 640);
      void inside(Finder f) => expect(phone.expandToInclude(t.getRect(f)), phone);
      final buttons = find.byType(FloatingActionButton);
      inside(buttons.first);
      inside(buttons.last);

      // The new project buttons cover nothing at the end of the list.
      await t.drag(find.byType(CustomScrollView), const Offset(0, -5000));
      await t.pumpAndSettle();
      final last = t.getRect(tile('old5'));
      expect(last.bottom, lessThanOrEqualTo(t.getRect(buttons.first).top));

      await search(t, 'Yasin');
      expect(t.takeException(), isNull);
      await t.ensureVisible(find.text('Clear search'));
      await t.pumpAndSettle();
      await t.tap(find.text('Clear search'));
      await t.pump();
      expect(listed(t).first, 'night3');

      await search(t, 'الرحمن');
      expect(listed(t), ['night2']);
      final menu = find.descendant(of: tile('night2'), matching: find.byType(PopupMenuButton<String>));
      inside(menu);
      expect(t.getCenter(menu).dx, lessThan(180), reason: 'at the end of the line, on the left');
      await openMenu(t, 'night2');
      inside(find.text('Rename'));
      inside(find.text('Delete'));
      await t.tap(find.text('Rename'));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      inside(saveButton);
      await t.enterText(titleField, 'ليلة الرحمن');
      await t.pump();
      await t.tap(saveButton);
      await until(t, () => inMemory('night2').title == 'ليلة الرحمن');
      expect(find.text('ليلة الرحمن'), findsOneWidget);
      expect(t.takeException(), isNull);
    });

    testWidgets('an empty library has no search, and starts without an old one', (t) async {
      await show(t, []);
      expect(find.byType(TextField), findsNothing);
      expect(find.text('Clip recitations, add reverb'), findsOneWidget);

      await t.runAsync(() => ProjectStore.instance.save(project('only', 'Only')));
      await t.pump();
      await search(t, 'only');
      await openMenu(t, 'only');
      await t.tap(find.text('Delete'));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(FilledButton, 'Delete'));
      await until(t, () => ProjectStore.instance.projects.isEmpty);
      expect(find.byType(TextField), findsNothing);
      await t.runAsync(() => ProjectStore.instance.save(project('next', 'Something else')));
      await t.pump();
      expect(listed(t), ['next']);
    });

    test('says which part a project was found by, only when its title does not', () {
      List<(String, String?)> found(String query) =>
          [for (final r in searchProjects(library(), query)) (r.project.id, r.part)];
      expect(found('mulk'), [('night3', 'Al-Mulk 1–10')]);
      expect(found('سورة'), [('night2', 'سُورَةُ الرَّحْمَٰن'), ('arabic', null)]);
      expect(found('yasin'), isEmpty);
      for (final blank in ['', '  ', '-', '\u064E']) {
        expect(found(blank), [('night3', null), ('night2', null), ('arabic', null), ('voice', null)]);
      }
    });

    test('ignores spelling differences that are easy to miss', () {
      for (final (text, query) in [
        ('Al-Mulk 1–10', 'al mulk 1-10'),
        ("Qur’an night", "qur'an"),
        ('ٱلرَّحْمَٰنِ', 'الرحمن'),
        ('الرحمن', 'الرَّحْمَٰن'),
        ('سورة الإخلاص', 'سوره الاخلاص'),
        ('يس', 'یس'),
        ('الكهف', 'الکهف'),
        ('هدى', 'هدي'),
        ('\u200Fالفاتحة\u200F  1', 'الفاتحة 1'),
        ('الـــملك', 'الملك'),
      ]) {
        expect(searchKey(text), contains(searchKey(query)), reason: '"$query" in "$text"');
      }
      expect(searchKey('الملك'), isNot(contains(searchKey('الكهف'))));
    });
  });

  group('rename', () {
    for (final (mode, change) in <(String, void Function(Project))>[
      ('clipping', (_) {}),
      ('reverb-only', (e) => e.useWholeFile()),
      ('unchanged-copy', (e) => e.useOriginal()),
    ]) {
      testWidgets('a $mode project keeps everything but its title, also after a restart', (t) async {
        final target = project('target', 'Voice 0021', parts: ['Al-Mulk'])..sourceUrl = 'https://youtu.be/BaW_jenozKc';
        change(target);
        await show(t, [project('newer', 'Newer'), target]);
        final files = [target.audioPath, target.videoPath!, p.join(dir.path, 'target', 'exports', 'Voice 0021.mp3')];
        for (final f in files) {
          File(f)
            ..createSync(recursive: true)
            ..writeAsStringSync('bytes of $f');
        }
        final before = saved('target');

        await rename(t, 'target', '  ليلة القدر  ');
        expect(find.text('ليلة القدر'), findsOneWidget);
        expect(find.text('Voice 0021'), findsNothing);
        expect(find.byType(SnackBar), findsNothing);
        expect(saved('target'), {...before, 'title': 'ليلة القدر'});

        await t.runAsync(() => ProjectStore.initAt(dir));
        expect(ProjectStore.instance.projects.map((e) => e.id), ['newer', 'target']);
        expect(inMemory('target').toJson(), {...before, 'title': 'ليلة القدر'});
        for (final f in files) {
          expect(File(f).readAsStringSync(), 'bytes of $f');
        }
        expect(Directory(p.join(dir.path, 'target')).listSync(), hasLength(4));
      });
    }

    testWidgets('only the chosen one of two projects with the same name changes', (t) async {
      await show(t, [project('a', 'Review'), project('b', 'Review'), project('c', 'Review')]);
      await rename(t, 'b', 'Friday');
      expect(listed(t), ['a', 'b', 'c']);
      expect(find.descendant(of: tile('b'), matching: find.text('Friday')), findsOneWidget);
      expect(find.text('Review'), findsNWidgets(2));
      await t.runAsync(() => ProjectStore.instance.load());
      expect({for (final e in ProjectStore.instance.projects) e.id: e.title}, {'a': 'Review', 'b': 'Friday', 'c': 'Review'});
    });

    testWidgets('a menu left open never acts on another project when the list changes', (t) async {
      final other = project('b', 'Second');
      await show(t, [project('a', 'First'), other]);
      await openMenu(t, 'a');
      await t.runAsync(() => ProjectStore.instance.save(other)); // Moves to the top.
      await t.pump();
      expect(listed(t), ['b', 'a']);
      await t.tap(find.text('Delete'));
      await t.pumpAndSettle();
      expect(find.textContaining('"Second"'), findsNothing);
    });

    testWidgets('works on a search result', (t) async {
      await show(t, [project('a', 'Review'), project('b', 'Review', parts: ['Al-Mulk'])]);
      await search(t, 'mulk');
      await rename(t, 'b', 'Friday');
      expect(listed(t), ['b']);
      expect(find.text('Friday'), findsOneWidget);
      expect(inMemory('a').title, 'Review');
    });

    testWidgets('a blank name cannot be saved, and cancelling changes nothing', (t) async {
      await show(t, [project('a', 'Review')]);
      final before = jsonOf('a').readAsStringSync();
      await openRename(t, 'a');
      expect(t.widget<TextField>(titleField).controller!.text, 'Review');
      expect(find.text('Enter a title'), findsNothing);
      for (final blank in ['', '   ', '\u00A0\t']) {
        await t.enterText(titleField, blank);
        await t.pump();
        expect(find.text('Enter a title'), findsOneWidget);
        expect(t.widget<FilledButton>(saveButton).onPressed, isNull);
        await t.testTextInput.receiveAction(TextInputAction.done);
        await t.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
      }
      await t.enterText(titleField, 'Changed my mind');
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(find.text('Review'), findsOneWidget);
      expect(jsonOf('a').readAsStringSync(), before);
    });

    testWidgets('Enter saves', (t) async {
      await show(t, [project('a', 'Review')]);
      await openRename(t, 'a');
      await t.enterText(titleField, 'Friday');
      await t.testTextInput.receiveAction(TextInputAction.done);
      await until(t, () => inMemory('a').title == 'Friday');
      expect(find.byType(AlertDialog), findsNothing);
      expect(saved('a')['title'], 'Friday');
    });

    testWidgets('one that cannot be saved says so and keeps the old title', (t) async {
      await show(t, [project('a', 'Review', parts: ['Al-Mulk'])]);
      final before = jsonOf('a').readAsStringSync();
      final updated = inMemory('a').updated;
      final folder = p.join(dir.path, 'a');
      addTearDown(() => Process.runSync('chmod', ['755', folder]));
      Process.runSync('chmod', ['555', folder]);

      await rename(t, 'a', 'Friday');
      expect(find.text('Could not rename "Review", so it keeps that title: Permission denied'), findsOneWidget);
      expect(find.text('Friday'), findsNothing);
      expect(find.text('Review'), findsOneWidget);
      expect(inMemory('a').title, 'Review');
      expect(inMemory('a').updated, updated);
      expect(jsonOf('a').readAsStringSync(), before);

      Process.runSync('chmod', ['755', folder]);
      await t.pump(const Duration(seconds: 5)); // The message goes.
      await t.pumpAndSettle();
      await rename(t, 'a', 'Friday');
      expect(saved('a')['title'], 'Friday');
      expect(inMemory('a').title, 'Friday');
    }, skip: Platform.isWindows); // Needs chmod.

    for (final (what, damage, message) in <(String, void Function(File), String)>[
      ('missing', (f) => f.parent.deleteSync(recursive: true), 'its files are missing'),
      ('damaged', (f) => f.writeAsStringSync('{"id": oops'), 'something unexpected went wrong'),
    ]) {
      testWidgets('a project whose files are $what is explained without internal details', (t) async {
        await show(t, [project('secretid', 'Review')]);
        damage(jsonOf('secretid'));
        await rename(t, 'secretid', 'Friday');
        final shown = t.widget<Text>(find.descendant(of: find.byType(SnackBar), matching: find.byType(Text))).data!;
        expect(shown, startsWith('Could not rename "Review", so it keeps that title: $message'));
        expect(shown, isNot(matches(RegExp('Exception|Error|Bad state|secretid|project.json'))));
        expect(inMemory('secretid').title, 'Review');
        expect(find.text('Review'), findsOneWidget);
      });
    }
  });

  group('store rename', () {
    late Project a;
    setUp(() async {
      a = project('a', 'Review', parts: ['Al-Mulk']);
      await ProjectStore.instance.save(a);
    });

    test('saves the title alone, not other edits that were never saved', () async {
      // As written by a newer version, with something this one doesn't know.
      jsonOf('a').writeAsStringSync(jsonEncode(saved('a')..['later'] = {'kept': true}));
      final before = saved('a');
      a
        ..audioPath = '/elsewhere.m4a'
        ..videoPath = null
        ..duration = 1
        ..updated = DateTime(2030)
        ..useOriginal();
      await ProjectStore.instance.rename('a', 'Friday');
      expect(saved('a'), {...before, 'title': 'Friday'});
      expect(a.title, 'Friday');
      expect((a.audioPath, a.keepOriginal), ('/elsewhere.m4a', true), reason: 'the edits are still there to be saved');
    });

    test('is not undone by a save asked for before it landed', () async {
      final renaming = ProjectStore.instance.rename('a', 'Friday');
      a.segments.add(Segment(id: 's', start: 1, end: 2));
      final saving = ProjectStore.instance.save(a);
      expect(a.title, 'Review', reason: 'not until it is saved');
      await Future.wait([renaming, saving]);
      expect(saved('a')['title'], 'Friday');
      expect(saved('a')['segments'], hasLength(2));
    });

    test('is not undone by another copy of the project either', () async {
      final copy = Project.fromJson(a.toJson())..useOriginal();
      final renaming = ProjectStore.instance.rename('a', 'Friday');
      final saving = ProjectStore.instance.save(copy);
      await Future.wait([renaming, saving]);
      expect((saved('a')['title'], saved('a')['keepOriginal']), ('Friday', true));
      expect(ProjectStore.instance.projects.single, same(copy));
      expect(copy.title, 'Friday');
      await ProjectStore.instance.save(copy);
      expect(saved('a')['title'], 'Friday');
    });

    test('that fails leaves the title of a waiting save alone', () async {
      jsonOf('a').deleteSync();
      final renaming = expectLater(ProjectStore.instance.rename('a', 'Friday'), throwsA(isA<ProjectMissing>()));
      final saving = ProjectStore.instance.save(a..title = 'Edited');
      await Future.wait([renaming, saving]);
      expect((saved('a')['title'], a.title), ('Edited', 'Edited'));
    });

    test('gives way to a title edited after it', () async {
      await ProjectStore.instance.rename('a', 'Friday');
      await ProjectStore.instance.save(a..title = 'Saturday');
      expect((saved('a')['title'], a.title), ('Saturday', 'Saturday'));
    });

    test('does not change that a save keeps the title it was asked to save', () async {
      final first = ProjectStore.instance.save(a..title = 'First');
      a.title = 'Second';
      await first;
      expect(saved('a')['title'], 'First');
      expect(a.title, 'Second');
      final second = ProjectStore.instance.save(a);
      a.title = 'Not saved yet';
      await second;
      expect(saved('a')['title'], 'Second');
    });

    test('refuses a blank title, and does not bring back a deleted project', () async {
      expect(() => ProjectStore.instance.rename('a', ' \n'), throwsArgumentError);
      final deleting = ProjectStore.instance.delete(a);
      await expectLater(ProjectStore.instance.rename('a', 'Friday'), throwsA(isA<ProjectMissing>()));
      await deleting;
      expect(Directory(p.join(dir.path, 'a')).existsSync(), isFalse);
    });

    test('refuses a project.json that links elsewhere or names another project', () async {
      final json = jsonOf('a').readAsStringSync();
      jsonOf('a').writeAsStringSync(jsonEncode(saved('a')..['id'] = 'b'));
      await expectLater(ProjectStore.instance.rename('a', 'Friday'), throwsFormatException);
      final outside = File(p.join(dir.path, 'outside.json'))..writeAsStringSync(json);
      jsonOf('a').deleteSync();
      Link(jsonOf('a').path).createSync(outside.path);
      await expectLater(ProjectStore.instance.rename('a', 'Friday'), throwsA(isA<FileSystemException>()));
      expect(outside.readAsStringSync(), json);
      expect(a.title, 'Review');
    }, skip: Platform.isWindows ? 'symbolic links need extra rights on Windows' : null);
  });

  testWidgets('the rename dialog gives back the trimmed title', (t) async {
    String? given;
    await t.pumpWidget(MaterialApp(
      home: Builder(builder: (c) => TextButton(onPressed: () async => given = await askProjectTitle(c, 'Old'), child: const Text('Go'))),
    ));
    await t.tap(find.text('Go'));
    await t.pumpAndSettle();
    await t.enterText(titleField, ' New ');
    await t.pump();
    await t.tap(saveButton);
    await t.pumpAndSettle();
    expect(given, 'New');
  });
}
