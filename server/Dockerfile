FROM node:24-bookworm-slim AS build
RUN corepack enable
WORKDIR /app/server
COPY server/package.json server/pnpm-lock.yaml server/pnpm-workspace.yaml ./
RUN pnpm install --frozen-lockfile
COPY server/tsconfig.json ./
COPY server/src ./src
RUN pnpm build && cp node_modules/@simplewebauthn/browser/dist/bundle/index.umd.min.js /app/passkeys.js && pnpm prune --prod

# ffmpeg with Intel's encoder, for smaller copies (Debian's cannot use the
# graphics chip). Only the programs, the two libraries they load at run time and
# the exact shared libraries of all four are kept. Both stages use the same base.
FROM node:24-bookworm-slim AS ffmpeg
# Newer versions want `-enc_time_base demux` for `-1` (src/media/ffmpeg.ts).
ADD --checksum=sha256:75558a2282c6f6f3ce88dd10e87c4b4d3af4736a1a1c812a57c1c57f849b58f6 \
    https://github.com/jellyfin/jellyfin-ffmpeg/releases/download/v8.1.3-2/jellyfin-ffmpeg8_8.1.3-2-bookworm_amd64.deb /tmp/ffmpeg.deb
RUN apt-get update && apt-get install -y --no-install-recommends /tmp/ffmpeg.deb \
    && cd /usr/lib/jellyfin-ffmpeg \
    && set -- ffmpeg ffprobe lib/dri/iHD_drv_video.so lib/libmfx-gen.so.1.2 \
    && for file in $(for f in "$@"; do echo "$PWD/$f"; ldd "$f" | awk '/=> \// {print $3}'; done | sort -u); do \
         case "$file" in /lib/*) destination="/kept/usr$file" ;; *) destination="/kept$file" ;; esac; \
         mkdir -p "$(dirname "$destination")" && cp -L "$file" "$destination" || exit 1; \
       done \
    && mkdir -p /kept/usr/bin \
    && ln -s ../lib/jellyfin-ffmpeg/ffmpeg ../lib/jellyfin-ffmpeg/ffprobe /kept/usr/bin/ \
    && find /usr/share/doc -name 'copyright*' -exec cp --parents '{}' /kept \;

FROM node:24-bookworm-slim AS runtime
# Links the published image to this repository so the release workflow may push it.
LABEL org.opencontainers.image.source="https://github.com/Alb11747/Vokoma"
COPY --from=ffmpeg /kept/ /
WORKDIR /app/server
COPY --from=build /app/server/package.json ./
COPY --from=build /app/server/node_modules ./node_modules
COPY --from=build /app/server/dist ./dist
# Stamp only the runtime package; source/contract generation stays deterministic.
ARG VOKOMA_VERSION=0.0.0
RUN VOKOMA_VERSION="$VOKOMA_VERSION" node --input-type=module -e 'import fs from "node:fs"; const p=JSON.parse(fs.readFileSync("package.json")); p.version=process.env.VOKOMA_VERSION; fs.writeFileSync("package.json", JSON.stringify(p)+"\n");'
USER node
EXPOSE 3000
ENTRYPOINT ["node", "dist/main.js"]
CMD ["api"]

FROM runtime AS web
COPY apps/client/build/web/ /app/web/
COPY --from=build /app/passkeys.js /app/web/passkeys.js
ENV VOKOMA_PACKAGED_WEB=1

# The default build needs only the server checkout.
FROM runtime AS standalone
