# Vokoma server (M0 A)

Requires Linux, Node 24, pnpm 10.30.3 and ffmpeg/ffprobe on PATH. Linux `/proc`
provides descriptor-based path verification. Media roots are read only; the database
lives separately in the configured data directory. Only generated temporary media is
used by tests.

```sh
cd server
corepack enable
pnpm install --frozen-lockfile
pnpm hash-password < password-input
cp config.example.json config.json
# Fill in the account hash, roots, and data directory; create a random secret file
# containing at least 32 characters, readable only by the server account.
VOKOMA_CONFIG=config.json pnpm dev
```

Do not commit passwords, configuration, key files, or database files. Native apps send passwords in the login JSON body over HTTPS; access tokens go in Authorization headers. The
API never accepts credentials in query parameters. Put the service behind TLS for
remote access. Set `trustProxy` (passed to Fastify) to the reverse proxy's address
so clients are told apart by `X-Forwarded-For`; otherwise every client behind the
proxy shares one limit. The limiter refuses a client for a minute after five failed
logins; a successful login clears its count. At most two password checks run at once.

Configuration is JSON (`tokenSecretFile` or `tokenSecret` for the signing key). The
only environment overrides are `VOKOMA_CONFIG`, `VOKOMA_HOST` and
`VOKOMA_DATA_DIRECTORY`, which the container uses. Keep the data directory outside
media roots, owned by the process user. Container bind mounts need permissions for
the image's `node` user (UID 1000).

Access tokens last 15 minutes. Refresh tokens do not expire: a device stays
signed in until it logs out or is revoked. They rotate on use and are stored only as
SHA-256 hashes. Until the new token is used, the previous one still works and returns
the same new token, so a client that lost the response stays logged in. Logout
immediately revokes both token types for that device. Already running byte transfers finish normally.

### Browser access

Browser access is off by default. The website and the apps use one public HTTPS address. It needs the packaged web image and a trusted reverse proxy. Set `browserOrigin` to the exact canonical address without a trailing slash (for example `https://vokoma.example.com`), `browserIngressFile` to the absolute path of a private read-only file, and `browserEnabled` to true. IP literals are unsupported. Passkeys are bound to this address, so changing it later makes existing ones useless. An old `nativeHost` setting is ignored.

The proxy marks website requests with a proof, the `X-Vokoma-Web-Ingress` header. Generate 32 random bytes for this site only, encoded as unpadded base64url, and give the same value to the proxy and the server by private file. Never include it in arguments, environment values, generated config literals, logs, diagnostics or a response.

- **With a proof** a request is the website's. It needs the exact Host, no Authorization header and one of the routes below, or it is refused. A wrong, empty or repeated proof is refused too, never ignored.
- **Without a proof** a request is an app's. Session cookies, setup codes, passkey routes, `/api/auth/session` and the packaged pages are refused. Everything except `/api/server`, password login and token refresh needs a Bearer token, and those last two refuse requests that carry Origin or Sec-Fetch headers.

So the proxy must follow these rules.

- Send the proof only when the request has no Authorization header, its Host is exact, and its method and path are in the list below. Leave out `/api/server`, because apps ask for it too. Never send it for `/api/auth/login` or `/api/auth/refresh`, which apps call without a token.
- In all other cases remove the header, whatever the client sent, and forward the request anyway.
- Overwrite Host and the forwarding headers. Forward Authorization, Cookie, Origin and Sec-Fetch headers unchanged, so that the server sees and refuses mixed credentials.
- Isolate the server from everything but the proxy.

To close only the website, stop sending the proof. The apps keep working, including password login. New website requests are refused at once, but a response that is already streaming runs to its end.

Preserve Set-Cookie, X-Vokoma-Device, Range, If-Range, Content-Range, ETag, media revision headers and status codes. Disable caching, credential and body logging, cross-origin access and framing. Do not rewrite API failures to HTML. Website writes need the exact configured Origin. GET and HEAD may omit it. Only the following routes are available to the website.

- GET and HEAD for packaged assets, `/api/server`, `/api/auth/session`, `/api/roots`, `/api/roots/:rootId/entries`, `/api/files/:fileId` and `/api/files/:fileId/content`. Only assets and liveness are public.
- Authenticated GET only for `/api/files/:fileId/remux`. Preserve the seek, revision and part query parameters and the X-Vokoma-Parts and X-Vokoma-Part response headers.
- POST for `/api/auth/passkeys/register/options`, `/api/auth/passkeys/register/verify`, `/api/auth/passkeys/login/options` and `/api/auth/passkeys/login/verify`. Registration requires a private invitation and confirmation with the exact newly created key. Both registration and sign-in require user verification. Challenges last two minutes. Pending confirmation lasts up to ten minutes within the original invitation deadline.
- Authenticated GET only for `/api/files/:fileId/subtitles`, while `subtitles.enabled` is on. Preserve the revision and part query parameters and the X-Vokoma-Container-Start-Ms and X-Vokoma-Omitted-Fonts response headers. The first answer can take as long as reading the whole file, and no byte is sent before that. Allow for this in the response timeout.
- Authenticated POST for `/api/sync` and `/api/auth/logout`. Password login, refresh, copies and other native operations are for the apps only. `test/one-address.test.ts` lists who may use each route, and a new route fails it until it is added there.

### Private enrollment and recovery

Only the designated account operator issues real invitations. Run `passkey-issue <absolute-new-private-file>` through the server CLI on a private writable mount outside media roots, web assets and logs. It writes a new owner-only file and never prints the code. Deliver the plain `/login.html` address and the separate one-use code directly to the user in a private channel, never through intermediaries, URLs or a ticket. Remove the private output after delivery. Codes last up to 24 hours. Registration options consume the code. Canceled registration requires a replacement. Retry a dismissed confirmation with the same new passkey. Existing sessions and keys remain intact until verification succeeds.

Issuing again or running `passkey-cancel` invalidates prior invitations and pending confirmation. `passkeys` lists local references. `passkey-revoke <reference>` revokes that key and its browser devices. `passkey-reset --confirm` revokes all browser keys and devices and cancels setup for lost-key recovery. Issue a fresh code afterward. Native logins and confirmed watch history are preserved. Use `revoke <device id>` to end only one device session.

To turn the website off for longer, stop sending the proof first, then set `browserEnabled` to false. Keep a schema-compatible server running. Releases up to nightly.42 do not start when `browserOrigin` is also the apps' address, so before going back to one, restore the older configuration first. Version 9 preserves native devices and retires legacy browser sessions. An older binary rejects this database. Never restore an old backup over new history for a routine web rollback.

### Browser session lifetime

At startup, keep the `deviceId` from `GET /api/auth/session` with the tab's outbox. Send it as `X-Vokoma-Device` on cookie-authenticated `POST /api/sync` and `POST /api/auth/logout` only. A missing or mismatched ID returns 401 without applying changes or clearing the cookie. Another tab may have signed in again. Stop using the old outbox in that case. Never retry it under the new ID. Native bearer requests do not require this header.

`GET /api/auth/session` returns only the browser's `deviceId`. Authenticated responses, including byte ranges, renew the same cookie and its server expiry for 365 days. Renewals within one second are combined. A delayed response checks that the device is still active before renewing. `POST /api/auth/logout` revokes the device and expires its cookie. Browser devices use the same CLI as native devices. Disabling browser access suspends acceptance of existing cookies. Revoke devices to invalidate them permanently before re-enabling it.

`pnpm build` produces `dist/`; `node dist/main.js api` runs the server (with `tsx
src/main.ts` the same commands work from source). `devices` lists registered devices
and `revoke <device id>` revokes one; both read `VOKOMA_CONFIG` and can run while the
server is up. `/api/server` is the public liveness endpoint. SIGTERM and SIGINT close
listeners and SQLite cleanly.

```sh
pnpm check          # formatting, lint, types, tests, contract freshness, build
pnpm format        # format server sources
pnpm openapi       # regenerate ../contracts/openapi.json after route/schema changes
```

Individual commands are `format:check`, `lint`, `typecheck`, `test`,
`openapi:check`, and `build`. The committed contract is generated without loading
real configuration or touching the media library. Runtime zod schemas validate JSON
requests and responses. File bytes are served by Node in M0 (`sendContent`), bypassing
JSON serialization. One byte range is honoured, including open-ended and suffix
ranges; a Range header that does not parse, uses another unit or asks for several
ranges is ignored and the whole file is sent with 200 (RFC 9110). Unsatisfiable
ranges return 416. HEAD ignores Range. If a file shrinks mid-transfer the connection
is closed rather than left waiting.

`POST /api/diagnostics/benchmark` (authenticated, JSON body up to 16 MiB with
`device`, `appVersion` and the results `content`) stores a client's engine
benchmark results as `diagnostics/benchmark-<UTC time>-<device>-<version>-<random>.jsonl`
in the data directory. Only the newest 20 uploads are kept; older ones are
deleted by the server.

Metadata shapes are described in `docs/milestones/M0.md`. Folder listing only
returns duration when a cached probe matches path, size and nanosecond modification
time; it never probes. A cold listing stats every entry first and then writes new or
changed rows in one transaction. Stable opaque file IDs persist in SQLite. Renames
create new IDs. Entries whose name starts with a dot or is not valid UTF-8 are not
listed; an entry that cannot be opened is skipped with a warning in the log.

Anime, TV and movie listing files may include a best-effort `series` hint from their relative path. Its key groups titles within a root and release path across recognized season and special folders. Recognized release tags can distinguish editions in a shared folder. Technical tags and bracketed season numbers can still collapse into the same group. A tag repeated from the release folder keeps the same key. Use `fileId` and `itemId` for playback and saved state.

Parsed anime files include `displayTitle` in folder listings. Null means unset and absence means unsupported. Native apps can send an authenticated `PUT /api/anime-title` with `itemId`, `seriesKey`, explicit `season` (null for unknown) and `title` (one line up to 200 UTF-16 units or null to clear). The server checks a nonmissing indexed file and its current root, then updates the parsed group and exact season. Specials and future files share the choice across folders. A move or parser change that changes the key requires a new choice. Sync, track preferences and downloads still use the parsed series.

Symlinks are followed when the file they resolve to is inside the root; anything that
resolves outside is refused (and omitted from listings). Containment is checked on
the opened descriptor's real path. Paths are POSIX relative paths, without parent
traversal or backslashes. Media names preserve Unicode and punctuation. ffprobe uses
a read-only inherited descriptor, has a 30-second limit and an 8 MiB output limit,
and cannot access network protocols. Concurrent requests for one file share a probe
and at most three probes run at once. Probe failures return a sanitized 422; API
responses never reveal paths. Unexpected failures return 500 `internal_error` and
are logged in full in the server log.

### Verified overflow for stream roots

A stream root can set `overflow` to an object with two absolute paths, `mountPath` (a separate read-only tree) and `inventoryFile` (a local file outside the library). Keep the data directory separate from both. Mount the directory containing the inventory so atomic replacements become visible. Only the verifier should have write access. Publish the inventory before moving a verified recording off local storage.

The verifier atomically replaces a UTF-8 JSON document with `version` equal to 1 and a `recordings` array. Each recording has nonempty provenance strings `original_path` and `drive_path`, a slash-separated `relative_path` identical under both roots, a positive integer `size_bytes`, a 64-digit hexadecimal `sha256` and the original nanosecond modification time `mtime_ns` as a decimal string. Only `relative_path` locates a file. Duplicate paths, hidden or traversal components, backslashes, unsupported extensions, conflicting ancestors or invalid fields invalidate the whole inventory. The verifier checks the digest before publication. The server checks the exact opened descriptor path, regular file type and size on access. It trusts the verifier and read-only storage for same-size content integrity.

Listing and sync read the inventory without visiting the mount. Local files take precedence. An unreadable inventory preserves known rows while local changes still publish. A missing or wrong-sized mounted recording returns 503 on the usual authenticated content endpoint. Retries pick up recovery automatically. HTTP validators describe the physical file so a resume can restart after a move.

The logical path preserves IDs, progress and chat. The original size and timestamp identify cached metadata, previews, copies and chat even when the mount rounds timestamps. No new preview, loudness or smaller-copy pass runs against overflow. A request for uncached metadata or chat may still probe the file. For transport streams, preparing chat without a matching clock samples ID3 windows across the recording, which can cost many remote seeks.

Build from the repository root with
`docker build -f server/Dockerfile -t vokoma:local .`.
The runtime image includes Jellyfin's ffmpeg and ffprobe with Intel's driver, pinned
in the Dockerfile, and their linked libraries. It is built for amd64 only. ffmpeg on the
host is only needed for generated test fixtures.
The slim image carries these libraries without Debian package records.
Image vulnerability scanners that rely on those records will not see them.
M0 runs one container (`api`). Copy
`deploy/compose.example.yaml` and replace its example mounts/config; create the
writable data directory first. `docker compose -f deploy/compose.example.yaml up
--build` starts it. Media mounts are read
only and only the API port is published, on loopback for a reverse proxy.

The standalone build includes no scanning jobs, persistent series or broadcast model, recorder behavior, web player or nginx deployment.

## Combined recordings

Authenticated `GET /api/items/{itemId}/broadcast` returns the same read-only view for any member of a verified split recording. A 404 means to play the requested item on its own. The response contains `durationMs`, `watched`, an opaque `revision` and ordered `parts`. Each part has its existing `itemId`, offered `fileId`, positive `durationMs` and cumulative `offsetMs`. Gaps between recordings add no playback time. Rebuild the timeline when the revision changes. It covers ordered membership, offered files and durations, independently of watch state. Sync still uses part IDs and part-relative times.

The index has no broadcast ID yet. A chat clock does not establish identity. The server orders indexed recordings by strict downloader UTC timestamp for each login, compares exact nonblank titles and allows gaps under ten minutes or overlaps up to three seconds for a repeated segment at a drive switch. Both files play in full, so the repeated segment can play twice. Larger overlaps, simultaneous starts, contained recordings and unknown intervening parts prevent grouping. The archive takes precedence over the original as in sync. Only already indexed files can participate. Opening a folder refreshes that index.

The request never probes or reads media bytes. It checks cached probes against the selected local files’ size and nanosecond modification time, or the verified inventory on local absence. The Drive mount can be offline. The modification time and expected recording end must both be at least five minutes old. Missing or stale evidence leaves the recordings separate without retiring files. Manual marks cover their own part. The server clips played and skimmed ranges to each duration, shifts them by the part offset and applies the stream watched rules once to the whole timeline.

## Sync

`POST /api/sync` stores bookmarks, resume positions, watch history and track choices, and returns everything that changed on any device. The exact shapes are in `contracts/openapi.json`.

The request has `since` (the `cursor` of the last answer, 0 at first), `deviceTime` (the device's clock when sending) and up to 10,000 `changes` in at most 1 MiB. A device with more to send splits them; the order does not matter. All times are milliseconds since 1970 UTC. Each change has `at`, the time it happened on the device's clock:

| `type`            | Fields                                                       | Effect                                                     |
| ----------------- | ------------------------------------------------------------ | ---------------------------------------------------------- |
| `position`        | `itemId`, `positionMs`, `durationMs` or null                 | The newest one wins                                        |
| `range`           | `itemId`, `kind` (`played` or `skimmed`), `startMs`, `endMs` | Added to what was watched                                  |
| `markWatched`     | `itemId`                                                     | Watched until marked otherwise                             |
| `markUnwatched`   | `itemId`                                                     | Drops ranges and marks up to this time; the position stays |
| `bookmark`        | All bookmark fields below                                    | The newest one wins as a whole                             |
| `trackPref`       | `rootId`, `folder`, `choice`                                 | The newest one wins as a whole                             |
| `seriesTrackPref` | `itemId`, `seriesKey`, `choice`                              | The newest choice wins for that series                     |

- Set `deviceTime` again for every attempt. The server turns `at` into its own time by the age of the change, so the device's clock may be wrong.
- Positions and ranges count from the first picture, not from the time stamps in the file, because a `.ts` can start at any value.
- Items in the answer are complete. The device replaces its copy and applies its unsent changes on top. `at` values in the answer are in the server's clock; `serverTime` shows the difference.
- `more` means that another page follows: ask again with the new `cursor`. An item that changes in between comes again later. Change numbers are unique and grow, but have gaps.
- `ignored` lists changes that were not used, with the reason. They are finished; do not send them again.
- `file` is the file to open now, or null if none exists. The server checks the items in the answer and the 10 most recently played of each library folder on every request. It also rotates through up to 10 distinct items with live bookmarks per request. Opening a folder checks its files immediately. If a library folder is empty, its disk is probably not mounted, and its files keep their last known state.

Sync items carry the same optional `series` as listings, derived from the indexed folder and extensionless name even when the file is missing. On upgrade the server republishes changed descriptors. For a `seriesTrackPref`, send the item's `series.key` as `seriesKey`. Unknown items return `unknown_item`. Streams, items without a series and mismatched keys return `invalid`. The item proves membership and needs no watch history.

Every page includes `seriesTrackPrefs` (possibly empty), each with `seriesKey`, `at` and `choice`, sharing the cursor with all other records. Use the series choice first and fall back to the independent folder `trackPrefs`. Both use the same audio language and per-audio-language subtitle choices, ranked by adjusted time, device ID and canonical choice JSON with sorted subtitle keys. Older clients can keep sending folder changes. On first seeing `seriesTrackPrefs`, sync from cursor 0 for choices earlier clients skipped. When the field is absent, retain pending series changes locally.

Every page includes a `bookmarks` array, even when empty. Clients seeing this field for the first time should sync from cursor 0 to recover bookmarks skipped by earlier clients. When it is absent, keep pending bookmark edits locally. Items, track preferences and bookmarks share one cursor and may arrive on separate pages.

A `bookmark` change requires `bookmarkId` (UUID), `itemId`, `positionMs` (nonnegative integer), `name` (up to 256 UTF-16 units), `subfolder` (null or 1–128 UTF-16 units), `deleted` (boolean) and `at`. Text must be well-formed and contain no NUL. The response omits `type`, normalizes the UUID to lowercase and adds the authenticated `deviceId`. The item's kind determines its top-level folder, Streams for `stream` and Anime for everything else. An existing UUID cannot move to another item. Such changes are ignored as `invalid`.

The highest server-adjusted time wins, then the lexicographically greatest device ID, then the greatest JSON string of `[deleted, positionMs, name, subfolder]` in UTF-16 order. Deletions therefore win a tie on time and device. A deletion keeps the full record as a tombstone even when it arrives before creation on a known item. A missing file leaves its bookmarks intact. A live bookmark publishes the item even if it has never been played, without recording any watch history.

State belongs to an item: all files in one folder whose names differ only in the video extension. An `.mkv` that replaces its `.ts` keeps the state. File lists give the `itemId` of each file. Items are kept after their files are gone.

The server decides what is watched: 80% of anime, movies and TV; for streams no gap above 60 s and less than 3 minutes (at most 20%) missed in total. Skimmed parts count. The first 15 and last 5 minutes of a stream are ignored, set by `watched.ignoreStartMinutes` and `watched.ignoreEndMinutes` in the configuration. A recording shorter than three times both together (60 minutes) is judged whole. A changed setting applies after a restart, also to earlier watching.

Watched ranges are stored with the newest time of every moment and joined only for the answer. Joining them earlier would make the result of "mark unwatched" depend on the order in which devices connect.

### Import PotPlayer bookmarks

Use the [extractor](../tools/bookmarks/README.md) with the server's configured root IDs. Save its JSON privately outside the repository. Run the following from the built server directory with the usual configuration and an existing, up-to-date database. The first command is a read-only preview. The optional second preview writes a new owner-only JSON file with one-based input rows, paths, matches and reasons for skipped or unresolved rows. Keep that report private too.

```sh
node dist/main.js import-bookmarks < bookmarks.json
node dist/main.js import-bookmarks --report mapping.json < bookmarks.json
# After checking both the extractor counts and the preview
node dist/main.js import-bookmarks --apply < bookmarks.json
```

The importer prints counts only. It looks up the exact configured root ID and case-sensitive relative path in the index, including files marked missing. For a stream recording ending in `.ts` without an exact match, it also accepts a single indexed item with an `.mkv` archive in the same folder with the identical stem. Extension case is ignored for this fallback. It never scans the disk. For an unknown root, check the extractor mapping. For a missing index match, check spelling and case, then open the containing folder in the app to index available files and preview again. Review ambiguous candidates and supply the exact indexed path where known.

Apply resolves the input again and commits only the additions in one transaction. Unmapped and ambiguous rows stay out. Invalid input aborts the entire batch. Existing bookmarks and deletions are preserved. Retries skip matching item, millisecond and name combinations and any previously imported IDs, even after edits or deletion. New bookmarks have no subfolder and sync without recording watch history.

## Smaller copies

A phone can ask for a smaller HEVC copy of a stream recording to download. `POST /api/files/{id}/copy` asks for one, `GET /api/copies/{id}` tells how far it is, and `/api/copies/{id}/content` serves it. `POST /api/copies/{id}/saved` and `DELETE /api/copies/{id}` tell the server that the device has it or does not want it any more. The app offers a copy only where a file list or a file's metadata has `smallerCopyBytes`.

Copies need an Intel graphics chip that encodes HEVC, access to its device, and an ffmpeg with QuickSync, which the image contains. At its start the server tries the encoder on a few generated pictures. If that fails, it logs the reason, offers no copies and otherwise works as usual. A new device or driver is noticed after a restart. Requests for copies are then answered with 503, and copies that were already queued wait. The same happens if ffmpeg hangs so that it cannot be ended.

One copy is made at a time, at the lowest CPU priority. At 1080p60 it takes about half as long as the recording. Stopping the server throws away an unfinished copy; it starts over at the next start. `nice` and `setpriv` must be on PATH; `setpriv` makes the kernel end ffmpeg if the server dies.

Settings, all optional, under `copies` in the configuration:

| Setting                  | Default               | Meaning                                                                     |
| ------------------------ | --------------------- | --------------------------------------------------------------------------- |
| `device`                 | `/dev/dri/renderD128` | The graphics device                                                         |
| `quality`                | 32                    | Fixed quality of the encoder. Lower is better and larger; 30 adds about 30% |
| `maxTotalGB`             | 60                    | Space for all copies. Further ones wait until others are deleted            |
| `minFreeGB`              | 100                   | No copy is started with less space free on the drive of the data directory  |
| `keepHoursAfterDownload` | 24                    | How long a copy stays after every device that asked for it has saved it     |
| `keepDays`               | 7                     | How long a copy stays that was not saved                                    |

Copies are in `copies/` in the data directory. Leave them out of backups.

## Previews and loudness

`POST /api/files/{id}/previews` returns images for the seek bar and the loudness of the audio tracks, or how far the server is with them. The first request puts the file into a queue. `/api/previews/{id}/content` holds the images: JPEG sheets one after the other, of which the app loads single ones with a Range header. The exact shape is in `contracts/openapi.json`.

ffmpeg reads the whole file once, at the lowest CPU and disk priority, and decodes the sound and only a few pictures per interval. A 6-hour recording takes about 6 to 10 minutes. One file is read at a time, beside a smaller copy if one is being made. No graphics chip is needed. `ionice` must be on PATH, like `nice` and `setpriv`. A file that changed in the last 5 minutes waits, because it may still be recorded. A file that fails is tried again after a week or when it has changed. If ffmpeg hangs so that it cannot be ended, no more previews are made until a restart; everything else goes on.

Settings, both optional, under `previews` in the configuration:

| Setting      | Default | Meaning                                                                             |
| ------------ | ------- | ----------------------------------------------------------------------------------- |
| `maxTotalGB` | 10      | Space for all images, about 20 MB for 6 hours. The longest unused are deleted first |
| `minFreeGB`  | 20      | No previews are made with less space free on the drive of the data directory        |

Images are in `previews/` in the data directory. They are made again when they are missing, so leave them out of backups.

## Stream chapters

With `"streamChapters": true` the server asks Twitch for the category changes of recorded broadcasts, at start and then every hour. It is off by default. The request goes to the interface of Twitch's website, because the official API has no chapters. It needs no account, names the channels from the stream file names, and can stop working when Twitch changes it. Then recordings without a saved archive have no chapters, and nothing else changes.

`GET /api/files/{fileId}/chapters` finds the archive by time: a file name has the time of its first segment, and a channel has one broadcast at a time. The recording must also end within 30 s of its archive or, if both start together, of the start of the next recording. Otherwise footage may be missing and the list is empty. The first request for a recording may have to read its duration from the file.

Twitch deletes archives after about two months. What it said about them stays in `stream-archives.json` in the data directory. **Include this file in backups**; it cannot be made again. The server replaces it by renaming a complete file. If it is unreadable at start, the server leaves it alone and offers no chapters until it is repaired and the server restarted. To add archives saved elsewhere, stop the server and place a file with this format:

```json
{
  "version": 1,
  "archives": [
    {
      "id": "1001",
      "broadcastId": null,
      "channel": "mock_cast",
      "createdAt": "2025-03-04T05:06:10Z",
      "lengthMs": 10800000,
      "chapters": [
        { "startMs": 0, "durationMs": 10800000, "title": "Sky Garden" }
      ]
    }
  ]
}
```

## Styled subtitles for browsers

Set `subtitles.enabled` to `true` to give the web player the ASS subtitles of local MKV files, with the fonts inside the file. It is off by default. Turning it off and restarting is the rollback. The other apps do not need it.

While it is on, `GET /api/roots` answers `subtitles: true`. A client may then ask `GET /api/files/{fileId}?subtitles=1`, also together with `conversion=1`. That question only looks at the local disk. `subtitles` is in the answer for a Matroska file with ASS tracks that has not changed for five minutes. It holds a `revision` and the stream indexes of those tracks.

`GET /api/files/{fileId}/subtitles?revision=…&part=<stream index>` returns a track as ASS. Its times are those of the file, and `X-Vokoma-Container-Start-Ms` is where the file starts in them, which can be below zero. `part=fonts` returns all TTF, OTF and TTC fonts, each after its length as a 32-bit big-endian number. `X-Vokoma-Omitted-Fonts` says how many could not be used. Names of fonts are never sent, used or logged.

| Status and code             | Meaning                                                                                |
| --------------------------- | -------------------------------------------------------------------------------------- |
| 409 `source_changed`        | The file has changed. Ask for its metadata again                                       |
| 422 `unsupported_subtitles` | Not an ASS track of a finished local MKV file                                          |
| 422 `subtitles_failed`      | The file cannot be read, or the track has over 32 MiB. The other tracks may still work |
| 503 `subtitles_busy`        | Four files are being read or waiting. Try again later                                  |
| 503 `subtitles_unavailable` | The disk is too full, the server is stopping, or ffmpeg hung and cannot be ended. Same |

The lines are spread over the whole file, so the first request reads all of it, for all tracks and fonts at once. The request stays open meanwhile, and others for the same file join it. When the last one is dropped, the server goes on for 30 seconds in case the client returns. One file is read at a time. Fonts are left out beyond 64 MiB in one file.

If the disk fails while the file is read, the answer is `subtitles_failed` and nothing is kept, so a later request can succeed. Do not repeat it by itself, because each one reads the whole file again. Damage in the file itself is different: ffmpeg skips the damaged places and the answer has all other lines, without a sign that some are missing. Usually that is a line or a few seconds. A file that is cut off gives the lines up to there. If ffmpeg or ffprobe hangs and cannot be ended, no more files are read until a restart.

A proxy in front of the server has to let through `GET /api/files/{fileId}/subtitles` with its query, the query `subtitles=1` on `GET /api/files/{fileId}`, and the website's own files in `/subtitles/`.

The results are in `subtitles/` in the data directory. `subtitles.maxTotalGB` (default 1) limits them, and the longest unused are deleted first. No file is read with less than `previews.minFreeGB` free. Leave the folder out of backups. It can be deleted while the server is stopped.

## Web image

Published images include the Flutter web build. Follow Browser access above to enable the website. The standalone build remains the default and has no web files. To reproduce the packaged image on Linux from the repository root with the Flutter version pinned in the client pubspec, run the following commands.

```sh
bash tools/release/build-web.sh
docker build --target web -f server/Dockerfile -t vokoma:web .
bash tools/release/smoke-web.sh vokoma:web
```

The image has `/subtitles/` with the renderer for styled subtitles. Its source code must be public as long as the image is ([how](../tools/release/subtitles/README.md)).

The smoke test uses Chrome, Node, npm, OpenSSL, curl and FFmpeg with libvpx. It creates an isolated account and temporary media, proxies HTTPS on loopback and checks the packaged player before CI saves the release image.

## Published images and manual updates

The release workflow publishes `ghcr.io/alb11747/vokoma-server:nightly`, immutable
versioned release tags, and `stable` on stable tags. Configure the Compose
service's image to that address instead of a local build. Stop playback before a
restart; M0 has no server self-update or automatic idle detection.

```sh
# Use the Compose file you configured for deployment.
docker compose pull
docker compose up -d --no-build
docker compose ps
docker compose logs --tail=50
```

Check GET /api/server through the configured endpoint after restarting. To roll
back, set the image to the previous version, pull and repeat up. Persist
the configured database directory across container replacements.

SQLite schema versions are tracked in `user_version`. Startup applies ordered,
transactional migrations and refuses databases newer than the code. Existing
unversioned M0 databases receive version 1 through the same idempotent table
creation used for fresh databases. Before changing an existing database, SQLite
makes a consistent file copy (including committed WAL data) at `vokoma.sqlite.bak`.
Only the latest completed backup is retained. Keep enough free space for that copy;
a backup failure prevents migration. Stop the server before restoring a backup,
and preserve/remove any SQLite WAL/SHM sidecars together with the replaced database.

Version 10 adds `anime_title`. Deploy the server first. Before starting, check free space on the data volume for another full database copy including committed WAL data, alongside any existing backup. Keep a fallback build with the version 10 migration alone. For routine rollback stop all database users and run that build against the upgraded database so later watch and bookmark writes survive. Version 9 refuses this database. Restoring the pre-upgrade backup is disaster recovery only and loses all later writes.

Version 8 adds an empty `series_pref` table and leaves folder preferences intact. The version 7 binary refuses version 8. To roll back, stop all database users, set aside the upgraded database with its WAL and SHM files, copy the pre-upgrade version 7 backup to `vokoma.sqlite`, then start the previous binary. Restoring loses all writes since that snapshot, including watch history and bookmarks. Keep the upgraded copy for recovery.

Published images set the runtime package version with the `VOKOMA_VERSION` build
argument. Local builds default to `0.0.0`; source package metadata and the committed
OpenAPI contract remain unchanged. To test a built image with generated MKV, MP4
and MPEG-TS fixtures (H.264, HEVC, AV1, AAC, FLAC, Opus and ASS), run:

```sh
# From server/, with Docker and host ffmpeg available.
IMAGE=vokoma:local EXPECTED_VERSION=0.0.0 node --test test/image.test.mjs
```

This checks the actual image as non-root with a read-only root filesystem and a
writable temporary data directory, including `/api/server` and OpenAPI versions.

File content responses include a strong ETag derived from the open file's device, inode, size and nanosecond modification and change times. Send that tag in If-Range with a resume request. A stale or unsupported validator returns the full response so a client can replace its partial safely.

## Recorded chat

Set `chat.rustlogUrl` to the base HTTP(S) URL of the JustLog-compatible server, without a query or credentials. Omit it to disable chat. Only stream items named `[YYYY-MM-DDTHH-mm-ss.sssZ] login - title.ext` qualify. The timestamp is UTC. The server sends the login and time ranges to Rustlog. It looks up current emotes and badges by channel through Twitch, 7TV, BTTV and FFZ. The app fetches images from the same authenticated server as chat.

Optional `chat.twitchCredentialsFile` points to a private JSON file with string fields `clientId` and `clientSecret`. Keep it outside the library and readable only by the server account. Without it the server can still display Twitch emotes tagged in the log and fetch public third-party sets. Twitch badge images and Helix emote lists need credentials. A first lookup waits up to two seconds. Sets refresh in the background on demand after six hours. A failed refresh keeps the last good set and retries after five minutes.

`chat.maxTotalGB` (default 2) caps compressed chat and `chat.maxImagesMB` (default 250) caps images, both in decimal units. Each evicts the least recently used files first. The server waits until both the last modification and the recording end are at least five minutes old. The first request queues preparation. Poll the status while preparing. A failed range fails the whole download and the queue retries after five minutes, doubling the delay up to a day. Empty results are checked again on demand after a week. A 404 from Rustlog means an empty range. The messages endpoint takes a half-open interval of up to five minutes in playback milliseconds.

### Browser playback of transport streams

An optional `remuxRevision` on file metadata selects the first H.264 8-bit 4:2:0 video and first AAC-LC audio in MPEG-TS. Keep compatible files on direct playback. Fetch `GET /api/files/{fileId}/remux?startMs=0&revision=…` with the same authorization as content. Use the requested part-local position for resume and unbuffered seeks. On 409 discard old buffers and reload metadata. A 422 means the server cannot provide this format or establish a safe seek point. Recover an interrupted transfer only against the same revision. Each GET authenticates separately.

For bounded playback the metadata GET advertises `X-Vokoma-Parts: 1`. Use the same GET route with `startMs=p12000` for a 12-second start, the original revision and `part=<uuid>.0` for the first request. The prefix makes older servers reject bounded requests even during a downgrade. A new random UUID identifies one playback attempt. It carries no authority. Every part including replay and close must match the authenticated device, file, revision and start. Numeric start values without a part still select the original stream for older clients.

Each reply contains up to 2 MiB of the same fragmented MP4 with Content-Length and `X-Vokoma-Part: 0/more` or `0/end` for index zero. Check the index and media headers before consuming bytes. Parse complete responses in order, preserving partial boxes across boundaries. Increment the index only after consuming the full response. Retry the same index after a broken connection. Only the last response can be replayed. Close with `part=<uuid>.close` on completion or cancellation. Up to four transfers per device and sixteen in total may hold a producer and descriptor. The server expires idle transfers after two minutes. Four abandoned tabs can temporarily fill the device limit. Opening another tab never evicts a different transfer. When an established producer fails or cannot advance within 12 seconds, the server releases it. HTTP 410 on a continuation permits an overlapping restart at the confirmed position with the pinned revision. A conflict, changed source or authentication error does not.

Responses advertising `X-Vokoma-Completion: VOKE` end with a `free` box containing exactly `VOKE` after the muxer exits successfully. Missing markers mean interruption even at an otherwise clean box boundary. A `free` box with payload `VOK2` followed by a decimal part-local millisecond value precedes each video fragment. It reports the end of real picture coverage based on cadence, since the last sample can extend across a gap before the next fragment reveals it. Older clients already skip unknown free boxes. Without the completion header a new client accepts legacy box-aligned EOF and cannot reliably detect a clean early cut.

Allow the local MediaSource blob URL in the browser media policy. Append the fragmented MP4 in MSE segments mode with the original timestamps. Check `X-Vokoma-Codecs` as the codecs parameter of `video/mp4`. Add `X-Vokoma-Origin-Ms` (the original first picture PTS) to part positions for seeking, subtract it for reporting. `X-Vokoma-First-Ms` is the actual first video position in this response relative to that origin. Clamp the seek to that first position if it lands up to 40 ms late. The earliest buffered time can be earlier because of audio. `X-Vokoma-Duration-Ms` is measured from the original first picture. Check `X-Vokoma-Revision` before appending. Cancel the previous fetch on replacement or disposal and bound buffering ahead of the playhead.

Read top-level MP4 boxes by their big-endian size across fetch chunks. Before an affected fragment the server inserts a `free` box with payload `VOK1` followed by a UTF-8 JSON array of half-open `{startMs,endMs}` gaps in part time. Skip the box when appending. These picture discontinuities of at least one second can appear buffered. Stop watch credit at the gap start, seek to its end and begin a fresh interval there, including when resuming inside a gap. Only gaps encountered in this response are known. No full-file index or background job is needed.

The source revision binds local reads to descriptor identity, size and timestamps, and overflow reads to the verifier’s digest. Reload metadata after a move. Remote startup uses a 64 MiB read watchdog per attempt, sampled every 20 ms until the first fragment. Sampling allows overshoot and measures process reads, not mount-level read-ahead. An initial six-second lead can expand once to 30 seconds when the first keyframe is late.

### Browser playback of MKV and MP4 files

Set `conversion.copy` to `true` to let browsers play MKV and MP4 files whose container or audio they do not support. It is off by default. The server copies the picture and copies or converts one audio track. It never encodes the picture, uses no graphics chip and stores nothing. Turning it off and restarting is the rollback.

While it is on, `GET /api/roots` answers `conversion: true`. A client may then ask `GET /api/files/{fileId}?conversion=1` for names ending in `.mkv`, `.mp4` or `.m4v`. That question only looks at the local disk, so a recording that is only in the overflow gives a 404 without opening the mount. `conversion` is in the answer for a file that has not changed for five minutes, has a known duration and an audio track, and whose picture is H.264 8-bit 4:2:0, HEVC Main or Main 10, or AV1 Main. Without it, open the file directly.

Request parts as for a bounded transport stream, with the `revision` from `conversion` and `convert=copy.<audio stream index>.<copy or aac>`. Use `copy` only if the track says so. `aac` works for every track and gives stereo AAC-LC with silence where the file has no sound, up to the end of the picture.

ffmpeg reads the file twice at once, once for the picture and once for the sound, and lets neither get ahead. So it needs no more memory where the sound is missing, for however long. To find the next sound in an MKV file it has to read up to it, so a start inside a very long silence takes as long as the disk needs for that. After 30 s it fails. Playback that runs into a very long silence in an MKV file, rather than starting inside it, can pause or break off on a slow disk, because a later part may take at most 12 seconds.

| 422 code            | Meaning                                                                                                       |
| ------------------- | ------------------------------------------------------------------------------------------------------------- |
| `unsupported_remux` | The file or the track is not eligible, or the switch is off                                                   |
| `unsafe_start`      | Picture and sound cannot both begin at or before the start                                                    |
| `remux_failed`      | ffmpeg gave nothing usable                                                                                    |
| `audio_gap`         | The copied sound is missing for over 100 ms and then goes on. Continue with `aac`. Also comes on a later part |

Copied sound may end before the picture. The server keeps the pictures after the last sound, up to 32 MiB, until it knows that no more sound follows. With more than that it answers `audio_gap`. The same if it finds no sound within the first 128 MiB that it reads for a start. End the stream after the last part, so that the browser plays them.

Known limit: a file with very long groups of pictures fails with `remux_failed`, because ffmpeg writes a whole group at once. At 24 pictures a second, that is from about 80 s between keyframes.

Known limit: Chrome cannot start at about 1 in 16 keyframes of H.264 files that have both open groups and layered B-frames, because later pictures refer to the group before. It fails on the original file at the same places. Neither an earlier start nor hiding the keyframe helps. The player reports that it cannot play the video, and "Try again" goes back to the last position.

This adds no route, header or path for a proxy in front of the server. It only adds the query `conversion=1` to `GET /api/files/{fileId}`, and `convert` to `GET /api/files/{fileId}/remux`. Let both through.

Position 0 is the start of the container, as in the apps, previews and smaller copies. `conversion.containerStartMs` is that place in the file's own timestamps. A transfer keeps those timestamps and adds `mediaOffsetMs`, which is only above zero if the container starts below zero. `X-Vokoma-Origin-Ms` is the sum of both. Subtitles use the file's timestamps: the media element's time minus `mediaOffsetMs`. `X-Vokoma-First-Ms` is the keyframe that the transfer starts with. Raise a start before `firstPictureMs` to it.

Only files in a stream root get `VOK1` gaps. Elsewhere a picture that stays for a second or more is not missing footage.

`test/conversion-media.ts` generates the files for the tests, and `test/conversion-browser.ts` serves them to a browser (see the [client README](../apps/client/README.md#browser-playback)).

### Cleanup preview

From the server source directory, run `pnpm --silent preview-cleanup < snapshot.json` for one media disk. The standalone command reads a supplied snapshot from standard input and prints JSON. Nothing invokes it during server startup. There is no library scan, database access, background job or cleanup operation. For example, use this invented snapshot.

```json
{
  "nowMs": 86400000,
  "clockTrusted": true,
  "disk": { "mounted": true, "measuredMs": 86400000, "freePercent": 10 },
  "groups": [
    {
      "id": "s",
      "kind": "stream",
      "location": "library",
      "complete": true,
      "watched": true,
      "files": [
        {
          "id": "a",
          "revision": "1",
          "watchedRevision": "1",
          "watched": true,
          "finalized": true,
          "playing": false,
          "downloading": false
        }
      ]
    }
  ]
}
```

Each group represents one entire broadcast or one anime season (`kind` set to `anime`). Use unique group and file IDs. Set `complete` only when membership is confirmed, including all expected parts or episodes. Supply current effective watched flags after manual changes, and the exact file revision covered by each watched flag. Set `finalized` only after writing stops. Use `bin` with the original `enteredBinMs` for a group already recycled. Report mixed locations as `mixed`. Missing or null evidence holds the group. Invalid structure, unknown fields or invalid timestamps reject the snapshot.

Times are UTC Unix milliseconds. Confirm the expected disk is mounted and the clock is reliable before setting those flags. Use false after an unexplained clock jump. The preview cannot detect a jump from a single snapshot. It accepts a free-space measurement up to five minutes old and rejects future readings.

Each group gets a reason and one decision. The example yields `recycle` with assumed entry now and expiry seven days later. For `in-bin`, the same calculation uses the original entry even after rewatching. Both include `expiresMs` and `due` (true at or past expiry). The current free percentage selects 60 days at 15% or above, seven days at 5% to below 15%, and one day below 5%. A fully watched anime season can only receive a `recommend` suggestion. A `keep` decision leaves the group where it is, including in the bin.
