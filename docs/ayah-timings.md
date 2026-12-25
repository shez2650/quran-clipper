# Ayah timings (prototype, `#19`)

A track of which ayah is recited when, tapped in while listening. It holds references only (`2:255`), never wording or translations. Its one output is a timing sheet to check and export; nothing is drawn on videos.

## Data

`Project.cues` is a list of `AyahCue` ([models.dart](../lib/core/models.dart)), saved in `project.json` under `cues`. The key is left out when there are none, so projects without timings are saved as before. An older version of the app opens a project with timings, but drops them when it saves.

| Field | Meaning |
|---|---|
| `id` | This occurrence. Reciting an ayah three times makes three cues with three ids |
| `segmentId` | The part it belongs to |
| `sourceTime` | When it starts, in seconds of the recording |
| `surah`, `ayah` | The reference. Both null for a blank: the audio carries on with no caption |
| `label` | The editor's own note, such as "second half" |
| `checkedStart`, `checkedEnd` | How the part was cut when the cue was last placed or checked |

A cue lasts until the next one in its part, or the end of the part. So a correction moves one boundary and nothing after it, and reordering parts moves their cues along. Marking never changes `Project.segments`.

Each cue is read on its own when a project opens. One that can't be right (half a reference, a surah of 115, a negative time) is set aside in `Project.damagedCues`, and the project and its other cues open as usual. It is saved again as it was, counts as something to review, and is shown on the timing screen until it is removed there. A cue with a missing or repeated `id` is fine otherwise, so it just gets a new one.

## Review

[ayah_timing.dart](../lib/core/ayah_timing.dart) works out every warning from the cues and parts as they are now. Nothing is stored or dropped when a part is edited, and undoing the edit clears the warning.

| Warning | When | To settle it |
|---|---|---|
| Cut differently | The part's edges moved since the cue was checked, and that changed what it covers | **It's right**, or move the cue |
| No longer in the part | None of what it covers is left in the part | Move it back in, or delete it |
| Part deleted | Its part is gone | Undo in the editor, **Move to part** when another part includes that time, or delete it |
| Never shows | Another cue starts at the same time, or it is shorter than a frame of the video | Move or delete one |
| Crossfade | It is heard while two parts overlap | Kept on the sheet with both references and both times: the app does not choose |
| Not marked | A stretch, or a whole part, before any cue | Mark it, or make it a blank |

A part that runs past the end of the recording is judged by where the recording ends, as that is where it is cut. Lining parts up with video frames is not an edit, and never asks for a review.

## Timing sheet

Plain text with tab-separated columns. Times are on the final timeline, from the same calculation as YouTube chapters (`finalTimeline` in [render.dart](../lib/core/render.dart)), for the order of the parts and the join chosen on the sheet. The join starts from the export defaults and is not tied to a later export, so choose the same one there.

Rows are listed part by part. Occurrences are counted by when each one starts, which in a crossfade can be before the last row of the part above. A note that a spreadsheet would run as a formula, such as `=1+1`, gets a `'` in front.

```
# Ayah timings: Fixture
# Between parts: Crossfade, 0.5 s
# Length: 0:49.50, 2 parts
# To review: 2
Start	End	Reference	Occurrence	Label	Part	Recording start	Recording end	Review
0:00.00	0:06.00	2:255	1	-	1	0:10.00	0:16.00	-
0:06.00	0:12.00	2:255	2	again	1	0:16.00	0:22.00	-
0:12.00	0:18.00	Blank	-	-	1	0:22.00	0:28.00	-
0:18.00	0:30.00	2:255	3	-	1	0:28.00	0:40.00	Parts 1 and 2 are both heard from 0:29.50 – 0:30.00 (crossfade). Check which reference applies there.
0:29.50	0:49.50	2:256	1	-	2	1:40.00	2:00.00	Parts 1 and 2 are both heard from 0:29.50 – 0:30.00 (crossfade). Check which reference applies there.
```

A spreadsheet may read `2:255` as a time: import the Reference column as text.

## Limits

- The app does not know how many ayahs a surah has, as counts differ between numbering traditions. **Next ayah** only counts up, so the next surah is chosen by hand.
- An ayah that carries on from one part into the next has to be marked again there, and counts as another occurrence.
- A tap is placed exactly where the playhead was. There is no allowance for reaction time beyond nudging the cue.
