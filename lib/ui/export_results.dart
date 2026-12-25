import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/export_receipt.dart';
import '../core/models.dart';
import '../core/time_format.dart';
import '../platform/file_save.dart';
import '../platform/reveal_file.dart';
import '../services/export_history.dart';
import '../services/storage.dart';

/// Finished exports, each with what's known about it and what can be done
/// with it: save or share on a phone, open, show in its folder or share on a
/// computer. Used for the export just made and for earlier ones.
class ExportFileList extends StatelessWidget {
  ExportFileList({super.key, required this.files, bool? desktop}) : desktop = desktop ?? isDesktop;
  final List<PastExport> files;

  /// Which actions to offer. By platform by default.
  final bool desktop;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (i, f) in files.indexed) ...[
            if (i > 0) const Divider(height: 1),
            _ExportFileTile(key: ValueKey(f.receipt.id), file: f, desktop: desktop),
          ],
        ],
      );
}

class _ExportFileTile extends StatefulWidget {
  const _ExportFileTile({super.key, required this.file, required this.desktop});
  final PastExport file;
  final bool desktop;

  @override
  State<_ExportFileTile> createState() => _ExportFileTileState();
}

class _ExportFileTileState extends State<_ExportFileTile> {
  ExportReceipt get receipt => widget.file.receipt;
  String get path => receipt.path;
  String get name => p.basename(path);

  /// As it was when last looked at.
  late ExportFileState _state = widget.file.state;

  /// Checking the file or saving it.
  bool _busy = false;

  /// Outlives this tile, to say how a save went after leaving the screen.
  late ScaffoldMessengerState _messenger;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _messenger = ScaffoldMessenger.of(context);
  }

  @override
  void didUpdateWidget(_ExportFileTile old) {
    super.didUpdateWidget(old);
    if (old.file.receipt != receipt || old.file.state != widget.file.state) _state = widget.file.state;
  }

  void _say(String message) {
    if (_messenger.mounted) _messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  void _setBusy(bool busy) {
    if (mounted) setState(() => _busy = busy);
  }

  /// Runs [action] on the file if it really is still the one exported. If it
  /// isn't, the tile says so instead.
  Future<void> _use(String what, Future<void> Function() action) async {
    if (_busy) return;
    _setBusy(true);
    try {
      final state = await exportFileState(receipt, verify: true, desktop: widget.desktop);
      _setBusy(false);
      if (!mounted) return;
      if (state != _state) setState(() => _state = state);
      if (state == ExportFileState.ready) await action();
    } catch (e) {
      final why = switch (e) {
        PlatformException() => e.message ?? e.code,
        FileSystemException() => e.message,
        _ => e,
      };
      _say('Could not $what: $why');
    } finally {
      _setBusy(false);
    }
  }

  /// Streams the file to where the user chooses, without reading it into
  /// memory (exports can be hundreds of megabytes).
  Future<void> _save() => _use('save', () async {
        _setBusy(true);
        if (await NativeFileSave().save(path)) _say('Saved');
      });

  Future<void> _share() => _use('share', () => SharePlus.instance.share(ShareParams(files: [XFile(path)])));

  Future<void> _open() => _use('open', () async {
        if (!await launchUrl(Uri.file(path))) _say('No app could open "$name".');
      });

  Future<void> _reveal() => _use('show the file', () async {
        if (!await revealFile(path)) await _openFolder();
      });

  Future<void> _openFolder() async {
    final folder = p.dirname(path);
    try {
      if (!await exportIsInPlace(receipt, desktop: widget.desktop) || !await Directory(folder).exists()) {
        return _say('The folder $folder is no longer there either.');
      }
      if (!await launchUrl(Uri.file(folder))) _say('Could not open $folder.');
    } catch (e) {
      _say('Could not open $folder: $e');
    }
  }

  String? get _problem => switch (_state) {
        ExportFileState.ready => null,
        ExportFileState.missing => receipt.inProject
            ? 'This file is no longer in the app. Export again to make a new copy.'
            : 'This file is no longer in ${p.dirname(path)}. It was moved, renamed or deleted after exporting. '
                'If you moved it, use it from where it is now; otherwise export again.',
        ExportFileState.replaced => 'The file that has this name now is not the one exported here: '
            'it was edited or replaced since.',
      };

  Widget _button(IconData icon, String label, VoidCallback onPressed) => TextButton.icon(
        onPressed: _busy ? null : onPressed,
        style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8)),
        icon: Icon(icon, size: 20),
        label: Text(label, semanticsLabel: '$label $name'),
      );

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final problem = _problem;
    final gone = problem != null;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            gone
                ? Icons.help_outline
                : switch (receipt.kind) {
                    ExportKind.audio => Icons.audio_file_outlined,
                    ExportKind.video => Icons.movie_outlined,
                    ExportKind.original => Icons.file_copy_outlined,
                  },
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name, style: t.textTheme.titleSmall, maxLines: 3, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 2),
                Text(
                  [
                    receipt.kind.label,
                    if (receipt.duration > 0) formatLength(receipt.duration),
                    _size(receipt.size),
                    _when(context, receipt.created),
                  ].join(' · '),
                  style: t.textTheme.bodySmall,
                ),
                Text(exportSummary(receipt) ?? 'The settings used were not recorded',
                    style: t.textTheme.bodySmall),
                if (gone) ...[
                  const SizedBox(height: 6),
                  Semantics(liveRegion: true, child: Text(problem, style: t.textTheme.bodyMedium)),
                ],
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (gone) ...[
                      if (widget.desktop) _button(Icons.folder_open, 'Open folder', _openFolder),
                    ] else ...[
                      if (widget.desktop) ...[
                        _button(Icons.play_arrow, 'Open', _open),
                        _button(Icons.folder_open, Platform.isMacOS ? 'Show in Finder' : 'Show in folder', _reveal),
                      ] else
                        _button(Icons.save_alt, 'Save', _save),
                      // Sharing files isn't possible on Linux.
                      if (!widget.desktop || !Platform.isLinux) _button(Icons.share, 'Share', _share),
                      if (_busy)
                        const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 12),
                          child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
                        ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

String _size(int bytes) => bytes < 1e5 ? '${(bytes / 1e3).ceil()} KB' : '${(bytes / 1e6).toStringAsFixed(1)} MB';

String _when(BuildContext context, DateTime time) {
  final l = MaterialLocalizations.of(context);
  final local = time.toLocal();
  final clock = l.formatTimeOfDay(TimeOfDay.fromDateTime(local),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context));
  return '${l.formatShortDate(local)}, $clock';
}

/// Finds a project's previous exports and keeps them up to date: when an
/// export finishes, and on coming back to the app, as files may have been
/// moved meanwhile.
class _PreviousExports extends StatefulWidget {
  const _PreviousExports({required this.projectId, this.desktop, required this.builder});
  final String projectId;
  final bool? desktop;

  /// Given null files while they are still being looked for, or with an error
  /// if they couldn't be.
  final Widget Function(BuildContext context, List<PastExport>? files, Object? error) builder;

  @override
  State<_PreviousExports> createState() => _PreviousExportsState();
}

class _PreviousExportsState extends State<_PreviousExports> with AutomaticKeepAliveClientMixin {
  final _recorded = ProjectStore.instance.exportsRecorded;
  late final AppLifecycleListener _lifecycle;
  List<PastExport>? _files;
  Object? _error;
  int _looks = 0;

  /// Kept when scrolled away, so scrolling back doesn't make the page jump.
  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _recorded.addListener(_look);
    _lifecycle = AppLifecycleListener(onResume: _look);
    _look();
  }

  @override
  void dispose() {
    _recorded.removeListener(_look);
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _look() async {
    final look = ++_looks;
    List<PastExport>? files;
    Object? error;
    try {
      files = await previousExports(widget.projectId, desktop: widget.desktop);
    } catch (e) {
      debugPrint('Could not look for previous exports: $e');
      error = e;
    }
    // A later look has fresher news.
    if (!mounted || look != _looks) return;
    setState(() {
      _files = files;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.builder(context, _files, _error);
  }
}

/// Leads to a project's previous exports. Takes no room when there are none.
class PreviousExportsCard extends StatelessWidget {
  const PreviousExportsCard({super.key, required this.project});
  final Project project;

  @override
  Widget build(BuildContext context) => _PreviousExports(
        projectId: project.id,
        builder: (context, files, _) {
          if (files == null || files.isEmpty) return const SizedBox.shrink();
          return Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Card(
              clipBehavior: Clip.antiAlias,
              child: ListTile(
                leading: const Icon(Icons.history),
                title: const Text('Previous exports'),
                subtitle: Text('${files.length} file${files.length == 1 ? '' : 's'}'
                    ' · latest ${_when(context, files.first.receipt.created)}'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => PreviousExportsScreen(project: project))),
              ),
            ),
          );
        },
      );
}

/// Every finished export of a project, to save, share or find again without
/// exporting it again.
class PreviousExportsScreen extends StatelessWidget {
  PreviousExportsScreen({super.key, required this.project, bool? desktop}) : desktop = desktop ?? isDesktop;
  final Project project;

  /// Which actions to offer. By platform by default.
  final bool desktop;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Previous exports')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: _PreviousExports(
            projectId: project.id,
            desktop: desktop,
            builder: (context, files, error) {
              if (error != null) return _message(t, Icons.error_outline, 'Could not look for previous exports:\n$error');
              if (files == null) return const Center(child: CircularProgressIndicator());
              if (files.isEmpty) {
                return _message(
                  t,
                  Icons.history,
                  desktop
                      ? 'No previous exports of "${project.title}" yet.\n\n'
                          'Files exported by earlier versions of the app are not listed, because the '
                          'Downloads/Quran Clipper folder does not say which project they came from.'
                      : 'No previous exports of "${project.title}" yet. Finished files will be listed here '
                          'to save or share at any time.',
                );
              }
              return ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                children: [
                  Text(project.title, style: t.textTheme.titleMedium, maxLines: 2, overflow: TextOverflow.ellipsis),
                  if (!desktop)
                    Text(
                      'These are kept inside the app and deleted with the project. '
                      'Save or share the ones you want to keep.',
                      style: t.textTheme.bodyMedium?.copyWith(color: t.colorScheme.onSurfaceVariant),
                    ),
                  const SizedBox(height: 12),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                      child: ExportFileList(files: files, desktop: desktop),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _message(ThemeData t, IconData icon, String text) => Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 48, color: t.colorScheme.onSurfaceVariant),
              const SizedBox(height: 16),
              Text(text, textAlign: TextAlign.center, style: t.textTheme.bodyLarge),
            ],
          ),
        ),
      );
}
