# Extract PotPlayer bookmarks

Run from the repository root with Python 3.10+ and UTF-16 exports with a `REGEDIT4` or `Windows Registry Editor Version 5.00` header. Supply each Windows folder and its Vokoma root ID as a pair.

```sh
python3 tools/bookmarks/extract.py --map 'D:\Shows' anime --map 'D:\Clips' streams first.reg second.reg
```

Standard output is a sorted JSON array of records like `{"rootId":"anime","path":"Series/01.mkv","positionMs":3200,"name":"Opening"}`. Treat this output and the backups as private. Prefixes match whole path components case-insensitively. The longest match wins. The tool never opens media files or contacts the server.

The extractor joins numbered `BMList` paths to `BMItem_N` sections within each profile and backup. It reads `milliseconds*name*thumbnail`, discards thumbnails, and combines exact matches across all four output fields. Standard error reports exported, duplicate, malformed and unmapped counts. Unmapped bookmarks include paths outside configured roots and URLs. The separate `urls` count is the URL subset of `unmapped`. Unreadable or invalid export headers stop extraction before any JSON is emitted.

See the [server import instructions](../../server/README.md#import-potplayer-bookmarks) to preview mappings and apply the JSON.

Run the synthetic tests with `python3 -B -m unittest discover -s tools/bookmarks`.
