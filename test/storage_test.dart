import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:quran_clipper/core/models.dart';
import 'package:quran_clipper/services/diagnostics.dart';
import 'package:quran_clipper/services/storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
      SettingsStore.instance.googleCredentials = 'first';
      SettingsStore.instance.googleCredentials = 'second';
      expect(SettingsStore.instance.googleCredentials, 'second');
      await SettingsStore.instance.flushSecrets();
      expect(secrets.writes, ['googleCredentials=first', 'googleCredentials=second']);
      expect(secrets.values['googleCredentials'], 'second');
    });

    test('a broken secret store keeps the plain preferences instead of signing out', () async {
      SharedPreferences.setMockInitialValues({'googleCredentials': '{"kept":true}'});
      await SettingsStore.init(secrets: _BrokenSecrets());
      expect(SettingsStore.instance.googleCredentials, '{"kept":true}');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('googleCredentials'), '{"kept":true}');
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

    test('app version matches pubspec.yaml', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final version = RegExp(r'^version:\s*([^+\s]+)', multiLine: true).firstMatch(pubspec)!.group(1);
      expect(appVersion, version);
    });
  });
}
