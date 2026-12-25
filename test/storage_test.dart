import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/services/diagnostics.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:quran_clipper/services/youtube_service.dart';
import 'package:quran_clipper/ui/home_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ayah_fixture.dart';

class _Paths extends Fake with MockPlatformInterfaceMixin implements PathProviderPlatform {
  _Paths(this.docs, this.support);
  final String? docs;
  final String support;
  @override
  Future<String?> getApplicationDocumentsPath() async {
    if (docs == null) throw PlatformException(code: 'denied', message: 'Documents access refused');
    return docs;
  }

  @override
  Future<String?> getApplicationSupportPath() async => support;
}

/// A secret store whose writes can be held, to check the order they land in.
class _SlowSecrets implements SecretStore {
  final values = <String, String>{};
  final writes = <String>[];
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String? value) async {
    await Future<void>.delayed(Duration(milliseconds: value == 'first' ? 30 : 1));
    writes.add('$key=$value');
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }
}

/// A secret store that refuses to write or delete the keys in [failing].
class _FlakySecrets implements SecretStore {
  _FlakySecrets({Set<String>? failing}) : failing = failing ?? {};
  final Set<String> failing;
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String? value) async {
    if (failing.contains(key)) throw PlatformException(code: 'secure_store', message: 'Keystore is busy');
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }
}

class _BrokenSecrets implements SecretStore {
  @override
  Future<String?> read(String key) => throw PlatformException(code: 'secure_store');
  @override
  Future<void> write(String key, String? value) => throw PlatformException(code: 'secure_store');
}

Project _project(String id, {String title = 'Recitation'}) =>
    Project(id: id, title: title, audioPath: '/nowhere/a.m4a', duration: 60);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('qc storage ');
    PathProviderPlatform.instance = _Paths(p.join(dir.path, 'Documents'), p.join(dir.path, 'Support'));
    SharedPreferences.setMockInitialValues({});
    await SettingsStore.init();
    await ProjectStore.init();
  });
  tearDown(() => dir.delete(recursive: true));

  group('safe file names', () {
    test('keep ordinary titles and drop characters files cannot have', () {
      expect(safeFileName('Surah Al-Mulk'), 'Surah Al-Mulk');
      expect(safeFileName('a/b\\c:d*e?f"g<h>i|j'), 'a b c d e f g h i j');
      expect(safeFileName('  \n\t '), 'Recitation');
      expect(safeFileName('tab\there'), 'tab here');
    });

    test('never cut a character or emoji in half', () {
      final emoji = '🕌' * 60; // Each is two UTF-16 units.
      final name = safeFileName(emoji);
      expect(name.length, lessThanOrEqualTo(80));
      expect(name.length.isEven, isTrue);
      expect(() => utf8.encode(name), returnsNormally);
      expect(name.runes.every((r) => r == '🕌'.runes.single), isTrue);
      // A family emoji is one character made of several code points.
      final family = '👨‍👩‍👧‍👦';
      final cut = safeFileName('${'x' * 75}$family');
      expect(cut, 'x' * 75, reason: 'the whole emoji does not fit, so none of it is kept');
      expect(safeFileName('${'x' * 60}$family'), '${'x' * 60}$family');
    });

    test('stay within 200 UTF-8 bytes', () {
      final arabic = 'سورة الملك ' * 20;
      expect(utf8.encode(safeFileName(arabic)).length, lessThanOrEqualTo(200));
      expect(utf8.encode(safeFileName('中' * 80)).length, lessThanOrEqualTo(200));
    });

    test('no trailing dots or spaces', () {
      expect(safeFileName('Recitation...'), 'Recitation');
      expect(safeFileName('Recitation . . '), 'Recitation');
      expect(safeFileName('...'), 'Recitation');
      expect(safeFileName('${'a' * 79}.b'), 'a' * 79, reason: 'cut at 80, then the trailing dot goes');
    });

    test('never a Windows device name', () {
      for (final reserved in ['CON', 'con', 'PRN', 'AUX', 'NUL', 'nul', 'COM1', 'com9', 'LPT1', 'Lpt9', 'CON.txt', 'nul .x']) {
        final name = safeFileName(reserved);
        expect(name.startsWith('_'), isTrue, reason: reserved);
      }
      for (final fine in ['CONSOLE', 'COM10', 'COM0', 'Nullah', 'auxiliary']) {
        expect(safeFileName(fine), fine);
      }
    });
  });

  group('project store', () {
    test('only accepts ids that are safe folder names', () {
      for (final bad in ['', '..', '.', 'a/b', r'a\b', '../x', 'a b', 'x' * 65, 'ü']) {
        expect(ProjectStore.isValidId(bad), isFalse, reason: bad);
        expect(() => ProjectStore.instance.dirFor(bad), throwsArgumentError, reason: bad);
      }
      expect(ProjectStore.isValidId(newId()), isTrue);
      expect(ProjectStore.isValidId('A-b_9'), isTrue);
      expect(() => ProjectStore.instance.save(_project('../escape')), throwsArgumentError);
      expect(() => ProjectStore.instance.deleteById('..'), throwsArgumentError);
    });

    test('a project from before ayah timings opens and saves unchanged', () async {
      final store = ProjectStore.instance;
      final file = File(p.join((await store.createDir('legacy')).path, 'project.json'));
      final old = {
        'id': 'legacy',
        'title': 'Before timings',
        'audioPath': '/nowhere/a.m4a',
        'videoPath': null,
        'videoHeight': null,
        'videoRequestedHeight': null,
        'sourceUrl': 'https://example.com/v',
        'duration': 60.5,
        'reverbOnly': false,
        'keepOriginal': false,
        'segments': [
          {'id': 's1', 'start': 1.25, 'end': 20.0, 'label': 'One'},
          {'id': 's2', 'start': 30.0, 'end': 41.5, 'label': ''},
        ],
        'created': '2026-01-01T00:00:00.000',
        'updated': '2026-01-02T00:00:00.000',
      };
      await file.writeAsString(jsonEncode(old));
      await store.load();
      expect(store.projects.single.cues, isEmpty);
      await store.save(store.projects.single);
      final saved = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      expect(saved..remove('updated'), old..remove('updated'));
    });

    test('ayah timings survive closing the app, repeats and blanks included', () async {
      final project = ayahFixture();
      final cues = jsonEncode(project.toJson()['cues']);
      await ProjectStore.instance.save(project);
      await ProjectStore.init();
      final back = ProjectStore.instance.projects.single;
      expect(jsonEncode(back.toJson()['cues']), cues);
      expect([for (final c in back.cues) '${c.id} ${c.ref ?? 'blank'}'],
          ['one 2:255', 'two 2:255', 'pause blank', 'three 2:255', 'next 2:256']);
      expect([for (final s in back.segments) (s.id, s.start, s.end)], [('a', 10.0, 40.0), ('b', 100.0, 120.0)]);
    });

    test('damaged ayah timings never hide a project, and are not lost by saving it', () async {
      final store = ProjectStore.instance;
      final file = File(p.join((await store.createDir('ayahs')).path, 'project.json'));
      final json = ayahFixture().toJson();
      final bad = [
        {'id': 'half', 'segmentId': 'a', 'sourceTime': 5, 'surah': 2, 'ayah': null},
        {'surah': 200, 'ayah': 1},
        'nonsense',
      ];
      await file.writeAsString(jsonEncode({...json, 'cues': [bad[0], ...json['cues'] as List, bad[1], bad[2]]}));
      await store.load();
      final project = store.projects.single;
      expect(project.segments, hasLength(2));
      expect([for (final c in project.cues) c.id], ['one', 'two', 'pause', 'three', 'next']);
      expect(project.damagedCues, bad);

      project.title = 'Renamed';
      await store.save(project);
      await store.load();
      expect(store.projects.single.title, 'Renamed');
      expect(store.projects.single.cues, hasLength(5));
      expect(store.projects.single.damagedCues, bad);
    });

    test('a project is only loaded from the folder named after it', () async {
      final root = ProjectStore.instance.root;
      Future<void> put(String folder, Project project) async {
        final d = await Directory(p.join(root.path, folder)).create();
        await File(p.join(d.path, 'project.json')).writeAsString(jsonEncode(project.toJson()));
      }

      await put('good', _project('good'));
      await put('mismatch', _project('somebody-else'));
      await put('bad name', _project('bad name'));
      await ProjectStore.instance.load();
      expect(ProjectStore.instance.projects.map((e) => e.id), ['good']);
      // Skipped folders are left alone.
      expect(Directory(p.join(root.path, 'mismatch')).existsSync(), isTrue);
    });

    test('delete removes only that project folder', () async {
      final keep = _project('keep');
      final gone = _project('gone');
      await ProjectStore.instance.save(keep);
      await ProjectStore.instance.save(gone);
      final outside = File(p.join(dir.path, 'outside.txt'))..writeAsStringSync('mine');
      await ProjectStore.instance.delete(gone);
      expect(ProjectStore.instance.dirFor('gone').existsSync(), isFalse);
      expect(ProjectStore.instance.dirFor('keep').existsSync(), isTrue);
      expect(outside.readAsStringSync(), 'mine');
      expect(ProjectStore.instance.projects.map((e) => e.id), ['keep']);
    });

    test('delete refuses a project folder that links elsewhere', () async {
      final target = await Directory(p.join(dir.path, 'precious')).create();
      File(p.join(target.path, 'keep.txt')).writeAsStringSync('keep');
      await Link(p.join(ProjectStore.instance.root.path, 'linked')).create(target.path);
      await expectLater(ProjectStore.instance.deleteById('linked'), throwsA(isA<FileSystemException>()));
      expect(File(p.join(target.path, 'keep.txt')).readAsStringSync(), 'keep');
    }, skip: Platform.isWindows ? 'symbolic links need extra rights on Windows' : null);

    test('a project folder that links elsewhere is neither loaded nor saved through', () async {
      final root = ProjectStore.instance.root.path;
      final elsewhere = await Directory(p.join(dir.path, 'elsewhere')).create();
      final json = File(p.join(elsewhere.path, 'project.json'))
        ..writeAsStringSync(jsonEncode(_project('linked', title: 'Outside').toJson()));
      await Link(p.join(root, 'linked')).create(elsewhere.path);
      // A real folder whose project.json links to a file elsewhere.
      final real = await Directory(p.join(root, 'jsonlink')).create();
      final outsideJson = File(p.join(dir.path, 'outside.json'))
        ..writeAsStringSync(jsonEncode(_project('jsonlink', title: 'Outside too').toJson()));
      await Link(p.join(real.path, 'project.json')).create(outsideJson.path);

      await ProjectStore.instance.load();
      expect(ProjectStore.instance.projects.map((e) => e.id), isNot(anyOf(contains('linked'), contains('jsonlink'))));
      await expectLater(ProjectStore.instance.save(_project('linked', title: 'Overwritten')), throwsA(isA<FileSystemException>()));
      expect((jsonDecode(json.readAsStringSync()) as Map)['title'], 'Outside');
      expect(() => ProjectStore.instance.dirFor('linked'), throwsA(isA<FileSystemException>()));
      await expectLater(ProjectStore.instance.createDir('linked'), throwsA(isA<FileSystemException>()));
      // Saving into the real folder replaces the link, never what it points to.
      await ProjectStore.instance.save(_project('jsonlink', title: 'Saved here'));
      expect((jsonDecode(outsideJson.readAsStringSync()) as Map)['title'], 'Outside too');
      expect(FileSystemEntity.isLinkSync(p.join(real.path, 'project.json')), isFalse);
    }, skip: Platform.isWindows ? 'symbolic links need extra rights on Windows' : null);

    test('a deletion that fails leaves the project listed and still saving', () async {
      final project = _project('survivor');
      await ProjectStore.instance.save(project);
      final folder = ProjectStore.instance.dirFor('survivor');
      final moved = await folder.rename(p.join(dir.path, 'moved away'));
      await Link(folder.path).create(moved.path);
      await expectLater(ProjectStore.instance.delete(project), throwsA(isA<FileSystemException>()));
      expect(ProjectStore.instance.projects.map((e) => e.id), contains('survivor'));
      // Put the real folder back, then carry on editing.
      await Link(folder.path).delete();
      await moved.rename(folder.path);
      await ProjectStore.instance.save(project..title = 'Edited afterwards');
      final saved = jsonDecode(File(p.join(folder.path, 'project.json')).readAsStringSync()) as Map;
      expect(saved['title'], 'Edited afterwards');
      expect(await ProjectStore.instance.createDir('survivor'), isA<Directory>());
      // And it can still be deleted for real.
      await ProjectStore.instance.delete(project);
      expect(folder.existsSync(), isFalse);
      expect(ProjectStore.instance.projects.map((e) => e.id), isNot(contains('survivor')));
    }, skip: Platform.isWindows ? 'symbolic links need extra rights on Windows' : null);

    test('saves of one project land in order, each through its own temporary file', () async {
      final project = _project('order');
      final saves = <Future<void>>[];
      for (var i = 0; i < 20; i++) {
        project.title = 'Title $i';
        saves.add(ProjectStore.instance.save(project));
      }
      await Future.wait(saves);
      final saved = jsonDecode(File(p.join(ProjectStore.instance.dirFor('order').path, 'project.json')).readAsStringSync()) as Map;
      expect(saved['title'], 'Title 19');
      final leftovers = ProjectStore.instance.dirFor('order').listSync().where((e) => e.path.endsWith('.tmp'));
      expect(leftovers, isEmpty);
      expect(ProjectStore.instance.projects.where((e) => e.id == 'order'), hasLength(1));
    });

    test('a failed save leaves the last good one usable, and the next one works', () async {
      final project = _project('full', title: 'Good');
      await ProjectStore.instance.save(project);
      final folder = ProjectStore.instance.dirFor('full').path;
      await Process.run('chmod', ['555', folder]);
      try {
        await expectLater(ProjectStore.instance.save(project..title = 'Refused'), throwsA(isA<FileSystemException>()));
      } finally {
        await Process.run('chmod', ['755', folder]);
      }
      await ProjectStore.instance.load();
      expect(ProjectStore.instance.projects.single.title, 'Good');
      await ProjectStore.instance.save(project..title = 'Latest');
      await ProjectStore.instance.load();
      expect(ProjectStore.instance.projects.single.title, 'Latest');
      expect(Directory(folder).listSync().where((e) => e.path.endsWith('.tmp')), isEmpty);
    }, skip: Platform.isWindows ? 'needs chmod' : null);

    test('a save still in flight when the project is deleted cannot bring it back', () async {
      final project = _project('racing');
      await ProjectStore.instance.save(project);
      // An autosave starts, then the project is deleted before it lands, and
      // another autosave arrives after.
      final inFlight = ProjectStore.instance.save(project..title = 'edited');
      final deleting = ProjectStore.instance.delete(project);
      final late = ProjectStore.instance.save(project..title = 'later');
      await Future.wait([inFlight, deleting, late]);
      expect(ProjectStore.instance.dirFor('racing').existsSync(), isFalse);
      expect(ProjectStore.instance.projects.where((e) => e.id == 'racing'), isEmpty);
      await ProjectStore.instance.load();
      expect(ProjectStore.instance.projects.where((e) => e.id == 'racing'), isEmpty);
      expect(() => ProjectStore.instance.createDir('racing'), throwsStateError);
    });

    test('starts from the app support folder when Documents is refused', () async {
      PathProviderPlatform.instance = _Paths(null, p.join(dir.path, 'Support'));
      await ProjectStore.init();
      expect(p.isWithin(p.join(dir.path, 'Support'), ProjectStore.instance.root.path), isTrue);
      expect(ProjectStore.instance.root.path, endsWith(p.join('Quran Clipper', 'projects')));
      await ProjectStore.instance.save(_project('works'));
      expect(ProjectStore.instance.dirFor('works').existsSync(), isTrue);
    });

    test('Documents stays the default, so existing projects are found', () async {
      expect(ProjectStore.instance.root.path, p.join(dir.path, 'Documents', 'Quran Clipper', 'projects'));
    });
  });

  group('secrets', () {
    test('plain preferences from older versions move into the secret store', () async {
      SharedPreferences.setMockInitialValues({'googleClientSecret': 's3cret', 'googleCredentials': '{"a":1}', 'googleClientId': 'id'});
      final secrets = _SlowSecrets();
      await SettingsStore.init(secrets: secrets);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('googleClientSecret'), isNull);
      expect(prefs.getString('googleCredentials'), isNull);
      expect(SettingsStore.instance.googleClientSecret, 's3cret');
      expect(SettingsStore.instance.googleCredentials, '{"a":1}');
      expect(SettingsStore.instance.googleClientId, 'id');
      expect(secrets.values['googleClientSecret'], 's3cret');
    });

    test('writes land in the order they were made', () async {
      final secrets = _SlowSecrets();
      await SettingsStore.init(secrets: secrets);
      unawaited(SettingsStore.instance.setGoogleCredentials('first'));
      unawaited(SettingsStore.instance.setGoogleCredentials('second'));
      expect(SettingsStore.instance.googleCredentials, 'second');
      await SettingsStore.instance.flushSecrets();
      expect(secrets.writes, ['googleCredentials=first', 'googleCredentials=second']);
      expect(secrets.values['googleCredentials'], 'second');
    });

    test('a broken secret store keeps the plain sign-in, and never writes anything new in plain text', () async {
      SharedPreferences.setMockInitialValues({'googleCredentials': '{"kept":true}'});
      await SettingsStore.init(secrets: _BrokenSecrets());
      expect(SettingsStore.instance.googleCredentials, '{"kept":true}');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('googleCredentials'), '{"kept":true}');
      await expectLater(SettingsStore.instance.setGoogleCredentials('{"new":true}'), throwsA(isA<PlatformException>()));
      expect(prefs.getString('googleCredentials'), '{"kept":true}', reason: 'the new sign-in is not saved in plain text');
    });

    test('a move that fails part-way loses nothing, and never falls back to plain text', () async {
      SharedPreferences.setMockInitialValues({'googleClientSecret': 's3cret', 'googleCredentials': '{"a":1}', 'googleClientId': 'id'});
      final secrets = _FlakySecrets(failing: {'googleCredentials'});
      await SettingsStore.init(secrets: secrets);
      final prefs = await SharedPreferences.getInstance();
      // The client secret was copied in, the sign-in wasn't: both still work...
      expect(secrets.values['googleClientSecret'], 's3cret');
      expect(SettingsStore.instance.googleClientSecret, 's3cret');
      expect(SettingsStore.instance.googleCredentials, '{"a":1}');
      // ...and no plain copy is removed until all of them are safely moved.
      expect(prefs.getString('googleClientSecret'), 's3cret');
      expect(prefs.getString('googleCredentials'), '{"a":1}');

      // A failed save is reported, and nothing new goes into plain text.
      await expectLater(SettingsStore.instance.setGoogleCredentials('{"b":2}'), throwsA(isA<PlatformException>()));
      expect(prefs.getString('googleCredentials'), '{"a":1}');

      // Once the store works, a new sign-in goes there and the stale plain
      // copy goes.
      secrets.failing.clear();
      await SettingsStore.instance.setGoogleCredentials('{"c":3}');
      expect(secrets.values['googleCredentials'], '{"c":3}');
      expect(prefs.getString('googleCredentials'), isNull);

      // The next start finishes the move.
      await SettingsStore.init(secrets: secrets);
      expect(prefs.getString('googleClientSecret'), isNull);
      expect(SettingsStore.instance.googleClientSecret, 's3cret');
      expect(SettingsStore.instance.googleCredentials, '{"c":3}');
    });

    test('a stale plain copy never hides a newer stored sign-in', () async {
      SharedPreferences.setMockInitialValues({'googleCredentials': '{"old":1}'});
      final secrets = _FlakySecrets()..values['googleCredentials'] = '{"new":2}';
      await SettingsStore.init(secrets: secrets);
      expect(SettingsStore.instance.googleCredentials, '{"new":2}');
      expect(secrets.values['googleCredentials'], '{"new":2}');
      expect((await SharedPreferences.getInstance()).getString('googleCredentials'), isNull);
    });

    test('signing out says so when the saved sign-in could not be removed', () async {
      final secrets = _FlakySecrets()..values['googleCredentials'] = '{"token":1}';
      await SettingsStore.init(secrets: secrets);
      expect(YouTubeService.instance.isSignedIn, isTrue);
      secrets.failing.add('googleCredentials');
      await expectLater(YouTubeService.instance.signOut(), throwsA(isA<PlatformException>()));
      expect(YouTubeService.instance.isSignedIn, isFalse, reason: 'signed out for now');
      expect(secrets.values['googleCredentials'], '{"token":1}', reason: 'still saved, which the user is told');
      secrets.failing.clear();
      await YouTubeService.instance.signOut();
      expect(secrets.values, isEmpty);
    });

    test('a test can keep its secrets apart from the real ones', () async {
      SharedPreferences.setMockInitialValues({'googleCredentials': 'real', 'qcTest_googleCredentials': 'test'});
      final secrets = _FlakySecrets();
      await SettingsStore.init(secrets: secrets, keyPrefix: 'qcTest_');
      expect(SettingsStore.instance.googleCredentials, 'test');
      await SettingsStore.instance.setGoogleCredentials(null);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('googleCredentials'), 'real');
      expect(secrets.values.keys, isEmpty);
    });
  });

  group('diagnostics', () {
    test('never contain tokens or the client secret', () {
      const leaked = 'token: ya29.a0AbCdEf-123 refresh 1//0gAbCdEfGhIjKlMn secret GOCSPX-abc_DEF '
          '{"access_token":"xyz","refresh_token":"abc"} /Users/someone/Music';
      final clean = sanitizeDiagnostics(leaked, home: '/Users/someone');
      for (final secret in ['ya29.a0AbCdEf-123', '1//0gAbCdEfGhIjKlMn', 'GOCSPX-abc_DEF', '"xyz"', '"abc"', '/Users/someone']) {
        expect(clean, isNot(contains(secret)));
      }
      expect(clean, contains('~/Music'));
    });

    test('reports the installed version and CI build number', () async {
      PackageInfo.setMockInitialValues(
        appName: 'Quran Clipper', packageName: 'test', version: '2.0.1', buildNumber: '177', buildSignature: '',
      );
      expect(await diagnosticsReport(), startsWith('Quran Clipper 2.0.1 (build 177)\n'));
    });

    test('the local Android build upgrades the published v1.2.2 APK', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final build = RegExp(r'^version:\s*[^+\s]+\+(\d+)$', multiLine: true).firstMatch(pubspec)!.group(1)!;
      expect(int.parse(build), greaterThan(41));
    });
  });

  group('home screen', () {
    Future<void> show(WidgetTester t) async {
      await t.pumpWidget(MaterialApp(home: HomeScreen()));
      await t.pump();
    }

    testWidgets('says nothing about storage when projects are in their usual folder', (t) async {
      await show(t);
      expect(find.byType(TemporaryStorageWarning), findsNothing);
    });

    testWidgets('says when projects are in a temporary folder', (t) async {
      await t.runAsync(() => ProjectStore.initAt(Directory(p.join(dir.path, 'Temporary')), temporary: true));
      await show(t);
      expect(find.byType(TemporaryStorageWarning), findsOneWidget);
      expect(find.textContaining('may clear it'), findsOneWidget);
    });

    testWidgets('a deletion that fails is reported, and the project stays', (t) async {
      final project = _project('stuck', title: 'Stuck project');
      await t.runAsync(() async {
        await ProjectStore.instance.save(project);
        final folder = ProjectStore.instance.dirFor('stuck');
        final moved = await folder.rename(p.join(dir.path, 'stuck moved'));
        await Link(folder.path).create(moved.path);
      });
      await show(t);
      await t.tap(find.byType(PopupMenuButton<String>));
      await t.pumpAndSettle();
      await t.tap(find.text('Delete').last);
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(FilledButton, 'Delete'));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await t.pumpAndSettle();
      expect(find.textContaining('Could not delete "Stuck project"'), findsOneWidget);
      expect(find.text('Stuck project'), findsOneWidget);
    }, skip: Platform.isWindows);
  });
}
