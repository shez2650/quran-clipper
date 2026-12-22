# Audio Seek Performance (`#17`)

Single-segment audio exports that start at or after `lateCutSeconds` (30 s) on verified audio-only `.m4a`, `.mp3`, `.wav`, and `.flac` files now seek to `floor(start - 1 s)` (a whole second 1–2 s before the cut, using `seekPreRollSeconds = 1 s`) before decoding instead of decoding linearly from `0 s`.

This document records the measured timing, peak memory, sample accuracy, scope, and reproducible benchmark commands for both macOS host FFmpeg and Android bundled FFmpegKit.

## Test Configuration

- **Source:** Synthetic 30-minute (1,800 s) 48 kHz mono AAC (`128 kbps`, `.m4a`) built by repeating 24 s ADTS blocks 75 times and muxing once with a seek index, with known edge impulses placed 30 ms inside both cut boundaries.
- **Cut & Output:** 12-second single-segment export to MP3 (`libmp3lame`, `192 kbps`), tested at:
  - **Early cut (`4.0 s → 16.0 s`):** below `lateCutSeconds` (30 s); production default (`seekEachPart: null`) stays linear (no `-ss`).
  - **Late cut (`1780.0 s → 1792.0 s`):** at/above `lateCutSeconds`; production default (`seekEachPart: null`) seeks with `-ss 1779.000000`.
- **Methodology:** 6 alternating pairs (`linear` vs `auto`) per cut position to reduce thermal/cache bias. Each run asserts `-ss` selection (`args.contains('-ss') == (automatic && start >= lateCutSeconds)`), decoded length (`576,000` samples), impulse positions (`[1440, 574560]`), and full-scale decoded RMS difference (`< 0.001`).

## Timing and Peak Memory

| Environment | FFmpeg | Cut | Mode | Median (ms) | Speedup | Decoded RMS Diff | Peak Memory |
|---|---|---|---|---:|---:|---:|---|
| macOS 27.2 (Apple M5, arm64) | Homebrew `9.0.2` | Early (4.0 s) | `linear` (`seekEachPart: false`) | 80.17 | — | 0.0 | 26.19 MiB max RSS / 14.44 MiB footprint |
| macOS 27.2 (Apple M5, arm64) | Homebrew `9.0.2` | Early (4.0 s) | `auto` (`seekEachPart: null`, linear) | 78.61 | 1.02× | 0.0 | 26.17 MiB max RSS / 14.45 MiB footprint |
| macOS 27.2 (Apple M5, arm64) | Homebrew `9.0.2` | Late (1780.0 s) | `linear` (`seekEachPart: false`) | 800.22 | — | 0.0 | 26.53 MiB max RSS / 14.80 MiB footprint |
| macOS 27.2 (Apple M5, arm64) | Homebrew `9.0.2` | Late (1780.0 s) | `auto` (`seekEachPart: null`, seeked) | **72.65** | **11.0×** (−90.9%) | 0.0 | 26.17 MiB max RSS / 14.44 MiB footprint |
| Android 15 (Pixel 7 emu, `arm64-v8a`) | FFmpegKit `n8.1.2` (`full-gpl-arm64-v8a-8.0.0`) | Early (4.0 s) | `linear` (`seekEachPart: false`) | 88.98 | — | 0.0 | 434.8 MiB app peak RSS (process-wide) |
| Android 15 (Pixel 7 emu, `arm64-v8a`) | FFmpegKit `n8.1.2` (`full-gpl-arm64-v8a-8.0.0`) | Early (4.0 s) | `auto` (`seekEachPart: null`, linear) | 90.17 | 0.99× | 0.0 | 434.8 MiB app peak RSS (process-wide) |
| Android 15 (Pixel 7 emu, `arm64-v8a`) | FFmpegKit `n8.1.2` (`full-gpl-arm64-v8a-8.0.0`) | Late (1780.0 s) | `linear` (`seekEachPart: false`) | 6,357.78 | — | 0.0 | 434.8 MiB app peak RSS (process-wide) |
| Android 15 (Pixel 7 emu, `arm64-v8a`) | FFmpegKit `n8.1.2` (`full-gpl-arm64-v8a-8.0.0`) | Late (1780.0 s) | `auto` (`seekEachPart: null`, seeked) | **85.44** | **74.4×** (−98.7%) | 0.0 | 434.8 MiB app peak RSS (process-wide) |

### Memory Measurement Notes

- **macOS host:** Measured in a separate run via `/usr/bin/time -l` wrapping `ffmpeg` invocations that pass `-filter_complex` (to isolate the render commands from fixture generation and verification decodes). Peak values reported above are the maximum across the 6 runs in each bucket. Both linear and seeked single-cut runs stay flat at ~26.2–26.5 MiB max RSS (~14.4–14.8 MiB peak memory footprint).
- **Android emulator:** FFmpegKit executes in-process inside the Flutter app; `ProcessInfo.maxRss` reports the combined Dart/Flutter + FFmpegKit process high-water mark (`455,938,048` bytes / `434.8 MiB`) across the full benchmark run rather than per-invocation FFmpeg RSS.

### Final Code Re-verification (Whole-Second Seek + `MediaInfo.seeksExactly`)

After switching late-cut seeking to whole-second pre-roll offsets and verifying `probe(source).seeksExactly == true` via FFprobe in both runners, both benchmarks were re-run against the final code:

| Environment | FFmpeg | Cut | `linear` (ms) | `auto` (ms) | Speedup | RMS Diff | App Peak RSS |
|---|---|---|---:|---:|---:|---:|---:|
| macOS 27.2 (Apple M5, arm64) | Homebrew `9.0.2` | Early (4.0 s) | 72.39 | 70.36 | 1.03× | 0.0 | — |
| macOS 27.2 (Apple M5, arm64) | Homebrew `9.0.2` | Late (1780.0 s) | 524.29 | **70.13** | **7.5×** (−86.6%) | 0.0 | — |
| Android 15 (Pixel 7 emu, `arm64-v8a`) | FFmpegKit `n8.1.2` | Early (4.0 s) | 92.38 | 91.77 | 1.01× | 0.0 | 425.2 MiB |
| Android 15 (Pixel 7 emu, `arm64-v8a`) | FFmpegKit `n8.1.2` | Late (1780.0 s) | 6,279.61 | **76.88** | **81.7×** (−98.8%) | 0.0 | 425.2 MiB |

## Android Codec & Edge Verification

Late cuts near EOF (`76.0004 s → 88.0 s` on an 88 s synthetic source) were also verified on Android FFmpegKit `n8.1.2` across codecs and non-zero start timestamps, comparing `seekEachPart: false` against production `seekEachPart: null`:

| Source | Codec | `auto` Used `-ss`? | Samples (`linear` / `auto`) | Impulse Peaks | Decoded RMS Diff |
|---|---|---|---:|---|---:|
| `original.wav` | PCM `s16le` | Yes | 576,000 / 576,000 | `[1440, 574560]` | `0.0` |
| `voice.mp3` | `libmp3lame` 192k | Yes | 576,000 / 576,000 | `[1440, 574560]` | `0.0` |
| `voice.opus` | `libopus` | No (excluded) | 576,000 / 576,000 | `[1440, 574560]` | `0.0` |
| `voice.m4a` | `aac` | Yes | 576,000 / 576,000 | `[1440, 574560]` | `4.69e-7` |
| `offset.m4a` | `aac` (`-output_ts_offset 2.5`) | Yes | 576,000 / 576,000 | `[2464, 575584]` | `4.27e-7` |

## Scope and Limitations

- **Graph-level benchmark vs. full `Exporter` run:** `tool/benchmark_audio_seek.dart` and `integration_test/audio_seek_test.dart` verify `probe(source).seeksExactly == true` and call `buildAudioArgs(..., seekEachPart: automatic ? null : false)` directly on `FfmpegRunner`. They measure FFmpeg execution time directly and do **not** include `Exporter._renderAudio`'s post-render duration check (`>= total - 0.1 s`) or its fallback retry to linear reading (`seekEachPart: false`) if a seeked render throws `FfmpegException` or comes out short.
- **Eligible inputs:** Automatic late-cut seeking only applies when `fps == null`, `segments.length == 1`, `segments.single.start >= 30`, and `readsExactlyFromSeek` (via `MediaInfo.seeksExactly`) confirms:
  - Container/codec match: M4A (`aac`, `alac`, `mp3`, `opus`), MP3 (`mp3`), WAV (`pcm_*`), or FLAC (`flac`).
  - No non-`attached_pic` video stream (embedded cover art is allowed).
  - Sample-counting `time_base` (`1/ticks` where `ticks % sampleRate == 0`, or `ticks * 2 == sampleRate` for HE-AAC).
  - WebM/MKV, Ogg/Opus, MPEG-TS, MP4/MOV, ADPCM, files with video tracks, multi-segment in-order exports, and footage exports remain on their existing paths.

## Reproducing the Benchmark

### Host (macOS / Linux / Windows with `ffmpeg` on `PATH`)

```bash
flutter pub get
flutter test --no-pub tool/benchmark_audio_seek.dart -r expanded
```

### Host Peak Memory (macOS `/usr/bin/time -l` wrapper)

Create a temporary wrapper directory (e.g. `$QC/memory/ffmpeg`, `chmod +x`) that wraps `-filter_complex` calls with `/usr/bin/time -l`:

```bash
#!/bin/bash
case "$*" in
  *"-filter_complex "*) exec /usr/bin/time -l -o "$QC/memory/$(basename "${!#}").$$.txt" /opt/homebrew/bin/ffmpeg "$@";;
  *) exec /opt/homebrew/bin/ffmpeg "$@";;
esac
```

Then run the benchmark in a separate pass with the wrapper prepended to `PATH`:

```bash
export QC=/tmp/qc-bench
mkdir -p "$QC/memory"
PATH="$QC/memory:$PATH" flutter test --no-pub tool/benchmark_audio_seek.dart -r expanded
```

### Android (Emulator or Device)

```bash
flutter test --no-pub integration_test/audio_seek_test.dart -d <device-id> -r expanded
```
