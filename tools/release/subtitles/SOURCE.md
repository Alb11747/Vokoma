# Source code of the subtitle renderer in the Vokoma web image

The web image contains four files of JASSUB 2.5.41 in `/app/web/subtitles/`: `jassub-worker.wasm`, `jassub-worker-modern.wasm` and the script that loads each. They include FriBidi, which is under the GNU Lesser General Public License, version 2.1 or later. This archive is their complete source code: JASSUB, the libraries in `lib/`, the patches in `build/patches/` and the build scripts. `SOURCES` lists the exact commits. `NOTICES` has all licences.

## Build it

You need Docker. The compiler is Emscripten 6.0.12, from the image that `Dockerfile` names.

```sh
docker build -t jassub-build .
docker run --rm -v "$PWD":/code jassub-build
```

The results are in `src/wasm/`. JASSUB publishes the two `.js` files after a pass through its TypeScript compiler (`npm run build`).

## Use a changed version

Change what you like, build it and replace the four files, for example with `-v "$PWD/jassub-worker.wasm":/app/web/subtitles/jassub-worker.wasm:ro` for the container.
