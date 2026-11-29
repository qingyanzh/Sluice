# syntax=docker/dockerfile:1
# Sluice account service and gateway, with the website baked in.
# Build from the repository root:  docker build -f deploy/Dockerfile -t sluice-server .

FROM rust:1-bookworm AS build
WORKDIR /src
COPY server/ server/
RUN --mount=type=cache,id=sluice-registry,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,id=sluice-server-target,target=/src/server/target,sharing=locked \
    cd server && cargo build --release --locked \
    && mkdir -p /out && cp target/release/sluice-account target/release/sluice-gateway /out/

FROM debian:bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --uid 10001 --home-dir /data --shell /usr/sbin/nologin sluice \
 && mkdir -p /data /srv/downloads && chown sluice /data
COPY --from=build /out/sluice-account /out/sluice-gateway /usr/local/bin/
COPY website/ /srv/website/
ENV DATABASE_PATH=/data/accounts.db \
    SITE_DIR=/srv/website \
    DOWNLOADS_DIR=/srv/downloads \
    RUST_LOG=info
USER sluice
WORKDIR /data
VOLUME ["/data"]
# compose.yaml picks the binary; default to the account service.
CMD ["sluice-account"]
