# Quran Clipper

Cut the recitations out of a video or recording and join them into one continuous recitation, without the talking in between. Export it as MP3, WAV and more, or upload it straight to your YouTube channel as a private video in a playlist.

Runs on **Android**, **macOS** and **Windows**. Each device works on its own, with no server needed.

## Install

Download from the [latest release](../../releases/latest):

| Device | File | First run |
|---|---|---|
| Android | `QuranClipper-android.apk` | Open the file. If asked, allow your browser or Files app to "install unknown apps". |
| Mac | `QuranClipper-macos.zip` | Unzip and drag **Quran Clipper** into Applications. The first time, right-click it and choose **Open**, then **Open** again. If macOS says it is damaged, run `xattr -cr "/Applications/Quran Clipper.app"` in Terminal once. |
| Windows | `QuranClipper-windows.zip` | Extract the whole ZIP and run `QuranClipper.exe`. Keep its `tools` folder and DLLs beside it. Windows 10+ (x64); yt-dlp and its JavaScript runtime are included. If SmartScreen appears, choose **More info**, then **Run anyway**. |

The app isn't signed by Apple or Microsoft, so these first-run warnings are expected. On a Mac, the first export after installing a new version may also ask to use your Downloads folder: choose **Allow**.

## Using it

1. **Start a project.** Paste a YouTube link, or open a video or audio file (voice recordings work too). On Android you can also **Share → Quran Clipper** from the YouTube app or a file manager. Then choose **Mark and clip**, [**Just add reverb**](#just-add-reverb), or **Keep recording as is**. The third option saves an exact copy in the original format without changing its sound or length, regardless of your export defaults.
   - **On Windows:** copy the video URL from your browser, click **Paste a YouTube link**, check the prefilled URL and click **Import**. No separate yt-dlp installation, PATH setup or browser extension is needed. **Also download the video** enables footage while marking; otherwise you can fetch it later by choosing **Original footage** on export.
   - YouTube can refuse private, unavailable, restricted or bot-blocked videos. The app shows the reason; try later or open a local file. The macOS app and Android APK include their YouTube download runtimes; no separate yt-dlp installation is needed. See [platform dependencies](docs/macos-android-downloader.md).
2. **Mark the recitations.** Play until a recitation begins, press **Mark start**, then press **Mark end** when it stops. Repeat for each recitation.
   - Drag a part's edges on the waveform, nudge them by 0.1 or 1 second with the **− / +** buttons, or tap a time to type it.
   - Reorder parts by dragging the handle, or with **Move up** and **Move down** in the ⋮ menu. Rename them there too.
   - **Preview all** plays the parts back to back.
   - On a computer: `Space` play/pause, `I`/`O` mark start/end, `←`/`→` seek, `,`/`.` fine seek, `+`/`−` zoom, `P` preview, `Alt ↑`/`Alt ↓` move the selected part, `Ctrl/⌘ Z` undo.
3. **Export.** Choose:
   - **Save as:** one joined file (default), or [separate files](#separate-files), one for each part.
   - **Audio format:** MP3 (default), M4A, Opus, WAV or FLAC.
   - **Between parts:** hard cut (default), fade, crossfade or a silent gap, with an adjustable length.
     - **Hear a join** plays about 3 seconds either side of a join as the export will have it, with its gap, fade or crossfade and any reverb, without exporting the whole recording. Pick a join or step through them with the arrows, **Repeat** it, and switch between **As exported** and **Dry** (the parts back to back with nothing added). With **Normalise final audio** on, the preview's loudness is only approximate, because the export adjusts the overall loudness of the whole recording.
   - **Extras:** final audio normalisation, a fade at the start and end, and [masjid reverb](#masjid-reverb).
     - **Normalise final audio** adjusts the overall loudness of the whole export. It doesn't match parts to each other, so quiet parts may still sound quieter.
   - **Video:** none, a still image or title card, or the original footage. A still image or title card can be landscape 16:9 (854 × 480, 1280 × 720 or 1920 × 1080) or portrait 9:16 (480 × 854, 720 × 1280 or 1080 × 1920); **Preview at phone size** shows the frame before you export. Your own picture is never cropped or stretched: if its shape is different, the space left over is black. Original footage keeps its own shape.
   - **Make these my defaults** saves your choices.

Projects save automatically and are listed on the first screen, most recent first. Search there by a project's title or the name of one of its parts, in English or Arabic (tashkeel is ignored), and use a project's ⋮ menu to rename or delete it. On a computer, exports go to `Downloads/Quran Clipper`. On Android, use **Save** or **Share** after exporting: exports stay inside the app until you do, and deleting the project deletes them too.

**Previous exports**, in a project's ⋮ menu and on its Export screen, lists every finished file so you can save, share or open it later without exporting again. If a file was moved, deleted or replaced since, it says so.

## Ayah timings (prototype)

Press the book icon above the parts (or `T`) to note which ayah is recited when. Only references such as 2:255 are kept, never wording or translations, and your parts and audio are not changed.

1. Where the first ayah begins, press **Choose reference** and enter its surah and ayah.
2. Play, and as each one starts press **Next ayah**, **Repeat** or, where a caption should be empty, **Blank**.
3. Go back to any cue to correct when it starts. The others stay where they are.
4. Press **Sheet** to check the times on the final timeline, then copy or save them as text.

Trimming or deleting a part flags the timings it affects, and the sheet says where a crossfade makes two references overlap. On a computer: `Space` play/pause, `N` next, `R` repeat, `B` blank, `S` choose reference, `↑`/`↓` previous/next cue, `[`/`]` nudge, `M` set to playhead. See [how it works](docs/ayah-timings.md).

## Separate files

Choose **Separate files** at the top of the Export screen to get a numbered audio file for each part instead of one joined recitation, for a revision set or an archive. Every export starts on **One joined file**, whatever your saved defaults are.

- **Check first.** The names, order and lengths are listed before you start: `01 - Al-Fatiha.mp3`, `02 - Al-Fatiha.mp3`, `03 - Part 3.mp3`. The number keeps them in order and apart when labels repeat, a part without a label is called `Part 3`, and very long labels are shortened. Go back to the parts to rename or reorder them.
- **What applies.** The format, final audio normalisation, edge fades (on files longer than a second) and masjid reverb are done to each file on its own, so every file gets its own 9-second echo. Transitions between parts and video aren't used.
- **If it stops.** Files are made one at a time. If you cancel, or something goes wrong, the finished ones are kept, and **Make the missing files** carries on from there.
- **On a computer** they are saved in a new folder named after the project in `Downloads/Quran Clipper`, with **Open folder** when it's done. If that folder exists, the new one is numbered: `Al-Mulk (2)`.
- **On Android**, **Save all to a folder** asks once where to save and makes a new folder there for the whole set. **Share all** sends them all to another app together.

## Masjid reverb

Turn on **Masjid reverb** under Extras on the Export screen for a long, dark, wide echo with a faint shimmer, and a light clean-up of the voice before it. It adds 9 seconds at the end for the echo to ring out; a video holds its last frame for those seconds.

- **Amount** makes the echo quieter or louder (Light, Normal, Strong).
- **Sparkle** turns the shimmer on or off.
- **Hear a 20-second preview** plays a short stretch ending where a part ends, so you can hear the tail. Switch between **With reverb** and **Original** to compare, and change Amount while it plays.

Exports with it on are named `Title (masjid reverb).mp3`, so they don't get mixed up with plain ones.

### Just add reverb

To put a whole file through the reverb with no cutting, choose **Just add reverb** after picking the file or link. You get the same Amount, Sparkle and preview, the preview being the last 20 seconds of the file, along with the audio format, **Normalise final audio**, fade, video and YouTube options. **Clip instead** at the top switches to marking parts by hand. The project stays in your list and reopens on this screen.

## YouTube upload (one-time setup)

Uploading uses your own free Google API project, so the app never sees your password.

You can skip this if you publish from YouTube Studio yourself: after exporting a video, press **Copy YouTube description** and paste it there. It has the source link and the chapters of that finished video, and copying works offline without signing in. Chapters are left out when YouTube would ignore them (it needs at least three, each 10 seconds or longer).

1. In [Google Cloud Console](https://console.cloud.google.com/projectcreate), create a project called "Quran Clipper".
2. Enable the [YouTube Data API v3](https://console.cloud.google.com/apis/library/youtube.googleapis.com).
3. Set up the [Google Auth Platform](https://console.cloud.google.com/auth/overview):
   - App name: Quran Clipper
   - Audience: External
   - Use your own Gmail for the contact details
4. Under [Audience → Test users](https://console.cloud.google.com/auth/audience), add your Gmail (the one that owns your channel).
5. Under [Clients](https://console.cloud.google.com/auth/clients), create a client:
   - Application type: **Desktop app**
   - Press **Create**, then **Download JSON**
6. In the app, go to **Settings → Import client_secret JSON file**, then **Sign in with Google**. Repeat this on each device; the same JSON works everywhere.

These steps are also shown inside the app's Settings. Two things to know:
- While the Google project is in Testing mode, Google may ask you to sign in again about once a week.
- Uploads from unreviewed personal projects are always **Private**, which suits a private playlist.

## Building from source

Requires Flutter 3.47+.

```bash
flutter pub get
flutter test          # includes real ffmpeg renders if ffmpeg is installed
flutter run           # macOS / Windows / connected Android phone
flutter build apk --release --target-platform android-arm64 --android-project-arg=abiFilters=arm64-v8a
```

Every push to `main` and every pull request runs the tests, a debug-signed Android build and the packaged Android downloader on an emulator in GitHub Actions. Pushing a tag such as `v1.0.5` also builds macOS and Windows and attaches all three to a GitHub release; the signed APK is only built and attached once the emulator checks have passed too.

The Android release signing key is *not* in the repo:
- Locally, `android/key.properties` points to it.
- In CI it comes from the `ANDROID_KEYSTORE_*` secrets, which only the tag-release job can read.

Keep a backup of the key. Without it, future APKs can't install over an existing one.

## How it works

| Piece | Package |
|---|---|
| Cutting, joining, encoding | `ffmpeg_kit_flutter_new` (FFmpeg 8, same build on all platforms). Graphs are built in [lib/core/render.dart](lib/core/render.dart): the sound is rendered once, and footage is cut per part from its own seek point on a 30 fps frame grid so picture and sound stay in sync. Long footage exports are made in batches of a few parts and joined without encoding again, so memory use stays bounded. A single part that starts 30 s or more in, without footage, is read from a whole second just before it instead of from the start. That is done only for M4A, MP3, WAV (PCM) and FLAC files with no moving picture and a clock that counts samples, where the cut falls on the same sample; if it fails or comes out short, the file is read from the start. Other sources (WebM, Ogg/Opus, MP4, TS), several parts and footage are read as before |
| Playback | `media_kit` (mpv) |
| YouTube download | Bundled yt-dlp + Deno on Windows/macOS; packaged yt-dlp/Python/QuickJS on Android |
| Google sign-in | Loopback OAuth (`googleapis_auth`), the same flow on every device |
| Upload | YouTube Data API v3 (`googleapis`), resumable upload |
| Previous exports | One small JSON receipt per finished file in the project's `receipts` folder ([lib/core/export_receipt.dart](lib/core/export_receipt.dart)), separate from `project.json`. Each holds the file's size, time and SHA-256, and a file is only opened, saved or shared while it still matches. Files in the project's own `exports` folder are listed even without one; files in the shared Downloads folder never are, as they could be another project's |

Windows downloader versions, source, licenses, update steps and clean-runner verification are documented in [Windows downloader packaging](docs/windows-downloader.md). Browser URL drag-and-drop is not supported; use the clipboard-prefilled link form.

Quran Clipper is free software under the GNU General Public License, version 3 or later (see [LICENSE](LICENSE)), matching the GPL builds of FFmpeg and youtubedl-android it ships with. Settings → Open source licenses lists every bundled component.
