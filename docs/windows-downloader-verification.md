# Windows YouTube import verification

## Current results — 29 November 2026

[Actions run 46058788059](https://github.com/shez2650/quran-clipper/actions/runs/46058788059)
passed Flutter analysis, the full test suite, Windows downloader/import tests,
Windows FFmpeg integration tests, the Windows release build, dependency packaging,
and extracted-ZIP checks with PATH reduced to Windows System32. The packaged
application stayed running during the startup check. macOS and Android were skipped.

The hosted runner's live YouTube request was refused with “Sign in to confirm
you're not a bot”. That live request did not pass.

The exact resulting artifact (SHA256
`aa545f2f0a26e88ff156dd6805b353219086bc3e0c6c9d2de90c88c5b22d9512`)
was downloaded and verified locally. On 29 November, with PATH reduced to Windows
System32, its bundled yt-dlp and explicit bundled Deno path downloaded audio
(3,222,777 bytes) and 360p video (7,041,227 bytes) for the existing repository
live-test video `dzLTlrwvuKs`. Both downloads completed with exit code zero.

The local downloader emitted YouTube JavaScript signature/n-challenge warnings:
some formats may be missing, although the selected audio/video formats downloaded
successfully. This is an upstream compatibility limitation to monitor when updating
the pinned downloader. Unavailable, private, restricted and bot-blocked videos
are not guaranteed to download.

The successful Actions build used commit
`e648a27d9f94f84c00aaedd0568aa4fb85ca427f`. The subsequent PR cleanup restores the
existing application version and removes Windows-release publication preparation;
it does not change downloader code. No release or tag was published.

## Earlier checks

On 22 November the dependency packaging script, pinned hashes, executable startup,
PowerShell syntax and direct clean-PATH audio/video downloads passed locally.
Actions was initially blocked by account billing; the later successful run above
supersedes that blocker.

## Scope

Project handoff, saved-project reopening, download failures and cancellation are
covered by automated tests. Reverb/export behavior is covered by existing native
FFmpeg integration tests. The live local check exercised the exact ZIP's tools;
it was not a manual end-to-end playback/marking session in the GUI.
