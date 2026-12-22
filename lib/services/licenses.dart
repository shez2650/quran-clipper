import 'package:flutter/foundation.dart';

/// Notices for the native tools bundled with the app, shown on the "Open
/// source licenses" page next to the Dart packages Flutter lists itself.
const bundledComponentNotices = <(List<String>, String)>[
  (
    ['FFmpeg', 'FFmpegKit', 'x264'],
    'Quran Clipper cuts, joins and encodes media with FFmpeg 8.1, built by FFmpegKit '
        '(ffmpeg_kit_flutter_new, full-gpl build) with libx264, LAME, Opus and other libraries.\n\n'
        'FFmpeg is licensed under the GNU Lesser General Public License 2.1 or later; this build '
        'enables GPL components (including x264), so it is distributed under the GNU General Public '
        'License version 3. FFmpegKit is licensed under the GNU LGPL 3.0 and, in its full-gpl '
        'variant, the GNU GPL 3.0.\n\n'
        'Source: https://ffmpeg.org/  https://github.com/arthenica/ffmpeg-kit  '
        'https://github.com/antonkarpenko/ffmpeg-kit  https://www.videolan.org/developers/x264.html',
  ),
  (
    ['yt-dlp'],
    'YouTube downloads on Windows, macOS and Android use yt-dlp 2026.10.26, including the '
        'yt-dlp-ejs JavaScript challenge solver.\n\n'
        'yt-dlp is released into the public domain under the Unlicense; the official one-file '
        'builds bundled with the app are combined works licensed under the GNU General Public '
        'License version 3 or later, with third-party notices included in the app package.\n\n'
        'Source: https://github.com/yt-dlp/yt-dlp/releases/tag/2026.10.26',
  ),
  (
    ['youtubedl-android'],
    'On Android, yt-dlp runs through youtubedl-android 0.18.1 '
        '(io.github.junkfood02.youtubedl-android), licensed under the GNU General Public License '
        'version 3.\n\nSource: https://github.com/yausername/youtubedl-android/tree/0.18.1',
  ),
  (
    ['Python'],
    'youtubedl-android bundles the CPython 3.12 interpreter, licensed under the Python Software '
        'Foundation License Version 2.\n\nSource: https://www.python.org/  '
        'https://docs.python.org/3/license.html',
  ),
  (
    ['QuickJS'],
    'youtubedl-android bundles the QuickJS JavaScript engine (Fabrice Bellard and Charlie '
        'Gordon), licensed under the MIT License.\n\nSource: https://bellard.org/quickjs/',
  ),
  (
    ['Deno'],
    'On Windows and macOS, yt-dlp runs its JavaScript challenge solver with Deno 2.9.8, '
        'licensed under the MIT License. Copyright the Deno authors.\n\n'
        'Source: https://github.com/denoland/deno/releases/tag/v2.9.8',
  ),
  (
    ['Quran Clipper'],
    'Quran Clipper is free software: you can redistribute it and/or modify it under the terms '
        'of the GNU General Public License as published by the Free Software Foundation, either '
        'version 3 of the License, or (at your option) any later version. It is distributed in the '
        'hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty '
        'of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See '
        'https://www.gnu.org/licenses/gpl-3.0.html',
  ),
];

var _registered = false;

/// Adds [bundledComponentNotices] to Flutter's license registry, once.
void registerOpenSourceLicenses() {
  if (_registered) return;
  _registered = true;
  LicenseRegistry.addLicense(() async* {
    for (final (packages, text) in bundledComponentNotices) {
      yield LicenseEntryWithLineBreaks(packages, text);
    }
  });
}
