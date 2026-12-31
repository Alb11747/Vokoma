# Subtitle renderer of the web player

`build.mjs` makes `build/web/subtitles/` for the website. `build-web.sh` calls it. The page loads the files only when a video needs them (`apps/client/lib/engine/web_subtitles.dart`).

- `player.js` drives JASSUB, which draws with libass.
- `NOTICES` has the licences of everything in that folder and is part of the image.
- The build replaces `rvfc-polyfill` (GPL) and `lfa-ponyfill` (gets fonts from Google) with empty modules, and fails if any other package gets into the bundle.
- The WASM files are copied unchanged into files of their own. That, the notices and the source code below are what the LGPL asks for, because FriBidi is in them.

## The source archive

The image is public, so the source of the WASM files must be, too. It is the file of a GitHub release of its own, `jassub-2.5.41-source`, because `publish.mjs` deletes old nightlies. That release must exist before the first image that contains these files, and stay for as long as such an image does.

```sh
bash source.sh /tmp/jassub-source
gh release create jassub-2.5.41-source /tmp/jassub-source/jassub-2.5.41-source.tar.xz* \
  --prerelease --latest=false --title 'Source code of JASSUB 2.5.41' --notes-file SOURCE.md
```

Keep `--prerelease --latest=false`, or the apps take it for an update.

## Another version of JASSUB

The version is pinned exactly, because `player.js` uses members that JASSUB does not document. To change it, set the version in `package.json`, `NOTICES`, `SOURCE.md` and `source.sh` with the commit that has the same WASM files, update the lock file and the sums in `build.mjs`, compare the licences, publish a new source archive and run the browser gate (`apps/client/README.md`).
