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
Gradle. That library packages yt-dlp, Python 3.12 and QuickJS for supported
Android ABIs. The app runs it through the `quran_clipper/youtube` method
channel (`YouTubeChannel.kt`) on a small process-wide thread pool, never on the
main thread and never holding on to the Activity. FFmpegKit continues to handle
editing and exports. The Android library is GPL-3.0; its upstream source and
license are at https://github.com/yausername/youtubedl-android/tree/0.18.1 .
The app does not self-update the runtime. New Android builds must review the
library's bundled yt-dlp version, native architecture support, licensing and
YouTube compatibility.

How the Android channel behaves:

- **Storage.** Downloads are only written inside app-private storage: the
  canonical download folder must be strictly inside `filesDir`, the Flutter
  documents folder (`getDir("flutter")`, i.e. `app_flutter`, where
  `ProjectStore` keeps projects), `cacheDir` or `noBackupFilesDir`. Symbolic
  links and `..` are resolved before checking, so neither can lead outside;
  `/sdcard/...` and similar paths are refused.
- **Requests.** Every call carries a request ID matching
  `^[A-Za-z0-9_-]{1,64}$` and a video ID matching `^[A-Za-z0-9_-]{11}$`, and
  each call is answered exactly once, including when the worker throws.
- **Progress.** yt-dlp runs with `--progress --newline` (its `--print` option
  otherwise implies `--quiet` and hides progress); lines that aren't progress
  never reset it. The saved file is the last printed path that really is a
  non-empty file inside the download folder.
- **Cancellation.** A cancel is remembered natively before the process is
  ended (off the main thread), so a request still unpacking Python stops
  before yt-dlp runs. The Dart side sends one cancel and stops waiting after
  five seconds even if the native side is stuck.
- **Errors.** Failures to unpack or start the runtime (I/O, security, linker
  and missing-binary errors, from setup or from starting yt-dlp) come back as
  `youtube_runtime`; the app then tries its built-in Dart downloader and, if
  that fails too, reports both causes. YouTube's own refusals come back as
  `youtube_failed` with yt-dlp's message kept for "Copy diagnostics".
- **Network.** Requests use `--socket-timeout 20 --retries 2
  --fragment-retries 2 --abort-on-unavailable-fragments` and keep yt-dlp's
  cache in the app cache folder.

The library's default zipimport yt-dlp is 2025.11.12 with EJS 0.3.1. Quran
Clipper packages the official `yt-dlp` zipimport asset from release 2026.10.26
(`sha256:e51e69e89489f199530f13d32a4342da3ddb2cf34842f364603a066db05afbf3`)
as `res/raw/yt_dlp_pinned`. It includes EJS 0.8.0 and replaces the library's
older copy in app-private storage on first use after an upgrade. The hash is
checked in CI, while streaming the resource during installation, and against
the installed file itself whenever its size or time changes, so a missing,
replaced or damaged copy is repaired even when the version marker says it's
current. The native library continues to supply its Python 3.12 and QuickJS
executables. The APK includes the official yt-dlp license and third-party
notices as Android resources, and the app lists all bundled components under
Settings → Open source licenses.

`runtimeCheck` (used by Settings → Diagnostics and by
`integration_test/android_youtube_runtime_test.dart`) reports the pinned
yt-dlp version, whether QuickJS runs, whether Python can import the
`yt_dlp_ejs` solver (from yt-dlp's own verbose report of the optional
libraries it imported), and whether a given projects folder is accepted for
downloads. To update, change the pinned asset, hash, expected version in the
Android runtime test, and notices together; verify Python and EJS
compatibility on an Android emulator.

Release APKs are built with `--android-project-arg=abiFilters=arm64-v8a`,
which keeps only the arm64 native libraries (FFmpeg, Python, QuickJS). Builds
without that property keep every ABI, so debug builds and the CI emulator test
still run on x86_64.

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
