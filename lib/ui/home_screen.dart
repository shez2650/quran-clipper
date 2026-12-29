import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/models.dart';
import '../core/search.dart';
import '../core/time_format.dart';
import '../platform/share_inbox.dart';
import '../services/downloader.dart';
import '../services/storage.dart';
import 'choose_screen.dart';
import 'export_results.dart';
import 'import_screen.dart';
import 'rename_dialog.dart';
import 'settings_screen.dart';

class HomeScreen extends StatefulWidget {
  HomeScreen({super.key, bool? receiveShares, this.downloader}) : receiveShares = receiveShares ?? Platform.isAndroid;

  /// Whether other apps can share to this one. Only on Android.
  final bool receiveShares;

  /// The real one by default; a stand-in for tests.
  final YouTubeDownloader? downloader;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  /// The import screen that's open, if any, and whether it's importing.
  ({Route<void> route, ValueNotifier<bool> working})? _import;

  final _search = TextEditingController();
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    if (widget.receiveShares) {
      ShareInbox.instance.onShared = _takeShare;
      // The one that started the app, if any.
      unawaited(_takeShare());
    }
  }

  @override
  void dispose() {
    if (widget.receiveShares && ShareInbox.instance.onShared == _takeShare) ShareInbox.instance.onShared = null;
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// Something was shared to the app from another Android app.
  Future<void> _takeShare() async {
    final IncomingShare? share;
    try {
      share = await ShareInbox.instance.take();
    } catch (e) {
      debugPrint('Could not receive what was shared: $e');
      return;
    }
    if (share == null || !mounted) return;
    final text = share.text ?? '';
    if (share.uri != null) {
      await _openImport(sharedUri: share.uri);
    } else if (YouTubeDownloader.parseUrlId(text) != null) {
      await _openImport(link: text);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Only YouTube links, recordings and videos can be shared to Quran Clipper.')));
    }
  }

  Future<void> _open(Widget screen) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => screen));

  /// Opens one import at a time. One that's running is left to finish; one
  /// that isn't (it failed, or nothing was chosen yet) makes way.
  Future<void> _openImport({String? link, bool editLink = false, String? sharedUri, bool pickFile = false}) async {
    final open = _import;
    if (open != null) {
      if (open.working.value) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Finish or cancel the current import first, then share it again.')));
        return;
      }
      if (open.route.isActive) Navigator.of(context).removeRoute(open.route);
    }
    // Shares and shared links start by themselves.
    final working = ValueNotifier(sharedUri != null || (link != null && !editLink));
    final route = MaterialPageRoute<void>(
      builder: (_) => ImportScreen(
        link: link,
        editLink: editLink,
        sharedUri: sharedUri,
        pickFile: pickFile,
        downloader: widget.downloader,
        working: working,
      ),
    );
    final mine = _import = (route: route, working: working);
    await Navigator.of(context).push(route);
    if (_import == mine) _import = null;
  }

  Future<void> _newFromLink() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final text = clip?.text ?? '';
    if (!mounted) return;
    // Only a real link is pasted in: not any 11-letter word on the clipboard.
    await _openImport(link: YouTubeDownloader.parseUrlId(text) != null ? text.trim() : null, editLink: true);
  }

  /// Shows what matches now, from the top.
  void _searchChanged() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {});
  }

  void _clearSearch() {
    _search.clear();
    _searchChanged();
  }

  /// What to tell the user about [e]. Anything else it says is only logged.
  static String _reason(Object e) => switch (e) {
        ProjectMissing() => 'its files are missing, perhaps because they were moved or deleted outside the app',
        FileSystemException(:final osError, :final message) => osError?.message ?? message,
        _ => 'something unexpected went wrong',
      };

  Future<void> _rename(Project p) async {
    final title = await askProjectTitle(context, p.title);
    if (title == null || title == p.title || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      await ProjectStore.instance.rename(p.id, title);
    } catch (e) {
      debugPrint('Could not rename project ${p.id}: $e');
      messenger.showSnackBar(SnackBar(content: Text('Could not rename "${p.title}", so it keeps that title: ${_reason(e)}')));
    }
  }

  Future<void> _delete(Project p) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Delete project?'),
        content: Text(deleteWarning(p.title, exportsInProject: !isDesktop)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Delete')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      await ProjectStore.instance.delete(p);
      // The search field goes with the last project. What was in it must not
      // hide the next one.
      if (mounted && ProjectStore.instance.projects.isEmpty) _clearSearch();
    } catch (e) {
      // The project is still there, and still saved as it changes.
      debugPrint('Could not delete project ${p.id}: $e');
      messenger.showSnackBar(SnackBar(content: Text('Could not delete "${p.title}": ${_reason(e)}')));
    }
  }

  /// Runs [action] on project [id], if it's still there. A project's menu
  /// can stay open while the list behind it changes.
  void _on(String id, void Function(Project) action) {
    for (final p in ProjectStore.instance.projects) {
      if (p.id == id) return action(p);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Quran Clipper'),
        actions: [
          IconButton(
            tooltip: 'Settings',
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => _open(const SettingsScreen()),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: ProjectStore.instance,
        builder: (context, _) {
          final store = ProjectStore.instance;
          final projects = store.projects;
          final list = projects.isEmpty
              ? _Empty(onLink: _newFromLink, onFile: () => _openImport(pickFile: true))
              : _list(theme, projects);
          if (!store.temporary) return list;
          return Column(children: [const TemporaryStorageWarning(), Expanded(child: list)]);
        },
      ),
      floatingActionButton: ListenableBuilder(
        listenable: ProjectStore.instance,
        builder: (context, _) => ProjectStore.instance.projects.isEmpty
            ? const SizedBox.shrink()
            : _NewButtons(onLink: _newFromLink, onFile: () => _openImport(pickFile: true)),
      ),
    );
  }

  Widget _list(ThemeData theme, List<Project> projects) {
    final query = _search.text;
    final shown = searchProjects(projects, query);
    return CustomScrollView(
      controller: _scroll,
      slivers: [
        PinnedHeaderSliver(
          child: ColoredBox(
            color: theme.scaffoldBackgroundColor,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: TextField(
                controller: _search,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  isDense: true,
                  hintText: 'Search titles and parts',
                  prefixIcon: const Icon(Icons.search),
                  suffixIcon: query.isEmpty
                      ? null
                      : IconButton(tooltip: 'Clear search', icon: const Icon(Icons.close), onPressed: _clearSearch),
                ),
                onChanged: (_) => _searchChanged(),
                // So the keyboard doesn't come back after opening a project.
                onTapOutside: (_) => FocusManager.instance.primaryFocus?.unfocus(),
              ),
            ),
          ),
        ),
        if (shown.isEmpty)
          SliverFillRemaining(hasScrollBody: false, child: _NoMatches(query: query.trim(), onClear: _clearSearch))
        else
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, _underButtons),
            sliver: SliverList.separated(
              itemCount: shown.length,
              separatorBuilder: (_, _) => const SizedBox(height: 10),
              findItemIndexCallback: (key) {
                final i = shown.indexWhere((r) => ValueKey(r.project.id) == key);
                return i < 0 ? null : i;
              },
              itemBuilder: (context, i) => _tile(theme, shown[i]),
            ),
          ),
      ],
    );
  }

  Widget _tile(ThemeData theme, SearchResult result) {
    final (project: p, :part) = result;
    final details = p.keepOriginal
        ? ['Original recording', if (p.duration > 0) formatLength(p.duration), _ago(p.updated)].join(' · ')
        : p.reverbOnly
        ? 'Masjid reverb · ${formatLength(p.duration)} · ${_ago(p.updated)}'
        : '${p.segments.length} part${p.segments.length == 1 ? '' : 's'}'
            ' · ${formatLength(p.stitchedLength)} of ${formatLength(p.duration)}'
            ' · ${_ago(p.updated)}';
    return Card(
      // So a choice from an open menu never lands on another project when the
      // list changes under it.
      key: ValueKey(p.id),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        contentPadding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        leading: CircleAvatar(
          backgroundColor: theme.colorScheme.primaryContainer,
          child: Icon(
            p.sourceUrl != null ? Icons.smart_display_outlined : (p.videoPath != null ? Icons.movie_outlined : Icons.graphic_eq),
            color: theme.colorScheme.onPrimaryContainer,
          ),
        ),
        title: Text(p.title, maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Text(part == null ? details : 'Part: $part\n$details'),
        trailing: PopupMenuButton<String>(
          // Each item acts on the project the menu was opened for.
          itemBuilder: (_) => [
            PopupMenuItem(onTap: () => _on(p.id, _rename), child: const Text('Rename')),
            PopupMenuItem(
              onTap: () => _on(p.id, (p) => _open(PreviousExportsScreen(project: p))),
              child: const Text('Previous exports'),
            ),
            PopupMenuItem(onTap: () => _on(p.id, _delete), child: const Text('Delete')),
          ],
        ),
        onTap: () => _open(screenFor(p)),
      ),
    );
  }

  static String _ago(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 1) return 'just now';
    if (d.inHours < 1) return '${d.inMinutes}m ago';
    if (d.inDays < 1) return '${d.inHours}h ago';
    if (d.inDays < 30) return '${d.inDays}d ago';
    return '${t.day}/${t.month}/${t.year}';
  }
}

/// Room left at the end of the list so [_NewButtons] cover none of it, even
/// one above the other.
const _underButtons = 160.0;

class _NewButtons extends StatelessWidget {
  const _NewButtons({required this.onLink, required this.onFile});
  final VoidCallback onLink;
  final VoidCallback onFile;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
        // Inside the margins on both sides: large text puts one above the
        // other on a narrow phone.
        constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width - 32),
        child: Wrap(
          alignment: WrapAlignment.end,
          spacing: 12,
          runSpacing: 12,
          children: [
            FloatingActionButton.extended(
              heroTag: 'file',
              onPressed: onFile,
              icon: const Icon(Icons.folder_open),
              label: const Text('File'),
              backgroundColor: Theme.of(context).colorScheme.secondaryContainer,
            ),
            FloatingActionButton.extended(
              heroTag: 'link',
              onPressed: onLink,
              icon: const Icon(Icons.link),
              label: const Text('YouTube link'),
            ),
          ],
        ),
      );
}

/// Shown when a search finds none of the projects.
class _NoMatches extends StatelessWidget {
  const _NoMatches({required this.query, required this.onClear});
  final String query;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(32, 32, 32, _underButtons),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.search_off, size: 48, color: t.colorScheme.onSurfaceVariant),
          const SizedBox(height: 12),
          Semantics(
            liveRegion: true,
            child: Text(
              'No project has a title or part called "$query"',
              style: t.textTheme.bodyLarge,
              textAlign: TextAlign.center,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(height: 16),
          FilledButton.tonal(onPressed: onClear, child: const Text('Clear search')),
        ],
      ),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty({required this.onLink, required this.onFile});
  final VoidCallback onLink;
  final VoidCallback onFile;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.auto_awesome_motion_outlined, size: 72, color: t.colorScheme.primary),
              const SizedBox(height: 20),
              Text('Clip recitations, add reverb', style: t.textTheme.headlineSmall, textAlign: TextAlign.center),
              const SizedBox(height: 10),
              Text(
                'Open a video or recording. Mark where each recitation starts and ends to get '
                'one continuous recitation without the talking, or put the whole file straight '
                'through the masjid reverb.',
                style: t.textTheme.bodyMedium?.copyWith(color: t.colorScheme.onSurfaceVariant),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 28),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: onLink,
                  icon: const Icon(Icons.link),
                  label: const Text('Paste a YouTube link'),
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: onFile,
                  icon: const Icon(Icons.folder_open),
                  label: const Text('Open a video or audio file'),
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Shown when projects had to go in a temporary folder: the system may clear
/// it, so they might not be there next time.
class TemporaryStorageWarning extends StatelessWidget {
  const TemporaryStorageWarning({super.key});

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Material(
      color: t.colorScheme.tertiaryContainer,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
          child: Row(
            children: [
              Icon(Icons.warning_amber_rounded, color: t.colorScheme.onTertiaryContainer),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Projects are being kept in a temporary folder because the usual one could not be used. '
                  'The system may clear it, so export anything you want to keep.',
                  style: t.textTheme.bodyMedium?.copyWith(color: t.colorScheme.onTertiaryContainer),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
