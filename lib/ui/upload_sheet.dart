import 'dart:io';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/storage.dart';
import '../services/youtube_service.dart';
import 'settings_screen.dart';

/// Opens [UploadSheet] for [videoPath]. It can only be closed with its own
/// buttons or Back, and neither works while an upload or playlist step is
/// running, so a video that's on YouTube is never forgotten and uploaded
/// twice. There is no drag handle: Flutter lets a handle drag the sheet away
/// even when dragging is turned off.
Future<void> showUploadSheet(BuildContext context,
        {required String videoPath, required String title, required String description, YouTubeService? service}) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: false,
      isDismissible: false,
      enableDrag: false,
      builder: (_) => UploadSheet(videoPath: videoPath, title: title, description: description, service: service),
    );

/// Sign in, choose title / playlist, and upload one video.
class UploadSheet extends StatefulWidget {
  const UploadSheet({super.key, required this.videoPath, required this.title, required this.description, this.service});
  final String videoPath;
  final String title;
  final String description;

  /// The real service by default; a stand-in for tests.
  final YouTubeService? service;

  @override
  State<UploadSheet> createState() => _UploadSheetState();
}

class _UploadSheetState extends State<UploadSheet> {
  late final YouTubeService yt = widget.service ?? YouTubeService.instance;
  late final _title = TextEditingController(text: widget.title);
  late final _desc = TextEditingController(text: widget.description);
  String _privacy = SettingsStore.instance.youtubePrivacy;
  String _category = SettingsStore.instance.youtubeCategory;

  /// Made for kids or not, as YouTube requires the uploader to say. Never
  /// guessed or remembered from another video: null until answered.
  bool? _madeForKids;
  bool _askAudience = false;
  List<PlaylistRef>? _playlists;
  String? _playlistId = SettingsStore.instance.lastPlaylistId;
  bool _busy = false;
  double? _progress;
  String? _error;

  /// Once the video is on YouTube it's remembered here, so a failed playlist
  /// step is retried on its own instead of uploading the video again.
  UploadResult? _uploaded;

  @override
  void initState() {
    super.initState();
    if (!youtubeCategories.containsKey(_category)) _category = '27';
    if (yt.isSignedIn) _loadAccount();
  }

  @override
  void dispose() {
    _title.dispose();
    _desc.dispose();
    super.dispose();
  }

  Future<void> _guard(Future<void> Function() fn) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await fn();
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadAccount() => _guard(() async {
        if (yt.channelTitle == null) await yt.loadChannel();
        final lists = await yt.playlists();
        if (!mounted) return;
        setState(() {
          _playlists = lists;
          if (_playlistId != null && !lists.any((l) => l.id == _playlistId)) _playlistId = null;
        });
      });

  Future<void> _signIn() => _guard(() async {
        await yt.signIn();
        await _loadAccount();
      });

  Future<void> _openSettings() async {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen()));
    if (!mounted) return;
    setState(() {});
    // Signing in (or out) may have happened there.
    if (yt.isSignedIn) {
      await _loadAccount();
    } else {
      setState(() {
        _playlists = null;
        _playlistId = null;
      });
    }
  }

  Future<void> _newPlaylist() async {
    final name = await showDialog<String>(context: context, builder: (_) => const _NewPlaylistDialog());
    if (name == null || name.trim().isEmpty || !mounted) return;
    await _guard(() async {
      final p = await yt.createPlaylist(name.trim());
      if (!mounted) return;
      setState(() {
        _playlists = [...?_playlists, p];
        _playlistId = p.id;
      });
    });
  }

  Future<void> _upload() async {
    final madeForKids = _madeForKids;
    if (madeForKids == null) {
      setState(() => _askAudience = true);
      return;
    }
    await _guard(() async {
      final playlistId = _playlists == null ? null : _playlistId;
      SettingsStore.instance.youtubePrivacy = _privacy;
      if (_playlists != null) SettingsStore.instance.lastPlaylistId = playlistId;
      SettingsStore.instance.youtubeCategory = _category;
      setState(() => _progress = 0);
      try {
        final result = await yt.upload(
          file: File(widget.videoPath),
          title: youtubeTitle(_title.text, fallback: youtubeTitle(widget.title)),
          description: _desc.text,
          madeForKids: madeForKids,
          privacy: _privacy,
          categoryId: _category,
          playlistId: playlistId,
          onProgress: (f) => mounted ? setState(() => _progress = f) : null,
        );
        if (mounted) setState(() => _uploaded = result);
      } finally {
        if (mounted) setState(() => _progress = null);
      }
    });
  }

  /// Adds the video that's already on YouTube to the playlist, without
  /// uploading it again. With [signInFirst] (the sign-in expired meanwhile)
  /// signs in again first.
  Future<void> _retryPlaylist({bool signInFirst = false}) => _guard(() async {
        final done = _uploaded!;
        try {
          if (signInFirst) await yt.signIn();
          await yt.addToPlaylist(done.videoId, done.playlistId!);
        } catch (e) {
          if (mounted) setState(() => _uploaded = UploadResult(videoId: done.videoId, playlistId: done.playlistId, playlistError: e));
          rethrow;
        }
        if (mounted) setState(() => _uploaded = UploadResult(videoId: done.videoId, playlistId: done.playlistId));
      });

  Future<void> _signOut() async {
    try {
      await yt.signOut();
    } catch (e) {
      if (mounted) setState(() => _error = 'Signed out, but the saved sign-in could not be removed from this device: $e');
    }
    if (mounted) {
      setState(() {
        _playlists = null;
        _playlistId = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return PopScope(
      // An upload in flight can't be swiped or backed out of by accident.
      canPop: !_busy,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(child: Text('Upload to YouTube', style: t.textTheme.titleLarge)),
                    if (!_busy && _uploaded == null)
                      IconButton(
                        tooltip: 'Close',
                        icon: const Icon(Icons.close),
                        onPressed: () => Navigator.pop(context),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                ..._body(t),
                if (_error != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(color: t.colorScheme.errorContainer, borderRadius: BorderRadius.circular(12)),
                    child: SelectableText(_error!, style: TextStyle(color: t.colorScheme.onErrorContainer)),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _body(ThemeData t) {
    final uploaded = _uploaded;
    if (uploaded != null) {
      final playlistFailed = uploaded.playlistError != null;
      return [
        Row(children: [
          Icon(Icons.check_circle, color: t.colorScheme.primary),
          const SizedBox(width: 8),
          const Expanded(child: Text('Uploaded. YouTube may take a few minutes to process it.')),
        ]),
        if (playlistFailed) ...[
          const SizedBox(height: 12),
          Text(
            'The video is on YouTube, but it could not be added to the playlist: ${uploaded.playlistError}',
            style: TextStyle(color: t.colorScheme.error),
          ),
          const SizedBox(height: 8),
          // The sign-in may have expired since: then sign in again here,
          // keeping the uploaded video, and only add it to the playlist.
          if (yt.isSignedIn)
            OutlinedButton.icon(
              onPressed: _busy ? null : _retryPlaylist,
              icon: const Icon(Icons.playlist_add),
              label: const Text('Retry adding to playlist'),
            )
          else
            OutlinedButton.icon(
              onPressed: _busy ? null : () => _retryPlaylist(signInFirst: true),
              icon: const Icon(Icons.login),
              label: const Text('Sign in & retry adding to playlist'),
            ),
        ],
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: () => launchUrl(Uri.parse('https://youtu.be/${uploaded.videoId}'), mode: LaunchMode.externalApplication),
          icon: const Icon(Icons.open_in_new),
          label: const Text('Open on YouTube'),
        ),
        TextButton(onPressed: _busy ? null : () => Navigator.pop(context), child: const Text('Close')),
      ];
    }
    if (!yt.isConfigured) {
      return [
        const Text('To upload, the app needs your own Google API client (free, about 5 minutes to set up). '
            'Settings has step-by-step instructions.'),
        const SizedBox(height: 16),
        FilledButton(onPressed: _openSettings, child: const Text('Open Settings')),
      ];
    }
    if (!yt.isSignedIn) {
      return [
        const Text('Sign in with the Google account that owns your YouTube channel. '
            'Your browser will open. Come back here when it says "Signed in".'),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: _busy ? null : _signIn,
          icon: _busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.login),
          label: const Text('Sign in with Google'),
        ),
      ];
    }
    final uploading = _busy && _progress != null;
    return [
      TextField(controller: _title, enabled: !uploading, decoration: const InputDecoration(labelText: 'Title'), maxLength: 100),
      const SizedBox(height: 4),
      TextField(
        controller: _desc,
        enabled: !uploading,
        decoration: const InputDecoration(labelText: 'Description'),
        minLines: 2,
        maxLines: 5,
      ),
      const SizedBox(height: 12),
      DropdownButtonFormField<String>(
        initialValue: _category,
        decoration: const InputDecoration(labelText: 'Category'),
        items: [
          for (final e in youtubeCategories.entries) DropdownMenuItem(value: e.key, child: Text(e.value)),
        ],
        onChanged: uploading ? null : (v) => setState(() => _category = v!),
      ),
      const SizedBox(height: 12),
      Row(
        children: [
          Expanded(
            child: _playlists == null
                ? (_busy ? const LinearProgressIndicator() : const Text('Your playlists could not be loaded'))
                : DropdownButtonFormField<String?>(
                    initialValue: _playlistId,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Add to playlist'),
                    items: [
                      const DropdownMenuItem<String?>(value: null, child: Text('None')),
                      for (final p in _playlists!)
                        DropdownMenuItem<String?>(value: p.id, child: Text(p.title, overflow: TextOverflow.ellipsis)),
                    ],
                    onChanged: uploading ? null : (v) => setState(() => _playlistId = v),
                  ),
          ),
          IconButton(tooltip: 'New playlist', onPressed: _busy ? null : _newPlaylist, icon: const Icon(Icons.playlist_add)),
        ],
      ),
      const SizedBox(height: 20),
      Text('Check before uploading', style: t.textTheme.titleMedium),
      const SizedBox(height: 4),
      Row(children: [
        const Icon(Icons.account_circle_outlined, size: 20),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            yt.channelTitle ?? (_busy ? 'Loading your channel…' : 'Your channel could not be loaded'),
            style: t.textTheme.bodyMedium,
          ),
        ),
        if (!_busy && (yt.channelTitle == null || _playlists == null))
          TextButton(onPressed: _loadAccount, child: const Text('Retry')),
        TextButton(
          onPressed: _busy ? null : _signOut,
          child: const Text('Sign out'),
        ),
      ]),
      const SizedBox(height: 12),
      DropdownButtonFormField<String>(
        initialValue: _privacy,
        decoration: const InputDecoration(labelText: 'Visibility'),
        items: const [
          DropdownMenuItem(value: 'private', child: Text('Private')),
          DropdownMenuItem(value: 'unlisted', child: Text('Unlisted')),
          DropdownMenuItem(value: 'public', child: Text('Public')),
        ],
        onChanged: uploading ? null : (v) => setState(() => _privacy = v!),
      ),
      if (_privacy != 'private')
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
            'Uploads from personal API projects that Google has not reviewed are locked to Private by YouTube.',
            style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant),
          ),
        ),
      const SizedBox(height: 16),
      ..._audience(t, enabled: !uploading),
      const SizedBox(height: 20),
      if (uploading) ...[
        Text('Uploading… ${((_progress ?? 0) * 100).toStringAsFixed(0)}%'),
        const SizedBox(height: 8),
        LinearProgressIndicator(value: _progress, minHeight: 6, borderRadius: BorderRadius.circular(3)),
      ] else
        FilledButton.icon(
          onPressed: _busy || yt.channelTitle == null ? null : _upload,
          icon: const Icon(Icons.cloud_upload_outlined),
          label: const Text('Upload'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
        ),
    ];
  }

  /// YouTube's audience question. Nothing is chosen until the uploader does.
  List<Widget> _audience(ThemeData t, {required bool enabled}) => [
        Text('Is this video made for kids?', style: t.textTheme.titleSmall),
        const SizedBox(height: 4),
        Text(
          'YouTube needs your answer for every video, wherever you live. Comments, personalised ads and some '
          'other features are turned off on videos made for kids.',
          style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant),
        ),
        RadioGroup<bool>(
          groupValue: _madeForKids,
          onChanged: (v) => setState(() {
            _madeForKids = v;
            _askAudience = false;
          }),
          child: Column(children: [
            RadioListTile(
              value: true,
              enabled: enabled,
              contentPadding: EdgeInsets.zero,
              title: const Text("Yes, it's made for kids"),
            ),
            RadioListTile(
              value: false,
              enabled: enabled,
              contentPadding: EdgeInsets.zero,
              title: const Text("No, it's not made for kids"),
            ),
          ]),
        ),
        if (_askAudience)
          Semantics(
            liveRegion: true,
            child: Text(
              'Choose whether this video is made for kids before uploading.',
              style: TextStyle(color: t.colorScheme.error),
            ),
          ),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            onPressed: () => launchUrl(Uri.parse('https://support.google.com/youtube/answer/9527654?hl=en'),
                mode: LaunchMode.externalApplication),
            icon: const Icon(Icons.open_in_new, size: 16),
            label: const Text('How to decide'),
          ),
        ),
      ];
}

/// Dialog that owns its [TextEditingController] so it stays alive while the
/// closing animation finishes.
class _NewPlaylistDialog extends StatefulWidget {
  const _NewPlaylistDialog();

  @override
  State<_NewPlaylistDialog> createState() => _NewPlaylistDialogState();
}

class _NewPlaylistDialogState extends State<_NewPlaylistDialog> {
  final _ctrl = TextEditingController(text: 'Quran recitations');

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('New private playlist'),
        content: TextField(controller: _ctrl, autofocus: true, onSubmitted: (v) => Navigator.pop(context, v)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, _ctrl.text), child: const Text('Create')),
        ],
      );
}
