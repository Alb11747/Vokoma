# Phone viewer

Goal: the Android phone is a complete way to watch. The user can start on any device, continue on the phone at the same place, watch with touch controls that react at once, and take long streams along without using mobile data.

This milestone takes the phone parts of M1 and M4 in [ARCHITECTURE.md](../ARCHITECTURE.md) before the desktop parts. Shared code (server, sync, engine) is written for all platforms, but only the phone needs to be finished here. Downloads of original files, with SD card support, already shipped in PR #9.

Not in this milestone: AniList matching and series pages, grouping stream parts into broadcasts, chat and heatmap, auto speed, deletion of any kind, WebSocket updates, global numpad keys, the web player.

## Order

| Part | Contents | Depends on |
|---|---|---|
| 1. Player | Touch controls, seek behaviour, tracks, chapters, zoom, picture-in-picture | — |
| 2a. State on the server | Items, resume position, watched ranges, track preferences, sync endpoint | — |
| 2b. State in the app | Local database, offline changes, continue row, resume | 1, 2a |
| 3. Smaller copies | HEVC copies of long streams for download | 2a |
| 4. Thumbnails and loudness | Seek-bar previews, even volume | 1, 3 (shares its job queue) |

Each part is one pull request with an independent review, and ends in a nightly build. At most two parts are built at once, and only 1 with 2a.

## Part 1: player

**Seeking.** The benchmark on the real phone (ARCHITECTURE.md, section 3) fixes these choices:
- Double-tap and the end of a scrub use a new `SeekMode.responsive`. `MpvEngine` turns it into a keyframe seek for `.ts` files and for AV1 decoded in software, and into an exact seek otherwise. In most of those files an exact seek takes 1.5 s to 7 s and a keyframe seek 0.3 s to 0.8 s. Files with long keyframe gaps (HEVC anime, up to 10 s) must stay exact, or a 10 s jump could land far off.
- While the finger moves, only the newest position is sought. A new seek is not sent while one is running.
- A back step in a `.ts` first tries `hr-seek-demuxer-offset` 0. Only if the frame did not move does it repeat with 3. On the phone 0 was usually faster and more exact, but on Windows it got stuck at keyframes.

**Controls.**
- One tap shows or hides the controls. They hide after 4 s of playback.
- Double-tap on the left or right third seeks 10 s. Further taps add up, and the total is shown.
- Holding plays at 2× until release, then returns to the earlier speed.
- Only play/pause sits in the centre. There are no previous or next buttons beside it. Frame-step buttons appear in the bottom row while paused.
- Pinch zooms only after the distance between the fingers has changed by 15%, so a clumsy tap does nothing. Two fingers move the picture. Zoom returns to normal below 1.1×.
- The ⋮ menu holds speed, crop to fill, audio, subtitles and lock rotation.
- No swipes for brightness or volume.
- The app follows rotation. A fullscreen button turns the screen to landscape. The system bars hide only in landscape.
- Mouse and keyboard behaviour on Windows does not change.

**Tracks.** `PlayerEngine` gains track selection. A pure function, `chooseTracks`, picks the tracks and is tested with track lists copied from real files (titles only):
- Audio: English, never commentary. Otherwise Japanese, otherwise the file's default.
- Subtitles: English "Signs & Songs". If the file has no English audio, full English subtitles instead, because signs alone would leave the dialogue untranslated. PLAN.md does not cover this case.
- "Switch audio language" toggles English and Japanese and applies the remembered subtitle choice for that language. Until 2b, choices are remembered only while the app runs.

**Chapters** come from the engine, so they also work offline. They are drawn on the seek bar. "Skip opening" and "Skip ending" buttons follow the chapter rules in ARCHITECTURE.md, section 6.

**Phone behaviour.**
- System picture-in-picture starts when the user leaves the app while a video plays, and from a button. It has play/pause and 10 s seek actions. Without picture-in-picture, leaving the app pauses.
- Playback pauses for calls and when headphones are unplugged. The screen stays on only while playing.
- Before streaming over a metered network without a local copy, the app asks. "Always allow" is a setting. The check uses the same Android network test as downloads.

## Part 2: resume, watched ranges and track memory

**Items.** State belongs to an item, not a file, because archiving replaces a `.ts` with an `.mkv` and state must survive that. Until M2 an item is one file name without its video extension in one folder. Migration 2 adds `item`, links `media_file` to it and fills it for existing rows. Before relying on this, compare the names of existing `.mkv` archives with their original names and report any difference.

**Tables:** `item_state` (position, watched flag, whether set by hand, reset time), `watch_range`, `track_pref` (per folder until series exist), each with the server's change number.

**One endpoint, `POST /api/sync`.** The request has the last change number the device saw and its own changes. The answer has the new number and everything newer, in pages. Sending the same change twice must have no effect.
- Position and preferences: the newest change wins. Change times later than the server's clock are cut to it, and equal times are decided by device ID.
- Watched ranges: joined. Each batch carries the time it was recorded.
- "Mark unwatched" sets a reset time and drops ranges recorded before it. Without this, a device that was offline would bring old ranges back.
- The server decides "watched" with the rules in ARCHITECTURE.md, section 8, so all devices agree. A choice made by hand wins until it is reset. Playback speed has no effect.

**In the app (2b).**
- A small SQLite database holds state and unsent changes. It is written every 5 s, and on pause, seek and leaving the app.
- Changes are sent on pause, after a seek settles, on leaving the app and every 30 s while playing. The app fetches on start and when it returns to the front. All of this works for downloaded files without a connection.
- The start screen gets a "Continue" row with one card for streams and one for anime.
- On start, the app opens what was paused last on any device, paused at that place, and Back leads to the start screen. On a metered network without a local copy it shows only the card, so opening the app never uses mobile data for video. A setting offers "last item on this device" and "start screen".
- File lists show progress and a watched mark, with "Mark watched" and "Mark unwatched" in the file menu.

## Part 3: smaller copies for downloads

A 6-hour stream is about 17 GB, and the default phone budget is 20 GB.

- The download button offers "Original" and "Smaller copy" for streams. Smaller is the default for streams, and the choice is remembered.
- The server makes an HEVC copy with the Intel graphics chip, at 1080p and the original frame rate, with the audio copied. The first task is a measurement on three real recordings: speed, size, and playback of a sample on the phone's hardware decoder. Aim for about 6 GB for 6 hours. If text in games becomes unreadable at that size, take more.
- Position 0 and the duration must match the original within 0.5 s, because resume and chat use the same time line. The job checks this and that the copy decodes without errors before offering it.
- Jobs are kept in a `job` table and survive a restart. One runs at a time with idle disk priority, so recording is never disturbed. The downloads screen shows waiting, preparing with progress, and failed with a reason.
- Copies are on the system drive in the data folder, never on the media disk. The limit is 60 GB, and no job starts with less than 100 GB free there. A copy is deleted 24 hours after the phone reports it complete, or after 7 days.
- Originals are only read.
- The container needs access to the graphics device. That change to the compose file belongs to this part.

## Part 4: thumbnails and loudness

- One pass over a file produces both the preview images and the loudness value, so a 17 GB recording is read from the media disk once. Sizes and intervals are in ARCHITECTURE.md, section 8. Measure one pass against separate seeks per image on a real 17 GB `.ts` before choosing.
- It runs when an item is first opened or downloaded, through the job queue from part 3. Playback never waits for it.
- Images are capped at 10 GB, and the longest unused go first. Downloads include them, so previews work offline.
- The app applies a fixed gain towards −16 LUFS with a limiter. "Night mode" is a setting, off by default.

## Checks

- Server and client checks pass in CI. New logic has tests: the gesture rules, track choice, skip buttons, merging of changes in any order, reset against late ranges, migration from version 1 with existing data.
- Tests use generated media, never the real library.
- The server update keeps existing logins and its automatic backup.

## Done when

On the real phone, with a nightly build:
- Double-tap and scrubbing in a long `.ts` and a 1080p60 AV1 archive show a new picture within about half a second in most cases.
- An anime episode with dual audio starts with the right tracks and remembers a changed one.
- A video paused on one device continues on another at the same place, including after watching offline in airplane mode.
- A 6-hour stream is downloaded as a smaller copy over Wi-Fi and plays offline with previews.
- Picture-in-picture works.

## Later

- WebSocket updates. Fetching on start and return is enough for one person. Revisit with the desktop player.
- Lock-screen and headset controls (media session). Revisit after the user has used picture-in-picture.
- Benchmark of HEVC 10-bit anime on the phone. The November run covered only streams.
