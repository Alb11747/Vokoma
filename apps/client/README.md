# Vokoma client

The Flutter app for Windows, Android and web (iOS and macOS later). M0 scope:
log in, browse the server's media folders, play a file with the M0 hotkeys. See
[docs/milestones/M0.md](../../docs/milestones/M0.md).

## Toolchain

Flutter **3.47.9** (stable), pinned in `pubspec.yaml` (`environment.flutter`);
CI reads it from there. Android builds need JDK 17 and the Android SDK
(platform 36; Gradle downloads the rest on first build).

## Commands

Run from `apps/client/`:

```sh
flutter pub get --enforce-lockfile
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
flutter build apk --release     # Local/PR builds are debug-signed; never distribute
flutter build windows --release # Windows (needs Windows and Visual Studio)
bash ../../tools/release/build-web.sh  # Linux, with curl, sha256sum, Node and npm
flutter test --platform chrome test/web_watch_chrome.dart
flutter test --platform chrome test/player_controller_test.dart test/watch_state_test.dart test/watch_tracker_test.dart test/web_app_test.dart test/web_library_test.dart
```

`test/mpv_core_test.dart` runs `MpvEngine` with a real libmpv (`apt install libmpv2`, or its path in `LIBMPV_LIBRARY_PATH`). It is skipped on Windows, and on a Linux machine without libmpv. CI always runs it.

CI (`.github/workflows/client.yml`) runs the same checks on pull requests and
uploads only the two native builds as workflow artifacts. The APK is signed with the Android
debug key; do not distribute it. Release builds use the existing CI keystore secrets.

## Web build

`lib/main.dart` selects `main_native.dart` on Windows and Android and `main_web.dart` in a browser. The web workflow checks the release build, storage and playback in Chrome. The build script uses local Flutter resources and verifies SQLite WASM against a pinned SHA-256 before staging it in both the build and test directories. Update that pin with the locked sqlite3 version.

**Japanese text.** Wrap user-supplied titles, names and chat in `mediaText` or `mediaRichText`. On web it loads the local Noto Sans JP Regular subset once, when a label needs it. CanvasKit uses the normal UI font first. Keep the subset out of the startup font manifest and keep Flutter's lookup for other missing glyphs on this origin in `web/flutter_bootstrap.js`. A glyph outside the bundled fonts can still appear as a box.

The subset covers kana, Japanese punctuation, full-width ASCII, half-width kana, JIS X 0208 kanji and all Jōyō kanji. Rare names, historic forms, emoji and other languages have no guaranteed coverage. Run `uv run tools/release/japanese.py` from the repository root to rebuild the WOFF2 and its [SIL Open Font License notice](web/assets/japanese/NOTICES) from the pinned source. The subtitle engines have their own fonts.

- Import `engine/web_engine.dart` only in browser code. Pass `WebEngine()` to `PlayerController` and mount one bounded `engine.buildView()` per engine. Use `BoxFit.cover` for crop. Subscribe to `errorStream` and `failedStream` before opening a file. Dispose the engine on exit.
- `api/web_api.dart` binds sync and logout to the first device ID returned by the session endpoint. Both requests include `X-Vokoma-Device`. The server must reject a different device with HTTP 401. The HttpOnly cookie remains the only credential. A 401 ends the tab's sync and returns to sign-in once.

### Checking unmuted startup

In a fresh browser profile with default autoplay restrictions, use generated clips with audible sound, one direct MP4 without conversion and one TS. Delay the initial history sync long enough to press Play once before the resume lookup returns. Verify that playback starts at the saved position with sound, or that a browser refusal leaves a visible Play button and a clear prompt and the next click starts sound. Repeat with a second press before sync returns and with Back just before it returns. Neither case should produce sound. Muted tests cannot verify browser activation.

### Browser watch history

Serve the sqlite3.dart **3.9.4** release's `sqlite3.wasm` at `/sqlite3.wasm` with type `application/wasm`. Use the matching pinned build for the client and Chrome fixtures. With the file staged at `test/sqlite3.wasm`, run `flutter test --platform chrome test/web_watch_chrome.dart`. The fixture uses generated device IDs and an HTTP test client.

`SyncedWebWatch` reuses the native SQL, outbox, paged sync and watch recorder. Native setup keeps the connection cache and WAL. In a secure browser context an exclusive Web Lock protects one IndexedDB snapshot per origin and device through the final flush. Another tab or unavailable storage leaves playback available with a warning and Retry history. Storage startup waits up to five seconds. Opening a video waits up to two seconds for initial sync, then uses the local item position.

SQLite works on a separate memory copy. Each serialized flush compares it with the IndexedDB copy and stages only changed blocks. This costs an extra copy in memory and a scan per flush. It prevents edits during a failed transaction from reaching the package's automatic queue drain. A failed flush stops recording and sync. Retry history opens the last committed database again. Hiding the page requests another save and flush. Sudden tab closure, storage eviction or quota exhaustion can lose changes. Sign-out waits up to three seconds for history before requesting logout. Unsent edits remain in that device's database after expiration. A new device ID gets its own database and cannot replay those edits. The browser does not download media for offline use.

### Library

The start screen offers the last unfinished recording and the last unfinished anime, movie or episode from any device, as in the native app. `itemsToContinue` is in `sync/watch_state.dart`, away from the native screens, so the browser build can use it. Rows show where a file opens (`resumeAt`), which a mark set by hand does not change. Row text leaves out what the folder already says. Files that would look the same, and the Continue cards, keep the release name and file type.

### Signing in

`web/login.html` uses the packaged local SimpleWebAuthn helper. Open the plain sign-in page, choose Set up a passkey and enter the separate one-use code. Confirm the new passkey before returning to the player. For later visits, choose Sign in with a passkey. The browser sends its HttpOnly session cookie automatically. No password or session token passes through Flutter. See the [server guide](../../server/README.md#browser-access) for proxy and enrollment requirements. The browser database stays bound to its original device. Confirmed history comes back from sync after a new login. Pending changes from another device are never replayed.

Before signing in or confirming a new key, choose whether to continue or return to the player to sync the active session first. If another tab owns history, sync there. To resume confirmation, reopen setup and choose Continue confirmation. An expired session can no longer upload edits. Sign-out tries to save and sync first and offers to stay signed in if that fails or edits remain, including edits awaiting file identification.

Only a per-device status flag in local storage tells the sign-in page that changes are pending or storage was unreliable. The page never opens a history database. Missing flags, older versions and inaccessible storage cannot establish that earlier sessions synced, so the page still warns and asks before continuing.

### Browser playback

Pass the same-origin `/api/files/{fileId}/content` URI to `open` without headers, user information, query or fragment. The server must authorize range requests with its HttpOnly cookie. The browser sends same-origin cookies even with the media element's anonymous CORS setting. The runner allows same-origin media and local blob URLs for MediaSource. No loopback proxy is involved.

`open` settles when the first frame is available, loading fails, the source changes or the engine closes. Initial failure reports the original URI and a message. A later failure reports only a message. `failure` in `engine/browser_engine.dart` tells a format problem from a broken transfer and a timeout. A blocked autoplay request leaves playback available through a Play gesture. For resume, use `play: false` and supply `start`.

Pass the original `fileName` too. For .ts, .mts and .m2ts recordings WebEngine checks the container first. An MP4 under a .ts name plays directly. Actual transport streams use the [server remux protocol](../../server/README.md#browser-playback-of-transport-streams). Other files stay on direct playback. The browser needs MediaSource with the advertised H.264 and AAC codecs. Unsupported recordings offer the native app. A changed revision stops playback. Retry probes the new revision and starts from the last confirmed position.

The player keeps both tracks on their source timeline and presents time relative to the first picture. It requests one wire part of at most 2 MiB at a time because a browser can drain an unread Fetch response. It requires bounded transfer support before starting a remux and stops after 64 MiB without playable progress. A high-bitrate recording with a long keyframe lead can hit that bound before the requested frame. It pauses fetch around 25 seconds ahead and trims back to about 15 seconds behind when more than 30 seconds accumulate. Actual byte use depends on bitrate, browser queues and keyframe spacing. Unbuffered seeks replace the stream. Only confirmed landings update history. Picture gaps signaled by the server are excluded from watch ranges, including when the browser reports continuous buffering. Gaps outside the responses fetched so far are unknown.

When the server offers it, the player asks for details of `.mkv`, `.mp4` and `.m4v` files before opening them, chooses the audio track as the native player does, and passes both to `open`. The engine then takes one of two routes. A file with one audio track that browsers play goes directly to the element. With several tracks, or one that browsers do not play, the engine uses the [server's copy](../../server/README.md#browser-playback-of-mkv-and-mp4-files) with the chosen track. If the first route shows no picture for a reason of format, it tries the other one once, unless direct playback could be silent. After the first picture the route never changes, except from copied to converted audio at a hole in the sound.

Limits of this:

- In Chrome, HEVC files always open directly, so they can play silently or with the wrong audio track. Copying HEVC waits until the gate below has passed in a Chrome that decodes it.
- Firefox gets a copy of every HEVC file, also with one audio track, because it can keep an old picture after a seek in a file that it opened itself.
- Sound may end before the picture in a copied track. Firefox then gets converted sound for the rest, because it stops where the sound ends at any speed but 1. It also does that in files that it opens itself.
- Chrome cannot start at some keyframes of H.264 files (see the server README).
- A file of 40 Mbit/s with 10 seconds between keyframes is too large to copy.

`tracks` lists every audio track of such a file. One is selected only if it is certain which one plays. `fileTimeOffset` leads from the clock of the element to the file's own timestamps.

#### Styled subtitles

When the server offers it, the player draws the ASS tracks of MKV files with the fonts in the file. [`tools/release/subtitles`](../../tools/release/subtitles/README.md) has the renderer, `engine/web_subtitles.dart` loads it and `features/web/web_subtitle_choice.dart` decides what is shown.

- The question for the tracks is part of the one for conversion, or comes after the first picture. The files are asked for only after the first picture and if a track is to be shown, because the server may have to read the whole video for them.
- The track is the one that the native app would choose with the same audio. If that track is not ASS, only one of the same kind and language takes its place. Otherwise nothing is shown, with a message.
- If the browser plays a file with several audio tracks itself, nobody knows which one it plays. Then the choice follows the language that they share, or is full English, and nothing that the user picks is stored.
- One renderer serves the file until another one is opened, over every video element that shows it. Lines of an earlier element are never shown on a new one.
- The renderer may take 15 s to start and 5 s to draw. After that it is ended, the video goes on and the menu offers "Try again". The player asks again by itself only if the server is busy (503), every 15 s and four times. Any other new request would make the server read the whole file again.
- A line follows the time of the picture that the browser reports, or the clock of the element while a picture stays for long or the browser reports none. Firefox 152 reports pictures too far ahead after the page was busy, so those times are not used.
- At most 1080 lines are drawn, one thread draws, and Chrome and Firefox are the only browsers whose clock is known. In others, a file that does not start at zero shows no subtitles.

The browser gate plays generated files in the finished website, in Chrome or Firefox. It compares the lines with the frame number in the picture, and goes through choices, sizes and failures. It needs `puppeteer-core` in a folder of its own. The first command stays open. Cases are named in `test/subtitles_gate.mjs`. `unknown` needs `CONVERSION=0` and `absent` needs `SUBTITLES=0`.

```sh
bash tools/release/build-web.sh
npm install --prefix /tmp/driver puppeteer-core@26.3.0
cd server
SUBTITLES=1 FIXTURES=both.mkv,japanese.mkv,held.mkv pnpm exec tsx test/conversion-browser.ts ../apps/client/build/web /tmp/vokoma-subtitles 8099
# In another terminal, from the repository root. PROGRAM is the path of the browser.
DRIVER=/tmp/driver OUT=/tmp/subtitles BROWSER=firefox PROGRAM=/path/to/firefox node apps/client/test/subtitles_gate.mjs timing paused held
```

After the case `reference`, `pnpm exec tsx test/subtitle-reference.ts /tmp/vokoma-subtitles /tmp/subtitles/firefox` compares what was drawn with the libass of FFmpeg, and writes both beside each other.

#### Limits

There is no picture transcoding and no choice of the audio track. Chapters, audio filters and demuxer settings are unavailable. All seek modes use the browser's time seek. A step pauses and seeks by 1/30 second in either direction, so it can repeat or skip a frame.

The Chrome suite runs explicitly because it imports browser bindings. Generate its two fixtures from `apps/client` in a clean checkout with FFmpeg and libvpx. Flutter's test server serves them from `test/`.

```sh
ffmpeg -nostdin -f lavfi -i testsrc2=size=160x90:rate=30 -t 2 -c:v libvpx -g 10 test/engine_fixture.webm
printf 'invalid video' > test/engine_invalid.webm
flutter test --platform chrome test/web_engine_chrome.dart
```

When a remux connection breaks, playback can continue on the existing element until roughly five seconds remain. A paused picture defers recovery until playback resumes. The client retries the same part, discarding any incomplete body before parsing it. If the producer stops or the server expires the transfer, the client uses the same retry budget to restart with overlapping data against the pinned revision, retaining the original clock, codec, duration and watch recorder. The initial remux GET and interrupted transfers share a limit of seven retries within 30 seconds of active recovery. Backoff grows from 250 ms to 10 seconds for transient failures including HTTP 429 and 502. Ten seconds of new buffered timeline beyond the break replenishes the budget. Authentication and revision failures require explicit action. The original first-picture timeout still applies.

For direct content the browser manages the range requests. The media element exposes general network and format errors, without the HTTP status or Retry-After header. The existing availability check can only describe its own later request. Direct playback adds no rate-limit probes or automatic retries.

The offline remux gate uses the synthetic 102-second recording from the server test. Run the server test from the repository root. It exports four clips with continuous audio from one revision before moving the file, then generates a direct-play MP4 with the original .ts name and a separate recording with a gap in both tracks. Each recording retains its own revision. The Chrome fixture stretches one video sample in the interrupted prefix to exercise a media clock that runs into missing picture time. The paired-gap prefix is unmodified. Choose a new output directory outside Git. Only the six playback headers are saved. The harness rejects mixed revisions and extra headers.

```sh
export WIRE="$(mktemp -d)/wire"
(cd server && VOKOMA_REMUX_FIXTURES="$WIRE" pnpm exec tsx --test test/remux.test.ts)
```

Build the standalone test target in a disposable checkout. Run the browser phase separately with Playwright, a codec-capable Chrome and the generated WebM and pinned SQLite WASM in the test directory. The harness confines requests to fixtures, including a temporary loopback HTTP server for mid-body socket resets and clean early EOF. Allow for a real 70-second pause. It exercises the real engine, controller, recorder and SQL store with an offline sync client.

```sh
cd apps/client
flutter build web --no-web-resources-cdn --no-wasm-dry-run --target test/remux_chrome.dart
cd test
CHROME=/path/to/chrome node remux.cjs
```

## Layout

```
lib/api/          Server API client, token storage, and the loopback media proxy
lib/engine/       PlayerEngine, MpvEngine (the only code that touches mpv/media_kit) and WebEngine
lib/sync/         Watch state: the local database, merging, and the exchange with the server
lib/features/     login, browser (with the start screen), bookmarks (of all videos), downloads, benchmark, player (touch interface in player/touch), web (library and player in a browser)
lib/platform/     Calls into the native runners (window modes on Windows, PlayerHost.kt on Android) and the browser page
windows/          Runner; libmpv.cmake pins the bundled libmpv
test/             Unit tests, with a fake server in test/fake_server.dart
```

## How things work

**Tokens.** The access token is kept in memory only. The refresh token and
device id are stored with flutter_secure_storage: on Windows a DPAPI-encrypted
file whose key is held in Credential Manager, on Android values encrypted with
a key in the Android Keystore. Refresh happens a minute before expiry and after
any 401, one refresh at a time, because the refresh token rotates. A 401 on
refresh signs the device out.

**Streaming with expiring tokens.** mpv reads its `http-header-fields` once when
it opens a file and reuses those headers for every later range request, so a
real access token in that header would start failing 15 minutes into playback.
Instead the player opens `http://127.0.0.1:<port>/files/<fileId>` on a loopback
proxy inside the app (`lib/api/media_proxy.dart`) and sends a random per-run
secret in its `Authorization` header, through mpv's header option. The proxy
checks the secret, adds the current access token (refreshing on 401) and
streams the server's response back with backpressure. Tokens never reach mpv or
any URL.

**Calls into mpv.** `MpvEngine` reads, sets and observes mpv's properties only through `MpvClient`, never with media_kit's `setProperty`, `getProperty` or `observeProperty`. Those run on the thread of the user interface and wait until mpv is done. Changing the subtitles of a paused stream then froze the app until their data had arrived, because the libmpv for Android retries without a pause until it has them. That wait still exists, in mpv's own thread: until it is over, mpv does nothing else, but the app stays usable. Closing the media proxy ends it, so the player does that first when the user leaves.

The position and the events of a seek come from this one client, because only on one handle is their order known. mpv names the target as the position at once, long before the frame there is shown, so a seek is over at mpv's `PLAYBACK_RESTART` and not when the position has moved. Seeks and frame steps run one after the other (`_inTurn`), so every event belongs to the only one that is running. A seek that shows no sign may have been skipped, or mpv has not come to it yet; `runUntilFrameShown` says how the engine finds out.

**Frame stepping.** `,` uses mpv's seek-based `frame-back-step`, which is exact.
Each key press steps once; while the key is held, a repeat is taken only when
the previous step has shown its frame, so releasing the key stops at once.

**MPEG-TS seeks.** FFmpeg's TS demuxer seeks to the first keyframe after the
target, so exact seeks landed up to one keyframe interval (2 s on Twitch
recordings) late. `.ts` files get `hr-seek-demuxer-offset=3`, which makes exact
seeks and back steps land on the right frame; see `hrSeekDemuxerOffsetFor` in
`lib/engine/mpv_engine.dart` for the measurements. On Android a back step first tries offset 0, which was faster and more exact on the phone, and repeats with 3 if the position did not move back.

**Direct seeks.** FFmpeg finds a time in a `.ts` file with up to 30 small reads, one after the other. With 0.5 to 1 s for each, reopening a recording took 24 s. On Windows, for `.ts` files from the server, a seek outside mpv's cache therefore jumps to the estimated place in the file, corrects that up to twice, waits until the target is in the cache and only then seeks exactly (`_seekDirectly` in the engine, `DirectSeek` for the estimate). mpv is paused during these steps, and position, playback state and the end of the seek are reported only for the whole. If a step does not work out, an ordinary seek follows. `MediaProxy` keeps the beginning and the last 256 KiB of the file, because both are read to open it, and loads them at the same time. It uses them only while the server's strong ETag, the size and the ranges match. Android keeps the ordinary seeks until this was measured on the phone. A pull request that changes the engine runs `windows-candidate.yml`, which plays a generated recording with slow requests on an unsigned Windows build and lists every request.

**Touch seeks.** `SeekMode.responsive` is a keyframe seek in `.ts` files and in AV1 decoded in software at 1080p, and exact otherwise (`responsiveSeekMode` in the engine says why). `PlayerController.touchSeek`, also used for the arrow keys, sends one seek at a time and keeps only the newest target while one runs. Playback rests while the finger is on the seek bar.

**Touch gestures.** `TouchGestures` works on raw pointer events, because Flutter's recognizers delay a tap until a double-tap is ruled out. The first tap shows the controls at once, and a second one takes that back and seeks.

**Opening and tracks.** A file opens paused, `chooseTracks` picks its tracks, then it plays, so nothing is heard from the wrong track. This applies on Windows too. Choices are remembered per folder and synced (see below).

**Recorded chat.** On Android, stream recordings use the same network permission as previews. Chat appears below the video in portrait and starts hidden in landscape. The button remembers each choice separately. The heatmap uses five-second counts even with the panel closed. While the panel follows playback it requests one minute at a time, keeps two minutes and updates at most four times per second during playback. Scrolling up freezes the list and stops prefetch until “Back to now” or a seek. Images use the authenticated server route. There is no offline chat.

**Multipart recordings.** A verified broadcast uses one timeline for the life of the player. Positions, bookmarks and watched intervals stay local to each recording in storage. Continue and startup share a bounded lookup for the two newest candidate recordings and the last one played here. Older candidates and unavailable lookups retain single-file behavior. Opening a file explicitly from Downloads always stays local.

Embedded chapters, chat activity and preview images cover the active recording only. Opening every recording to get chapters or requesting every chat status could start unnecessary work. After part transitions have been verified on devices, revisit caching chapters and heatmaps as parts are visited and fetching a preview only for the hovered part, subject to the same download and network checks.

**Stream chapters.** For a single stream recording, `Previews` also asks the server for the category changes of the broadcast. They take the place of the file's own chapters on the seek bar and for the section keys, never for the skip buttons. A failed request is repeated while the video is open. A download keeps the chapters that were known when its previews were ready. A broadcast of several recordings and the web player have none yet.

**Bookmarks.** `PlayerBookmarks` holds the bookmarks of the open video and follows `WatchStore`. `B` or Add takes the place at that moment and asks for a name and a subfolder; nothing is stored before Save. When the player has to close the editor because the network was lost or became metered, it opens it again with the same text once the video goes on. The panel lists only the open video. The small triangles below the seek bar are the same bookmarks.

`BookmarksScreen` lists the bookmarks of all videos, opened from the start screen: the folders Anime and Streams, then the user's subfolders. A bookmark whose video this device does not know yet is under "Unknown videos" until a sync brings it. Opening one goes through `playFile` like everything else, with the bookmark as the start instead of the place the user left. Bookmarks are changed only in the player.

**Preview images.** `Previews` asks the server for the images and the loudness when a file is opened, and every 20 s while the server is still making them. While the finger moves, it loads the sheet under it, one at a time, and keeps the last six. Until it is there, the last picture of this drag stays, dimmed, or an empty box is shown. Each drag also asks again if the server had no images yet. Whatever goes wrong, the seek bar shows only the time, as with an older server. A download brings the images along as `<video>.jpgs`, and the server's answer in its queue entry.

**Loudness.** `gainFor` turns the loudness of an audio track into a fixed gain. `PlayerController.selectAudio` sets it with the track; around the change the lower gain of both applies. The player waits up to half a second for the loudness before the first sound. What arrives later counts from the next opening, unless nothing was played yet. In `MpvEngine`, Windows uses mpv's `af` filters. The libmpv for Android has no limiter, so there `SoundEffect.kt` attaches Android's `DynamicsProcessing` to an audio session of its own, and mpv plays through `audiotrack` instead of `opensles` to join it. If the phone cannot do that (before Android 9), if the effect fails, or if mpv falls back to `opensles` by itself, playback goes on and the app only turns loud videos down with mpv's volume.

**Auto speed.** Streams only, off by default, turned on under ⋮ → Speed. The server sends the silence of each audio track with the previews, and the bursts of chat with the previews or the chat status. `AutoSpeed` turns both into a speed for each position: normal speed, and in silence of at least 3 s a rise of 0.5× per second of video up to the maximum in the settings, falling again so that it is normal where the silence ends or the time before a burst begins. `PlayerController` applies it from the engine's position updates; there is no timer or request for it. Choosing a speed by hand ends it for the open video. Holding a finger on the video wins until release. After a seek, a change of the track or another file it starts again from normal speed. Without the silence of the playing track, as with an older server or download, the speed stays with the user.

All times are inside the open file. For a broadcast of several files, use the engine's position in the active part, never the time of the whole broadcast. On a change of the part, call `PlayerController.setSpeedSignals` with what is known of the new part, or with nothing, and then `opened`.

**Series.** A file with `series` in the folder listing shows the title, season and episode or kind of special above its file name. The list keeps the server's order, and the player and downloads still use the file name. Files without it, as from an older server, show the file name as before.

In an anime folder, long-press or right-click a parsed file and choose **Edit display title**. Save or clear the title while connected to the server. Reload other devices’ folders to see it. Every current and future file in that parsed group and season shares the title across folders, including specials. Files with no detected season share one choice within the group, separate from season zero. The menu hides this action on older servers.

**Watch state.** `WatchStore` keeps two things in SQLite: the items as the server last sent them, and the changes the server does not have yet. Reading an item puts those changes on top (`applyChanges`), so the app shows the same with and without a connection. Every user of every server has a database file of their own. Signing in as somebody else shows and sends nothing of the last user, and unsent changes wait until their owner signs in again. In sessions from before this version the user name is unknown, so signing in again starts a new file; signing out sends everything first if it can.

`SyncClient` sends all changes and fetches all pages. A change made while a request runs has a new number in the database, so the answer does not remove it. The time of sending is read again for every attempt, also after a 401. A failed attempt is repeated while the app is open and something waits. An answer only changes the database: the player reads its start position once, when it opens a file.

`WatchRecorder` saves the position and what was seen every 5 s of playback, on pause, on every jump and when the app is left. While paused, a position that still moves is saved a second later and not when the app is left: by then another device may have gone on, and an old place would look new. It sends after a pause, one second after the last seek, on leaving and every 30 s of playback. Opening a video without playing or seeking saves nothing, or the app would make each video it opens by itself the last one played.

Until the engine reports a position of its own, the place the file was opened at counts as the position (`PlayerController.opened`). The engine says 0 until then, and on a slow connection that lasts.

`WatchTracker` decides what was seen. The player announces every jump, because the engine's positions around a seek are ambiguous. A part grows only while the position moves as fast as the elapsed time and the speed explain. Right after a jump the elapsed time explains nothing, until the jump is seen to have landed, or for 2 s. Each double-tap or key press is a jump of its own, so eight taps of 10 s are skimming, not one jump of 80 s. Scrubbing marks nothing.

Positions count from the start of the file as mpv reports it, which is 0 also for a `.ts` whose time stamps start elsewhere. A video left in its last 2%, at most a minute, starts from the beginning and is not offered in "Continue".

**Durations.** When the end of a `.ts` cannot be read on a bad connection, mpv reports a duration of seconds for a recording of hours. The app never sends one that is shorter than the known duration, or more than 5 s shorter than the position, and each time it streams a video it lets the server read the file, once per file. The server then uses its own value.

**Start of the app.** The start screen comes from the local database first. The app then opens the last video, paused, once the first sync has finished or 2 s have passed. It does so only if the video is saved on the device, or the network is unmetered and the server was not found unreachable, and if the user has touched nothing. It also waits until a pending update was installed or ruled out, because an open player would prevent the installation.

**Items of downloads.** A download stores its item and folder, and is found by its item after an archive replaced the file on the server. Downloads of versions without this get theirs when their folder is listed: at the start for folders with auto-download, otherwise when the user opens the folder. Until then their state is kept under the file's id and not sent.

**Lost connections.** The engine reports a broken connection in one of two ways. A stream that ends more than 10 s early is one. In the other, mpv says nothing: after a seek without a connection it stays at the target, "buffering", and hardly ever asks again, also when the network is back. `ConnectionWatch` notices that. When mpv cannot seek at all it goes on where it was, without an error; a seek that ends far from its target while the connection is broken therefore counts as a lost connection at the target. `ConnectionWatch` counts how long the player has waited without a byte from the media proxy and without moving: 3 s if there is no network or the last request failed, else 20 s. A slow connection still brings bytes, so it never counts as lost.

The player then says that there is no connection and closes the proxy. It opens the file again, at the place the user wanted and paused if it was paused, as soon as Android reports a network or the server answers. The second happens only once at the same place, so a file that always gets stuck there is not opened in a loop; "Try again" is always there. On mobile data the question comes first. A file that cannot be loaded or decoded is not a lost connection if the server answered: mpv reports it (`failedStream`), and the player says that it can't be played and does nothing by itself.

**Subtitles on Android.** libass finds no system fonts there, so subtitles without embedded fonts were invisible. The engine links the system's Roboto into a folder of its own for libass. Roboto has no Japanese characters, so Japanese text needs embedded fonts.

**Metered networks.** `PlayerHost.kt` reports the default network with the same test as Wi-Fi-only downloads (`allowed` in `DownloadQueue.kt`), so Ethernet also counts as metered. When streaming is not allowed, the player closes the media proxy, because a paused mpv keeps reading ahead, and opens the file again at the same place once it is allowed. On Android the read-ahead is 64 MB in memory. media_kit's default is a disk cache without a limit, which copied a whole 312 MB test file within about two minutes. Windows still uses that default.

**Global numpad shortcuts on Windows (provisional).** While a video is ready, including in the background and picture-in-picture, numpad 1/2/3 seek back, toggle playback and seek forward. Keys 4/5/6 slow down, toggle normal speed and speed up. They use the plain arrow jump and speed step. Dialogs, editing and recovery suspend new presses. Only seeks and speed steps repeat. Suspension preserves ownership until release. Closing the player removes the hook immediately, so Windows receives any later repeats or releases of keys still held.

The unelevated low-level hook matches nonextended physical scan codes with either NumLock state. It passes physical Alt codes through and accepts injected Alt combinations for PowerToys. Windows cannot distinguish a remapper that converts a physical Alt code into the same injected combination, or another injector producing the same events. Only shortcut numbers and their activation reach Flutter. No unrelated input is stored or logged.

Before settling the design, check both NumLock states with and without PowerToys on Windows, including Alt codes, held keys across dialogs and teardown, dedicated navigation keys, foreground and background playback and PiP. Check the remaining PLAN hypotheses with an elevated foreground app, a fullscreen raw-input game and a competing hotkey registration. Record misses and duplicates before drawing conclusions.

**Picture-in-picture on Windows.** The app's window is normal, fullscreen or picture-in-picture, never two at once. `AppWindow.setMode` asks for a mode, and `flutter_window.cpp` does the rest. It saves the normal window (place, styles, always-on-top) when leaving it and goes through it on every change. It also restores it when a change fails and when the player closes. If restoring itself fails, the window counts as still being in the old mode: the saved window and the exit button stay, it no longer returns to letting clicks through, and Esc or the button tries again. So leaving picture-in-picture always leads to the normal window, also if it was entered from fullscreen.

The small window is borderless and always on top, and clicks go to what is behind it. Its opacity is in the ⋮ menu. While Ctrl and the left Alt key are held it is solid: drag it anywhere, or resize it at its edges. The right Alt key does not count, because AltGr looks like Ctrl+Alt. The "Exit PiP" button always takes clicks, also while another app has the focus. With the keyboard, switch to Vokoma and press Esc.

A window that lets clicks through gets no input, so a timer asks Windows 20 times per second whether the two keys are down, only in this mode. This modifier check is independent of playback shortcuts. While an app that runs as administrator has the focus, Windows may not report the keys; the button still works. The Flutter view covers the whole window, so it is subclassed in this mode to pass the hit test on to the window, which Windows then moves and resizes itself.

**Emulator.** On an emulator without the needed OpenGL support mpv shows no picture (`eglCreateContext` errors in logcat), and opening a file again in the same player, as after a lost connection, always fails: mpv gives up a file that it loads with a video output that does not work. The first file escapes that only because media_kit sets the output after loading it. To test such flows there, pass `vo: 'null'` to `VideoControllerConfiguration` in a local build.

**libmpv.** On Windows, `windows/libmpv.cmake` downloads the official mpv
0.42.0 libmpv release (hash-checked) and installs it over media_kit's bundled
2023 build; CI checks the result. Pass `-DVOKOMA_PINNED_LIBMPV=OFF` to CMake to
use media_kit's library instead. Android still uses media_kit's library (an mpv
snapshot from October 2023 with FFmpeg 6.0).

## Engine benchmark

`lib/features/benchmark` repeats `tools/engine-bench/bench.lua` inside the app,
through `PlayerEngine` only: 20 forward and 20 seek-based back steps at 31 % and
62 % of the file, 10 far keyframe and 10 far exact seeks, and ±5 s seeks, with
the file paused and the video on screen. Each operation is timed from the
command to the engine's frame-shown completion, the one frame stepping uses
(`runUntilFrameShown` in `lib/engine/mpv_engine.dart`). An operation the engine releases by its own
timeout, or that takes over 30 s, is a timeout, not a sample; three in a row
end the series. Back steps are classified against the frame timestamps the
forward steps visited over the same range, so variable frame rate files are
judged correctly: exact, stuck, skipped, wrong direction or unverified. A
series whose positioning seek fails is recorded as not measured. `.ts`
files repeat the back steps with the demuxer seek offset overridden to 0
(benchmark only) to compare with the normal behavior, which on Android is 0
with a retry at 3 s. Results from before the phone player used 3 s only.

Start it with a long press or right click on a file (Run engine benchmark), or
from About / updates → Benchmark (Run on the standard set; the set is filled
from the current folder and kept in preferences, at most 6 evenly spaced files
per press so a large folder does not start a run of unknown length). One JSON
object per file is appended to `Vokoma/engine-benchmark.jsonl` in the app's
documents folder; the results screen shows it as a table and shares it
(Android) or copies the path and content (Windows). Upload to server sends the
file to `POST /api/diagnostics/benchmark`, for when a share target refuses a
file that large; nothing is uploaded otherwise.

## Hotkeys (Windows, M0)

Space play/pause · `←`/`→` 5 s, Shift 30 s, Ctrl 90 s, Alt 1 s · `,`/`.`
previous/next frame · `[`/`]` speed −/+0.1 (0.25×–4×) · `/` normal ↔ previous
speed · `F` fullscreen · `Shift+M`/`Ctrl+M` mute · `Esc` leaves fullscreen,
then the player. Number keys do nothing.

Moving the mouse over the video shows the controls, which hide after 4 s of playback together with the pointer. Clicks on the video do nothing. The time and preview image under the pointer are above the seek bar. Streams have their chat beside the video. A touch screen works as on Android.

## Touch (Android)

Tap shows or hides the controls, which hide after 4 s of playback. Double-tap on the left or right third seeks 10 s, and more taps add up. Holding plays at 2×. Pinching zooms after the fingers moved 15% apart or together, and two fingers move the zoomed picture. ⋮ holds speed, crop to fill, audio, subtitles and lock rotation. The menu also has night mode. Settings, in the menu of the start screen, has the size of the double-tap and arrow key jumps, the hold speed, the speed step, the maximum speed, night mode, what the app opens at its start and, on the phone, streaming on mobile data and automatic downloads of series and channels. Every speed that the user chooses goes through `PlayerController.setSpeed`, which ends auto speed. That and all other changes go through `_applySpeed`, which keeps it within the maximum and rounds it to 0.05. A step past normal speed stops there first.

Leaving the app while a video plays starts picture-in-picture. Playback pauses for calls, when another app takes the sound and when headphones are unplugged.

## Releases and updates

Install the Windows Setup executable or Android APK from this repository's GitHub
Releases. Nightly is the default channel. About / updates (available before login
and in the browser toolbar) shows current version, channel, last successful check,
status and Check now. Checks run at launch and every four hours; downloads happen
in the background. Choose install on next restart or install when idle. Idle means
one minute without pointer or keyboard interaction and no open player, including paused players.
Updates are never applied during a player session. Channel changes never downgrade.

Release workflow: main pushes debounce for 30 minutes, then run all server/client
checks and build both native packages. Each nightly uploads all assets to a draft before publication; three published
nightlies are retained; a `vX.Y.Z` tag produces stable. Android build codes share one increasing
workflow counter across channels. Do not delete/recreate the release workflow's
run history or lower its counter. Nightly versions are X.Y.Z-nightly.build; stable
versions match the tag. From Actions,
Release → Run workflow → dry_run uses a debug-signed APK and throwaway manifest key, without production
secrets or publication. Never
use pull-request artifacts for distribution: they are debug-signed and cannot
update a production installation because the certificate differs.

The updater verifies the Ed25519 detached signature on update.json and checks the
signed package SHA-256 and size, including immediately before applying. The public
key is in lib/updates/release.dart and tools/release/update-public.pem. A key change
requires shipping a client trusting it before changing the signing secret. No
private key belongs in this repository. Windows uses Velopack 1.2.161 through a
self-contained .NET launcher (no separate .NET installation needed); its own
size/hash verification is additional integrity checking, not publisher signature
verification. Windows Setup is per-user and not Authenticode signed; expect the
initial SmartScreen warning. Delta packages are not generated.

Android additionally compares APK package name, increasing versionCode and the
exact installed signing certificate set. PackageInstaller validates the APK's
signature at commit. Without the permission to install
unknown apps the update stays downloaded, and About / updates explains it and opens
the setting. Nothing else opens it. Back in the app, the update is installed. Android 12+ requests USER_ACTION_NOT_REQUIRED for self-updates
and declares UPDATE_PACKAGES_WITHOUT_USER_ACTION; OS policy and target-SDK rules
can still require confirmation. Earlier Android versions require confirmation.

Before release acceptance, test two successive builds on Windows and a real phone,
both policies, both channels, playback veto, interrupted downloads, corrupt packages,
certificate mismatch, denied approval and the OS confirmation fallback. CI does not
prove those device behaviors. Velopack checksum behavior is documented in its
[UpdateManager source](https://github.com/velopack/velopack/blob/1.2.161/src/lib-csharp/UpdateManager.cs).
Android silent-install conditions are in the
[SessionParams API](https://developer.android.com/reference/android/content/pm/PackageInstaller.SessionParams#setRequireUserAction(int)).

Production signing setup: create a `release-signing` GitHub environment with selected
deployment policies for branch `main` and tag pattern `v*`. Move
`ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, and
`UPDATE_SIGNING_KEY` into that environment and remove the repository-level copies.
Only the publication job reads them, after rechecking that its main/tag commit is
an ancestor of origin/main. Dry runs cannot produce updates trusted by the app.
Failed Windows apply attempts are remembered by version and shown in About / updates;
the launcher restarts the player on failure instead of closing it on every launch.

## Android offline downloads

The browser's download icon opens Downloads even while the library is loading or unavailable. Use the arrow beside a file or **All** for the files directly in the current folder. Auto-download uses only the folder you enable. Playing from the browser refreshes its listing. Playing a saved file uses the cached listing without fetching metadata.

For a regular episode, the next files are later episodes with the same series key, ordered by season and episode number. An omitted season counts as season 1. Specials and season 0 are excluded. Enabling the folder starts at the beginning when the regular episodes identify a single series. Otherwise it waits for playback of an identified episode. Streams and listings without series metadata keep the server's natural order.

The default window covers the next three unwatched items, including local marks and resets awaiting sync. Variants of one episode share a slot, even when a replacement changes both IDs, provided the old watch or download record identifies the same series, season and episode in this folder. Files already queued or on disk count toward the window, so replaying the same file cannot keep extending it.

Beyond folders, the player asks once per series or channel whether to download its next videos (`scope_consent.dart`). It asks over the running video after a second of real playback that the user started. The question is at the top of the video while no controls are shown there. It never asks for the video that the app opens paused, for a saved video opened from Downloads, in picture-in-picture, under a dialog, while a lost connection recovers, or on a metered network without "Always allow" (a stream follows its own consent). If one of these begins during a lookup, the lookup ends and is repeated after more playback. Leaving without an answer asks again the next time. Answers can be changed or forgotten in Settings and do not affect folders with auto-download. A stream without a smaller copy is not queued while smaller copies are chosen, and the player says so instead of taking the original. If nothing could be queued right after agreeing, it says why and leads to Downloads.

Downloads default to unmetered Wi-Fi and a 20 GB decimal budget. The queue reserves each file's full size, including paused and failed items. Cancel or delete to free a reservation. Changing storage affects new downloads only. Forgetting an unavailable copy releases its reservation and leaves any bytes on the missing card untouched. The queue is per server and survives signing out, which stops work until another login to that server. Windows keeps its streaming workflow.

Android JobScheduler waits for a validated network and runs a persisted job independently of Flutter and can defer or preempt it under OS power and quota policies. The job binds connections to the selected network and checks its capabilities. Notification permission is optional. Android uses the same encrypted session key as existing installs. Session.kt serializes refresh and logout for the job and foreground API, with access tokens cached only in memory. An open response can finish after token expiry. Each new request obtains a current token and retries one 401 through the same broker.

Of a stream, the phone can save a smaller copy that the server makes first, if the server offers it. Such a download is "preparing" until the copy is ready. Then the transfer starts by itself. While copies are prepared, a second periodic job (`CopyCheck`) wakes the download job every 15 minutes under the same network rule, and an open app asks every 30 seconds. The budget counts an estimate until the size is known. The download stays the original's file and item, so its place, lists and automatic downloads work the same. Finished and cancelled copies are reported to the server, later if it is out of reach. "Download the original instead" is offered while a copy is prepared and when none can be made.

The same job gets the preview images and the loudness of each download (`Previews.kt`), before the videos, so that the server can make them during a long transfer. While the server is busy with them, `CopyCheck` asks again, and an open app every 30 seconds. The images count toward the budget once their size is known. If they do not fit, or the server does not know the file, it is asked again after a day. Downloads of versions without previews are handled in the same way when the app starts.

Resume requires the server's strong ETag and a matching range and length. An older server without a validator forces a fresh transfer after interruption. Only a complete file renamed from its partial is eligible for playback. Its own extension, not the original's, controls TS seek behavior.

After building the APK, run `cd android && ./gradlew :app:testDebugUnitTest` for queue, network policy and mock HTTP tests. On a phone, verify a trusted LAN HTTP server can refresh after 15 minutes and resume a transfer. Prefer HTTPS because plain HTTP exposes credentials and media to anyone able to observe the connection. Verify an upgrade with a saved session, screen lock during a long transfer, loss and return of Wi-Fi, metered Wi-Fi, notification denial, SD removal and reinsertion, process restart, and playback in airplane mode.

The gate for converted playback runs the real server on generated media, in any browser and without a driver. The page plays each case and compares the picture's frame number, the tone and the beeps with the position. Build it and add the probe. Then open `http://127.0.0.1:8099/?` followed by case names from `test/conversion_browser.dart`, separated by commas. Allow playback with sound without a click.

```sh
cd apps/client
flutter build web --no-web-resources-cdn --no-wasm-dry-run --target test/conversion_browser.dart
cp test/conversion_probe.js build/web/probe.js
cd ../../server
FIXTURES=aac.mkv,ac3.mkv,tracks.mkv pnpm exec tsx test/conversion-browser.ts ../apps/client/build/web /tmp/vokoma-media 8099
```
