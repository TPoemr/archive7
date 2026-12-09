FROM dart:3.5.4-sdk AS build
WORKDIR /app
COPY pubspec.yaml pubspec.lock ./
RUN dart pub get
COPY lib ./lib
COPY bin ./bin
COPY migrations ./migrations
RUN dart compile exe bin/server.dart -o /app/archive7-server

FROM debian:bookworm-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates libssl3 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --create-home --uid 10001 archive7
WORKDIR /app
COPY --from=build /app/archive7-server ./archive7-server
COPY --from=build /app/migrations ./migrations
USER archive7
ENV A7_LISTEN_HOST=0.0.0.0 \
    A7_LISTEN_PORT=8080 \
    A7_TEMP_DIR=/tmp
EXPOSE 8080
ENTRYPOINT ["/app/archive7-server"]
