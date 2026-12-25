import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../core/mime.dart';

/// Android "Save to…": the system picker chooses where, then the file is
/// streamed there natively (see FileSaveChannel.kt), so a large export never
/// has to be read into memory.
class NativeFileSave {
  NativeFileSave({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('quran_clipper/file_save');
  final MethodChannel _channel;

  /// True once saved, false if the user backed out of the picker.
  Future<bool> save(String sourcePath, {String? fileName}) async {
    final r = await _channel.invokeMapMethod<String, Object?>('saveFile', {
      'sourcePath': sourcePath,
      'fileName': fileName ?? p.basename(sourcePath),
      'mimeType': mimeTypeFor(sourcePath),
    });
    return r?['status'] == 'saved';
  }

  /// Saves every file in [sourcePaths] after asking just once where: into a
  /// new folder called [folderName] (or "[folderName] (2)" and so on, never
  /// one that is already there) inside the folder the user picks. All or
  /// nothing: if one can't be saved, those before it are taken back.
  ///
  /// The name of the new folder once saved, null if the user backed out.
  Future<String?> saveAll(List<String> sourcePaths, {required String folderName}) async {
    final r = await _channel.invokeMapMethod<String, Object?>('saveFiles', {
      'sourcePaths': sourcePaths,
      'folderName': folderName,
    });
    return r?['status'] == 'saved' ? r!['folder'] as String? ?? folderName : null;
  }
}
