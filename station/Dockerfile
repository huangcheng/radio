# OTP station image. Build from repo root:
#   docker build -t radio-station -f station/Dockerfile station/
FROM erlang:27 AS build
WORKDIR /src
COPY rebar.config rebar.lock ./
COPY src src
COPY config config
RUN rebar3 as prod release

FROM debian:bookworm-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg ca-certificates curl \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 --home /tmp --shell /usr/sbin/nologin radio
WORKDIR /opt/radio
COPY --from=build /src/_build/prod/rel/radio/ ./
USER radio
ENV HOME=/tmp \
    ERL_EPMD_ADDRESS=127.0.0.1 \
    RADIO_MUSIC_DIR=/var/lib/radio/music
EXPOSE 8000
HEALTHCHECK --interval=30s --timeout=5s --retries=3 \
  CMD curl -fsSI --max-time 3 http://127.0.0.1:8000/stream >/dev/null || exit 1
CMD ["bin/radio", "foreground"]
