import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/export_receipt.dart';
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
  SettingsStore._(this._prefs, this._secretStore, String keyPrefix)
      : _clientSecretKey = '${keyPrefix}googleClientSecret',
        _credentialsKey = '${keyPrefix}googleCredentials';
  static late SettingsStore instance;

  final String _clientSecretKey;
  final String _credentialsKey;
  List<String> get _secretKeys => [_clientSecretKey, _credentialsKey];

  /// [keyPrefix] keeps a test's secrets apart from the real ones on the
  /// device it runs on.
  static Future<void> init({SecretStore? secrets, @visibleForTesting String keyPrefix = ''}) async {
    final prefs = await SharedPreferences.getInstance();
    final store = SettingsStore._(
        prefs, secrets ?? (Platform.isAndroid ? AndroidKeystoreSecretStore() : PrefsSecretStore(prefs)), keyPrefix);
    await store._loadSecrets();
    instance = store;
  }

  final SharedPreferences _prefs;
  final SecretStore _secretStore;
  final _secrets = <String, String>{};
  Future<void> _writes = Future.value();

  bool get _plain => _secretStore is PrefsSecretStore;

  /// Reads the secrets once, moving any left in plain preferences by an older
  /// version into the secret store.
  ///
  /// Every plain value is written to the secret store and read back before
  /// any plain copy is removed, so a failure part-way loses nothing: the
  /// plain copies stay in use for now and the move is tried again on the
  /// next start. Values the secret store already had are kept either way,
  /// and new values still only ever go to the secret store.
  Future<void> _loadSecrets() async {
    final store = _secretStore;
    final legacy = <String, String>{
      for (final key in _secretKeys) key: ?_prefs.getString(key),
    };
    if (_plain) {
      _secrets.addAll(legacy);
      return;
    }
    final stored = <String, String>{};
    for (final key in _secretKeys) {
      try {
        final v = await store.read(key);
        if (v != null) stored[key] = v;
      } catch (e) {
        debugPrint('Could not read $key from secure storage: $e');
      }
    }
    // A plain copy next to a stored one is stale: it was left behind when
    // removing it failed after a newer value was stored.
    _secrets
      ..addAll(legacy)
      ..addAll(stored);
    if (legacy.isEmpty) return;
    try {
      for (final e in legacy.entries) {
        if (stored.containsKey(e.key)) continue;
        await store.write(e.key, e.value);
        if (await store.read(e.key) != e.value) throw StateError('Secure storage did not keep ${e.key}');
      }
      for (final key in legacy.keys) {
        await _prefs.remove(key);
      }
    } catch (e) {
      debugPrint('Could not move saved sign-in details into secure storage yet: $e');
    }
  }

  /// Uses [value] at once and stores it (or removes it, for null), in order
  /// with every other change, so an older value can never land last. The
  /// result fails if it couldn't be stored, so callers can say so.
  Future<void> _setSecret(String key, String? value) {
    if (value == null) {
      _secrets.remove(key);
    } else {
      _secrets[key] = value;
    }
    final store = _secretStore;
    final write = _writes.then((_) async {
      await store.write(key, value);
      // A plain copy an older version left must not come back on the next
      // start, now that the secret store has the latest.
      if (!_plain && _prefs.containsKey(key)) await _prefs.remove(key);
    });
    _writes = write.then<void>((_) {}, onError: (Object e) => debugPrint('Could not save $key: $e'));
    return write;
  }

  /// Completes when every secret change so far has been tried.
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

  /// Takes effect at once; completes when the secret is stored, or fails if
  /// it couldn't be.
  Future<void> setGoogleClient(String id, String secret) async {
    final s = secret.trim();
    final stored = _setSecret(_clientSecretKey, s.isEmpty ? null : s);
    notifyListeners();
    await _prefs.setString('googleClientId', id.trim());
    await stored;
  }

  /// Saved OAuth credentials JSON (access + refresh token).
  String? get googleCredentials => _secrets[_credentialsKey];

  /// Takes effect at once; completes when they are stored (or removed, for
  /// null), or fails if that couldn't be done.
  Future<void> setGoogleCredentials(String? v) {
    final stored = _setSecret(_credentialsKey, v);
    notifyListeners();
    return stored;
  }

  String? get lastPlaylistId => _prefs.getString('lastPlaylistId');
  set lastPlaylistId(String? v) => v == null ? _prefs.remove('lastPlaylistId') : _prefs.setString('lastPlaylistId', v);

  String get youtubePrivacy => _prefs.getString('youtubePrivacy') ?? 'private';
  set youtubePrivacy(String v) => _prefs.setString('youtubePrivacy', v);

  /// YouTube category for uploads. Education by default.
  String get youtubeCategory => _prefs.getString('youtubeCategory') ?? '27';
  set youtubeCategory(String v) => _prefs.setString('youtubeCategory', v);
}

/// There is no saved project [id]: it was deleted, in the app or outside it.
class ProjectMissing implements Exception {
  const ProjectMissing(this.id);
  final String id;

  @override
  String toString() => 'ProjectMissing: $id';
}

/// Projects live in `<app documents>/Quran Clipper/projects/<id>/project.json`
/// alongside any downloaded media, exports (on a phone) and a receipt for
/// each finished export.
class ProjectStore extends ChangeNotifier {
  ProjectStore._(this.root, {this.temporary = false});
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

  /// Uses [root] directly. For tests and as a last resort, when [temporary]
  /// says the system may clear it.
  static Future<void> initAt(Directory root, {bool temporary = false}) => _open(root, temporary: temporary);

  static Future<void> _open(Directory root, {bool temporary = false}) async {
    await root.create(recursive: true);
    final store = ProjectStore._(root, temporary: temporary);
    await store.load();
    instance = store;
  }

  final Directory root;

  /// Projects are in a temporary folder the system may clear, because no
  /// lasting one could be used. The home screen says so.
  final bool temporary;

  final List<Project> projects = [];

  /// Each project's saves and deletion, one at a time and in order.
  final _queue = <String, Future<void>>{};

  /// Being deleted right now: no new working folders meanwhile.
  final _deleting = <String>{};

  /// Deleted for good: later saves are dropped instead of bringing it back.
  final _deleted = <String>{};

  /// The latest title each project was given by [rename], and how many times
  /// that has happened, so an older save can tell that it missed one.
  final _renames = <String, ({int count, String title})>{};

  /// Goes up whenever a finished export has been recorded.
  final exportsRecorded = ValueNotifier(0);

  static void _checkId(String id) {
    if (!isValidId(id)) throw ArgumentError.value(id, 'id', 'Not a valid project id');
  }

  static FileSystemException _linked(String path) =>
      FileSystemException('Refusing to use a project folder that links elsewhere', path);

  /// The folder of project [id], directly inside [root]. Throws if a link
  /// (to somewhere else) has been put in its place.
  Directory dirFor(String id) {
    _checkId(id);
    final dir = Directory(p.join(root.path, id));
    if (FileSystemEntity.typeSync(dir.path, followLinks: false) == FileSystemEntityType.link) throw _linked(dir.path);
    return dir;
  }

  /// [dir] really is the folder of [id] directly inside [root]: not a link,
  /// and not anywhere else once every link on the way is followed.
  Future<void> _checkContained(Directory dir, String id) async {
    final type = await FileSystemEntity.type(dir.path, followLinks: false);
    if (type == FileSystemEntityType.link) throw _linked(dir.path);
    if (type != FileSystemEntityType.directory) return;
    final real = await dir.resolveSymbolicLinks();
    final rootReal = await root.resolveSymbolicLinks();
    if (!p.equals(real, p.join(rootReal, id))) throw _linked(dir.path);
  }

  /// The folder of [id], created if needed, after checking it is the
  /// project's own (see [_checkContained]).
  Future<Directory> _ownDir(String id) async {
    final dir = dirFor(id);
    await root.create(recursive: true);
    await _checkContained(dir, id);
    await dir.create();
    await _checkContained(dir, id);
    return dir;
  }

  /// What is saved for project [id]. Only an ordinary file in the project's
  /// own folder (see [_checkContained]) that names it as its own is trusted.
  Future<Map<String, dynamic>> _read(String id) async {
    final dir = dirFor(id);
    await _checkContained(dir, id);
    final f = File(p.join(dir.path, 'project.json'));
    final type = await FileSystemEntity.type(f.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) throw ProjectMissing(id);
    if (type != FileSystemEntityType.file) throw FileSystemException('The saved project is not an ordinary file', f.path);
    final json = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
    if (json['id'] != id) throw FormatException('It says it is project "${json['id']}"');
    return json;
  }

  /// Reads every project. A folder is only trusted when it really is a
  /// folder in [root] (not a link to one elsewhere) and the project inside
  /// names it as its own: anything else is skipped and left untouched.
  Future<void> load() async {
    final found = <Project>[];
    await for (final e in root.list(followLinks: false)) {
      final name = p.basename(e.path);
      if (e is Link) {
        debugPrint('Skipping $name: it links somewhere else');
        continue;
      }
      if (e is! Directory || !isValidId(name)) continue;
      try {
        found.add(Project.fromJson(await _read(name)));
      } on ProjectMissing {
        // A folder with no project saved in it.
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

  /// The project's folder, for its downloads and exports.
  Future<Directory> createDir(String id) {
    _checkId(id);
    if (_deleted.contains(id) || _deleting.contains(id)) throw StateError('Project $id was deleted');
    return _ownDir(id);
  }

  /// Where a phone's exports go: a folder in the project that holds nothing
  /// else.
  Directory exportsDirFor(String id) => Directory(p.join(dirFor(id).path, 'exports'));

  Future<Directory> createExportsDir(String id) async {
    await createDir(id);
    return _createFolder(id, 'exports');
  }

  /// The exports folder of project [id], as long as it really is one (see
  /// [_ownFolder]).
  Future<Directory?> ownExportsDir(String id) => _ownFolder(id, 'exports');

  /// The folder [name] directly inside project [id]'s own. Null when there is
  /// none, or when it or the project's folder links somewhere else.
  Future<Directory?> _ownFolder(String id, String name) async {
    try {
      final dir = Directory(p.join(dirFor(id).path, name));
      if (await FileSystemEntity.type(dir.path, followLinks: false) != FileSystemEntityType.directory) return null;
      final real = await dir.resolveSymbolicLinks();
      return p.equals(real, p.join(await root.resolveSymbolicLinks(), id, name)) ? dir : null;
    } on FileSystemException {
      return null;
    }
  }

  /// Like [_ownFolder], but creates it if needed.
  Future<Directory> _createFolder(String id, String name) async {
    final dir = Directory(p.join((await _ownDir(id)).path, name));
    if (await FileSystemEntity.isLink(dir.path)) throw _linked(dir.path);
    await dir.create();
    return await _ownFolder(id, name) ?? (throw _linked(dir.path));
  }

  /// Runs [fn] after everything already queued for project [id].
  Future<void> _enqueue(String id, Future<void> Function() fn) {
    final next = (_queue[id] ?? Future<void>.value()).catchError((Object _) {}).then((_) => fn());
    _queue[id] = next;
    unawaited(next.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
      if (identical(_queue[id], next)) _queue.remove(id);
    }));
    return next;
  }

  /// Saves [project]. Saves of one project happen one at a time, in order,
  /// each through its own temporary file. A save that arrives while the
  /// project is being deleted waits to see how that goes: it is dropped if
  /// the project was deleted, instead of bringing it back, and saved if the
  /// deletion failed.
  Future<void> save(Project project) {
    final id = project.id;
    _checkId(id);
    if (_deleted.contains(id)) return Future.value();
    project.updated = DateTime.now();
    // What the project is now, not when this save gets its turn.
    final json = project.toJson();
    final renames = _renames[id]?.count;
    return _enqueue(id, () async {
      if (_deleted.contains(id)) return;
      final renamed = _renames[id];
      if (renamed != null && renamed.count != renames) {
        // Renamed since: that must not be undone, by this save or by the next
        // one of a copy of the project that still has the old title.
        if (project.title == json['title']) project.title = renamed.title;
        json['title'] = renamed.title;
      }
      await _write(id, json);
      projects.removeWhere((e) => e.id == id);
      projects.insert(0, project);
      notifyListeners();
    });
  }

  /// Gives project [id] a new title and changes nothing else that is saved
  /// for it, not even its place in the list. Edits that aren't saved stay
  /// that way. The project itself only changes once the new title is saved:
  /// if that fails it keeps the old one, and the error is passed on to be
  /// shown.
  Future<void> rename(String id, String title) {
    _checkId(id);
    final name = title.trim();
    if (name.isEmpty) throw ArgumentError.value(title, 'title', 'A project needs a title');
    return _enqueue(id, () async {
      await _write(id, await _read(id)..['title'] = name);
      _renames[id] = (count: (_renames[id]?.count ?? 0) + 1, title: name);
      projects.where((e) => e.id == id).firstOrNull?.title = name;
      notifyListeners();
    });
  }

  /// Replaces the project.json of [id] in one step, or not at all.
  Future<void> _write(String id, Map<String, dynamic> json) async {
    final dir = await _ownDir(id);
    await _writeWhole(
      File(p.join(dir.path, 'project.json')),
      const JsonEncoder.withIndent('  ').convert(json),
    );
  }

  /// Writes [f] through a temporary file next to it, so it's never there
  /// half-written.
  Future<void> _writeWhole(File f, String json) async {
    final tmp = File('${p.withoutExtension(f.path)}.${newId()}.tmp');
    try {
      await tmp.writeAsString(json, flush: true);
      // Replaces [f] itself, even if it was a link: never what a link
      // points to.
      await tmp.rename(f.path);
    } catch (_) {
      try {
        await tmp.delete();
      } catch (_) {}
      rethrow;
    }
  }

  /// Remembers a finished export, in order with the project's saves and
  /// deletion. Each receipt is a new file and project.json isn't touched, so
  /// exports finishing together, another copy of the app, and edits being
  /// saved can't overwrite one another. Dropped if the project was deleted.
  Future<void> addReceipt(ExportReceipt receipt) {
    final id = receipt.projectId;
    _checkId(id);
    final json = const JsonEncoder.withIndent('  ').convert(receipt.toJson());
    return _enqueue(id, () async {
      if (_deleted.contains(id)) return;
      final dir = await _createFolder(id, 'receipts');
      await _writeWhole(File(p.join(dir.path, '${receipt.id}.json')), json);
      exportsRecorded.value++;
    });
  }

  /// Notes that [files], by name and size, in project [id]'s exports folder
  /// only count together: [job] is about to put them there one after the
  /// other. Until all of them are there none is a finished export, also if
  /// the app is killed in between.
  Future<void> addPending(String id, String job, Map<String, int> files) {
    _checkId(id);
    final json = jsonEncode(files);
    return _enqueue(id, () async {
      if (_deleted.contains(id)) return;
      final dir = await _createFolder(id, 'receipts');
      await _writeWhole(File(p.join(dir.path, '$job$_pending')), json);
    });
  }

  /// Takes back [addPending], once all the files are there or none is.
  Future<void> removePending(String id, String job) {
    _checkId(id);
    return _enqueue(id, () async {
      final dir = await _ownFolder(id, 'receipts');
      if (dir == null) return;
      final f = File(p.join(dir.path, '$job$_pending'));
      if (await f.exists()) await f.delete();
    });
  }

  static const _pending = '.pending';

  /// Every set of files noted by [addPending] and not taken back.
  Future<List<Map<String, int>>> pending(String id) => _readEach(
      id, _pending, (name, json) => (json as Map).map((k, v) => MapEntry(k as String, (v as num).toInt())));

  /// Every file in project [id]'s receipts folder whose name ends in [ext],
  /// read by [parse]. Any that can't be are skipped and left alone.
  Future<List<T>> _readEach<T>(String id, String ext, T Function(String name, Object? json) parse) async {
    final dir = await _ownFolder(id, 'receipts');
    if (dir == null) return [];
    final found = <T>[];
    await for (final e in dir.list(followLinks: false)) {
      if (e is! File || p.extension(e.path) != ext) continue;
      try {
        found.add(parse(p.basenameWithoutExtension(e.path), jsonDecode(await e.readAsString())));
      } catch (err) {
        debugPrint('Skipping broken ${e.path}: $err');
      }
    }
    return found;
  }

  /// The receipts of project [id], in no particular order. Any that can't be
  /// read, or that belong to another project, are skipped and left alone.
  Future<List<ExportReceipt>> receipts(String id) async {
    final exportsDir = exportsDirFor(id).path;
    final all = await _readEach(id, '.json',
        (name, json) => ExportReceipt.fromJson(json as Map<String, dynamic>, id: name, exportsDir: exportsDir));
    return [...all.where((r) => r.projectId == id)];
  }

  /// Deletes the project and every file inside its folder. Source files
  /// that live outside the folder (picked local files) are left alone.
  Future<void> delete(Project project) => deleteById(project.id);

  /// Deletes project [id], after any save already on its way. If deleting
  /// fails the project stays, still listed and still saved as it changes,
  /// and the error is passed on to be shown.
  Future<void> deleteById(String id) {
    _checkId(id);
    _deleting.add(id);
    return _enqueue(id, () async {
      try {
        final dir = Directory(p.join(root.path, id));
        await _checkContained(dir, id);
        if (await dir.exists()) await dir.delete(recursive: true);
        _deleted.add(id);
      } finally {
        _deleting.remove(id);
      }
      projects.removeWhere((e) => e.id == id);
      notifyListeners();
    });
  }

  bool ownsFile(Project project, String path) => p.isWithin(dirFor(project.id).path, path);
}

/// Where finished exports go on desktop: ~/Downloads/Quran Clipper. Created
/// if needed, unless [create] is false.
Future<Directory> desktopExportDir({bool create = true}) async {
  final downloads = await getDownloadsDirectory();
  final base = downloads ?? await getApplicationDocumentsDirectory();
  final dir = Directory(p.join(base.path, 'Quran Clipper'));
  if (create) await dir.create(recursive: true);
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
  final result = cleanFileName(name, maxLength: maxLength);
  if (result.isEmpty) return 'Recitation';
  if (_reservedWindowsName.hasMatch(result.split('.').first.trim())) return '_$result';
  return result;
}

/// What [safeFileName] keeps of [name], for use as part of a longer file
/// name: it can be empty, or a Windows device name.
String cleanFileName(String name, {int maxLength = 80}) {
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
  return out.toString().replaceAll(RegExp(r'[. ]+$'), '').trim();
}
