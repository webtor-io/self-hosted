ARG ALPINE_VER="3.22"
ARG S6_OVERLAY_VER="3.2.0.2"
ARG S6_VERBOSITY=1

# Component images are pinned by tag AND digest so Renovate can bump them
# one at a time and each component's provenance is fully reproducible.
# Nothing is compiled here any more. The Alpine base below and its apk
# packages are NOT pinned to a digest and will float to whatever `apk add`
# resolves at build time.
FROM ghcr.io/webtor-io/torrent-store:master@sha256:031bb7daa2e061ea52970fbc9173fba66d3856ae2f212808435d9aaddb02d0ce AS torrent-store
FROM ghcr.io/webtor-io/magnet2torrent:master@sha256:8491af88a91287172b1b8d246830e818bea79b2bc1d9e55370bc4f15e68682aa AS magnet2torrent
FROM ghcr.io/webtor-io/external-proxy:master@sha256:b2e14e62b15a436771abce79790b2c3de61573adccc6bc0f02dbde26b18212cd AS external-proxy
FROM ghcr.io/webtor-io/torrent-web-seeder:master@sha256:5ff67d436d526bd33ad5beae4f3f674d60b5459eabf73c26538d15a000243305 AS torrent-web-seeder
FROM ghcr.io/webtor-io/torrent-web-seeder-cleaner:main@sha256:14bb5bb3cb50b566242e6cbaa4ab8dbee823fc5256f92c1acb9345cd614499ff AS torrent-web-seeder-cleaner
FROM ghcr.io/webtor-io/link-seeder:main@sha256:fb81bbfa924ac6ba5641219e001d52967e48cc63f2787e86d0612a50815500ae AS link-seeder
FROM ghcr.io/webtor-io/content-transcoder:master@sha256:3e7d29215ab23ba1228f5e42c15fcf710de853a5afa70eedac2ea495ae2176cf AS content-transcoder
FROM ghcr.io/webtor-io/content-prober:master@sha256:1acbdaba3ac2b7a2a1aad0353e36a192140cbe64562db8bfe7964863974b6fd3 AS content-prober
FROM ghcr.io/webtor-io/torrent-archiver:master@sha256:747bfb18fef6915e85e69e41cb703602e958a0fd7d52ca8f8ed2eea64c6b100a AS torrent-archiver
FROM ghcr.io/webtor-io/srt2vtt:master@sha256:2d07fdc7bc3f4fb199f82f9124dd5dc5ac1e4869ab2591964eecac28d54ceefd AS srt2vtt
FROM ghcr.io/webtor-io/subtitle-translate:master@sha256:2deca8ec2d1c1f765c4a728df438605ecc1b3bbf71da0d782f46c294f01ba784 AS subtitle-translate
FROM ghcr.io/webtor-io/video-info:master@sha256:3636f700b50463351b5e97f181d49d03ece6b74379ee6f48f69208857ccae216 AS video-info
FROM ghcr.io/webtor-io/torrent-http-proxy:master@sha256:7ee63dbef8cf48a7b9388cecfcbfd07e097c1af5c793eaad1300e441275aeecd AS torrent-http-proxy
FROM ghcr.io/webtor-io/rest-api:main@sha256:69436fed69295ce700c7eae4ddfe9eac0d9f723cd013c80a5d9c77a10182792f AS rest-api
FROM ghcr.io/webtor-io/web-ui:main@sha256:1276c1c01927c3cf2aa6badbeaef15d03a256845a254a6baa7549307464b2286 AS web-ui
FROM ghcr.io/webtor-io/nginx-vod:main@sha256:8a86365563d6f0312d9d542a56997375681b6ed808f3f2b0bc02fc280e422033 AS nginx-vod
FROM ghcr.io/webtor-io/vault:main@sha256:fc284892f1d86ed595401cbc1c504bb706f7fa9682e451bcecca1b8f1ce4981d AS vault

# Not a webtor component: the S3 gateway backing /storage. Apache 2.0, one
# static binary, and its posix backend keeps objects as ordinary files so a
# self-hoster can read their own data without this program. Pinned like every
# other stage; Renovate does not watch it (renovate.json matches
# ghcr.io/webtor-io/**), so bumps here are deliberate and manual.
FROM ghcr.io/versity/versitygw:latest@sha256:c4cbd9d9cb8dedbb055ac788dbd02635651b9b1cebac95b095b3217231aa87ad AS versitygw

# Not webtor components: the event bus and the CLI that provisions its stream.
# Both publish linux/amd64 and linux/arm64. Renovate does not watch either
# (renovate.json matches ghcr.io/webtor-io/**), so bumps here are manual.
FROM nats:alpine@sha256:d4ac35882ac65aff236cd65b9d3fa4d24332c681e1a85f94eedccd3cdd65b1da AS nats
FROM natsio/nats-box:latest@sha256:ffce8bd103383f179f8c7f11cf645726acf5d17280706c530c3b342dbe16334c AS natsbox

FROM alpine:${ALPINE_VER}

ARG S6_OVERLAY_VER
ARG S6_VERBOSITY
ARG TARGETARCH
ENV S6_VERBOSITY=$S6_VERBOSITY

LABEL org.opencontainers.image.source="https://github.com/webtor-io/self-hosted"

RUN apk --no-cache add redis ffmpeg ca-certificates openssl pcre zlib envsubst uuidgen \
    postgresql postgresql-client postgresql-contrib curl attr

ADD https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VER}/s6-overlay-noarch.tar.xz /tmp/
RUN tar -C / -Jxpf /tmp/s6-overlay-noarch.tar.xz && rm /tmp/s6-overlay-noarch.tar.xz

# s6-overlay ships per-arch tarballs under names that do not match TARGETARCH.
RUN case "$TARGETARCH" in \
      amd64) s6arch=x86_64 ;; \
      arm64) s6arch=aarch64 ;; \
      *) echo "unsupported TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
    esac && \
    curl -fsSL -o /tmp/s6-overlay-arch.tar.xz \
      "https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VER}/s6-overlay-${s6arch}.tar.xz" && \
    tar -C / -Jxpf /tmp/s6-overlay-arch.tar.xz && \
    rm /tmp/s6-overlay-arch.tar.xz

WORKDIR /app

# Binary names must match what the s6 run scripts invoke (/app/<service>).
COPY --from=torrent-store /server ./torrent-store
COPY --from=magnet2torrent /server ./magnet2torrent
COPY --from=external-proxy /server ./external-proxy
COPY --from=torrent-web-seeder /server ./torrent-web-seeder
COPY --from=torrent-web-seeder-cleaner /server ./torrent-web-seeder-cleaner
COPY --from=link-seeder /server ./link-seeder
COPY --from=torrent-archiver /server ./torrent-archiver
COPY --from=srt2vtt /server ./srt2vtt
COPY --from=subtitle-translate /server ./subtitle-translate
COPY --from=video-info /server ./video-info
COPY --from=torrent-http-proxy /server ./torrent-http-proxy
COPY --from=rest-api /server ./rest-api
COPY --from=versitygw /usr/local/bin/versitygw ./versitygw
COPY --from=nats /usr/local/bin/nats-server ./nats-server
COPY --from=natsbox /usr/local/bin/nats ./nats
COPY --from=content-transcoder /app/server ./content-transcoder
COPY --from=content-transcoder /app/player ./player
# Only the binary: it shells out to ffprobe, which this image already carries
# for content-transcoder.
COPY --from=content-prober /app/server ./content-prober
COPY --from=web-ui /app/server ./web-ui/web-ui
COPY --from=web-ui /app/templates ./web-ui/templates
COPY --from=web-ui /app/pub ./web-ui/pub
COPY --from=web-ui /app/migrations ./web-ui/migrations
COPY --from=web-ui /app/assets/dist ./web-ui/assets/dist
COPY --from=nginx-vod /usr/local/nginx /usr/local/nginx

# Vault gets its own working directory, not /app, because common-services
# discovers migrations at the CWD-relative path "migrations". Since web-ui
# moved into ./web-ui above, /app/migrations does not exist for anyone --
# started from /app, vault would silently discover zero migrations, create
# an empty gopg_migrations table, and never create its own schema.
COPY --from=vault /server ./vault/vault
COPY --from=vault /migrations ./vault/migrations

COPY etc/webtor /etc/webtor
COPY etc/nginx/conf /usr/local/nginx/conf
COPY s6-overlay /etc/s6-overlay
COPY cont-init.d /etc/cont-init.d

RUN find /etc/s6-overlay -type f \( -name run -o -name up \) -exec chmod +x {} +
RUN find /etc/cont-init.d -type f -exec chmod +x {} +

EXPOSE 8080
# Optionally expose Postgres for host access
EXPOSE 5432

ENTRYPOINT ["/init"]
