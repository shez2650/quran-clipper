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
  Future<void> show(WidgetTester t, List<Project> projects) async {
    t.view.physicalSize = const Size(800, 1600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.runAsync(() async {
      for (final project in projects.reversed) {
        await ProjectStore.instance.save(project);
      }
    });
    await t.pumpWidget(MaterialApp(home: HomeScreen(receiveShares: false)));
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
      // A file where the project's folder should be: nothing can be saved.
      final folder = Directory(p.join(dir.path, 'a'));
      final aside = Directory('${dir.path} aside');
      addTearDown(() => aside.existsSync() ? aside.deleteSync(recursive: true) : null);
      folder.renameSync(aside.path);
      final block = File(folder.path)..createSync();

      await rename(t, 'a', 'Friday');
      expect(find.textContaining('Could not rename "Review", so it keeps that title: '), findsOneWidget);
      expect(find.text('Friday'), findsNothing);
      expect(find.text('Review'), findsOneWidget);
      expect(inMemory('a').title, 'Review');
      expect(inMemory('a').updated, updated);

      block.deleteSync();
      aside.renameSync(folder.path);
      expect(jsonOf('a').readAsStringSync(), before);
      await t.pump(const Duration(seconds: 5)); // The message goes.
      await t.pumpAndSettle();
      await rename(t, 'a', 'Friday');
      expect(saved('a')['title'], 'Friday');
      expect(inMemory('a').title, 'Friday');
    });
  });

  group('store rename', () {
    test('is not undone by a save asked for before it landed', () async {
      final a = project('a', 'Review');
      await ProjectStore.instance.save(a);
      final renaming = ProjectStore.instance.rename('a', 'Friday');
      a.segments.add(Segment(id: 's', start: 1, end: 2));
      final saving = ProjectStore.instance.save(a);
      expect(a.title, 'Review', reason: 'not until it is saved');
      await Future.wait([renaming, saving]);
      expect(saved('a')['title'], 'Friday');
      expect(saved('a')['segments'], hasLength(1));
    });

    test('refuses a blank title, and does not bring back a deleted project', () async {
      final a = project('a', 'Review');
      await ProjectStore.instance.save(a);
      expect(() => ProjectStore.instance.rename('a', ' \n'), throwsArgumentError);
      final deleting = ProjectStore.instance.delete(a);
      await expectLater(ProjectStore.instance.rename('a', 'Friday'), throwsStateError);
      await deleting;
      expect(Directory(p.join(dir.path, 'a')).existsSync(), isFalse);
    });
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
