# Uplink relay in a container (docs/network/self-hosting.md).
#
#   docker build -t ghost-relay .            # from messaging/relay
#   docker run -d --name ghost-relay -p 127.0.0.1:8787:8787 -v ghost-relay-data:/data \
#     --env-file relay.env --restart unless-stopped ghost-relay
#
# Or deploy/compose.yaml, which adds Caddy for TLS (and coturn for calls, if you want it).
# Dart dependencies resolve offline. The runtime installs curl and the system CA bundle.

# Release builds provide the exact native executable already tested by the program job.
# BuildKit prunes the unused input stage in each mode.
ARG PROGRAM_SOURCE=build
FROM dart:3.11 AS build
WORKDIR /src
COPY pubspec.yaml ./
COPY bin ./bin
COPY lib ./lib
# The test package is for development only: without it there is nothing to fetch, and pub get only writes the
# package config the compiler reads.
RUN sed -i '/^dev_dependencies:/,$d' pubspec.yaml && dart pub get --offline
RUN mkdir -p /out/data && dart compile exe bin/relay.dart -o /out/ghost-relay

FROM scratch AS prebuilt
COPY out /out

FROM ${PROGRAM_SOURCE} AS program

# APNs uses the HTTP/2 client in curl. Keep the runtime unprivileged.
FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl && rm -rf /var/lib/apt/lists/*
COPY --from=program /out/ghost-relay /app/ghost-relay
# What it keeps (pairings, usernames, sealed backups, Files, the Marketplace) lives in /data, owned by the user it runs
# as: never root.
COPY --from=program --chown=65532:65532 /out/data /data
USER 65532:65532
VOLUME /data
EXPOSE 8787
# Listens on every interface inside the container; publish the port to 127.0.0.1 only (as above) and let the web
# server that holds the certificate pass requests on to it.
ENTRYPOINT ["/app/ghost-relay", "--host", "0.0.0.0", "--port", "8787", "--data", "/data"]
