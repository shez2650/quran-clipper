# Android YouTube import measurements

Measured on 22 December 2026 with an Android 15 arm64 emulator. These are
individual observations on a live network. CPU load, YouTube's player and
the connection affect the results. They do not predict a particular phone's
timings.

## Procedure

Compare the app at `efc0922` with the single-pass importer. Use the same
debug-signed AOT/R8 release configuration for both builds.

```sh
flutter build apk --release --target-platform android-arm64 --android-project-arg=abiFilters=arm64-v8a
```

For each build, install on a clean test emulator and send the shared YouTube
link for `FW8F6w8_Sj4` with Android's `ACTION_SEND` and MIME type `text/plain`.
Use the default audio-only setting. After reaching the choice screen, go back
and share the same link again in the same app process. Do not reuse the
downloaded file.

The temporary measurement build used a Dart stopwatch starting at
`_importLink`, with markers immediately before and after downloader calls,
on progress callbacks, after probing and saving, and in a post-frame callback
after navigating to `ChooseScreen`. Android elapsed time measured runtime
setup. Logcat timestamps captured the first raw yt-dlp percentages before UI
throttling. No timing logs are enabled in the shipping app.

## Results

Times are in seconds. Milestones are elapsed since the start of import.
Intervals overlap the milestones and should not be added to them.

| Milestone | Cold before | Cold after | Warm before | Warm after |
| --- | ---: | ---: | ---: | ---: |
| Title available to the UI | 34.816 | 0.383 | 28.433 | 0.207 |
| Metadata from yt-dlp | 34.816 | 10.231 | 28.433 | 8.039 |
| First positive native progress | 61.958 | 10.387 | 54.571 | 8.598 |
| First positive Flutter progress | 62.349 | 10.548 | 54.837 | 8.709 |
| First 100% progress | 64.665 | 11.867 | 56.005 | 10.321 |
| Choice screen | 65.099 | 12.338 | 56.580 | 10.927 |

| Interval | Cold before | Cold after | Warm before | Warm after |
| --- | ---: | ---: | ---: | ---: |
| Python unpack / runtime init | 1.579 | 1.379 in background | 0.000 | 0.000 |
| Pin verification / installation | 0.048 | 0.038 in background | 0.001 | 0.000 |
| Separate metadata call including setup | 34.777 | removed | 28.364 | removed |
| Audio request to positive Flutter progress | 27.511 | 10.233 | 26.391 | 8.589 |
| First reported transfer progress at 0% to 100% | 2.701 | 1.472 | 1.432 | 1.723 |
| First 100% to downloader return | 0.242 | 0.247 | 0.317 | 0.364 |
| FFmpeg probe, project save and first frame | 0.192 | 0.224 | 0.258 | 0.242 |

Both cold and warm imports produced 14,241,381 bytes and a probed duration of
879.920181 seconds before and after. The observed speedup to positive Flutter
progress was 5.91× cold and 6.30× warm. End-to-end speedups were 5.28× and
5.18×. The initial unpack finished before the Dart import began in the new
cold run. The preview came from oEmbed, independently of yt-dlp. Transfer
time varied in both directions.

## What changed the result

- A separate emulator trace of the pinned CLI showed the webpage, TV Samsung
  and visionOS player requests, player JS, QuickJS, then an HLS manifest.
  QuickJS took 18.56 seconds and failed in that trace. Direct HTTPS M4A was
  still available. Skipping JS-dependent formats and manifests delivered
  identical audio by SHA-256. Restricting the client list to visionOS alone
  returned HTTP 403, so the app keeps yt-dlp's default clients.
- On the emulator's bundled Python 3.12.11, importing yt-dlp, EJS and the
  YouTube extractor took 2.55–2.61 seconds from the zip, 1.17 seconds from
  unpacked sources, and 0.40 seconds with warm bytecode. The unpacked tree
  occupied 19 MiB. The library invokes a fixed path. Retaining the pinned
  archive avoids replacing its integrity check with a mutable executable
  tree and a second verification system.
- Format 140 uses direct HTTPS with yt-dlp's own chunk sizing. Fragment
  concurrency does not apply. Opus was smaller at 11,427,423 bytes, but its
  observed 1.79-second transfer was similar to M4A. Keep M4A preference,
  the full format fallback and FFmpeg validation.
- A second audio-only import (`dzLTlrwvuKs`) reached the choice screen in
  9.734 seconds. An audio-and-video import (`jNQXAC9IVRw`) loaded the saved
  formats for video and reached the choice screen in 32.469 seconds.
  Cancelling the original link during transfer removed the working directory
  in 136 ms. The project tree contained no temporary download directory,
  partial media or info JSON afterward.
