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
| 4. Previews and loudness | Seek-bar previews, even volume | 1, 3 (uses its job table) |

Each part is one pull request with an independent review, and ends in a nightly build. Parts 1 and 2a can be built at once: 1 changes only `apps/client`, 2a only `server` and `contracts`.

## Part 1: player

**Seeking.** The benchmark on the real phone (ARCHITECTURE.md, section 3) fixes these choices:
- Double-tap and the end of a scrub use a new `SeekMode.responsive`. `MpvEngine` turns it into a keyframe seek for `.ts` files and for AV1 decoded in software at 1080p or above, and into an exact seek otherwise. In most of the first group an exact seek takes 1.5 s to 7 s and a keyframe seek 0.3 s to 0.8 s. Everything else stays exact. Anime can have keyframe gaps of 10 s, so a keyframe seek could miss a 10 s jump completely, and smaller AV1 files seek exactly in under 1 s.
- Repeated double-taps seek to an absolute target: the position at the first tap plus the total. Relative keyframe seeks would drift.
- While the finger moves, only the newest position is sought. A new seek is not sent while one is running.
- On Android, a back step in a `.ts` first tries `hr-seek-demuxer-offset` 0 and compares the engine's position before and after. If the frame did not move back, it repeats with 3. The end of mpv's `seeking` state is not enough to tell, because a stuck step also ends it. On the phone 0 was usually faster and more exact, but on Windows it got stuck at keyframes, so Windows keeps 3. The benchmark's override still wins.

**Controls.**
- One tap shows or hides the controls. They hide after 4 s of playback.
- Double-tap on the left or right third seeks 10 s. Further taps add up, and the total is shown.
- Holding plays at 2× until release, then returns to the earlier speed.
- The double-tap distance and the hold speed are settings.
- Only play/pause sits in the centre. There are no previous or next buttons beside it. Frame-step buttons appear in the bottom row while paused.
- Pinch zooms only after the distance between the fingers has changed by 15%, so a clumsy tap does nothing. Two fingers move the picture. Zoom returns to normal below 1.1×.
- The ⋮ menu holds speed, crop to fill, audio, subtitles and lock rotation.
- No swipes for brightness or volume.
- The app follows rotation. A fullscreen button turns the screen to landscape. The system bars hide only in landscape.
- Mouse and keyboard behaviour on Windows does not change.

**Tracks.** `PlayerEngine` gains track selection. A pure function, `chooseTracks`, picks the tracks and is tested with track lists copied from real files (language, title and the default and forced marks, which `MediaTrack` gains):
- Audio: English, never commentary. Otherwise Japanese, otherwise the file's default.
- Subtitles: English "Signs & Songs". If the file has no English audio, full English subtitles instead, because signs alone would leave the dialogue untranslated. PLAN.md does not cover this case.
- "Switch audio language" toggles English and Japanese and applies the remembered subtitle choice for that language, or the default above if there is none.
- A choice is remembered as a description, never as a track number: the audio language, and for each audio language the subtitle language and kind (`full`, `signs`, `commentary` or `off`). Until 2b, it is remembered only while the app runs.

**Chapters** come from the engine, so they also work offline. They are drawn on the seek bar. "Skip opening" and "Skip ending" buttons follow the chapter rules in ARCHITECTURE.md, section 6.

**Phone behaviour.**
- System picture-in-picture starts when the user leaves the app while a video plays, and from a button. It has play/pause and 10 s seek actions. Without picture-in-picture, leaving the app pauses.
- Playback pauses for calls and when headphones are unplugged. The screen stays on only while playing.
- Before streaming over a metered network without a local copy, the app asks. "Always allow" is a setting. The check uses the same Android network test as downloads. If the phone moves from Wi-Fi to a metered network while streaming, playback pauses, the app stops reading from the server and asks again.

## Part 2: resume, watched ranges and track memory

**Items.** State belongs to an item, not a file, because archiving replaces a `.ts` with an `.mkv` and state must survive that. Until M2 an item is one file name without its video extension in one folder. Migration 2 adds `item`, links `media_file` to it and fills it for existing rows. Before relying on this, compare the names of existing `.mkv` archives with their original names and report any difference.

**Data.**
- `item` has its own ID. Folder and name are only how a file finds its item, so M2 can turn several items into one broadcast without changing IDs.
- `item_state` keeps three separate times: for the position, for a watched mark set by hand, and for the last reset. With one shared time, marking an old file as watched would move its position and put it in "Continue".
- `watch_range` marks each range as played or skimmed. Played wins where they overlap.
- `track_pref` belongs to a folder until series exist, in the form described in part 1.
- File lists gain `itemId`. If an item has several files, the server offers one that exists now and prefers the `.mkv`.

**One endpoint, `POST /api/sync`.** The request has the last change number the device saw, the device's clock at sending, and its own changes. The answer has every item and preference changed since then, in pages.
- **Whole items.** Each changed item gets a new, unique change number and is sent complete: state, joined ranges, and what a device needs to show and open it without having seen its folder (name, folder, library kind, file ID, size, duration). The device replaces its copy and applies its unsent changes on top.
- **Clocks.** The server converts each change to its own time by how old the change was when sent: time of change + (server clock − device clock at sending), never later than now. This works for clocks that are fast or slow, and for repeated requests.
- **Position, watched mark and preferences:** the newest change wins. Equal times are decided by device ID.
- **Ranges** are joined. A joined range keeps the later time, so a late reset can leave too much marked as watched but never removes newer watching.
- **"Mark unwatched"** sets the reset time and drops ranges and marks up to it. Without this, a device that was offline would bring old ranges back. The position stays.
- **Unknown items** are accepted and ignored one by one. A deleted file must never block a device's other changes.
- The size limit is 1 MB, checked after sign-in.

**Watched.** The server decides with the rules in ARCHITECTURE.md, section 8, so all devices agree. The app sends the duration with the position, because the server may not have read the file yet. For streams the first 15 minutes and the last 5 are ignored; both are server settings. A mark set by hand wins until it is reset. Playback speed has no effect.

**In the app (2b).**
- A small SQLite database holds state and unsent changes. It is written every 5 s, and on pause, seek and leaving the app.
- Played ranges come from real playback only. A forward jump of up to 45 s marks the part between as skimmed. Backward jumps and scrubbing mark nothing.
- Changes are sent on pause, after a seek settles, on leaving the app and every 30 s while playing. The app fetches on start and when it returns to the front. All of this works for downloaded files without a connection. Downloads store the `itemId`, so a downloaded `.ts` keeps its state after the server replaces the file.
- The start screen gets a "Continue" row with one card for streams and one for anime. It is drawn from the local database first, so the app also starts without a connection, with Continue and Downloads usable.
- On start, the app opens what was paused last on any device, paused at that place, and Back leads to the start screen. It waits up to 2 s for the first sync, or it would open what was newest yesterday. On a metered network without a local copy it shows only the card, so opening the app never uses mobile data for video. A setting offers "last item on this device" and "start screen".
- The seek bar draws watched parts brighter. File lists show progress and a watched mark, with "Mark watched" and "Mark unwatched" in the file menu.

## Part 3: smaller copies for downloads

Recent recordings have about 8.4 Mbit/s, so a 6-hour stream is about 23 GB. The default phone budget is 20 GB.

- For streams, the download button offers "Original" and "Smaller copy". Smaller is the default, and the choice is remembered, also for automatic downloads. Only H.264 files are offered as smaller copies: the others in the library are AV1 or HEVC and small already. The format comes from the content, because some `.ts` files are really MP4.
- The server makes an HEVC copy with the Intel graphics chip at a fixed quality and copies the sound. Size and frame rate stay as they are. For 6 hours this gives 4 to 7 GB and takes about 3 hours. The measurements are in ARCHITECTURE.md, section 8.
- Resume and chat use the same time line as the original. ffmpeg must be told to keep breaks in the time stamps (`-copyts -start_at_zero`); by default it silently removes them. About 2% of the recordings have large ones. Time stamps that jump back cannot be kept in Matroska, so such a copy is refused. No recording with them was found.
- A finished copy is checked: ffmpeg's exit code, the number of pictures, and the first and last picture, which must be within 0.5 s of the original. Both are measured from the start of the file, because `.ts` files start at an arbitrary time. A full decode would take another half hour for 6 hours and is not done. If a copy cannot be made, the app says so and offers the original. It never switches to the original by itself, because that is much larger.
- Jobs are kept in a `job` table and survive a restart. An interrupted copy starts over. One copy is made at a time inside the existing server process, at the lowest CPU priority. Reading is not slowed down: encoding did not make other reads from the media disk slower.
- The download queue on the phone has a "preparing" state. A periodic background job asks the server every 15 minutes, the shortest interval that Android allows, and starts the transfer when the copy is ready. Until then the budget counts an estimate, 30% of the original. The phone reports a finished transfer to the server.
- Copies are on the system drive in the data folder, never on the media disk. The defaults are a limit of 60 GB and no new job with less than 100 GB free there. A copy is deleted 24 hours after the phone reports it complete, or after 7 days. All of these are server settings.
- Originals are only read.
- The server image contains ffmpeg with the Intel driver, and the container needs access to the graphics device. Without it the server works as before and offers no copies.
- Known limit: the phone's check for finished copies can wait while its main download job is pending, for example during Android's delay after dropped connections.
- Known limit: if the media disk is not mounted when the server looks for work, all queued copies fail and must be retried by hand.

## Part 4: previews and loudness

**Measured** on a real recording of 6.8 hours and 25.6 GB (`.ts`, H.264 1080p60), at the lowest CPU and disk priority, on the busy server. The media disk reads about 150 MB/s.

| Way | Time | CPU time | Read from the media disk |
|---|---|---|---|
| One pass, images and loudness | 6:40 min | 6:20 min | the whole file once |
| A seek for each of the 2,430 images, estimated from 40 | about 12.5 min | about 7.5 min | a few MB per image |
| The loudness alone | | about 1:10 min | the whole file, because sound and picture are mixed |

- One pass over the file makes everything. Seeks would take longer and save nothing, because the loudness needs the whole file anyway. The pass is limited by decoding, not by the disk. During it, reading 1 MB at a random place of another recording took 96 ms instead of 73 ms in the median, and 146 ms instead of 143 ms at the 95th percentile. With heavier other work on the server a pass took 10 minutes. A 24-minute episode takes about 20 seconds.
- It runs when a file is first opened or downloaded, one file at a time, the one asked for last first. It uses the `job` table from part 3 but has its own place beside the copies, so previews do not wait for a long copy. Playback never waits for it. Files changed in the last 5 minutes wait until they are finished. A file that fails is tried again after a week or when it has changed.
- Image n covers the time from n intervals after the start, on the time line of the app and of smaller copies. During a break in the time stamps the picture before it stays.
- Images are capped at 10 GB, and the longest unused go first. Downloads store them and the loudness beside the video, count them in the budget and delete them with it, so both work offline. Downloads of earlier versions get theirs the next time the app starts on an allowed network, if the server still has the file.
- The app loads single sheets, and only the one under the finger. Streaming on mobile data needs the same consent as the video. Beside a saved video without images, they are loaded only on unmetered networks or with "Always allow".
- The app applies a fixed gain towards −16 LUFS with a limiter, at most 15 dB up and 20 dB down. "Night mode" is a setting, off by default. If the loudness becomes known only while a video already plays, it counts from the next opening, so the volume never changes within a video.
- On Android the gain, the limiter and night mode are Android's own `DynamicsProcessing` effect, because media_kit's libmpv has no such filters there. Where it does not work, for example before Android 9, loud videos are only made quieter.
- Of recordings and AV1, only keyframes are decoded. Other H.264 and HEVC often has open groups of pictures; from the keyframes alone ffmpeg brought 18 of 89 out of order in one episode. There only B-pictures are skipped. On 14 random episodes the rest was in order and exactly like after full decoding.
- Known limit: an image shows the last decoded picture before the middle of its interval. In anime such pictures can be up to 16 s apart, so the image can be that old.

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

- Using the home network address directly. Downloads at home already work through the public address. Do this if they turn out slow there.
- WebSocket updates. Fetching on start and return is enough for one person. Revisit with the desktop player.
- Lock-screen and headset controls (media session). Revisit after the user has used picture-in-picture.
- Benchmark of HEVC 10-bit anime on the phone. The November run covered only streams.
- The cause of inexact back steps on the phone. Revisit if stepping still fails after part 1.
- Making smaller copies in parts of about 10 minutes, so that an interrupted job loses little. Do this if restarts of the server turn out to waste much work. The parts hold only the picture, and the sound of the original is added when they are joined. Two traps: with only the picture mapped, `-start_at_zero` counts from the first picture and loses its offset to the sound (up to 0.1 s), and `-ss` and `-t` must come before `-i`, because after it they count from zero with `-copyts`.
