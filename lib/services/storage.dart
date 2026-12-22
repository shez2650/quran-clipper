import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/models.dart';

/// Where the Google client secret and sign-in tokens are kept.
abstract class SecretStore {
  Future<String?> read(String key);

  /// Removes the value when [value] is null.
  Future<void> write(String key, String? value);
}

/// Plain app preferences. Used on computers, where the ad-hoc signed macOS
/// app can't use the system keychain's data protection, and as a fallback.
class PrefsSecretStore implements SecretStore {
  PrefsSecretStore(this._prefs);
  final SharedPreferences _prefs;

  @override
  Future<String?> read(String key) async => _prefs.getString(key);

  @override
  Future<void> write(String key, String? value) async {
    if (value == null) {
      await _prefs.remove(key);
    } else {
      await _prefs.setString(key, value);
    }
  }
}

/// Encrypted with an AES-256-GCM key that never leaves the Android Keystore
/// (see MainActivity.kt).
class AndroidKeystoreSecretStore implements SecretStore {
  AndroidKeystoreSecretStore({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('quran_clipper/secure_store');
  final MethodChannel _channel;

  @override
  Future<String?> read(String key) => _channel.invokeMethod<String>('read', {'key': key});

  @override
  Future<void> write(String key, String? value) => value == null
      ? _channel.invokeMethod<void>('delete', {'key': key})
      : _channel.invokeMethod<void>('write', {'key': key, 'value': value});
}

/// App-wide preferences: export defaults and Google credentials.
class SettingsStore extends ChangeNotifier {
  SettingsStore._(this._prefs, this._secretStore);
  static late SettingsStore instance;

  static const _clientSecretKey = 'googleClientSecret';
  static const _credentialsKey = 'googleCredentials';
  static const _secretKeys = [_clientSecretKey, _credentialsKey];

  static Future<void> init({SecretStore? secrets}) async {
    final prefs = await SharedPreferences.getInstance();
    final store = SettingsStore._(prefs, secrets ?? (Platform.isAndroid ? AndroidKeystoreSecretStore() : PrefsSecretStore(prefs)));
    await store._loadSecrets();
    instance = store;
  }

  final SharedPreferences _prefs;
  SecretStore _secretStore;
  final _secrets = <String, String>{};
  Future<void> _writes = Future.value();

  /// Reads the secrets once, moving any left in plain preferences by an older
  /// version into the secret store. If the secret store can't be used, the
  /// plain preferences stay in use, so nobody is signed out by an upgrade.
  Future<void> _loadSecrets() async {
    final store = _secretStore;
    if (store is PrefsSecretStore) {
      for (final key in _secretKeys) {
        final v = _prefs.getString(key);
        if (v != null) _secrets[key] = v;
      }
      return;
    }
    try {
      for (final key in _secretKeys) {
        final plain = _prefs.getString(key);
        if (plain != null) {
          // Only forget the plain copy once the secret store has it.
          await store.write(key, plain);
          if (await store.read(key) != plain) throw StateError('Secure storage did not keep $key');
          await _prefs.remove(key);
          _secrets[key] = plain;
        } else {
          final v = await store.read(key);
          if (v != null) _secrets[key] = v;
        }
      }
    } catch (e) {
      debugPrint('Secure storage unavailable, keeping preferences: $e');
      _secretStore = PrefsSecretStore(_prefs);
      _secrets.clear();
      for (final key in _secretKeys) {
        final v = _prefs.getString(key);
        if (v != null) _secrets[key] = v;
      }
    }
  }

  void _setSecret(String key, String? value) {
    if (value == null) {
      _secrets.remove(key);
    } else {
      _secrets[key] = value;
    }
    // One at a time, in order, so an older value can never land last.
    final store = _secretStore;
    _writes = _writes.then((_) => store.write(key, value)).catchError((Object e) {
      debugPrint('Could not save $key: $e');
    });
  }

  /// Completes when every secret change so far has been written.
  Future<void> flushSecrets() => _writes;

  ExportSettings get exportDefaults {
    final raw = _prefs.getString('exportDefaults');
    if (raw == null) return ExportSettings();
    try {
      return ExportSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return ExportSettings();
    }
  }

  set exportDefaults(ExportSettings s) {
    _prefs.setString('exportDefaults', jsonEncode(s.toJson()));
    notifyListeners();
  }

  /// Download video as well as audio when importing a YouTube link.
  bool get downloadVideoByDefault => _prefs.getBool('downloadVideo') ?? false;
  set downloadVideoByDefault(bool v) {
    _prefs.setBool('downloadVideo', v);
    notifyListeners();
  }

  String get googleClientId => _prefs.getString('googleClientId') ?? '';
  String get googleClientSecret => _secrets[_clientSecretKey] ?? '';
  void setGoogleClient(String id, String secret) {
    _prefs.setString('googleClientId', id.trim());
    final s = secret.trim();
    _setSecret(_clientSecretKey, s.isEmpty ? null : s);
    notifyListeners();
  }

  /// Saved OAuth credentials JSON (access + refresh token).
  String? get googleCredentials => _secrets[_credentialsKey];
  set googleCredentials(String? v) {
    _setSecret(_credentialsKey, v);
    notifyListeners();
  }

  String? get lastPlaylistId => _prefs.getString('lastPlaylistId');
  set lastPlaylistId(String? v) => v == null ? _prefs.remove('lastPlaylistId') : _prefs.setString('lastPlaylistId', v);

  String get youtubePrivacy => _prefs.getString('youtubePrivacy') ?? 'private';
  set youtubePrivacy(String v) => _prefs.setString('youtubePrivacy', v);

  /// YouTube category for uploads. Education by default.
  String get youtubeCategory => _prefs.getString('youtubeCategory') ?? '27';
  set youtubeCategory(String v) => _prefs.setString('youtubeCategory', v);
}

/// Projects live in `<app documents>/Quran Clipper/projects/<id>/project.json`
/// alongside any downloaded media and exports.
class ProjectStore extends ChangeNotifier {
  ProjectStore._(this.root);
  static late ProjectStore instance;

  /// Project ids double as folder names, so only these characters are used.
  static final idPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
  static bool isValidId(String id) => idPattern.hasMatch(id);

  /// Uses the Documents folder, where everyone's projects already are. If it
  /// can't be used (on macOS, for instance, when access to Documents is
  /// refused), the app's own support folder is used instead of failing to
  /// start.
  static Future<void> init() async {
    try {
      final docs = await getApplicationDocumentsDirectory();
      await _open(Directory(p.join(docs.path, 'Quran Clipper', 'projects')));
    } catch (e) {
      debugPrint('Documents folder unavailable ($e); keeping projects in the app support folder.');
      final support = await getApplicationSupportDirectory();
      await _open(Directory(p.join(support.path, 'Quran Clipper', 'projects')));
    }
  }

  /// Uses [root] directly. For tests and as a last resort.
  static Future<void> initAt(Directory root) => _open(root);

  static Future<void> _open(Directory root) async {
    await root.create(recursive: true);
    final store = ProjectStore._(root);
    await store.load();
    instance = store;
  }

  final Directory root;
  final List<Project> projects = [];
  final _saving = <String, Future<void>>{};
  final _deleted = <String>{};

  static void _checkId(String id) {
    if (!isValidId(id)) throw ArgumentError.value(id, 'id', 'Not a valid project id');
  }

  Directory dirFor(String id) {
    _checkId(id);
    return Directory(p.join(root.path, id));
  }

  /// Reads every project. A folder is only trusted when the project inside
  /// names it as its own: anything else is skipped and left untouched.
  Future<void> load() async {
    final found = <Project>[];
    await for (final e in root.list()) {
      if (e is! Directory) continue;
      final name = p.basename(e.path);
      final f = File(p.join(e.path, 'project.json'));
      if (!isValidId(name) || !await f.exists()) continue;
      try {
        final project = Project.fromJson(jsonDecode(await f.readAsString()) as Map<String, dynamic>);
        if (project.id != name) {
          debugPrint('Skipping ${e.path}: it says it is project "${project.id}"');
          continue;
        }
        found.add(project);
      } catch (err) {
        debugPrint('Skipping broken project ${e.path}: $err');
      }
    }
    found.sort((a, b) => b.updated.compareTo(a.updated));
    projects
      ..clear()
      ..addAll(found);
    notifyListeners();
  }

  Future<Directory> createDir(String id) {
    if (_deleted.contains(id)) throw StateError('Project $id was deleted');
    return dirFor(id).create(recursive: true);
  }

  /// Saves [project]. Saves of one project happen one at a time, in order,
  /// each through its own temporary file, and a save that arrives after the
  /// project was deleted is dropped instead of bringing it back.
  Future<void> save(Project project) {
    final id = project.id;
    _checkId(id);
    if (_deleted.contains(id)) return Future.value();
    project.updated = DateTime.now();
    // What the project is now, not when this save gets its turn.
    final json = const JsonEncoder.withIndent('  ').convert(project.toJson());
    final next = (_saving[id] ?? Future<void>.value()).catchError((Object _) {}).then((_) => _write(project, json));
    _saving[id] = next;
    unawaited(next.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
      if (identical(_saving[id], next)) _saving.remove(id);
    }));
    return next;
  }

  Future<void> _write(Project project, String json) async {
    if (_deleted.contains(project.id)) return;
    final dir = await dirFor(project.id).create(recursive: true);
    final f = File(p.join(dir.path, 'project.json'));
    final tmp = File(p.join(dir.path, 'project.${newId()}.tmp'));
    try {
      await tmp.writeAsString(json, flush: true);
      await tmp.rename(f.path);
    } catch (_) {
      try {
        await tmp.delete();
      } catch (_) {}
      rethrow;
    }
    if (_deleted.contains(project.id)) return;
    projects.removeWhere((e) => e.id == project.id);
    projects.insert(0, project);
    notifyListeners();
  }

  /// Deletes the project and every file inside its folder. Source files
  /// that live outside the folder (picked local files) are left alone.
  Future<void> delete(Project project) => deleteById(project.id);

  Future<void> deleteById(String id) async {
    _checkId(id);
    _deleted.add(id);
    // Let a save that's already writing finish, so it can't recreate the
    // folder after it's gone.
    final pending = _saving[id];
    if (pending != null) {
      try {
        await pending;
      } catch (_) {}
    }
    final dir = dirFor(id);
    if (await dir.exists()) {
      final rootPath = await root.resolveSymbolicLinks();
      final real = await dir.resolveSymbolicLinks();
      if (!p.equals(p.dirname(real), rootPath) || p.basename(real) != id) {
        throw FileSystemException('Refusing to delete a folder outside the projects folder', real);
      }
      await Directory(real).delete(recursive: true);
    }
    projects.removeWhere((e) => e.id == id);
    notifyListeners();
  }

  bool ownsFile(Project project, String path) => p.isWithin(dirFor(project.id).path, path);
}

/// Where finished exports go on desktop: ~/Downloads/Quran Clipper.
Future<Directory> desktopExportDir() async {
  final downloads = await getDownloadsDirectory();
  final base = downloads ?? await getApplicationDocumentsDirectory();
  final dir = Directory(p.join(base.path, 'Quran Clipper'));
  await dir.create(recursive: true);
  return dir;
}

/// What deleting a project takes with it. On a computer exports go to the
/// Downloads folder; on a phone they live inside the project until saved.
String deleteWarning(String title, {required bool exportsInProject}) => exportsInProject
    ? '"$title" will be removed, along with its downloaded files and any exports inside the app. '
        'Copies you saved or shared elsewhere are kept.'
    : '"$title" and its downloaded files will be removed. Files you exported are kept.';

bool get isDesktop => Platform.isMacOS || Platform.isWindows || Platform.isLinux;

final _reservedWindowsName = RegExp(r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$', caseSensitive: false);

/// A file name made from [name] that every platform accepts: no characters
/// that aren't allowed, at most [maxLength] UTF-16 units (and 200 UTF-8
/// bytes) without cutting a character or emoji in half, no trailing dots or
/// spaces, and never a Windows device name such as CON or LPT1.
String safeFileName(String name, {int maxLength = 80}) {
  final cleaned = name
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F\x7F]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final out = StringBuffer();
  var units = 0, bytes = 0;
  for (final g in cleaned.characters) {
    final b = utf8.encode(g).length;
    if (units + g.length > maxLength || bytes + b > 200) break;
    out.write(g);
    units += g.length;
    bytes += b;
  }
  var result = out.toString().replaceAll(RegExp(r'[. ]+$'), '').trim();
  if (result.isEmpty) return 'Recitation';
  if (_reservedWindowsName.hasMatch(result.split('.').first.trim())) result = '_$result';
  return result;
}
