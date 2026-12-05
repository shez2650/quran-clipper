# macOS and Android YouTube downloader

macOS release packaging puts yt-dlp 2026.10.26 and Deno 2.9.8 in
`Quran Clipper.app/Contents/Resources/tools`. The yt-dlp executable is universal;
the script combines the official Intel and Apple Silicon Deno binaries with
`lipo`. `tool/bundle_macos_downloader.sh` verifies each official release asset's
SHA256 before packaging and copies the upstream licenses. The final app is
ad-hoc signed after bundling. This allows local installation, but it is **not
notarized** and macOS Gatekeeper may require the existing manual Open step.
The app's release entitlement disables App Sandbox; network and child process
execution are required. FFmpegKit already ships with the Flutter app for
clipping and exports; yt-dlp selects separate audio and video streams and does
not need a separate FFmpeg executable.

Android uses `io.github.junkfood02.youtubedl-android:library:0.18.1`, pinned in
Gradle. That library packages yt-dlp, Python 3.11 and QuickJS for supported
Android ABIs. The app starts it on a background thread through a Flutter method
channel, saves only inside app storage, reports progress, and cancels by process
ID. FFmpegKit continues to handle editing and exports. The Android library is
GPL-3.0; its upstream source and license are at
https://github.com/yausername/youtubedl-android/tree/0.18.1 . The app does not
self-update the runtime. New Android builds must review the library's bundled
yt-dlp version, native architecture support, licensing and YouTube compatibility.

The library's default zipimport yt-dlp is 2025.11.12 with EJS 0.3.1. Quran
Clipper packages the official `yt-dlp` zipimport asset from release 2026.10.26
(`sha256:e51e69e89489f199530f13d32a4342da3ddb2cf34842f364603a066db05afbf3`)
as `res/raw/yt_dlp_pinned`. It includes EJS 0.8.0 and replaces the library's
older copy in app-private storage on first use after an upgrade. The integrity
hash is checked both in CI and before installation. The native library continues
to supply its Python 3.11 and QuickJS executables. The APK includes the official
yt-dlp license and third-party notices as Android resources. To update, change
the pinned asset, hash, expected version in the Android runtime test, and
notices together; verify Python and EJS compatibility on an Android emulator.

The official yt-dlp macOS executable is a GPL-3.0-or-later combined work with
third-party licenses. The app bundle includes the official `LICENSE` and
`THIRD_PARTY_LICENSES.txt`. Deno is MIT licensed; its license is also included.
Source and pinned release assets:

- https://github.com/yt-dlp/yt-dlp/releases/tag/2026.10.26
- https://github.com/denoland/deno/releases/tag/v2.9.8
- https://github.com/yausername/youtubedl-android/releases/tag/0.18.1

To update macOS, change versions and hashes in the bundling script, run the
macOS build, inspect both architectures and signs, and test imports without
system tools. To update Android, change the pinned Gradle version, build the
APK, and test on a real arm64 device. Restricted, private, unavailable, or
bot-blocked YouTube videos may still fail. Metadata lookup failure only gives
the project a fallback title; the download still determines availability.
