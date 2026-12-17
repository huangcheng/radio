# OTP station image. Build from repo root:
#   docker build -t radio-station -f station/Dockerfile station/
# Uses Aliyun Alpine mirrors (works on CN hosts; harmless elsewhere).
FROM erlang:27-alpine AS build
RUN apk --no-cache --repositories-file /dev/null \
      -X https://mirrors.aliyun.com/alpine/v3.22/main \
      -X https://mirrors.aliyun.com/alpine/v3.22/community \
      add --quiet bash curl ffmpeg
WORKDIR /src
COPY rebar.config rebar.lock ./
COPY src src
COPY config config
RUN rebar3 as prod release

FROM erlang:27-alpine
RUN apk --no-cache --repositories-file /dev/null \
      -X https://mirrors.aliyun.com/alpine/v3.22/main \
      -X https://mirrors.aliyun.com/alpine/v3.22/community \
      add --quiet bash curl ffmpeg \
    && addgroup -S -g 10001 radio \
    && adduser -S -D -u 10001 -G radio -h /home/radio radio
WORKDIR /opt/radio
COPY --from=build /src/_build/prod/rel/radio/ ./
USER radio
ENV HOME=/home/radio \
    ERL_EPMD_ADDRESS=127.0.0.1 \
    RADIO_MUSIC_DIR=/var/lib/radio/music \
    ERL_CRASH_DUMP=/tmp/erl_crash.dump \
    RUNNER_LOG_DIR=/tmp/log
EXPOSE 8000
HEALTHCHECK --interval=30s --timeout=5s --retries=3 \
  CMD curl -fsSI --max-time 3 http://127.0.0.1:8000/stream >/dev/null || exit 1
CMD ["bin/radio", "foreground"]
