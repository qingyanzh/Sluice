# Sluice account service and gateway, with the website baked in.
# Build from the repository root:  docker build -f deploy/Dockerfile -t sluice-server .

FROM rust:1-bookworm AS build
WORKDIR /src
COPY server/ server/
# The gateway embeds the mainland-China country database for visit regions (visits.rs).
COPY resources/geoip-cn.mmdb resources/geoip-cn.mmdb
RUN cd server && cargo build --release --locked

FROM debian:bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --uid 10001 --home-dir /data --shell /usr/sbin/nologin sluice \
 && mkdir -p /data /srv/downloads && chown sluice /data
COPY --from=build /src/server/target/release/sluice-account /src/server/target/release/sluice-gateway /usr/local/bin/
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
