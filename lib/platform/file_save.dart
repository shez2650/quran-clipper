import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../core/mime.dart';

/// Saving failed, and what had been written by then could not all be removed
/// again.
class PartlySaved implements Exception {
  PartlySaved(this.message, {required this.folder, required this.files});

  /// Why saving failed.
  final String message;

  /// The new folder left behind, for a set of files.
  final String? folder;

  /// Files known to be left behind. Some may be incomplete.
  final List<String> files;

  static Never _from(PlatformException e) {
    final left = e.details is Map ? e.details as Map : const {};
    throw PartlySaved(e.message ?? e.code,
        folder: left['folder'] as String?, files: [...(left['files'] as List? ?? const []).cast<String>()]);
  }

  @override
  String toString() {
    final what = switch ((folder, files.length)) {
      (final f?, 0) => 'the new folder "$f" may have been left behind',
      (final f?, 1) => '"${files.single}" may have been left in the new folder "$f"',
      (final f?, final n) => '$n files may have been left in the new folder "$f"',
      (null, _) => 'an unfinished copy may have been left where you were saving',
    };
    return 'Saving failed ($message) and $what. Check the destination before trying again. '
        'Everything is still in the app.';
  }
}

/// Android "Save to…": the system picker chooses where, then the file is
/// streamed there natively (see FileSaveChannel.kt), so a large export never
/// has to be read into memory.
class NativeFileSave {
  NativeFileSave({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('quran_clipper/file_save');
  final MethodChannel _channel;

  Future<Map<String, Object?>?> _call(String method, Map<String, Object?> arguments) async {
    try {
      return await _channel.invokeMapMethod<String, Object?>(method, arguments);
    } on PlatformException catch (e) {
      if (e.code == 'partly_saved') PartlySaved._from(e);
      rethrow;
    }
  }

  /// True once saved, false if the user backed out of the picker. Throws
  /// [PartlySaved] if it failed and left something behind.
  Future<bool> save(String sourcePath, {String? fileName}) async {
    final r = await _call('saveFile', {
      'sourcePath': sourcePath,
      'fileName': fileName ?? p.basename(sourcePath),
      'mimeType': mimeTypeFor(sourcePath),
    });
    return r?['status'] == 'saved';
  }

  /// Saves every file in [sourcePaths] after asking just once where: into a
  /// new folder called [folderName] (or "[folderName] (2)" and so on, never
  /// one that is already there) inside the folder the user picks. If one
  /// can't be saved, those before it are taken back; [PartlySaved] says what
  /// is left when that fails too.
  ///
  /// The name the new folder really got, or null if the user backed out.
  Future<String?> saveAll(List<String> sourcePaths, {required String folderName}) async {
    final r = await _call('saveFiles', {
      'sourcePaths': sourcePaths,
      'folderName': folderName,
    });
    return r?['status'] == 'saved' ? r!['folder'] as String? ?? folderName : null;
  }
}
